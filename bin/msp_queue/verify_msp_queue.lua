-- Behaviour check for the MSP request queue (issue #2378).
--
-- Run it:
--     lua5.4 bin/msp_queue/verify_msp_queue.lua
--
-- What it drives, and why:
--   * tasks/msp/common.lua and tasks/msp/queue.lua are pure functions of a
--     transport, a clock and a set of queued messages -- no radio, no FC and
--     no Ethos needed. The transport is a stub that records every frame handed
--     to it and hands back whatever reply frames a scenario queued up, so the
--     claims below are measured, not inferred.
--   * os.clock() is replaced before either module is loaded (common.lua binds
--     `local os_clock = os.clock` at load time), and it advances by a fixed
--     micro-step per call. The micro-step is not cosmetic: mspPollReply() polls
--     inside a `while os_clock() < deadline` loop, so a frozen clock would spin
--     there forever. Wall-clock jumps are made explicitly with clock.set().
--
-- The issue names three defects -- a poisoned TX buffer, a retry counter that
-- counts elapsed windows instead of send attempts, and a multi-frame write
-- stretched over one background task tick per frame. Only the first two are
-- fixed. The third is kept on purpose: draining a whole write in one tick
-- overflowed Ethos's pushFrame() queue on hardware and broke every save, so
-- "one frame per tick" is pinned below instead.
--
--   * "retiring a message hands the TX buffer back" calls _finish() with the
--     buffer deliberately filled. It cannot be satisfied by fixing the retry
--     counter, only by clearing the buffer on the retire path.
--   * "a stale reply cannot poison the next request" aborts a request whose
--     reply was truncated mid-frame, then delivers the orphaned continuation.
--
-- The two cases that describe the old behaviour are the point: a check that
-- cannot fail proves nothing about the behaviour it passes.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local MSP = ROOT .. "/src/rfsuite/tasks/msp"

local failures = 0
local checks = 0

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

-- ---------------------------------------------------------------------------
-- Environment
-- ---------------------------------------------------------------------------

-- Controllable clock. `set()` jumps; every call also nudges forward so the
-- bounded poll loops in common.lua terminate.
local clock = { now = 0.0, step = 0.001 }
local realClock = os.clock
os.clock = function()
  local t = clock.now
  clock.now = t + clock.step
  return t
end

-- queue.lua asks Ethos whether it is running in the simulator; on a real radio
-- the answer is false and the queue takes the transport path, which is the path
-- under test. Without this global the queue cannot be loaded at all. Since
-- issue #2382 it reads the flag once, while being loaded, so the flag has to be
-- in place before the module is dofile'd -- see the simulator case below.
system = { getVersion = function() return { simulation = false } end }

-- Every MSP line debugLog was asked to print, as "TAG cmd note".
local logLines = {}
package.loaded["rfsuite.lib.require"] = function(name)
  if name == "lib/debug_log.lua" then
    return {
      print = function(msg) logLines[#logLines + 1] = tostring(msg) end,
      mspEnabled = function() return true end,
      msp = function(direction, command, payload, note)
        logLines[#logLines + 1] = string.format("%s %s %s", tostring(direction),
          tostring(command), tostring(note))
      end,
    }
  end
  error("unexpected dependency: " .. tostring(name))
end

-- A transport with S.Port's framing budget: 6 bytes per frame, one of which is
-- the MSPv2 status flag, so 5 payload bytes per frame.
local function newTransport(opts)
  opts = opts or {}
  local t = {
    maxTxBufferSize = opts.maxTxBufferSize or 6,
    maxRxBufferSize = opts.maxRxBufferSize or 6,
    sent = {},     -- every frame handed to mspSend, in order
    replies = {},  -- frames mspPoll() will hand back, oldest first
  }
  function t.mspSend(payload, isWrite)
    local frame = {}
    for i = 1, #payload do frame[i] = payload[i] end
    frame[1] = payload[1] or 0
    t.sent[#t.sent + 1] = { bytes = frame, isWrite = isWrite }
    return true
  end
  function t.mspPoll()
    return table.remove(t.replies, 1)
  end
  return t
end

-- Builds the reply frames a flight controller would put on the wire, in the
-- layout tasks/msp/common.lua's receivedReply() parses: a start frame carrying
-- status, flags, command and length, then continuation frames carrying payload
-- bytes, numbered from 1.
--
-- `chunks` is a list of byte lists; one continuation frame is emitted per entry.
local function replyFrames(cmd, declaredLen, chunks)
  local frames = {}
  local start = {}
  start[1] = 0x40 | 0x10 -- version bits (2 << 5) + start flag, sequence 0
  start[2] = 0            -- flags, skipped by receivedReply()
  start[3] = cmd % 256
  start[4] = math.floor(cmd / 256) % 256
  start[5] = declaredLen % 256
  start[6] = math.floor(declaredLen / 256) % 256
  frames[1] = start
  for i, chunk in ipairs(chunks) do
    local frame = { i & 0x0F } -- sequence continues from 1
    for j = 1, #chunk do frame[j + 1] = chunk[j] end
    frames[#frames + 1] = frame
  end
  return frames
end

-- Restarts the module graph so no state leaks between cases: common.lua keeps
-- its buffers in upvalues that only setTransport() and the request API touch,
-- and a fresh dofile is the only way to get a clean set.
local function newRig(opts)
  local common = dofile(MSP .. "/common.lua")
  local Queue = dofile(MSP .. "/queue.lua")
  local transport = newTransport(opts)
  common.setTransport(transport)
  local queue = Queue.new(common)
  -- opts.api = {major, minor}: what the session would pass once MSP_API_VERSION
  -- has answered. Left out, the queue behaves as before the version is known.
  if opts and opts.api then queue:setFirmwareApi(opts.api[1], opts.api[2]) end
  clock.now = 0.0
  return {
    common = common,
    queue = queue,
    transport = transport,
    tick = function() queue:processQueue() end,
    jump = function(seconds) clock.now = clock.now + seconds end,
  }
end

local function newMessage(cmd, opts)
  opts = opts or {}
  local payload = opts.payload
  if payload == nil then
    payload = {}
    for i = 1, opts.payloadBytes or 0 do payload[i] = i & 0xFF end
  end
  local msg = {
    command = cmd,
    payload = payload,
    isWrite = opts.isWrite,
    maxRetries = opts.maxRetries,
    retryDelay = opts.retryDelay,
    noLateHold = opts.noLateHold,
    replies = {},
    errors = {},
  }
  msg.processReply = function(_, buf) msg.replies[#msg.replies + 1] = buf end
  -- errorHandler is called as handler(reason), with no self -- see the message
  -- shape documented atop tasks/msp/queue.lua.
  msg.errorHandler = function(reason) msg.errors[#msg.errors + 1] = reason end
  return msg
end

-- Counts the frames one processQueue() produced, i.e. a single wakeup's worth.
local function framesAfterOneTick(rig, message)
  local before = #rig.transport.sent
  rig.queue:add(message)
  rig.tick()
  return #rig.transport.sent - before
end

-- How many of the frames handed to the transport were addressed to `cmd`.
--
-- A version-2 request frame laid out by mspProcessTxQ() is
--   status, <flags>, cmd1, cmd2, len1, len2, data...
-- so the command sits at bytes 3 and 4; in version 3 (status bits 0x60) it is
--   status, cmd1, cmd2, len, data...
-- at bytes 2 and 3. Only start frames are counted: a continuation carries
-- payload, which could look like any command.
--
-- Counting "frames on the wire" instead would not do: a poisoned buffer still
-- leaks its leftovers onto the wire, it just leaks the *previous* request's
-- frames.
local function framesForCommand(sent, cmd)
  local count = 0
  for _, frame in ipairs(sent) do
    local b = frame.bytes
    local at = ((b[1] or 0) & 0x60) == 0x60 and 2 or 3
    if (b[1] or 0) & 0x10 ~= 0 and b[at] == cmd % 256 and b[at + 1] == math.floor(cmd / 256) % 256 then
      count = count + 1
    end
  end
  return count
end

-- ---------------------------------------------------------------------------
-- Defect 1 in isolation: the TX buffer belongs to the message, not the queue
-- ---------------------------------------------------------------------------

-- No timing, no retry counting, no drain involved: the buffer is filled by
-- hand, a message is retired, and the buffer has to come back. Only clearing it
-- on the retire path can make this pass.
do
  local rig = newRig()
  local msg = newMessage(0x1234)
  rig.queue:add(msg)
  rig.queue.current = msg
  rig.common.mspSendRequest(0x1234, {1, 2, 3})
  check("precondition: a filled TX buffer refuses the next request",
    rig.common.mspSendRequest(0x1235, {}) == false)
  rig.queue:_finish()
  check("retiring a message hands the TX buffer back",
    rig.common.mspSendRequest(0x1235, {}) == true)
  check("retiring a message resets retryCount",
    rig.queue.retryCount == 0,
    "retryCount=" .. tostring(rig.queue.retryCount))
end

-- Reported rather than called blindly: before the fix queue.lua had no
-- abortCurrent() at all, and a missing method would abort the run instead of
-- reporting the case -- which is the difference between "this fails on the old
-- code" and "this could not be measured on the old code".
do
  local rig = newRig()
  local msg = newMessage(0x1234)
  rig.queue:add(msg)
  rig.queue.current = msg
  rig.common.mspSendRequest(0x1234, {1, 2, 3})
  if type(rig.queue.abortCurrent) ~= "function" then
    check("aborting a message hands the TX buffer back", false,
      "queue.lua has no abortCurrent(), so there is no way to abandon a message " ..
      "and hand the shared TX buffer back")
    check("aborting reports the reason to the message's own handler", false,
      "queue.lua has no abortCurrent()")
  else
    rig.queue:abortCurrent("aborted")
    check("aborting a message hands the TX buffer back",
      rig.common.mspSendRequest(0x1235, {}) == true)
    check("aborting reports the reason to the message's own handler",
      #msg.errors == 1 and msg.errors[1] == "aborted",
      "errors=" .. #msg.errors .. " first=" .. tostring(msg.errors[1]))
  end
end

-- ---------------------------------------------------------------------------
-- Defect 2 in isolation: a refused hand-off is not a send attempt
-- ---------------------------------------------------------------------------

-- MSP_TELEMETRY_CONFIG's size, the worst case the issue names: 52 payload bytes
-- plus the 5-byte MSPv2 header, at 5 payload bytes per S.Port frame.
local BIG_WRITE_CMD = 0x8A
local BIG_WRITE_BYTES = 52
-- Derived from the framing rather than measured, so that the checks below can
-- be anchored on what the message owes the wire instead of on whatever the
-- first attempt happened to produce -- anchoring on the first attempt is what
-- let the old one-frame-per-tick code satisfy this arithmetic by accident.
local BIG_WRITE_FRAMES = math.ceil((5 + BIG_WRITE_BYTES) / 5)

-- One frame per tick: Ethos's pushFrame() queue is shallow, and a burst of a
-- whole multi-frame write overflowed it on hardware.
do
  local rig = newRig()
  local frames = framesAfterOneTick(rig, newMessage(BIG_WRITE_CMD,
    { isWrite = true, payloadBytes = BIG_WRITE_BYTES }))
  check("one tick puts exactly one frame on the wire", frames == 1,
    "frames in a single tick=" .. frames)
  for _ = 2, BIG_WRITE_FRAMES do rig.tick() end
  check("the rest of the write follows one frame per tick",
    #rig.transport.sent == BIG_WRITE_FRAMES,
    "frames after " .. BIG_WRITE_FRAMES .. " ticks=" .. #rig.transport.sent)
end

-- Ticks until a message has put all BIG_WRITE_FRAMES frames of one attempt on
-- the wire, without letting its retry window elapse.
local function sendWholeAttempt(rig)
  for _ = 1, BIG_WRITE_FRAMES do rig.tick() end
end

-- A silent link, so every retry window is a real miss. Each permitted attempt
-- has to put the *whole* message on the wire -- not one frame of it, and not
-- nothing at all. The expectation is anchored on the frame count above, so a
-- code that merely counts the windows it slept through cannot pass.
do
  local maxRetries = 2
  local rig = newRig()
  local msg = newMessage(BIG_WRITE_CMD, { isWrite = true, payloadBytes = BIG_WRITE_BYTES,
    maxRetries = maxRetries })
  rig.queue:add(msg)
  sendWholeAttempt(rig)
  for _ = 1, maxRetries do
    rig.jump(1.0) -- past the 0.8s default retry delay
    sendWholeAttempt(rig)
  end
  rig.jump(1.0)
  rig.tick() -- the last attempt's window has elapsed: give up
  local expected = BIG_WRITE_FRAMES * (maxRetries + 1)
  check("every attempt puts the whole message on the wire",
    #rig.transport.sent == expected,
    "frames=" .. #rig.transport.sent .. " expected=" .. expected ..
    " (" .. (maxRetries + 1) .. " attempts x " .. BIG_WRITE_FRAMES .. " frames)")
  check("the message is given up once its attempts are spent",
    #msg.errors == 1 and msg.errors[1] == "max_retries",
    "errors=" .. #msg.errors .. " first=" .. tostring(msg.errors[1]))
  check("giving up hands the TX buffer back",
    rig.common.mspSendRequest(0x4321, {}) == true)
end

-- ---------------------------------------------------------------------------
-- The issue's actual scenario: an aborted multi-frame write must not kill MSP
-- ---------------------------------------------------------------------------

do
  local rig = newRig()
  local write = newMessage(BIG_WRITE_CMD, { isWrite = true, payloadBytes = BIG_WRITE_BYTES,
    maxRetries = 1 })
  rig.queue:add(write)
  -- The first attempt dies mid-send: only half its frames are out when the
  -- retry window elapses. maxRetries=1 buys two hand-offs, and the message is
  -- only given up on the third window, where 2 > 1.
  for _ = 1, 6 do rig.tick() end
  rig.jump(1.0)
  sendWholeAttempt(rig) -- finishes attempt 1 (refused re-arm), then attempt 2
  sendWholeAttempt(rig)
  rig.jump(1.0)
  rig.tick()
  check("the aborted write reported an error", #write.errors >= 1,
    "errors=" .. #write.errors)

  -- A normal configuration page opens next. This is the whole issue: before the
  -- fix the buffer was still occupied here, so this request never reached the
  -- wire and the page hung with no error and no timeout.
  local read = newMessage(0x1E, { maxRetries = 1 })
  rig.queue:add(read)
  rig.tick()
  check("a request after an aborted write reaches the wire under its own command",
    framesForCommand(rig.transport.sent, read.command) == 1,
    "frames for 0x1E=" .. framesForCommand(rig.transport.sent, read.command) ..
    " (0 means the request was refused and only leftovers of the dead write went out)")

  -- And it completes: the FC answers.
  for _, frame in ipairs(replyFrames(read.command, 2, { {7, 8} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  rig.jump(1.0)
  rig.tick()
  check("a request after an aborted write still gets its reply",
    #read.replies == 1 and read.replies[1][1] == 7 and read.replies[1][2] == 8,
    "replies=" .. #read.replies .. " errors=" .. #read.errors)
end

-- ---------------------------------------------------------------------------
-- Defect 4: a stale reply cannot poison the next request
-- ---------------------------------------------------------------------------

-- A read whose reply the link cut in half. The queue gives up on it with the
-- assembly state still half-built: mspStarted true, one byte buffered, two
-- announced. The request that takes its place arms mspLastReq, and only *then*
-- do the abandoned reply's remaining frames turn up.
--
-- Those frames complete the old reply, and completing a reply clears mspLastReq
-- (tasks/msp/common.lua's mspPollReply). The new request's own start frame then
-- asks `mspRxReq == mspLastReq` and is told no, so the new reply can never be
-- assembled and the new request times out -- a second, independent way for one
-- aborted request to kill the traffic that follows it. Clearing the assembly
-- state when a request is armed is what closes that window.
do
  local rig = newRig()
  local stale = newMessage(0x09, { maxRetries = 0 }) -- maxRetries=0: one miss, then give up
  for _, frame in ipairs(replyFrames(stale.command, 2, { {0xAA} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  rig.queue:add(stale)
  rig.tick() -- sends, then reads a reply that stops after one of its two bytes

  rig.jump(1.0)
  rig.tick() -- max_retries: the message is abandoned with a half-built reply

  -- The rest of the abandoned reply arrives late, and completes it.
  rig.transport.replies[#rig.transport.replies + 1] = { 2, 0xBB }

  local fresh = newMessage(0x09, { maxRetries = 2 })
  rig.queue:add(fresh)
  rig.tick() -- arms the new request, then reads the orphaned frame
  for _, frame in ipairs(replyFrames(fresh.command, 1, { {0x42} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  rig.jump(1.0)
  rig.tick()

  local got = fresh.replies[1]
  check("a late frame of an abandoned reply does not disarm the next request",
    #fresh.replies == 1 and got and got[1] == 0x42,
    "replies=" .. #fresh.replies .. " errors=" .. #fresh.errors ..
    " first error=" .. tostring(fresh.errors[1]) ..
    " payload=" .. (got and string.format("%02X", got[1] or 0) or "none") ..
    " (AA/BB would be the abandoned request's own bytes handed to this one)")
end

-- ---------------------------------------------------------------------------
-- Defect 5: mspClearBufs() must wipe half-assembled RX state
-- ---------------------------------------------------------------------------

do
  local rig = newRig()
  local partial = newMessage(0x09)
  for _, frame in ipairs(replyFrames(partial.command, 2, { {0xAA} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  rig.queue:add(partial)
  rig.tick() -- starts assembly

  rig.queue:clear() -- drops in-flight work and resets buffers via mspClearBufs()

  -- Deliver the late orphaned frame
  rig.transport.replies[#rig.transport.replies + 1] = { 2, 0xBB }

  local fresh = newMessage(0x09, { maxRetries = 1 })
  rig.queue:add(fresh)
  rig.tick()
  for _, frame in ipairs(replyFrames(fresh.command, 1, { {0x42} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  rig.jump(1.0)
  rig.tick()

  local got = fresh.replies[1]
  check("mspClearBufs resets RX state so late orphaned frames cannot complete",
    #fresh.replies == 1 and got and got[1] == 0x42,
    "replies=" .. #fresh.replies .. " payload=" .. (got and string.format("%02X", got[1] or 0) or "none"))
end

do
  local rig = newRig()
  rig.common.mspSendRequest(0x09, {})
  local frames = replyFrames(0x09, 2, { {0xAA} })
  rig.transport.replies = { frames[1] }
  rig.common.mspPollReply() -- assemblies first frame

  rig.common.mspClearBufs() -- resets RX assembly state

  rig.transport.replies = { { 1, 0xBB } }
  local cmd, buf = rig.common.mspPollReply()
  check("mspClearBufs directly clears assembly state so orphaned continuation is rejected",
    cmd == nil and buf == nil,
    "cmd=" .. tostring(cmd) .. " buf=" .. tostring(buf))
end

-- ---------------------------------------------------------------------------
-- A broken reply is resent at once, and still spends an attempt
-- ---------------------------------------------------------------------------

-- The FC's answer loses its second continuation frame on the link: start,
-- sequence 1, then sequence 3. The queue sees the break on the tick that reads
-- the out-of-sequence frame and resends on the next tick, without waiting for
-- the retry window -- on firmware at MSP API 12.10 or later, which answers a
-- replacement request with its own start frame (rotorflight-firmware #521).
local API_WITH_REPLACEMENT_START = {12, 10}
local API_4_6 = {12, 9}

local function brokenReply(cmd)
  local frames = replyFrames(cmd, 12, { {1, 2, 3, 4, 5}, {6, 7, 8, 9, 10}, {11, 12} })
  table.remove(frames, 3) -- sequence 2 lost: the sequence jumps from 1 to 3
  return frames
end

-- Reads every reply frame queued on the transport, however many ticks the
-- bounded poll loop needs for them. An idle queue does not poll, so frames
-- left after the message completed (a status-only trailer) are read directly.
local function drainReplies(rig)
  while #rig.transport.replies > 0 do
    if rig.queue:isProcessed() then rig.common.mspPollReply() else rig.tick() end
  end
end

do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(msg)
  rig.tick() -- attempt 1
  for _, frame in ipairs(brokenReply(msg.command)) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  drainReplies(rig)
  check("precondition: the broken reply was not delivered", #msg.replies == 0,
    "replies=" .. #msg.replies)
  rig.tick() -- no clock jump: the retry window is nowhere near elapsed
  check("a sequence break resends on the next tick, not after the retry window",
    framesForCommand(rig.transport.sent, msg.command) == 2,
    "frames=" .. framesForCommand(rig.transport.sent, msg.command) ..
    " (1 means the queue waited for the 0.8s window)")
  check("the resend spends an attempt", rig.queue.retryCount == 2,
    "retryCount=" .. tostring(rig.queue.retryCount))

  -- The FC answers the resend in full, from its own start frame.
  for _, frame in ipairs(replyFrames(msg.command, 2, { {7, 8} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  drainReplies(rig)
  check("the resend's reply is delivered",
    #msg.replies == 1 and msg.replies[1][1] == 7 and msg.replies[1][2] == 8,
    "replies=" .. #msg.replies .. " errors=" .. #msg.errors)
end

-- A link that breaks every reply must still end in max_retries, not resend
-- for ever: maxRetries=1 buys two attempts, both broken.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(0x1E, { maxRetries = 1 })
  rig.queue:add(msg)
  rig.tick() -- attempt 1
  for _ = 1, 2 do
    for _, frame in ipairs(brokenReply(msg.command)) do
      rig.transport.replies[#rig.transport.replies + 1] = frame
    end
    drainReplies(rig)
    rig.tick() -- attempt 2 after the first break; after the second, give up
  end
  check("a link that breaks every reply gives the message up after maxRetries",
    #msg.errors == 1 and msg.errors[1] == "max_retries",
    "errors=" .. #msg.errors .. " first=" .. tostring(msg.errors[1]))
  check("no attempt beyond maxRetries went out",
    framesForCommand(rig.transport.sent, msg.command) == 2,
    "frames=" .. framesForCommand(rig.transport.sent, msg.command))
end

-- Firmware 4.6 (API 12.09) answers a replacement request without a start
-- frame, so an early resend there only spends an attempt. The queue waits for
-- the retry window, as it did before; so does a queue that has not been told
-- the API version yet, and one told nil on a disconnect.
for _, case in ipairs({
  { label = "API 12.09", api = API_4_6 },
  { label = "an unknown API version", api = nil },
  { label = "a disconnect", api = API_WITH_REPLACEMENT_START, disconnect = true },
}) do
  local rig = newRig({ api = case.api })
  if case.disconnect then rig.queue:setFirmwareApi(nil, nil) end
  local msg = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(msg)
  rig.tick() -- attempt 1
  for _, frame in ipairs(brokenReply(msg.command)) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  drainReplies(rig)
  rig.tick()
  check("after " .. case.label .. ", a sequence break waits for the retry window",
    framesForCommand(rig.transport.sent, msg.command) == 1,
    "frames=" .. framesForCommand(rig.transport.sent, msg.command))
  rig.jump(1.0)
  rig.tick()
  check("after " .. case.label .. ", the resend follows the retry window",
    framesForCommand(rig.transport.sent, msg.command) == 2,
    "frames=" .. framesForCommand(rig.transport.sent, msg.command))
end

-- A break and, in the same poll, the start of a newer reply to the same
-- command (an earlier resend answered). Resending then would throw the newer
-- reply away; the queue lets it finish instead.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(msg)
  rig.tick() -- attempt 1
  for _, frame in ipairs(brokenReply(msg.command)) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  local newer = replyFrames(msg.command, 7, { {21, 22, 23, 24, 25}, {26, 27} })
  rig.transport.replies[#rig.transport.replies + 1] = newer[1]
  clock.step = 0.0001 -- one poll slice takes every frame queued
  rig.tick()
  clock.step = 0.001
  rig.tick()
  check("no resend while a newer reply is being assembled",
    framesForCommand(rig.transport.sent, msg.command) == 1,
    "frames=" .. framesForCommand(rig.transport.sent, msg.command))
  for i = 2, #newer do rig.transport.replies[#rig.transport.replies + 1] = newer[i] end
  drainReplies(rig)
  check("the newer reply is delivered",
    #msg.replies == 1 and msg.replies[1][1] == 21 and msg.replies[1][7] == 27,
    "replies=" .. #msg.replies .. " errors=" .. #msg.errors)
end

-- ---------------------------------------------------------------------------
-- A late reply to an earlier command does not break the message in flight
-- ---------------------------------------------------------------------------

-- Issue #2653: a single-frame reply to an earlier command, then the current
-- message's multi-frame reply. The parser used to take the late frame as a
-- complete reply, which cleared the request it was waiting for, so the real
-- reply was discarded frame by frame and the message waited out its window.
do
  local rig = newRig()
  local msg = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(msg)
  rig.tick()
  rig.transport.replies[#rig.transport.replies + 1] = replyFrames(0x0A, 0, {})[1]
  for _, frame in ipairs(replyFrames(msg.command, 7, { {1, 2, 3, 4, 5}, {6, 7} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
  drainReplies(rig)
  check("a late reply to another command leaves the current one deliverable",
    #msg.replies == 1 and msg.replies[1][7] == 7 and #msg.errors == 0,
    "replies=" .. #msg.replies .. " errors=" .. #msg.errors)
  check("and costs no resend",
    framesForCommand(rig.transport.sent, msg.command) == 1,
    "frames=" .. framesForCommand(rig.transport.sent, msg.command))
end

-- A late error reply to another command does not abort the message in flight.
do
  local rig = newRig()
  local msg = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(msg)
  rig.tick()
  local late = replyFrames(0x0A, 1, { {2} })
  late[1][1] = late[1][1] | 0x80 -- error bit
  for _, frame in ipairs(late) do rig.transport.replies[#rig.transport.replies + 1] = frame end
  drainReplies(rig)
  check("a late error reply to another command does not abort the message",
    #msg.errors == 0, "errors=" .. #msg.errors .. " first=" .. tostring(msg.errors[1]))
end

-- ---------------------------------------------------------------------------
-- Issue #2738: a late answer to a repeated or abandoned request is not taken
-- for the next request with the same command
-- ---------------------------------------------------------------------------

local function pushReply(rig, cmd, value)
  for _, frame in ipairs(replyFrames(cmd, 1, { {value} })) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
  end
end

-- The FC answers both copies of a request that was sent twice. The first
-- answer completes it. The second arrives after the next request with the same
-- command was queued, and used to complete that request with old data.
do
  local rig = newRig()
  local first = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(first)
  rig.tick() -- attempt 1
  rig.jump(0.9)
  rig.tick() -- no answer in the window: attempt 2
  pushReply(rig, 0x1E, 7)
  drainReplies(rig)
  check("precondition: the first answer completes the resent request",
    #first.replies == 1 and first.replies[1][1] == 7, "replies=" .. #first.replies)

  local follower = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(follower)
  rig.tick()
  check("the next request with that command waits out the late answer's window",
    framesForCommand(rig.transport.sent, 0x1E) == 2,
    "frames=" .. framesForCommand(rig.transport.sent, 0x1E) .. " (3 means it went out at once)")
  pushReply(rig, 0x1E, 5) -- the second answer to the first copy
  rig.tick()
  rig.jump(0.9)
  rig.tick()
  pushReply(rig, 0x1E, 9) -- the answer to the follower
  drainReplies(rig)
  check("the late answer does not complete the next request with the same command",
    #follower.replies == 1 and follower.replies[1][1] == 9,
    "replies=" .. #follower.replies .. " first=" .. tostring(follower.replies[1] and follower.replies[1][1]))
end

-- #2964: a write answered by a bare acknowledgement (noLateHold) is not held back once it
-- is lost. The next write with its command goes out as soon as the lost one is given up.
-- Without the flag the same sequence holds that write for a full reply window.
local function lostWriteThenFollower(noLateHold)
  local rig = newRig()
  local lost = newMessage(0x1E, { maxRetries = 0, noLateHold = noLateHold })
  rig.queue:add(lost)
  rig.tick() -- sent, the reply never comes
  rig.jump(0.9)
  rig.tick() -- given up at the end of its window
  local follower = newMessage(0x1E, {})
  rig.queue:add(follower)
  rig.tick()
  return framesForCommand(rig.transport.sent, 0x1E)
end

check("a lost write with noLateHold does not hold the next write with its command",
  lostWriteThenFollower(true) == 2, "frames=" .. lostWriteThenFollower(true))
check("a lost write without noLateHold still holds the next write (#2738)",
  lostWriteThenFollower(nil) == 1, "frames=" .. lostWriteThenFollower(nil))

-- A request that was retired unanswered may still be answered once it is
-- late. The next request with that command waits, the same way.
do
  local rig = newRig()
  local abandoned = newMessage(0x1E, { maxRetries = 0 })
  rig.queue:add(abandoned)
  rig.tick()
  rig.jump(0.9)
  rig.tick()
  check("precondition: the unanswered request is retired",
    #abandoned.errors == 1 and abandoned.errors[1] == "max_retries",
    "errors=" .. #abandoned.errors)

  local follower = newMessage(0x1E)
  rig.queue:add(follower)
  rig.tick()
  check("the next request waits out the window of a retired request",
    framesForCommand(rig.transport.sent, 0x1E) == 1,
    "frames=" .. framesForCommand(rig.transport.sent, 0x1E))
  pushReply(rig, 0x1E, 5)
  rig.tick()
  rig.jump(0.9)
  rig.tick()
  pushReply(rig, 0x1E, 9)
  drainReplies(rig)
  check("a late answer to the retired request does not complete the next one",
    #follower.replies == 1 and follower.replies[1][1] == 9,
    "replies=" .. #follower.replies .. " first=" .. tostring(follower.replies[1] and follower.replies[1][1]))
end

-- The hold is per command, and a request answered once holds nothing back.
do
  local rig = newRig()
  local retired = newMessage(0x1E, { maxRetries = 0 })
  rig.queue:add(retired)
  rig.tick()
  rig.jump(0.9)
  rig.tick()
  local other = newMessage(0x1F)
  rig.queue:add(other)
  rig.tick()
  check("a retired request holds back only its own command",
    framesForCommand(rig.transport.sent, 0x1F) == 1)
end

do
  local rig = newRig()
  local once = newMessage(0x1E)
  rig.queue:add(once)
  rig.tick()
  pushReply(rig, 0x1E, 7)
  drainReplies(rig)
  local again = newMessage(0x1E)
  rig.queue:add(again)
  rig.tick()
  check("a request answered on its first send holds nothing back",
    framesForCommand(rig.transport.sent, 0x1E) == 2)
end

-- clear() (a reconnect, arming, a transport swap) drops the request in flight
-- without holding its command: the next request is the first on the new link.
do
  local rig = newRig()
  local inflight = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(inflight)
  rig.tick()
  rig.jump(0.9)
  rig.tick()
  rig.queue:clear()
  local after = newMessage(0x1E)
  rig.queue:add(after)
  rig.tick()
  check("after clear() the next request with that command goes out at once",
    framesForCommand(rig.transport.sent, 0x1E) == 3,
    "frames=" .. framesForCommand(rig.transport.sent, 0x1E) .. " (2 means it waited)")
end

-- clear(true) on the same link (an arming clear): the request cleared there can still be answered,
-- so the next request with its command waits for the reply window, as a retried one does (#2738).
do
  local rig = newRig()
  local inflight = newMessage(0x1E, { maxRetries = 2 })
  rig.queue:add(inflight)
  rig.tick()
  rig.queue:clear(true)
  local after = newMessage(0x1E)
  rig.queue:add(after)
  rig.tick()
  check("after clear(true) the next request with that command is held for a reply window",
    framesForCommand(rig.transport.sent, 0x1E) == 1,
    "frames=" .. framesForCommand(rig.transport.sent, 0x1E) .. " (2 means it was not held)")
  rig.jump(2.0)
  rig.tick()
  check("and goes out once the window has passed",
    framesForCommand(rig.transport.sent, 0x1E) == 2,
    "frames=" .. framesForCommand(rig.transport.sent, 0x1E))
end

-- ---------------------------------------------------------------------------
-- A frame the transport refuses is offered again, unchanged
-- ---------------------------------------------------------------------------

-- Ethos's pushFrame() returns false when its queue has no room. Such a frame
-- used to be dropped on the floor, which the FC saw as a lost request chunk
-- and the queue paid for with a whole retry window.
do
  local rig = newRig()
  local refused = {}
  local sendFrame = rig.transport.mspSend
  rig.transport.mspSend = function(payload, isWrite)
    if #refused < 2 then
      local copy = {}
      for i = 1, #payload do copy[i] = payload[i] end
      refused[#refused + 1] = copy
      return false
    end
    return sendFrame(payload, isWrite)
  end
  local write = newMessage(BIG_WRITE_CMD, { isWrite = true, payloadBytes = 7 }) -- header + 7 bytes: 3 frames
  rig.queue:add(write)
  for _ = 1, 2 + 3 do rig.tick() end -- two refusals, then the three frames
  check("a refused frame is not counted as sent",
    #refused == 2 and #rig.transport.sent == 3,
    "refused=" .. #refused .. " sent=" .. #rig.transport.sent)
  local same = #rig.transport.sent >= 1
  for i = 1, 6 do
    if same and rig.transport.sent[1].bytes[i] ~= refused[1][i] then same = false end
  end
  check("the refused frame goes out later byte for byte, same sequence number", same,
    "first sent status=" .. tostring(rig.transport.sent[1] and rig.transport.sent[1].bytes[1]) ..
    " refused status=" .. tostring(refused[1][1]))
  local seq0 = refused[1][1] & 0x0F
  check("the frames after it continue the sequence",
    #rig.transport.sent == 3 and
    rig.transport.sent[2].bytes[1] == 0x40 + ((seq0 + 1) & 0x0F) and
    rig.transport.sent[3].bytes[1] == 0x40 + ((seq0 + 2) & 0x0F),
    "status bytes=" .. (#rig.transport.sent == 3 and string.format("%02X %02X %02X",
      rig.transport.sent[1].bytes[1], rig.transport.sent[2].bytes[1],
      rig.transport.sent[3].bytes[1]) or ("sent=" .. #rig.transport.sent)))
end

-- A transport that refuses everything (module off) must not wedge the TX
-- buffer: past the refusal cap the frame is dropped as before, so each retry
-- window still spends an attempt and the message ends in max_retries.
do
  local rig = newRig()
  rig.transport.mspSend = function() return false end
  local msg = newMessage(0x1E, { maxRetries = 1 })
  rig.queue:add(msg)
  for _ = 1, 2 do
    for _ = 1, 20 do rig.tick() end -- well past the refusal cap
    rig.jump(1.0)
    rig.tick() -- attempt 2, then give up
  end
  check("a transport that refuses every frame still lets the message run out of attempts",
    #msg.errors == 1 and msg.errors[1] == "max_retries",
    "errors=" .. #msg.errors .. " first=" .. tostring(msg.errors[1]))
end

-- A frame dropped at the refusal cap was never handed to the transport, so it
-- must not mark the message sent: a reboot dropped there stays unsent for
-- rebootNotSent(). Ten refusals are kept; the eleventh is dropped.
do
  local rig = newRig()
  local offered = 0
  rig.transport.mspSend = function() offered = offered + 1; return false end
  local msg = newMessage(0x1E, { maxRetries = 1 })
  rig.queue:add(msg)
  for _ = 1, 20 do rig.tick() end -- well past the refusal cap
  check("a frame dropped at the refusal cap is not counted as sent",
    offered >= 11 and msg.sent ~= true,
    "offered=" .. offered .. " sent=" .. tostring(msg.sent))
end

-- A transport answers nil when it has no sensor and queued nothing (crsf and
-- sport mspSend). That is a refusal, not a handoff: the frame is offered again
-- and only an accepted frame marks the message sent.
do
  local rig = newRig()
  local nilsLeft = 2
  local sendFrame = rig.transport.mspSend
  rig.transport.mspSend = function(payload, isWrite)
    if nilsLeft > 0 then nilsLeft = nilsLeft - 1; return nil end
    return sendFrame(payload, isWrite)
  end
  local write = newMessage(BIG_WRITE_CMD, { isWrite = true, payloadBytes = 7 }) -- 3 frames
  rig.queue:add(write)
  for _ = 1, 2 + 3 do rig.tick() end -- two nil answers, then the three frames
  check("a frame answered nil is offered again and not counted as sent",
    #rig.transport.sent == 3 and write.sent == true,
    "sent=" .. #rig.transport.sent .. " msg.sent=" .. tostring(write.sent))
  local nilOnly = newRig()
  nilOnly.transport.mspSend = function() return nil end
  local stuck = newMessage(0x1E, { maxRetries = 0 })
  nilOnly.queue:add(stuck)
  for _ = 1, 20 do nilOnly.tick() end
  check("a transport answering nil forever does not mark the message sent",
    stuck.sent ~= true, "msg.sent=" .. tostring(stuck.sent))
end

-- The refusal count belongs to the message. One abandoned after seven
-- refusals must not leave the next with three: its frame would then be
-- dropped on the fourth refusal instead of kept.
do
  local rig = newRig()
  local refusals = 0
  local sendFrame = rig.transport.mspSend
  rig.transport.mspSend = function(payload, isWrite)
    if refusals > 0 then refusals = refusals - 1; return false end
    return sendFrame(payload, isWrite)
  end
  local first = newMessage(0x1E, { maxRetries = 0 })
  rig.queue:add(first)
  refusals = 7
  for _ = 1, 7 do rig.tick() end
  rig.queue:abortCurrent("aborted")
  local second = newMessage(0x1F, { maxRetries = 0 })
  rig.queue:add(second)
  refusals = 7
  for _ = 1, 8 do rig.tick() end
  check("a new message starts with a fresh refusal count",
    framesForCommand(rig.transport.sent, second.command) == 1,
    "frames for the second message=" .. framesForCommand(rig.transport.sent, second.command) ..
    " (0 means its frame was dropped at a cap left over from the first)")
end

-- ---------------------------------------------------------------------------
-- Defect 6: invalid requests must abort immediately without deadlocking the queue
-- ---------------------------------------------------------------------------

do
  local rig = newRig()
  local errReported = nil
  local bad = { command = nil, payload = {}, errorHandler = function(err) errReported = err end }
  local added = rig.queue:add(bad)
  check("Queue:add rejects request without command", added == false and errReported == "invalid_request",
    "added=" .. tostring(added) .. " err=" .. tostring(errReported))

  local errCurrent = nil
  local directBad = { command = nil, payload = {}, errorHandler = function(err) errCurrent = err end }
  rig.queue.current = directBad
  rig.tick()
  check("processQueue aborts unvalidated invalid request in current",
    errCurrent == "invalid_request" and rig.queue.current == nil,
    "err=" .. tostring(errCurrent) .. " current=" .. tostring(rig.queue.current))

  -- Verify queue is not deadlocked and processes following valid messages
  local valid = newMessage(0x1E, { maxRetries = 1 })
  rig.queue:add(valid)
  rig.tick()
  check("valid request after invalid request is transmitted normally",
    framesForCommand(rig.transport.sent, valid.command) == 1,
    "frames for 0x1E=" .. framesForCommand(rig.transport.sent, valid.command))
end

-- ---------------------------------------------------------------------------
-- Defect 7: simulator missing response aborts cleanly via abortCurrent
-- ---------------------------------------------------------------------------

-- The flag is read once, when queue.lua is loaded, so the global has to be in
-- place first. Flipping it after the module exists is not a scenario any more:
-- nothing can change whether the script runs in the simulator while it runs.
do
  local realGetVersion = system.getVersion
  system.getVersion = function() return { simulation = true } end
  local rig = newRig()
  local simMsg = newMessage(0x1234)
  rig.queue:add(simMsg)
  rig.tick()
  check("simulator missing response aborts with no_response",
    #simMsg.errors == 1 and simMsg.errors[1] == "no_response" and rig.queue.current == nil,
    "errors=" .. #simMsg.errors .. " current=" .. tostring(rig.queue.current))
  system.getVersion = realGetVersion
end

-- ---------------------------------------------------------------------------
-- A reply longer than the retry window is not a timeout
-- ---------------------------------------------------------------------------

-- A 448-byte reply (e.g. a 32 x 14-byte rule pool): one start frame
-- plus 90 continuation frames at 5 bytes each over S.Port. Streamed at one
-- frame per 0.1s, the reply takes 9s -- far past the 0.8s retry window. The
-- window used to count from the send alone, so a resend cut every attempt
-- off part-way through and the page load failed on max_retries.
local POOL_CMD = 172
local POOL_BYTES = 448

local function poolChunks()
  local chunks, chunk = {}, nil
  for i = 1, POOL_BYTES do
    if not chunk or #chunk == 5 then chunk = {}; chunks[#chunks + 1] = chunk end
    chunk[#chunk + 1] = i % 251
  end
  return chunks
end

do
  local rig = newRig()
  local msg = newMessage(POOL_CMD)
  rig.queue:add(msg)
  rig.tick() -- sends
  for _, frame in ipairs(replyFrames(POOL_CMD, POOL_BYTES, poolChunks())) do
    rig.transport.replies[#rig.transport.replies + 1] = frame
    rig.jump(0.1)
    rig.tick()
  end
  local got = msg.replies[1]
  check("a reply still arriving past the retry window is not resent",
    framesForCommand(rig.transport.sent, POOL_CMD) == 1,
    "requests sent=" .. framesForCommand(rig.transport.sent, POOL_CMD))
  check("a reply still arriving past the retry window completes",
    #msg.replies == 1 and #msg.errors == 0 and #got == POOL_BYTES
      and got[1] == 1 and got[POOL_BYTES] == POOL_BYTES % 251,
    "replies=" .. #msg.replies .. " errors=" .. #msg.errors ..
    " first error=" .. tostring(msg.errors[1]) .. " bytes=" .. (got and #got or 0))
end

-- The window still runs out when the reply stops part-way: silence, not the
-- length of the reply, is what triggers a resend.
do
  local rig = newRig()
  local msg = newMessage(POOL_CMD)
  rig.queue:add(msg)
  rig.tick() -- sends
  local frames = replyFrames(POOL_CMD, POOL_BYTES, poolChunks())
  for i = 1, 11 do
    rig.transport.replies[#rig.transport.replies + 1] = frames[i]
    rig.jump(0.1)
    rig.tick()
  end
  rig.jump(1.0) -- the link goes quiet for longer than the window
  rig.tick()
  check("a reply that stops part-way is resent after the window",
    framesForCommand(rig.transport.sent, POOL_CMD) == 2,
    "requests sent=" .. framesForCommand(rig.transport.sent, POOL_CMD))
end

-- One frame of a long reply is lost on the link. The rest of that reply keeps
-- arriving and is discarded. On API 12.10 the queue resends on the tick after
-- it sees the break, while that tail is still arriving: the firmware answers a
-- request that replaces a reply in progress with its own start frame
-- (rotorflight-firmware #521), so there is nothing to wait for. It used to
-- wait for the whole broken reply to finish and then the retry window on top
-- -- here, 7s of stale frames plus 0.8s of silence for one lost frame. The
-- stale frames must not trigger any further resend.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(POOL_CMD)
  rig.queue:add(msg)
  rig.tick() -- sends
  local frames = replyFrames(POOL_CMD, POOL_BYTES, poolChunks())
  local resentAt
  for i = 1, #frames do
    if i ~= 23 then -- lost on the link, 110 bytes in
      rig.transport.replies[#rig.transport.replies + 1] = frames[i]
    end
    rig.jump(0.1)
    rig.tick()
    if not resentAt and framesForCommand(rig.transport.sent, POOL_CMD) == 2 then
      resentAt = i
    end
  end
  -- Frame 24 is the first out of sequence; the tick that reads it sees the
  -- break and the next tick resends.
  check("a broken reply is resent on the tick after the break, not after it has finished",
    resentAt ~= nil and resentAt <= 25,
    "resent at frame " .. tostring(resentAt) .. " of " .. #frames ..
    " (nil means the queue waited for silence)")
  check("the stale tail of the broken reply triggers no further resend",
    framesForCommand(rig.transport.sent, POOL_CMD) == 2 and #msg.errors == 0,
    "requests sent=" .. framesForCommand(rig.transport.sent, POOL_CMD) ..
    " errors=" .. #msg.errors)

  for i = 1, #frames do
    rig.transport.replies[#rig.transport.replies + 1] = frames[i]
    rig.jump(0.1)
    rig.tick()
  end
  local got = msg.replies[1]
  check("the resend's reply arrives complete",
    #msg.replies == 1 and #msg.errors == 0 and got and #got == POOL_BYTES,
    "replies=" .. #msg.replies .. " errors=" .. #msg.errors ..
    " bytes=" .. (got and #got or 0))
end

-- ---------------------------------------------------------------------------
-- Framing: version 2 to start, version 3 from API 12.10, back on a refusal
-- ---------------------------------------------------------------------------

-- Reply frames as telemetry/msp_shared.c's sendMspReply() writes version 3: a
-- start frame of status, command and an 8-bit length (0xFF then a 16-bit
-- length from 255 bytes), payload in whatever room is left, then continuations
-- of five bytes. A chunk is sent as partial while the rest fills it exactly,
-- so a reply that ends on a frame boundary is followed by a status-only frame.
local function replyFramesV3(cmd, bytes, opts)
  opts = opts or {}
  local seq = opts.seq or 0
  local status = 0x60 | 0x10 | (seq & 0x0F)
  if opts.error then status = status | 0x80 end
  local frame = { status, cmd % 256, math.floor(cmd / 256) % 256 }
  if #bytes >= 0xFF then
    frame[4], frame[5], frame[6] = 0xFF, #bytes % 256, math.floor(#bytes / 256) % 256
  else
    frame[4] = #bytes
  end
  local frames, pos = { frame }, 1
  while true do
    while #frame < 6 and pos <= #bytes do
      frame[#frame + 1] = bytes[pos]
      pos = pos + 1
    end
    if pos > #bytes and #frame < 6 then break end
    seq = seq + 1
    frame = { 0x60 | (seq & 0x0F) }
    frames[#frames + 1] = frame
    if pos > #bytes then break end
  end
  return frames
end

local function bytesOf(n, base)
  local t = {}
  for i = 1, n do t[i] = (base + i) % 256 end
  return t
end

local function queueReplies(rig, frames)
  for _, f in ipairs(frames) do rig.transport.replies[#rig.transport.replies + 1] = f end
end

-- Before the API version is known, and on 4.6 (12.09), requests go out as
-- MSPv2: version bits 2 and a flags byte.
for _, case in ipairs({ { label = "an unknown API version", api = nil }, { label = "API 12.09", api = API_4_6 } }) do
  local rig = newRig({ api = case.api })
  rig.queue:add(newMessage(0x1E))
  rig.tick()
  local b = rig.transport.sent[1] and rig.transport.sent[1].bytes or {}
  check("with " .. case.label .. ", a request goes out in version 2",
    (b[1] or 0) & 0x60 == 0x40 and b[2] == 0 and b[3] == 0x1E and b[4] == 0 and b[5] == 0 and b[6] == 0,
    string.format("bytes=%02X %02X %02X %02X %02X %02X", b[1] or 0, b[2] or 0, b[3] or 0, b[4] or 0, b[5] or 0, b[6] or 0))
end

-- From API 12.10 a request goes out in version 3: command and an 8-bit length
-- right after the status byte, so the first frame has room for payload.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  rig.queue:add(newMessage(0x1E, { payload = { 0xAA, 0xBB, 0xCC } }))
  rig.tick()
  local b = rig.transport.sent[1].bytes
  check("from API 12.10, a request goes out in version 3 with payload in its start frame",
    b[1] & 0x70 == 0x70 and b[2] == 0x1E and b[3] == 0 and b[4] == 3 and b[5] == 0xAA and b[6] == 0xBB,
    string.format("bytes=%02X %02X %02X %02X %02X %02X", b[1], b[2], b[3], b[4], b[5], b[6]))
end

-- A version-3 request of 300 bytes announces its length as 0xFF and 16 bits.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  rig.queue:add(newMessage(0x1E, { isWrite = true, payload = bytesOf(300, 0) }))
  rig.tick()
  local b = rig.transport.sent[1].bytes
  check("a version-3 request of 300 bytes carries 0xFF and a 16-bit length",
    b[2] == 0x1E and b[3] == 0 and b[4] == 0xFF and b[5] == 0x2C and b[6] == 0x01,
    string.format("bytes=%02X %02X %02X %02X %02X", b[2], b[3], b[4], b[5], b[6]))
end

-- Version-3 replies: a short one, one that ends exactly on a frame boundary,
-- and the 16-bit length form of a long one.
for _, n in ipairs({ 11, 12, 300 }) do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(0x1E)
  rig.queue:add(msg)
  rig.tick()
  queueReplies(rig, replyFramesV3(0x1E, bytesOf(n, 7)))
  drainReplies(rig)
  local got = msg.replies[1]
  check("a version-3 reply of " .. n .. " bytes is delivered whole",
    got and #got == n and got[1] == 8 and got[n] == (n + 7) % 256 and #msg.errors == 0,
    "replies=" .. #msg.replies .. " bytes=" .. (got and #got or 0) .. " errors=" .. #msg.errors)
end

-- A firmware without version 3 refuses it: start and error bits, the version
-- bits of the request, and an MSPv2 body for command 0 (flags, command 0,
-- length 1, the error code). The link falls back to version 2, the request
-- goes again at once in version 2, the refusal is not counted as an attempt
-- and not reported as an error, and the link stays on version 2.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(0x1E, { maxRetries = 0 })
  rig.queue:add(msg)
  rig.tick()
  queueReplies(rig, { { 0x60 | 0x10 | 0x80, 0, 0, 0, 1, 0 }, { 0x61, 0 } })
  drainReplies(rig)
  rig.tick()
  local last = rig.transport.sent[#rig.transport.sent].bytes
  check("a refusal of version 3 resends the request at once, in version 2",
    #rig.transport.sent == 2 and last[1] & 0x70 == 0x50 and last[3] == 0x1E,
    "sent=" .. #rig.transport.sent .. string.format(" status=%02X", last[1]))
  check("the refusal is neither an attempt nor an error",
    rig.queue.retryCount == 1 and #msg.errors == 0,
    "retryCount=" .. rig.queue.retryCount .. " errors=" .. #msg.errors .. " first=" .. tostring(msg.errors[1]))
  queueReplies(rig, replyFrames(0x1E, 2, { { 7, 8 } }))
  drainReplies(rig)
  check("the version-2 resend is answered and delivered",
    #msg.replies == 1 and msg.replies[1][1] == 7, "replies=" .. #msg.replies)
  check("the link stays on version 2", rig.common.framing() == 2,
    "framing=" .. tostring(rig.common.framing()))
end

-- An error reply in version 3 that names its command is a real answer, not a
-- refusal of the framing.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local msg = newMessage(0x1E, { maxRetries = 0 })
  rig.queue:add(msg)
  rig.tick()
  queueReplies(rig, replyFramesV3(0x1E, { 2 }, { error = true }))
  drainReplies(rig)
  check("a version-3 error reply for the command stays an error, framing 3 kept",
    #msg.errors == 1 and rig.common.framing() == 3,
    "errors=" .. #msg.errors .. " framing=" .. tostring(rig.common.framing()))
end

-- A start frame in version 0 or 1 answers nothing this suite asked for.
do
  local rig = newRig()
  local msg = newMessage(0x1E)
  rig.queue:add(msg)
  rig.tick()
  queueReplies(rig, { { 0x30, 1, 0x1E, 9, 0, 0 } }) -- version 1: length 1, command 0x1E
  drainReplies(rig)
  check("a version-1 start frame is not taken as a reply", #msg.replies == 0,
    "replies=" .. #msg.replies)
end

-- A new queue (a transport swap) starts the link in version 2 again.
do
  local rig = newRig({ api = API_WITH_REPLACEMENT_START })
  local Queue = dofile(MSP .. "/queue.lua")
  Queue.new(rig.common)
  check("a new queue starts the link in version 2", rig.common.framing() == 2,
    "framing=" .. tostring(rig.common.framing()))
end

-- ---------------------------------------------------------------------------

print()
if failures == 0 then
  print(string.format("all %d checks passed", checks))
  os.clock = realClock
  os.exit(0)
end
print(string.format("%d of %d checks FAILED", failures, checks))
os.clock = realClock
os.exit(1)
