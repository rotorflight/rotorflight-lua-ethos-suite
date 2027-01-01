-- The bus keeps delivering after callbacks are cut off at the instruction limit
-- (issue #3017).
--
-- Run it:
--     lua5.4 bin/bus_limit/verify_bus_after_limit_stop.lua
--     lua5.4 bin/bus_limit/verify_bus_after_limit_stop.lua --self-test
--
-- The claim: with "sticky" emulation of Ethos's limit (an error on every counted
-- instruction from the limit until the callback returns, so the bus's own restore
-- code is cut off too), a publish that is cut off leaves the bus's nesting depth
-- raised. Without recovery the bus refuses publishes after about seven stops
-- ("recursion limit reached (8)"). With the recovery that the background task runs
-- at the start of its next tick (bus.recoverAfterStop), every publish after a stop
-- is delivered.
--
-- The tick wrapper below does what tasks/background.lua's taskWakeup does. The
-- self-test drops the recovery call and requires the delivery check to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local H = dofile(ROOT .. "/bin/perf/instruction_harness.lua")
local SELF_TEST = arg and arg[1] == "--self-test"

-- The bus is loaded from its own file, as in the suite. The harness counts only
-- functions whose source path contains /src/rfsuite/, so the bus and the loop
-- handler below are counted.
local bus = assert(loadfile("lib/bus.lua"))()
if SELF_TEST then
  bus.recoverAfterStop = function() end
end

local failures = 0
local function check(name, ok, detail)
  io.stdout:write(string.format("%s  %s%s\n", ok and "ok  " or "FAIL", name, detail and ("  " .. detail) or ""))
  if not ok then failures = failures + 1 end
end

local LIMIT_MESSAGE = "Max instructions count reached"
local STOPS = 12

local received = 0
bus.subscribe("probe", function() received = received + 1 end)
-- The loop runs in suite code, so the harness counts its instructions and cuts it off.
local loopBody = assert(load(
  "local LIMIT = ... local x = 0 for i = 1, 10 * LIMIT do x = x + i end return x",
  "@" .. ROOT .. "/src/rfsuite/probe_loop.lua"))
bus.subscribe("loop", function() loopBody(H.LIMIT) end)

-- One background tick, as tasks/background.lua's taskWakeup handles it.
local stoppedAtLimit = false
local function tick(fn)
  if stoppedAtLimit then
    stoppedAtLimit = false
    bus.recoverAfterStop()
  end
  local ok, err = pcall(fn)
  if not ok and tostring(err):find(LIMIT_MESSAGE, 1, true) then stoppedAtLimit = true end
  return ok, err
end

H.start()
H.enforceLimit("sticky")
local refused = 0
for i = 1, STOPS do
  H.measure(function() tick(function() bus.publish("loop", {}) end) end)
  local before = received
  local ok, err
  H.measure(function() ok, err = tick(function() bus.publish("probe", {}) end) end)
  if not ok or received == before then
    refused = refused + 1
    if refused == 1 then io.stdout:write(string.format("        first refused publish after stop %d: %s\n", i, tostring(err))) end
  end
end
H.stop()

check(string.format("every publish after %d cut-off callbacks is delivered", STOPS),
  received == STOPS and refused == 0,
  string.format("%d of %d delivered", received, STOPS))

if SELF_TEST then
  local caught = failures > 0
  io.stdout:write(caught and "self-test: the missing recovery was caught (the FAIL line above is meant to be there)\n"
    or "self-test: the missing recovery was NOT caught\n")
  os.exit(caught and 0 or 1)
end
os.exit(failures == 0 and 0 or 1)
