-- Behaviour check for #3049: the Setup Wizard's motor hold must not leave the motor running
-- after Stop when the link loses answers.
--
-- Run it (from the repository root):
--     lua5.4 bin/wizard_motor_hold/verify_wizard_motor_hold.lua
--     lua5.4 bin/wizard_motor_hold/verify_wizard_motor_hold.lua --self-test
--
-- What it drives: the real lib/wizard_motor_hold.lua, the real lib/msp_motor_override.lua write
-- builder and the real tasks/msp/queue.lua, with a transport whose replies never come back. The
-- flight controller got every write and the radio heard none of the answers. A value lapses on the
-- FC one second after the last write it received (flight/motors.c, MOTOR_OVERRIDE_TIMEOUT).
--
-- It pins:
--   1. after Stop, the zero reaches the transport within that second;
--   2. while the hold runs, a running value is sent again inside that second;
--   3. at most one running write is live in the queue at a time;
--   4. a second Spin press while a running write is pending does not put a second one ahead of
--      the zero, and no running value reaches the link after Stop;
--   5. requests the wizard queued before Stop (not motor traffic) go first, and each waits at
--      most its own retry window. No running value reaches the link after Stop, even then.
--   6. the running values keep coming up to Stop (the gap from the last one to Stop counts), and
--      nothing that is not a zero goes out once the first zero has reached the link.
-- The wiring of the Setup Wizard onto this module is read from its source (the shell is not run
-- here): it holds no own motor state any more and uses the module for hold, wakeup and release.
--
-- --self-test takes out, one at a time and then all together, the mechanisms that make the motor
-- hold safe: noLateHold, maxRetries = 0, the cancel of the last running write when a new one is
-- sent, and the cancel on Stop. Each version must turn a check red. All together is the plain
-- repeated write of the state before #3049. Exit 0 when every mutant is caught.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local LIB = ROOT .. "/src/rfsuite/lib/"
local QUEUE = ROOT .. "/src/rfsuite/tasks/msp/queue.lua"
local HOLD = LIB .. "wizard_motor_hold.lua"
local WIZARD = ROOT .. "/src/rfsuite/app/pages/setup_wizard.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print("  ok    " .. label)
    if detail then print("        " .. tostring(detail)) end
  else
    failures = failures + 1
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

-- Line endings are normalised: a Windows checkout of a *.lua file holds CRLF (.gitattributes), and
-- the patterns below are written with LF.
local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

-- Controllable clock: the queue and the hold both measure with os.clock().
local fakeClock = 0
os.clock = function() return fakeClock end

-- The queue reads the simulator flag once at load (tasks/msp/queue.lua, isSim).
_G.system = {getVersion = function() return {simulation = false, radio = {name = "stub"}} end}

local mspcodec = assert(loadfile(LIB .. "mspcodec.lua"))()
local savedRequire = package.loaded["rfsuite.lib.require"]
package.loaded["rfsuite.lib.require"] = function(name)
  if name == "lib/mspcodec.lua" then return mspcodec end
  if name == "lib/debug_log.lua" then
    return {print = function() end, format = function() end, msp = function() end,
      enabled = function() return false end, mspEnabled = function() return false end}
  end
  error("unexpected dependency: " .. tostring(name))
end
local motorOverride = assert(loadfile(LIB .. "msp_motor_override.lua"))()
package.loaded["rfsuite.lib.require"] = savedRequire

local OVERRIDE_DEADLINE = 1.0
local WRITE_COMMAND = 195
local READ_COMMAND = 101        -- any request that is not motor traffic
local RETRY_WINDOW = 0.8        -- tasks/msp/queue.lua, DEFAULT_RETRY_DELAY
local EPS = 1e-9

