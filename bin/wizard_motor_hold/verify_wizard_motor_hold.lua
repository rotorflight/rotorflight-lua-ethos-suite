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
--   3. at most one running write waits in the queue ahead of the zero.
-- The wiring of the Setup Wizard onto this module is read from its source (the shell is not run
-- here): it holds no own motor state any more and uses the module for hold, wakeup and release.
--
-- --self-test takes out, one at a time and then all together, the three things that make the
-- motor hold safe (noLateHold, the single running write that waits for its answer, and the
-- maxRetries = 0 of a running value). Each version must turn a check red. All together is the
-- state before #3049. Exit 0 when every mutant is caught.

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

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return s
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
local HOLD_VALUE = 300       -- 30 % per mille
local RELEASE_AT = 3.0       -- Stop is pressed here

-- Runs one hold: start, run, Stop at RELEASE_AT, then keep the queue going for the rest.
local function scenario(holdSource)
  fakeClock = 0
  local sent = {}
  local queue = newLossyQueue(sent)
  local hold = loadHold(holdSource).new({
    build = motorOverride.buildWriteMessage,
    off = motorOverride.OVERRIDE_OFF,
    send = function(msg) queue:add(msg) end,
    clock = os.clock,
  })
  hold:start(0, HOLD_VALUE, 30)
  local releaseAt, maxAhead = nil, 0
  for _ = 1, RUN_SECONDS * 20 do
    fakeClock = fakeClock + 0.05
    if not releaseAt and fakeClock >= RELEASE_AT then
      releaseAt = fakeClock
      hold:release()
    end
    hold:tick(true)
    queue:wakeup()
    local ahead = #queue.pending + (queue.current and 1 or 0)
    if ahead > maxAhead then maxAhead = ahead end
  end

  local zeroAt, runs, widest, lastRun = nil, 0, 0, nil
  for _, s in ipairs(sent) do
    if s.command == WRITE_COMMAND and s.payload[1] == 0 then
      local value = s.payload[2] + (s.payload[3] or 0) * 256
      if value == 0 and s.t >= releaseAt and not zeroAt then
        zeroAt = s.t
      elseif value ~= 0 and s.t < releaseAt then
        runs = runs + 1
        if lastRun then widest = math.max(widest, s.t - lastRun) end
        lastRun = s.t
      end
    end
  end
  return {
    zeroLatency = zeroAt and (zeroAt - releaseAt) or math.huge,
    runs = runs,
    widest = widest,
    maxAhead = maxAhead,
  }
end

-- Returns the results of the three checks, for the self-test to read.
local function runChecks(holdSource)
  local r = scenario(holdSource)
  local results = {}

  results.zero = r.zeroLatency <= OVERRIDE_DEADLINE + 1e-9
  check("after Stop the zero reaches the link within the FC's one second, with every reply lost",
    results.zero, string.format("zero after %.2f s", r.zeroLatency))

  results.refresh = r.runs >= 3 and r.widest <= OVERRIDE_DEADLINE + 1e-9
  check("a running value is sent again inside the FC's one second, with every reply lost",
    results.refresh, string.format("%d running writes, widest gap %.2f s", r.runs, r.widest))

  results.queue = r.maxAhead <= 2
  check("at most one running write waits in the queue ahead of the zero",
    results.queue, string.format("up to %d requests queued", r.maxAhead))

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

if SELF_TEST then
  print()
  print("--self-test: each mechanism out on its own, then all three together (the state before #3049)")
  local base = readFile(HOLD)
  local mutants = {
    {
      name = "noLateHold out of a running write",
      pattern = "msg%.maxRetries = 0\n    msg%.noLateHold = true",
      repl = "msg.maxRetries = 0",
    },
    {
      name = "the wait for the last running write out",
      pattern = "if inFlight and now %- lastWriteAt < M%.GIVE_UP_S then return nil end",
      repl = "",
    },
    {
      name = "maxRetries = 0 out of a running write",
      pattern = "msg%.maxRetries = 0\n    msg%.noLateHold = true",
      repl = "msg.noLateHold = true",
    },
  }
  -- All three out together: the running write is a plain repeated write again.
  local all = base:gsub("msg%.maxRetries = 0\n    msg%.noLateHold = true", "")
  all = all:gsub("if inFlight and now %- lastWriteAt < M%.GIVE_UP_S then return nil end", "")
  for _, m in ipairs(mutants) do
    local spliced, n = base:gsub(m.pattern, m.repl)
    check("self-test: the splice applies (" .. m.name .. ")", n == 1, "applied " .. n)
    local before = failures
    local results = runChecks(spliced)
    failures = before
    local red = not (results.zero and results.refresh and results.queue)
    check("self-test: " .. m.name .. " goes red", red)
  end
  local before = failures
  local results = runChecks(all)
  failures = before
  check("self-test: all three out (the state before #3049) goes red",
    not (results.zero and results.refresh and results.queue))
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
