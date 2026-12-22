-- MSP byte-framing engine (sequencing, chunking).
--
-- Two framings of an MSPv2 command, chosen per link (setFraming()):
--   version 2  FLAGS CMD_LOW CMD_HIGH LEN_LOW LEN_HIGH
--   version 3  CMD_LOW CMD_HIGH LEN, and when LEN is 0xFF, LEN_LOW LEN_HIGH
--              after it (rotorflight-firmware telemetry/msp_shared.c)
-- No CRC at this layer: the telemetry frame carries its own. Version 3 leaves
-- two payload bytes in a 6-byte S.Port start frame that version 2 fills with
-- header alone, one frame fewer on most messages. Over CRSF it saves a frame
-- only at a few reply sizes.
--
-- Every link starts in version 2, so MSP_API_VERSION reads on any firmware.
-- tasks/msp/queue.lua's setFirmwareApi() offers version 3 from the API version
-- that has it. A firmware without it answers a version-3 request with a start
-- frame that has the error bit set and command 0; that drops the link back to
-- version 2 (see receivedReply()). A reply is parsed by the version bits of its
-- own start frame. Versions 0 and 1 are never asked for, so never accepted.
--
-- Protocol-agnostic: talks to whatever transport was registered via
-- setTransport() (see transport_sport.lua / transport_crsf.lua). Private to
-- the background task subsystem -- nothing outside tasks/msp/ should load
-- this file directly; go through lib/bus.lua's "msp.request" topic
-- instead (see tasks/background.lua).
--
-- Adapted from rotorflight-lua-ethos-suite's tasks/scheduler/msp/common.lua
-- (arithmetic/native-bitop framing, proven in production for both S.Port
-- and CRSF), simplified: no protocol trace logger, no adaptive poll-budget
-- tuning, no dependency on any shared session table -- the transport is an
-- explicit local instead of a global lookup.

local os_clock = os.clock

-- Optional Ethos 26.1.3+ instruction budget. Cache the capability once; older
-- radios keep the existing drain behaviour. Leave headroom for the rest of
-- the background wakeup; this is a cooperative bound, not preemption.
local getInstructionsUsage = system and system.getInstructionsUsage
local DRAIN_INSTRUCTION_LIMIT = 60

local math_floor = math.floor

local MSP_STARTFLAG = 1 << 4

-- Bounds on the two drain loops below. They are different bounds on purpose,
-- because the two loops throw away different things -- see each one's own
-- comment.
--
-- mspPollReply() assembles a reply, so its bound is wall time: a frame count
-- that actually bound it would slice one long reply across wakeups, and the
-- slice is not harmless (see POLL_SLICE_SECONDS for what makes it survivable).
local POLL_SLICE_SECONDS = 0.003
-- mspClearBufs() discards frames without looking at them, so its bound is a
-- frame count: nothing there is lost by stopping early.
local CLEAR_FRAME_CAP = 2