-- The real queue with a transport that hands every frame over and never hears an answer.
local function newLossyQueue(sent)
  local common = setmetatable({
    mspSendRequest = function(cmd, payload)
      sent[#sent + 1] = {t = fakeClock, command = cmd, payload = payload}
      return true
    end,
    mspTxFrameCount = function() return 0 end,
    mspRxFrameCount = function() return 0 end,
    mspFramingFallbackCount = function() return 0 end,
    mspRxBreakInfo = function() return 0, 0, 0, 0, 0 end,
    mspRxInProgress = function() return false end,
    mspPollReply = function() return nil end,
  }, {__index = function() return function() end end})
  local quietLog = {
    print = function() end, format = function() end, msp = function() end,
    enabled = function() return false end, mspEnabled = function() return false end,
  }
  local saved = package.loaded["rfsuite.lib.require"]
  package.loaded["rfsuite.lib.require"] = function(name)
    if name == "lib/debug_log.lua" then return quietLog end
    error("unexpected dependency of the queue: " .. tostring(name))
  end
  local Queue = assert(loadfile(QUEUE))()
  package.loaded["rfsuite.lib.require"] = saved
  return Queue.new(common)
end

-- The hold module, from the given source (a spliced copy for the self-test).
local function loadHold(source)
  package.loaded["rfsuite.lib.wizard_motor_hold"] = nil
  local mod = assert(load(source, "@" .. HOLD))()
  package.loaded["rfsuite.lib.wizard_motor_hold"] = nil
  return mod
end

local RUN_SECONDS = 10
local TICK = 0.05
local HOLD_VALUE = 300       -- 30 % per mille
local RELEASE_AT = 3.0       -- Stop is pressed here

local function runningValue(payload)
  return payload[2] + (payload[3] or 0) * 256
end

local function isRunningWrite(msg)
  return msg.command == WRITE_COMMAND and runningValue(msg.payload) ~= 0
end

-- Runs one hold: Spin at the start (and again at opts.starts), Stop at RELEASE_AT, and the queue
-- keeps going for the rest. opts.ahead: that many requests that are not motor traffic are queued
-- at opts.aheadAt (default: just before Stop), and they are lost like everything else.
local function scenario(holdSource, opts)
  opts = opts or {}
  local starts = opts.starts or {0}
  local ahead = opts.ahead or 0
  local aheadAt = opts.aheadAt or RELEASE_AT
  fakeClock = 0
  local sent = {}
  local queue = newLossyQueue(sent)
  local hold = loadHold(holdSource).new({
    build = motorOverride.buildWriteMessage,
    off = motorOverride.OVERRIDE_OFF,
    send = function(msg) queue:add(msg) end,
    clock = os.clock,
  })
  local nextStart = 1
  local aheadQueued = false
  local releaseAt, maxLive = nil, 0
  for i = 0, math.floor(RUN_SECONDS / TICK + EPS) do
    fakeClock = i * TICK
    while starts[nextStart] and fakeClock + EPS >= starts[nextStart] do
      hold:start(0, HOLD_VALUE, 30)
      nextStart = nextStart + 1
    end
    if not aheadQueued and ahead > 0 and fakeClock + EPS >= aheadAt then
      aheadQueued = true
      -- Different commands: a lost request with the same command would also hold the next one
      -- back for its late-answer window (tasks/msp/queue.lua, holdLateAnswers), a second cost.
      for k = 1, ahead do
        queue:add({command = READ_COMMAND + k, payload = {}, maxRetries = 0, simulatorResponse = {}})
      end
    end
    if not releaseAt and fakeClock + EPS >= RELEASE_AT then
      releaseAt = fakeClock
      hold:release()
    end
    hold:tick(true)
    queue:wakeup()
    local live = 0
    local function count(msg)
      if isRunningWrite(msg) and msg.validUntil ~= -1 then live = live + 1 end
    end
    for _, msg in ipairs(queue.pending) do count(msg) end
    if queue.current then count(queue.current) end
    if live > maxLive then maxLive = live end
  end

  local zeroAt, runsAfterStop, runs, widest, lastRun = nil, 0, 0, 0, nil
  local sentOnce = {}      -- payload table (one per message) -> times it went out
  local repeats = 0
  for _, s in ipairs(sent) do
    if s.command == WRITE_COMMAND then
      if runningValue(s.payload) == 0 then
        if s.t + EPS >= releaseAt and not zeroAt then zeroAt = s.t end
      else
        if sentOnce[s.payload] then repeats = repeats + 1 end
        sentOnce[s.payload] = true
        if s.t + EPS >= releaseAt then
          runsAfterStop = runsAfterStop + 1
        else
          runs = runs + 1
          if lastRun then widest = math.max(widest, s.t - lastRun) end
          lastRun = s.t
        end
      end
    end
  end
  -- The refresh must run up to Stop: the FC lapses one second after the last write it got, so a
  -- gap between that write and Stop counts as well as the gaps between the writes.
  if lastRun then widest = math.max(widest, releaseAt - lastRun) else widest = math.huge end
  -- Nothing that is not a zero may go out once the first zero has reached the link.
  local runsAfterZero = 0
  if zeroAt then
    for _, s in ipairs(sent) do
      if s.command == WRITE_COMMAND and runningValue(s.payload) ~= 0 and s.t > zeroAt + EPS then
        runsAfterZero = runsAfterZero + 1
      end
    end
  end
  return {
    zeroLatency = zeroAt and (zeroAt - releaseAt) or math.huge,
    runs = runs,
    widest = widest,
    runsAfterStop = runsAfterStop,
    runsAfterZero = runsAfterZero,
    repeats = repeats,
    maxLive = maxLive,
  }
end

-- Returns the results of the checks, for the self-test to read.
local function runChecks(holdSource)
  local results = {}

  local base = scenario(holdSource)
  results.zero = base.zeroLatency <= OVERRIDE_DEADLINE + EPS
  check("after Stop the zero reaches the link within the FC's one second, with every reply lost",
    results.zero, string.format("zero after %.2f s", base.zeroLatency))

  results.refresh = base.runs >= 3 and base.widest <= OVERRIDE_DEADLINE + EPS
  check("a running value is sent again inside the FC's one second, up to Stop, with every reply lost",
    results.refresh, string.format("%d running writes, widest gap up to Stop %.2f s",
      base.runs, base.widest))

  results.afterZero = base.runsAfterZero == 0 and base.runsAfterStop == 0
  check("no running value goes out after the first zero, nor after Stop",
    results.afterZero, string.format("%d after the zero, %d after Stop",
      base.runsAfterZero, base.runsAfterStop))

  results.live = base.maxLive <= 1
  check("at most one running write is live in the queue at a time",
    results.live, string.format("up to %d live running writes", base.maxLive))

  -- A running value carries the pilot's value at the time it was written. The queue must not
  -- repeat it: a repeat would send that old value again after the pilot has moved on.
  results.once = base.repeats == 0
  check("a running value goes out once, the queue does not repeat it",
    results.once, string.format("%d repeats", base.repeats))

  local double = scenario(holdSource, {starts = {0, 0.1, 0.2}})
  results.double = double.zeroLatency <= OVERRIDE_DEADLINE + EPS and double.runsAfterStop == 0
    and double.maxLive <= 1
  check("a second and third Spin press do not put a running write ahead of the zero",
    results.double, string.format("zero after %.2f s, %d running after Stop, up to %d live",
      double.zeroLatency, double.runsAfterStop, double.maxLive))

  -- Queued half a second before Stop, so the running value written at Stop is still waiting
  -- behind them when Stop is pressed.
  local busy = scenario(holdSource, {ahead = 3, aheadAt = RELEASE_AT - 0.5})
  local busyBound = RETRY_WINDOW * 4 + 0.1   -- the running write in flight, then three lost requests
  results.busy = busy.runsAfterStop == 0 and busy.zeroLatency <= busyBound
  check("behind requests the wizard queued before Stop, no running value still reaches the link",
    results.busy, string.format("zero after %.2f s (bound %.1f s, a lost request costs its window), "
      .. "%d running after Stop", busy.zeroLatency, busyBound, busy.runsAfterStop))

  return results
end

print("Setup Wizard motor hold (#3049)")
runChecks(readFile(HOLD))

-- The wizard's wiring, read from its source: the shell keeps no motor state of its own.
do
  local source = readFile(WIZARD)
  check("the wizard holds no motor state of its own", not source:find("heldMotor", 1, true))
  check("the wizard starts, refreshes and releases its motor hold through the module",
    source:find("motorHold:start(index, value, seconds)", 1, true) ~= nil
      and source:find('motorHold:tick(canMove()) == "released"', 1, true) ~= nil
      and source:find("motorHold:release()", 1, true) ~= nil)
end

local function allGreen(results)
  for _, v in pairs(results) do
    if not v then return false end
  end
  return true
end

if SELF_TEST then
  print()
  print("--self-test: each mechanism out on its own, then all together (the state before #3049)")
  local base = readFile(HOLD)
  local mutants = {
    {
      name = "noLateHold out of a running write",
      pattern = "msg%.maxRetries = 0\n    msg%.noLateHold = true",
      repl = "msg.maxRetries = 0",
    },
    {
      name = "maxRetries = 0 out of a running write",
      pattern = "msg%.maxRetries = 0\n    msg%.noLateHold = true",
      repl = "msg.noLateHold = true",
    },
    {
      name = "the cancel of the last running write out (a new one)",
      pattern = "cancelRunning%(%)\n    seq = seq %+ 1",
      repl = "seq = seq + 1",
    },
    {
      name = "the cancel of the running write out (Stop)",
      pattern = "cancelRunning%(%)\n    sendOff",
      repl = "sendOff",
    },
    {
      name = "the refresh out after 1.9 s of the clock",
      pattern = "    if inFlight and now %- lastWriteAt < M%.GIVE_UP_S then return nil end",
      repl = "    if now > 1.9 then return nil end\n    if inFlight and now - lastWriteAt < M.GIVE_UP_S then return nil end",
    },
    {
      name = "the zero sends a running value when it gives up",
      pattern = "local function sendOff%(index%)\n    local msg = build%(index, off%)",
      repl = "local function sendOff(index)\n    local msg = build(index, off, nil, function() sendRunning(index, 300) end)",
    },
  }
  -- All of them out together: the running write is a plain repeated write again.
  local all = base:gsub("msg%.maxRetries = 0\n    msg%.noLateHold = true", "")
  all = all:gsub("    cancelRunning%(%)\n", "")
  for _, m in ipairs(mutants) do
    local spliced, n = base:gsub(m.pattern, m.repl)
    check("self-test: the splice applies (" .. m.name .. ")", n == 1, "applied " .. n)
    local before = failures
    local results = runChecks(spliced)
    failures = before
    check("self-test: " .. m.name .. " goes red", not allGreen(results))
  end
  local before = failures
  local results = runChecks(all)
  failures = before
  check("self-test: all of them out (the state before #3049) go red", not allGreen(results))
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
