-- tasks/msp/common.lua reuses its request, frame and reply buffers.
--
-- Run it:
--     lua5.4 bin/msp_buffers/verify_msp_buffers.lua
--
-- common.lua built a new request buffer per request, a new payload table per
-- frame, and a new reply buffer on every reset (each request resets it). They
-- are now reused, with two rules that this pins:
--   * the request buffer is as long as mspTxLen says, whatever an earlier,
--     longer request left in it: a short request after a long one sends only its
--     own bytes, and a frame is as long as the transport's frame, no longer;
--   * a reply handed to its caller is the caller's: the next reply is assembled
--     in a table of its own, so a callback that keeps a reply keeps it intact.
-- And that a request and its frames, and a reset, allocate no table once the
-- buffers exist, against the removed code run through the same measurement.

local NS = "rfsuite"

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local MSP = scriptDir() .. "/../../src/" .. NS .. "/tasks/msp"

local checks, failures = 0, 0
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

system = {getVersion = function() return {simulation = false} end}

-- A transport that records each frame as sent (a copy: the real ones copy too).
local function newTransport(frameSize)
  local t = {maxTxBufferSize = frameSize, maxRxBufferSize = frameSize, sent = {}, replies = {}}
  function t.mspSend(payload)
    local copy = {}
    for i = 1, #payload do copy[i] = payload[i] end
    t.sent[#t.sent + 1] = copy
    return true
  end
  function t.mspPoll() return table.remove(t.replies, 1) end
  return t
end

-- MSPv2 reply frames, as in bin/msp_queue/verify_msp_queue.lua.
local function replyFrames(cmd, bytes, frameSize)
  local frames = {}
  local start = {0x40 | 0x10, 0, cmd % 256, (cmd >> 8) % 256, #bytes % 256, (#bytes >> 8) % 256}
  local pos = 1
  while #start < frameSize and pos <= #bytes do start[#start + 1] = bytes[pos]; pos = pos + 1 end
  frames[1] = start
  local seq = 1
  while pos <= #bytes do
    local frame = {seq & 0x0F}
    while #frame < frameSize and pos <= #bytes do frame[#frame + 1] = bytes[pos]; pos = pos + 1 end
    frames[#frames + 1] = frame
    seq = seq + 1
  end
  return frames
end

local function sendAll(common)
  local guard = 0
  while common.mspProcessTxQ() do
    guard = guard + 1
    if guard > 1000 then error("TX never finished") end
  end
end

-- The bytes of a request as the frames carried them, status bytes dropped.
local function sentBytes(t, from)
  local out = {}
  for i = from or 1, #t.sent do
    local frame = t.sent[i]
    for j = 2, #frame do out[#out + 1] = frame[j] end
  end
  return out
end

local function bytes(n, seed)
  local out = {}
  for i = 1, n do out[i] = (i * 7 + seed) % 256 end
  return out
end

local function poll(common)
  for _ = 1, 200 do
    local cmd, buf, err = common.mspPollReply()
    if cmd then return cmd, buf, err end
  end
end

-- ---------------------------------------------------------------------------
-- Requests: a short one after a long one
-- ---------------------------------------------------------------------------
print("requests")
for _, frameSize in ipairs({6, 64}) do
  local common = dofile(MSP .. "/common.lua")
  local t = newTransport(frameSize)
  common.setTransport(t)
  local long = bytes(40, 1)
  check(string.format("[%d B frames] a 40-byte request is accepted", frameSize), common.mspSendRequest(110, long))
  sendAll(common)
  local got = sentBytes(t)
  -- MSPv2 header: flags, cmd lo, cmd hi, len lo, len hi, then the payload.
  local ok = got[1] == 0 and got[2] == 110 and got[4] == 40
  for i = 1, 40 do ok = ok and got[5 + i] == long[i] end
  check(string.format("[%d B frames] it goes out whole", frameSize), ok)
  local before = #t.sent
  local short = {9, 8, 7}
  check(string.format("[%d B frames] then a 3-byte request is accepted", frameSize), common.mspSendRequest(111, short))
  sendAll(common)
  got = sentBytes(t, before + 1)
  local shortOk = got[2] == 111 and got[4] == 3 and got[6] == 9 and got[7] == 8 and got[8] == 7
  local tailZero = true
  for i = 9, #got do if got[i] ~= 0 then tailZero = false end end
  check(string.format("[%d B frames] it sends its own bytes, none of the long one's", frameSize), shortOk and tailZero,
    table.concat(got, ","))
  local sizes = true
  for i = 1, #t.sent do if #t.sent[i] ~= frameSize then sizes = false end end
  check(string.format("[%d B frames] every frame is a frame long, no longer", frameSize), sizes)
end

-- A smaller transport after a bigger one: no frame keeps the bigger size.
do
  local common = dofile(MSP .. "/common.lua")
  common.setTransport(newTransport(64))
  common.mspSendRequest(110, bytes(40, 3))
  sendAll(common)
  local small = newTransport(6)
  common.setTransport(small)
  common.mspSendRequest(111, {1, 2})
  sendAll(common)
  check("after a switch to a 6-byte transport the frames are 6 bytes", #small.sent > 0 and #small.sent[1] == 6,
    #small.sent > 0 and #small.sent[1] or "none")
end

-- ---------------------------------------------------------------------------
-- Replies: a reply handed out stays the caller's
-- ---------------------------------------------------------------------------
print("replies")
do
  local common = dofile(MSP .. "/common.lua")
  local t = newTransport(6)
  common.setTransport(t)
  local first = bytes(30, 5)
  common.mspSendRequest(120, {})
  sendAll(common)
  for _, frame in ipairs(replyFrames(120, first, 6)) do t.replies[#t.replies + 1] = frame end
  local cmd, kept = poll(common)
  local same = cmd == 120 and #kept == 30
  for i = 1, 30 do same = same and kept[i] == first[i] end
  check("a 30-byte reply over seven frames is assembled", same)

  local second = bytes(12, 9)
  common.mspSendRequest(121, {})
  sendAll(common)
  for _, frame in ipairs(replyFrames(121, second, 6)) do t.replies[#t.replies + 1] = frame end
  local cmd2, buf2 = poll(common)
  check("the next reply is assembled", cmd2 == 121 and #buf2 == 12 and buf2[12] == second[12])
  check("in a table of its own", buf2 ~= kept)
  local intact = #kept == 30
  for i = 1, 30 do intact = intact and kept[i] == first[i] end
  check("the first reply, kept by its caller, is untouched", intact)

  -- A reply cut short by a reset, then a full one: no byte of the cut one stays.
  common.mspSendRequest(122, {})
  sendAll(common)
  local cut = replyFrames(122, bytes(20, 2), 6)
  t.replies[#t.replies + 1] = cut[1]
  t.replies[#t.replies + 1] = cut[2]
  poll(common)
  common.mspSendRequest(123, {})
  sendAll(common)
  local third = bytes(8, 4)
  for _, frame in ipairs(replyFrames(123, third, 6)) do t.replies[#t.replies + 1] = frame end
  local cmd3, buf3 = poll(common)
  local clean = cmd3 == 123 and #buf3 == 8
  for i = 1, 8 do clean = clean and buf3[i] == third[i] end
  check("a reply after one cut short by a new request carries only its own bytes", clean,
    buf3 and table.concat(buf3, ",") or "no reply")
end

-- ---------------------------------------------------------------------------
-- tasks/msp/transport_sport.lua: one request frame, one reply table
-- ---------------------------------------------------------------------------
print("S.Port transport")
do
  local pushed, queue = {}, {}
  local function frameOf(physId, primId, appId, value)
    return {
      physId = function() return physId end, primId = function() return primId end,
      appId = function() return appId end, value = function() return value end,
    }
  end
  local sensor = {
    pushFrame = function(_, f)
      pushed[#pushed + 1] = {physId = f.physId, primId = f.primId, appId = f.appId, value = f.value}
      return true
    end,
    popFrame = function() return table.remove(queue, 1) end,
  }
  sport = {getSensor = function() return sensor end}
  local sportTransport = dofile(MSP .. "/transport_sport.lua")
  sportTransport.mspSend({0x50, 0x01, 0x02, 0x03, 0x04, 0x05})
  sportTransport.mspSend({0x30, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E})
  check("each request frame carries its own bytes",
    #pushed == 2 and pushed[1].appId == 0x0150 and pushed[1].value == 0x05040302
      and pushed[2].appId == 0x0A30 and pushed[2].value == 0x0E0D0C0B and pushed[2].primId == 0x30)
  queue[1] = frameOf(0x99, 0x32, 0x1111, 0) -- another sensor's frame: skipped
  queue[2] = frameOf(0x1B, 0x32, 0x0201, 0x06050403)
  queue[3] = frameOf(0x00, 0x32, 0x0807, 0x0C0B0A09)
  local first = sportTransport.mspPoll()
  local firstBytes = first and table.concat(first, ",")
  local second = sportTransport.mspPoll()
  check("a reply frame comes back as its six bytes", firstBytes == "1,2,3,4,5,6", firstBytes)
  check("and the next one as its own", second and table.concat(second, ",") == "7,8,9,10,11,12")
  check("an empty queue is nil", sportTransport.mspPoll() == nil)
  sport = nil
end

-- ---------------------------------------------------------------------------
-- Allocation
-- ---------------------------------------------------------------------------
print("allocation")
local ITERATIONS = 2000
local ballast = {}
for i = 1, 400000 do ballast[i] = i end
local function bytesPerCall(fn)
  collectgarbage("collect")
  collectgarbage("collect")
  local prev = collectgarbage("setpause", 1000)
  local before = collectgarbage("count")
  for _ = 1, ITERATIONS do fn() end
  local after = collectgarbage("count")
  collectgarbage("setpause", prev)
  return (after - before) * 1024 / ITERATIONS
end

do
  local common = dofile(MSP .. "/common.lua")
  local t = newTransport(6)
  t.mspSend = function() return true end -- a transport that copies into its own buffer
  common.setTransport(t)
  local request = bytes(12, 1)
  common.mspSendRequest(130, request)
  sendAll(common)
  local now = bytesPerCall(function()
    common.mspSendRequest(130, request)
    sendAll(common)
  end)
  -- The removed shape: a request table, a payload table per frame (four here),
  -- and a reply buffer for the reset.
  local removed = bytesPerCall(function()
    local buf = {0, 130, 0, 12, 0}
    for i = 1, 12 do buf[#buf + 1] = request[i] end
    for _ = 1, 4 do
      local payload = {}
      for j = 1, 6 do payload[j] = j end
    end
    local rx = {}
    return buf, rx
  end)
  check(string.format("a 12-byte request, four frames: at most 16 B (now %.1f B, removed code %.1f B)", now, removed),
    now <= 16 and removed > 16)
  ballast = nil
end

print(string.format("%s: %d checks, %d failure(s)", failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