local mspSeq = 0
local mspRemoteSeq = 0
local mspRxBuf = {}
-- True once mspPollReply() has handed mspRxBuf to a reply callback, which may
-- keep it: the next reply then gets a table of its own. Until then a reset
-- clears the one it has.
local mspRxHandedOut = false
local mspRxError = false
local mspRxSize = 0
local mspRxReq = 0
local mspStarted = false
local mspLastReq = 0
local mspLastReqIsWrite = false
-- The request being sent, reused from one request to the next: mspTxLen bytes
-- of it are the request, whatever is left past them is not.
local mspTxBuf = {}
local mspTxLen = 0
local mspTxIdx = 1
-- One frame's payload, refilled for every frame: both transports copy it
-- before mspSend() returns.
local txFrame = {}
-- The framing new requests are built in, and the one the request in flight
-- was built in: a fallback mid-request must not relabel its remaining frames.
local mspFraming = 2
local mspTxFraming = 2
-- Times the link fell back from version 3 to 2, ever: see
-- mspFramingFallbackCount().
local mspFramingFallbacks = 0
-- MSP reply frames received, ever -- accepted or discarded. Only its change
-- matters: see mspRxFrameCount().
local mspRxFrames = 0
-- MSP request frames actually handed to the transport, ever. Arming mspTxBuf
-- (mspSendRequest) is not a send: the transport can refuse the frame, and a
-- teardown can drop the buffer before it goes out. The queue marks a message
-- sent from this counter, so a reboot dropped before handoff stays owed (#2863).
local mspTxFrames = 0
-- Replies dropped part-way because a continuation frame broke the sequence,
-- ever, plus the details of the latest one: see mspRxBreakInfo().
local mspRxBreaks = 0
local mspRxBreakExpected, mspRxBreakGot, mspRxBreakBytes, mspRxBreakSize = 0, 0, 0, 0

-- {mspSend = fn(payload, isWrite), mspPoll = fn() -> payload|nil,
--  maxTxBufferSize = n, maxRxBufferSize = n}
local transport = nil

local function setTransport(t)
  transport = t
end

local function maxTx() return transport.maxTxBufferSize end
local function maxRx() return transport.maxRxBufferSize end

local function setFraming(version)
  mspFraming = (version == 3) and 3 or 2
end

local function mkStatusByte(isStart)
  local status = mspSeq + (mspTxFraming << 5)
  if isStart then status = status + MSP_STARTFLAG end
  return status & 0x7F
end

-- A transport answers false when it did not queue the frame (Ethos's
-- pushFrame() does so when its outgoing queue has no room), and nil when it has
-- no sensor at all. The frame is then kept, sequence number and all, and
-- offered again on the next call: a request
-- frame that is simply dropped costs a whole retry window, since the FC never
-- sees the request. Capped, so a transport that refuses everything (module
-- off) still lets the queue's retry accounting run out instead of pumping the
-- same frame for ever: past the cap the frame is dropped as it always was.
-- The count belongs to the message, so clearing the buffer clears it too.
local TX_REFUSAL_CAP = 10
local mspTxRefusals = 0

local function mspClearTxBuf()
  mspTxLen, mspTxIdx = 0, 1
  mspTxRefusals = 0
end

-- Empties the reply being assembled.
local function resetRxBuf()
  if mspRxHandedOut then
    mspRxBuf = {}
    mspRxHandedOut = false
  else
    for i = #mspRxBuf, 1, -1 do mspRxBuf[i] = nil end
  end
end

-- Process TX buffer into protocol-sized packets; returns true while more
-- frames remain to be sent.
local function mspProcessTxQ()
  if mspTxLen == 0 then return false end

  local payload = txFrame
  payload[1] = mkStatusByte(mspTxIdx == 1)
  local seq, idx = mspSeq, mspTxIdx -- restored when the transport refuses the frame
  mspSeq = (mspSeq + 1) & 0x0F

  local limit = maxTx()
  local i = 2
  while (i <= limit) and (mspTxIdx <= mspTxLen) do
    payload[i] = mspTxBuf[mspTxIdx]
    mspTxIdx = mspTxIdx + 1
    i = i + 1
  end
  for j = i, limit do payload[j] = 0 end
  for j = #payload, limit + 1, -1 do payload[j] = nil end

  -- Only an explicit true is a handoff. false (queue full) and nil (no sensor,
  -- nothing queued) are both refusals, and a frame dropped past the cap is
  -- never counted: msg.sent must not claim a frame the transport did not get.
  local accepted = transport.mspSend(payload, mspLastReqIsWrite) == true
  if not accepted and mspTxRefusals < TX_REFUSAL_CAP then
    mspTxRefusals = mspTxRefusals + 1
    mspSeq, mspTxIdx = seq, idx
    return true
  end
  mspTxRefusals = 0
  if accepted then mspTxFrames = mspTxFrames + 1 end

  if mspTxIdx > mspTxLen then
    mspClearTxBuf()
    return false
  end
  return true
end

-- Format and queue an MSP request for transmission. `isWrite` only matters
-- to transports (like CRSF) that distinguish read vs write at the link
-- layer; ignored otherwise.
local function mspSendRequest(cmd, payload, isWrite)
  if type(payload) ~= "table" or not cmd or type(cmd) ~= "number" then return false end
  if mspTxLen ~= 0 then return false end -- TX already busy

  local len = #payload
  local cmd1 = cmd % 256
  local cmd2 = math_floor(cmd / 256) % 256
  local len1 = len % 256
  local len2 = math_floor(len / 256) % 256
  local buf, n = mspTxBuf, 0
  if mspFraming == 3 then
    buf[1], buf[2] = cmd1, cmd2
    if len < 0xFF then
      buf[3] = len
      n = 3
    else
      buf[3], buf[4], buf[5] = 0xFF, len1, len2
      n = 5
    end
  else
    buf[1], buf[2], buf[3], buf[4], buf[5] = 0, cmd1, cmd2, len1, len2
    n = 5
  end
  mspTxFraming = mspFraming
  for i = 1, len do buf[n + i] = payload[i] % 256 end
  mspTxLen = n + len

  mspLastReq = cmd
  mspLastReqIsWrite = isWrite and true or false
  mspTxIdx = 1

  -- A new request also invalidates whatever the *previous* one left
  -- half-assembled. mspStarted/mspRxBuf/mspRxSize/mspRemoteSeq are only
  -- reset on a completed reply (mspPollReply) or a transport swap
  -- (mspClearBufs), so a request that died between two reply frames left
  -- mspStarted true with a partial mspRxBuf behind it. The orphaned
  -- continuation frames then passed the sequence check in receivedReply()
  -- -- which knows nothing about which command they belong to -- and were
  -- appended to the *next* command's payload. Reset all four here, so
  -- receivedReply()'s start flag is the only thing that may open a buffer.
  mspStarted = false
  resetRxBuf()
  mspRxSize, mspRemoteSeq = 0, 0
  mspRxError = false

  return true
end

-- Internal: process one reply packet. Returns true once a full reply has
-- been assembled (possibly across several calls, for multi-frame replies).
local function receivedReply(payload)
  mspRxFrames = mspRxFrames + 1
  local idx = 1
  local status = payload[idx] or 0
  local start = (status & 0x10) ~= 0
  local seq = status & 0x0F
  idx = idx + 1

  if start then
    resetRxBuf()
    mspRxError = (status & 0x80) ~= 0

    local version = (status >> 5) & 0x03
    if version == 3 then
      local cmd1 = payload[idx] or 0; idx = idx + 1
      local cmd2 = payload[idx] or 0; idx = idx + 1
      local len = payload[idx] or 0; idx = idx + 1
      if len == 0xFF then
        local len1 = payload[idx] or 0; idx = idx + 1
        local len2 = payload[idx] or 0; idx = idx + 1
        len = ((len2 & 0xFF) << 8) | (len1 & 0xFF)
      end
      mspRxReq = ((cmd2 & 0xFF) << 8) | (cmd1 & 0xFF)
      mspRxSize = len
    elseif version == 2 then
      idx = idx + 1 -- skip flags byte
      local cmd1 = payload[idx] or 0; idx = idx + 1
      local cmd2 = payload[idx] or 0; idx = idx + 1
      local len1 = payload[idx] or 0; idx = idx + 1
      local len2 = payload[idx] or 0; idx = idx + 1
      mspRxReq = ((cmd2 & 0xFF) << 8) | (cmd1 & 0xFF)
      mspRxSize = ((len2 & 0xFF) << 8) | (len1 & 0xFF)
    else
      mspStarted = false
      resetRxBuf()
      mspRxSize, mspRemoteSeq = 0, 0
      return nil
    end

    -- A firmware without version 3 refuses it: it answers in the request's
    -- version bits, with the error bit, and lays out command 0 as MSPv2, which
    -- reads here as command 0 (its flags byte) and length 0. No firmware that
    -- has version 3 sends command 0. Fall back to version 2 for this link and
    -- hand the request back, so the queue resends it at once
    -- (mspFramingFallbackCount()). Only once: the refusals of the request's
    -- other frames find the link already on version 2.
    if mspRxError and mspRxReq == 0 and mspTxFraming == 3 and mspFraming == 3 then
      mspFraming = 2
      mspFramingFallbacks = mspFramingFallbacks + 1
      mspClearTxBuf()
      mspStarted = false
      resetRxBuf()
      mspRxSize, mspRemoteSeq = 0, 0
      return nil
    end

    mspStarted = (mspRxReq == mspLastReq)
    -- A late reply to an earlier command is not ours. It used to fall through
    -- to the copy loop below, and one that fits in this frame came back as a
    -- complete reply: mspPollReply() then cleared mspLastReq, so the real
    -- reply's start frame no longer matched and the message waited out its
    -- retry window (issue #2653).
    if not mspStarted then
      resetRxBuf()
      mspRxSize, mspRemoteSeq = 0, 0
      return nil
    end
  else
    if (not mspStarted) or (((mspRemoteSeq + 1) & 0x0F) ~= seq) then
      if mspStarted then
        mspRxBreaks = mspRxBreaks + 1
        mspRxBreakExpected = (mspRemoteSeq + 1) & 0x0F
        mspRxBreakGot = seq
        mspRxBreakBytes = #mspRxBuf
        mspRxBreakSize = mspRxSize
      end
      mspStarted = false
      resetRxBuf()
      mspRxSize, mspRemoteSeq = 0, 0
      return nil
    end
  end

  while (idx <= maxRx()) and (#mspRxBuf < mspRxSize) do
    mspRxBuf[#mspRxBuf + 1] = payload[idx]
    idx = idx + 1
  end

  if #mspRxBuf < mspRxSize then
    mspRemoteSeq = seq
    return false -- continues in the next frame
  end

  mspStarted = false
  return true
end

-- Poll for a complete MSP reply. Non-blocking: bounded to a small wall-time
-- slice per call so a slow/absent transport can't stall the task's wakeup.
-- Multi-frame replies are reassembled across successive calls -- the assembly
-- state lives in upvalues, so stopping early just resumes on the next call.
--
-- The slice is the one place in this file where the work and the bound are not
-- interchangeable, and the coupling is worth stating: a resend discards the
-- half-assembled reply. mspSendRequest() resets mspStarted/mspRxBuf/
-- mspRxRemoteSeq on every send, because a new command's continuation frames
-- would otherwise be appended to the previous one's payload. So a reply that
-- needs more than one wakeup to assemble is only safe because processQueue()
-- re-arms lastSent on every wakeup it sees a reply frame arrive
-- (queue.lua's mspRxFrameCount check), which suppresses the resend for as long
-- as frames keep coming. Slicing therefore holds as long as consecutive
-- wakeups stay inside DEFAULT_RETRY_DELAY -- a period far longer than the 0.05s
-- the rest of this subsystem already schedules its session poll at.
--
-- 5ms was well above what the work needs. The issue asks for 1-2ms; 3ms is the
-- smallest cut that changes nothing bin/msp_queue/verify_msp_queue.lua already
-- pins -- that gate's clock charges a millisecond per clock read rather than per
-- frame, so the frames one call can take there is slice/1ms, and at 2ms it stops
-- being able to take a minimal two-frame reply inside one wakeup (two of its
-- cases go red). Re-basing that gate's clock model is what would unlock 1-2ms;
-- until then this is the measured limit of the cut, not a preference.
--
-- bin/perf/verify_clock_budgets.lua pins the number and the slicing case
-- together, because the second one is what says how far it may be cut at all.
local function mspPollReply()
  if not transport then return nil, nil, nil end
  local deadline = os_clock() + POLL_SLICE_SECONDS
  local polled = false
  while os_clock() < deadline do
    -- The first read of every wakeup is taken whatever the budget says. A
    -- budget checked before the first read lets a wakeup that starts over the
    -- limit read nothing at all; while the budget stays over, no reply is ever
    -- read and every request ends on max_retries. One frame per wakeup is the
    -- progress the budget leaves room for; the rest waits for the budget.
    if polled and getInstructionsUsage and getInstructionsUsage() >= DRAIN_INSTRUCTION_LIMIT then break end
    polled = true
    local pkt = transport.mspPoll()
    if pkt == nil then
      return nil, nil, nil
    end
    if type(pkt) == "table" then
      local ok, done = pcall(receivedReply, pkt)
      if ok and done then
        mspLastReq = 0
        mspRxHandedOut = true
        return mspRxReq, mspRxBuf, mspRxError
      end
    end
  end
  return nil, nil, nil
end

-- Forgets the request in flight and any reply part-way through it, and leaves
-- the transport alone. From here on a reply is taken for a request only when
-- one with its command is sent again, so a late answer to a request that was
-- retired while the FC may still answer it is discarded (issue #2738). Unlike
-- mspClearBufs() it does not drain: a reply already on its way for the next
-- request must stay where it is.
local function mspForgetRequest()
  mspLastReq = 0
  mspStarted = false
  resetRxBuf()
  mspRxSize, mspRemoteSeq = 0, 0
  mspRxError = false
end

-- Drain stale replies out of the transport's incoming-frame queue. Bounded by
-- a frame count rather than by a wall-time deadline: frames can back up on a
-- busy link, and for the S.Port transport a single transport.mspPoll() call
-- already walks its whole native frame buffer looking for a match, so an
-- uncapped `while transport.mspPoll() do end` here could churn through an
-- unbounded backlog in one wakeup with no yield point -- and a deadline
-- checked between polls cannot bound that inner walk either. What this loop
-- can honour is a number of frames.
--
-- Any frames left over past the cap are harmless leftovers -- nothing here
-- acts on their contents, mspLastReq is 0 so they cannot be matched against a
-- request either, and the next mspPollReply() simply keeps draining them.
local function mspClearBufs()
  mspClearTxBuf()
  mspLastReq = 0
  mspStarted = false
  resetRxBuf()
  mspRxSize, mspRemoteSeq = 0, 0
  mspRxError = false
  if transport then
    for _ = 1, CLEAR_FRAME_CAP do
      if getInstructionsUsage and getInstructionsUsage() >= DRAIN_INSTRUCTION_LIMIT then break end
      if not transport.mspPoll() then break end
    end
  end
end

return {
  setTransport = setTransport,
  -- 2 or 3: the framing new requests are built in. Set by tasks/msp/queue.lua.
  setFraming = setFraming,
  framing = function() return mspFraming end,
  -- Grows by one each time a firmware refused version 3 and the link fell
  -- back to version 2. The queue resends the message in flight when it moves.
  mspFramingFallbackCount = function() return mspFramingFallbacks end,
  mspSendRequest = mspSendRequest,
  mspProcessTxQ = mspProcessTxQ,
  mspPollReply = mspPollReply,
  mspClearBufs = mspClearBufs,
  mspForgetRequest = mspForgetRequest,
  -- Exported separately from mspClearBufs because the two answer different
  -- questions. mspClearBufs() is a transport swap: throw away the queue AND
  -- drain the link's stale incoming frames. mspClearTxBuf() is narrower --
  -- just hand back a half-built outgoing message -- which is what a caller
  -- needs when it abandons a single message and intends to keep using the
  -- same transport. Draining the RX side there too would swallow a reply
  -- that is already on its way for the *next* request.
  mspClearTxBuf = mspClearTxBuf,
  -- Grows by one for every MSP reply frame received, including frames
  -- receivedReply() discards. The queue watches it change to tell an FC
  -- that is still sending from a silent link: see queue.lua's
  -- processQueue() for why a discarded frame counts too.
  mspRxFrameCount = function() return mspRxFrames end,
  -- Request frames handed to the transport, ever. The queue snapshots this to
  -- learn that a message really went out; it is not the same as arming mspTxBuf.
  mspTxFrameCount = function() return mspTxFrames end,
  -- Diagnostics only: how many replies were dropped part-way on a sequence
  -- break, and for the latest one the sequence number expected, the one
  -- that arrived, and how many of how many payload bytes were assembled.
  mspRxBreakInfo = function()
    return mspRxBreaks, mspRxBreakExpected, mspRxBreakGot, mspRxBreakBytes, mspRxBreakSize
  end,
  -- True while a reply to the request in flight is part-way assembled. The
  -- queue does not resend into it: a break followed, in the same poll, by the
  -- start of a newer reply would otherwise throw that reply away.
  mspRxInProgress = function() return mspStarted end,
  -- The drain bounds, exported only so bin/perf/verify_clock_budgets.lua can
  -- pin the numbers themselves. Hard-coding them in the harness instead would
  -- let a loosened budget pass, because "never spends more than N" stays green
  -- at any larger N.
  POLL_SLICE_SECONDS = POLL_SLICE_SECONDS,
  CLEAR_FRAME_CAP = CLEAR_FRAME_CAP,
}
