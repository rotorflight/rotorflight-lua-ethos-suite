-- A single flat MSP request queue: FIFO + one in-flight message + a retry
-- counter. Private to the background task subsystem -- the only way
-- anything else may add work to it is via lib/bus.lua's "msp.request"
-- topic (see tasks/background.lua), never by loading this file directly.
--
-- Adapted from rotorflight-lua-ethos's RF2/MSP/mspQueue.lua: one flat
-- object, no per-request promise/future, replies delivered via a plain
-- callback (`processReply`) stored on the same message table that was
-- queued.
--
-- This file used to force a full `collectgarbage()` in _finish(), i.e. on
-- *every* completed message, justified above as "that same file's deliberate
-- RAM discipline". That rationale did not survive contact with
-- docs/memory-and-module-lifecycle.md section 9: a live A/B log there measured
-- a forced full collect as making no difference to RAM growth at all, because
-- a full cycle can only reclaim what is genuinely unreachable. The call
-- therefore bought nothing in memory, on a path that runs on every background
-- task wakeup. (Its cost is a separate question and is *not* established here:
-- measured on desktop Lua 5.3, one forced collect at a few hundred KB of live
-- heap costs a few hundredths of a millisecond and scales with the heap -- see
-- the printed figures in bin/msp_gc/verify_msp_disconnect.lua. What that costs
-- on a radio is unmeasured.) The incremental collector reclaims these message
-- tables on its own, on its own schedule.
--
-- Queue:clear() keeps its collect: it is rare (transport swap, arming,
-- disconnect) and lands on a real teardown, which is the one place a forced
-- cycle is worth having.
--
-- IMPORTANT: this module takes the shared tasks/msp/common.lua *instance*
-- as a constructor argument (Queue.new(common)) rather than loading its own
-- copy via loadfile(). loadfile() has no require()-style caching -- two
-- independent loadfile("tasks/msp/common.lua") calls (one here, one in
-- tasks/background.lua) would produce two separate module instances, each with
-- its own `transport` upvalue, and setTransport() on one would never be
-- seen by the other. There must be exactly one common.lua instance,
-- created once by tasks/background.lua and handed to both setTransport() and
-- this queue.
--
-- Message shape: {
--   command = <MSP command id>,
--   payload = {...} | nil,              -- omit/{} for parameterless reads
--   isWrite = true | nil,                -- only matters to CRSF (frame type)
--   processReply = function(message, buf) ... end,
--   errorHandler = function(reason) ... end,   -- reason: "timeout"|"max_retries"|
--                                              -- "callback_error"|"queue_error"|...
--   simulatorResponse = {...},           -- reply bytes used in the Ethos simulator
--   retryDelay = <seconds added to the 0.8s default>,
--   maxRetries = <default 5>,
--   noLateHold = true | nil,              -- a write whose answer is a bare acknowledgement: a late copy
--                                         -- of it may be taken by the next request with its command,
--                                         -- and that does no harm, so that request is not held back (#2964)
--   validUntil = <os.clock() time after which it is not sent, or sent again: error "expired">,
--   clearQueue = true,                    -- handled by tasks/background.lua before add()
-- }

local Queue = {}
Queue.__index = Queue
local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local debugLog = requireModule("lib/debug_log.lua")

local DEFAULT_RETRY_DELAY = 0.8
local DEFAULT_MAX_RETRIES = 5
local MAX_PENDING = 20
local EMPTY_PAYLOAD = {}

-- Computed once at load, the same way tasks/session.lua does for its own
-- simulator gate: system.getVersion() crosses the C++/Lua boundary and
-- allocates a table per call, and whether the script runs in the Ethos
-- simulator cannot change while the script is running. Re-deriving it on every
-- tick bought one table and one boundary crossing per wakeup for a constant.
local isSim = system.getVersion().simulation == true

-- A page's processReply/errorHandler runs inside the background task's
-- wakeup (issue #2363). Ethos does not stop a task whose wakeup raises: it logs
-- the error and calls wakeup again -- measured in the WASM simulator, Ethos
-- 26.1.3, 1020 errors in a row from taskWakeup() and the task was still being
-- called; not measured on a radio. What an error does cost is the rest of that
-- tick, and taskWakeup() runs the scheduler (session, audio events, logging)
-- after the queue, so one that repeats starves all of it on every tick. So both
-- are called under pcall: the failure is printed, the queue carries on, and the
-- page is told through its errorHandler where there is one.
--
-- Printed, not swallowed -- and at most once a second per call site, because a
-- reply that fails will fail again on the next poll of the same page. The
-- count of lines held back goes on the next line that does get through.
local REPORT_INTERVAL = 1
local lastReportAt = {}
local suppressed = {}

-- Lua lets error() carry any value, and converting one can raise: a table with
-- a __tostring that throws would make the report itself the second failure, and
-- Queue:wakeup() calls report() outside its pcall. So the conversion is guarded
-- and falls back to the type.
local function errorText(err)
  local ok, text = pcall(tostring, err)
  if ok and type(text) == "string" then return text end
  return "<error of type " .. type(err) .. ">"
end

local function report(site, err)
  local now = os.clock()
  local last = lastReportAt[site]
  if last and (now - last) >= 0 and (now - last) < REPORT_INTERVAL then
    suppressed[site] = (suppressed[site] or 0) + 1
    return
  end
  lastReportAt[site] = now
  local held = suppressed[site]
  suppressed[site] = nil
  print("[msp queue] " .. site .. " failed: " .. errorText(err)
    .. (held and (" (+" .. held .. " suppressed)") or ""))
end

local function notifyError(message, reason)
  if message then debugLog.msp("ERR", message.command, message.payload, reason) end
  local handler = message and message.errorHandler
  if handler then
    local ok, err = pcall(handler, reason)
    if not ok then report("errorHandler", err) end
  end
end

-- A request that was sent more than once, or retired without an answer, can
-- still be answered late: by the copy the FC buffered, or by an answer that
-- comes after the retry window. That answer carries this command, so the next
-- request with the same command would take it for its own (issue #2738). Such
-- a command is held back for one reply window before its next send. Meanwhile
-- no request with that command is armed, so mspPollReply() discards the late
-- answer. A request sent once and answered is not late, so it holds nothing.
local function holdLateAnswers(queue, msg, answered)
  if not msg or queue.retryCount == 0 then return end
  if answered and queue.retryCount == 1 then return end
  -- A write answered by a bare acknowledgement (noLateHold): a late copy of it, taken by the
  -- next write with the same command, changes nothing, and the hold would cost a full
  -- reply window before that write goes out (#2964).
  if msg.noLateHold then return end
  queue.quietUntil[msg.command] = os.clock() + DEFAULT_RETRY_DELAY + (msg.retryDelay or 0)
  queue.common.mspForgetRequest()
end

function Queue.new(common)
  -- A new queue is a new link (tasks/background.lua makes one on a transport
  -- swap): version 2 until setFirmwareApi() says otherwise.
  common.setFraming(2)
  return setmetatable({
    common = common,
    pending = {},
    current = nil,
    lastSent = nil,
    retryCount = 0,
    resendNow = false,
    -- Off until the session has read an API version that has the firmware
    -- fix this relies on; see Queue:setFirmwareApi().
    resendOnBreak = false,
    rxFrames = 0,
    -- The shared common instance outlives a queue (tasks/background.lua
    -- makes a new queue on a transport swap), so start from its count or the
    -- first message would see every break it ever recorded as a new one.
    rxBreaks = (common.mspRxBreakInfo()),
    framingFallbacks = common.mspFramingFallbackCount(),
    lastTickAt = nil,
    -- Frames already handed to the transport, snapshot for msg.sent below.
    txFrames = common.mspTxFrameCount(),
    -- Command id -> os.clock() time before which it is not sent again; see
    -- holdLateAnswers().
    quietUntil = {},
  }, Queue)
end

-- Called by tasks/session.lua once MSP_API_VERSION has answered, and with nil
-- on a disconnect. Resending on a broken reply needs the firmware to answer a
-- request that replaces a reply in progress with a reply of its own, START
-- frame first. That is rotorflight-firmware #521, MSP API 12.10, in no 4.6
-- release. On 4.6 the resend's answer comes without a START frame and is
-- discarded, so an early resend would only spend an attempt; the queue keeps
-- waiting for retryDelay of silence there, as it always did.
--
-- The same API version selects the framing (tasks/msp/common.lua). Version 3
-- is offered from 12.10, the version of Rotorflight 4.7, which is to carry
-- rotorflight-firmware #583. A 12.10 build without it refuses version 3 once,
-- and the link falls back to version 2 for its lifetime.
function Queue:setFirmwareApi(major, minor)
  local apiWith12_10 = major ~= nil and minor ~= nil
    and (major > 12 or (major == 12 and minor >= 10))
  self.resendOnBreak = apiWith12_10
  self.common.setFraming(apiWith12_10 and 3 or 2)
end

function Queue:isProcessed()
  return not self.current and #self.pending == 0
end

function Queue:add(message)
  if not message or not message.command or type(message.command) ~= "number" or (message.payload and type(message.payload) ~= "table") then
    notifyError(message, "invalid_request")
    return false
  end
  if #self.pending >= MAX_PENDING then
    notifyError(message, "queue_full")
    return false
  end

  self.pending[#self.pending + 1] = message
  return true
end

-- Drops everything in-flight/queued -- called on transport swap (see
-- tasks/background.lua's checkTransportChange()), which a mid-reboot
-- telemetry-link dropout triggers just as readily as a real protocol
-- change. Self-caught bug, found live: this used to wipe self.current/
-- self.pending with no notification at all, so a page waiting on that
-- message's callback (e.g. app/page_runtime.lua's performSave(), which
-- only closes its "Saving..." dialog and re-enables Save/Reload from
-- processReply/errorHandler) never heard back -- neither success nor
-- error, no eventual max_retries timeout either, since the message was
-- gone from the queue entirely, not merely slow. The dialog then had no
-- event left that could ever close it, short of reloading the whole
-- script. Snapshot both before resetting queue state so a handler that
-- itself calls Queue:add() (e.g. a retry) lands in the already-cleared
-- queue, not the one about to be discarded.
--
-- Also called on disconnect (tasks/session.lua's setConnected()) and on
-- arming (its updateArmState()) -- a link that went away takes the queue with
-- it, and the next handshake must not queue FIFO behind a backlog that can no
-- longer be answered.
--
-- The collectgarbage() here is the one full cycle this file keeps, and it is
-- deliberate: clear() is rare and lands on a real teardown, which is the only
-- place a forced cycle earns its cost. By clearing droppedCurrent and
-- droppedPending before calling collectgarbage(), the dropped messages and
-- payloads are immediately reclaimed along with what the surrounding teardown
-- left behind. _finish() below is the hot path and does not have even that.
function Queue:clear(sameLink)
  local droppedCurrent = self.current
  local droppedPending = self.pending
  self.pending = {}
  self.current = nil
  self.lastSent = nil
  self.retryCount = 0
  self.resendNow = false
  self.common.mspClearBufs()
  -- sameLink: the link stays up (an arming clear), so the answer to the request cleared here can
  -- still come, the copy the flight controller buffered or a reply in transit. Its command is held
  -- back the way a retried request is held (holdLateAnswers, #2738), so the next request with that
  -- command does not take that late answer for its own (CodeRabbit, #2967). A clear on a new link
  -- holds nothing: the next request is the first on that link.
  if droppedCurrent and sameLink then
    self.quietUntil[droppedCurrent.command] = os.clock() + DEFAULT_RETRY_DELAY + (droppedCurrent.retryDelay or 0)
    self.common.mspForgetRequest()
  end
  if droppedCurrent then notifyError(droppedCurrent, "cleared") end
  for i = 1, #droppedPending do notifyError(droppedPending[i], "cleared") end
  droppedCurrent = nil
  droppedPending = nil
  collectgarbage()
end

local function popFirst(list)
  return table.remove(list, 1)
end

-- Retires whatever message is in flight.
--
-- The shared TX buffer in tasks/msp/common.lua belongs to the *message* being
-- sent, not to the queue, and mspSendRequest() refuses to arm a new one while
-- that buffer is still populated. So retiring a message has to hand the buffer
-- back -- otherwise a message that died between two of its frames left the
-- buffer occupied for the rest of the script's life, and from then on every
-- mspSendRequest() returned false without putting a byte on the wire, mspLastReq
-- was never updated, mspPollReply() could never match, and each new message
-- burned its whole retry budget before dying on max_retries. All MSP traffic
-- dead, no error and no timeout to show for it, and the only way out was
-- reloading the script.
--
-- Doing it here rather than at the individual abort sites makes that a
-- property of "a message ended" instead of something each new `return` has to
-- remember.
--
-- No forced GC cycle here, unlike the other teardown boundary in this file:
-- Queue:clear() is rare and lands on a real teardown, while processQueue()
-- runs this on every background task wakeup. The header comment says what a
-- full collect does and does not buy; bin/msp_gc/verify_msp_disconnect.lua
-- pins both halves of that.
function Queue:_finish(answered)
  holdLateAnswers(self, self.current, answered)
  self.common.mspClearTxBuf()
  self.current = nil
  self.lastSent = nil
  self.retryCount = 0
  self.resendNow = false
end

-- Abort the in-flight message: retire it, then report the reason. The message
-- is snapshotted before _finish() because that clears self.current, and the
-- handler has to be the one belonging to the message that was just abandoned.
function Queue:abortCurrent(reason, answered)
  local msg = self.current
  self:_finish(answered)
  notifyError(msg, reason or "aborted")
  return msg
end

function Queue:_deliver(buf)
  local msg = self.current
  self:_finish(true)
  if msg.processReply then
    -- The queue is already clear of this message (see _finish() above), so a
    -- failing callback leaves nothing half-done on this side.
    local ok, err = pcall(msg.processReply, msg, buf)
    if not ok then
      report("processReply", err)
      notifyError(msg, "callback_error")
    end
  end
end

function Queue:processQueue()
  if self:isProcessed() then return end

  if not self.current then
    self.current = popFirst(self.pending)
    self.retryCount = 0
    self.lastSent = nil
  end

  local msg = self.current
  local payload = msg.payload or EMPTY_PAYLOAD
  if not msg.command or type(msg.command) ~= "number" or type(payload) ~= "table" then
    return self:abortCurrent("invalid_request")
  end

  local common = self.common

  if isSim then
    if not msg.simulatorResponse then
      debugLog.msp("SIM", msg.command, msg.payload, "no_response")
      return self:abortCurrent("no_response")
    end
    debugLog.msp("SIM>", msg.command, msg.payload)
    debugLog.msp("SIM<", msg.command, msg.simulatorResponse)
    self:_deliver(msg.simulatorResponse)
    return
  end

  local retryDelay = DEFAULT_RETRY_DELAY + (msg.retryDelay or 0)
  local maxRetries = msg.maxRetries or DEFAULT_MAX_RETRIES
  local now = os.clock()

  -- Not aborted while an answer may still be on its way: only a send is refused.
  if msg.validUntil and now >= msg.validUntil
    and (not self.lastSent or self.resendNow or (now - self.lastSent) >= retryDelay) then
    return self:abortCurrent("expired")
  end

  -- Held back by holdLateAnswers(). The hold stops the send only: the rest of
  -- this wakeup still reads the transport, which discards the late answer.
  local heldUntil = self.quietUntil[msg.command]
  local held = not self.lastSent and heldUntil ~= nil and now < heldUntil

  if not held and (not self.lastSent or self.resendNow or (now - self.lastSent) >= retryDelay) then
    -- Only give up once a *previous* send's own retryDelay window has
    -- fully elapsed with no reply -- never fail the message in the same
    -- breath as firing a fresh (re)send, which would judge that attempt
    -- before it had any chance at a reply. Self-caught bug: this used to
    -- resend and immediately check retryCount > maxRetries in the same
    -- call, so the last permitted retry was always declared failed on
    -- arrival instead of getting its own window -- effectively giving
    -- every message one fewer real attempt than maxRetries promised.
    if self.lastSent and self.retryCount > maxRetries then
      return self:abortCurrent("max_retries")
    end
    -- The return value used to be dropped on the floor, which made a refused
    -- hand-off indistinguishable from a successful send: lastSent and
    -- retryCount were advanced either way, so maxRetries was reached after
    -- 6 x 0.8s of wall clock with not one byte having left the radio. Count
    -- real hand-offs only, and say so out loud when there was none.
    if common.mspSendRequest(msg.command, payload, msg.isWrite) then
      -- The note is built only when it is printed: this runs on every send and resend.
      if debugLog.mspEnabled() then
        debugLog.msp("TX", msg.command, payload, "try=" .. tostring(self.retryCount + 1))
      end
      -- Arming the local TX buffer is not a send: the transport may refuse the
      -- frame, or a teardown may drop it before it goes out. msg.sent is set
      -- after the handoff below, and is the only evidence page_runtime uses
      -- to tell a reboot that went out from one that never did (#2863).
      self.lastSent = now
      self.retryCount = self.retryCount + 1
      self.resendNow = false
      self.rxFrames = common.mspRxFrameCount()
    else
      debugLog.msp("TX!", msg.command, payload, "tx_busy")
    end
  end

  -- One frame per wakeup, deliberately. Both transports hand the frame to
  -- Ethos's pushFrame(). Draining a whole multi-frame write in one tick
  -- (#2411) broke every save on hardware -- the burst outruns what
  -- pushFrame() will queue, so the FC never sees a complete write. A frame
  -- pushFrame() refuses is kept for the next tick rather than lost
  -- (common.lua's mspProcessTxQ). An abandoned mid-send write no longer
  -- poisons the link either way, since _finish() hands the TX buffer back.
  common.mspProcessTxQ()

  -- A frame of this message actually reached the transport. Marking it at
  -- mspSendRequest() time instead would let a queue teardown that drops an
  -- unsent MSP_REBOOT pass for a reboot that happened: the same-board
  -- reconnect would then settle a restart that is still owed (#2863).
  local txFrames = common.mspTxFrameCount()
  if txFrames ~= self.txFrames then
    self.txFrames = txFrames
    msg.sent = true
  end

  local cmd, buf, err = common.mspPollReply()

  -- Never resend while the FC is still sending a reply this side can use.
  -- retryDelay used to count from the send alone, so a reply longer than the
  -- window (a 448-byte reply is ~90 S.Port frames) was cut off by a resend
  -- part-way through, and every attempt died the same way until max_retries
  -- failed the page load. Every reply frame re-arms the window, including
  -- ones this side discards.
  local rxFrames = common.mspRxFrameCount()
  if rxFrames ~= self.rxFrames then
    self.rxFrames = rxFrames
    if self.lastSent then self.lastSent = now end
  end

  -- A reply dropped part-way (a lost frame breaks the sequence) is resent on
  -- the next tick, not after retryDelay of silence, on firmware that answers
  -- a replacement request with its own START frame (see setFirmwareApi()).
  -- The rest of the broken reply keeps arriving and is discarded, so it
  -- cannot poison the new one. Waiting for silence cost retryDelay plus the
  -- rest of the old reply on every lost frame -- over a second for a long
  -- reply; this costs one round trip. The break still spends an attempt, so a
  -- link that keeps losing frames ends in max_retries as before. No resend
  -- while a newer reply is already being assembled: it would throw that reply
  -- away.
  -- The firmware refused version 3 and the link is back on version 2 (see
  -- tasks/msp/common.lua's receivedReply()). The request was answered at once
  -- with a refusal, so there is nothing to wait for: send it again now. The
  -- refused attempt is not counted -- the request never reached the command.
  local fallbacks = common.mspFramingFallbackCount()
  if fallbacks ~= self.framingFallbacks then
    self.framingFallbacks = fallbacks
    if self.lastSent then
      self.resendNow = true
      if self.retryCount > 0 then self.retryCount = self.retryCount - 1 end
    end
    debugLog.msp("V2", msg.command, EMPTY_PAYLOAD, "firmware refused framing 3")
  end

  local breaks, expected, got, bytes, size = common.mspRxBreakInfo()
  if breaks ~= self.rxBreaks then
    self.rxBreaks = breaks
    if self.lastSent and self.resendOnBreak and not common.mspRxInProgress() then
      self.resendNow = true
    end
    -- MSP-log only: got past expected means frames were lost; gap is the
    -- time since the previous tick, long gaps pointing at an overflowed Ethos
    -- frame queue.
    if debugLog.mspEnabled() then
      debugLog.msp("SEQ", msg.command, EMPTY_PAYLOAD, string.format(
        "expected=%d got=%d bytes=%d/%d gap=%dms", expected, got, bytes, size,
        math.floor(((now - (self.lastTickAt or now)) * 1000) + 0.5)))
    end
  end
  self.lastTickAt = now

  if cmd == msg.command and not err then
    debugLog.msp("RX", cmd, buf)
    self:_deliver(buf)
  elseif err then
    debugLog.msp("ERR", msg.command, msg.payload or EMPTY_PAYLOAD, err)
    self:abortCurrent(err, true)
  end
end

-- What the background task calls every tick. processQueue() reaches into the
-- transport (Ethos's pushFrame()/popFrame()), and an error from there used to
-- leave the task through taskWakeup(). Here it is printed, the message that was
-- in flight is retired with "queue_error", and the next one gets its turn.
--
-- The state is reset by hand first rather than through _finish(): _finish()
-- reaches into the transport too, and if that is what just failed, retiring
-- through it would fail the same way and leave self.current set -- the same
-- error again on every tick, and the queue stuck behind it.
function Queue:wakeup()
  local ok, err = pcall(self.processQueue, self)
  if ok then return end
  report("processQueue", err)

  local msg = self.current
  self.current = nil
  self.lastSent = nil
  self.retryCount = 0
  self.resendNow = false
  local cleared, clearErr = pcall(self.common.mspClearTxBuf)
  if not cleared then report("mspClearTxBuf", clearErr) end
  notifyError(msg, "queue_error")
end

return Queue
