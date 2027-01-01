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
-- functions whose source path contains /src/rfsuite/, so the bus is counted, and so
-- are the suite chunks loaded below (the loop body and the capture restore). The
-- handler closures in this file are not counted.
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
-- The loop body is a chunk whose source is under src/rfsuite, so the harness counts
-- its instructions and cuts it off. The closure that calls it is defined here under
-- bin/ and is not counted; only loopBody is.
local loopBody = assert(load(
  "local LIMIT = ... local x = 0 for i = 1, 10 * LIMIT do x = x + i end return x",
  "@" .. ROOT .. "/src/rfsuite/probe_loop.lua"))
bus.subscribe("loop", function() loopBody(H.LIMIT) end)

-- The capture restore of tasks/background.lua, as a counted suite chunk: a stop can
-- land in it too (#3017).
local captureOff = assert(load(
  "local x = 0 for i = 1, 10 do x = x + i end",
  "@" .. ROOT .. "/src/rfsuite/probe_capture.lua"))

-- One background tick, as tasks/background.lua's taskWakeup handles it: the restore
-- of the previous tick's stop is protected and repeated until it runs clean, the
-- tick body and the capture restore are each protected, and any error flags a stop.
local stoppedAtLimit, stoppedKey = false, nil
local function tick(fn)
  if stoppedAtLimit and pcall(bus.recoverAfterStop, stoppedKey) and pcall(captureOff) then
    stoppedAtLimit = false
  end
  local key = bus.callbackKey()
  local ok, err = pcall(fn)
  local offOk = pcall(captureOff)
  if not ok or not offOk then stoppedAtLimit, stoppedKey = true, key end
  return ok, err
end

-- Direct checks, before the limit is enforced (#3017, review findings 2 and 3).
-- An owner set in the callback that was cut off is cleared by the next tick's
-- recovery. On Lua 5.4 the owner is keyed by the running coroutine, not by a
-- shared key, so clearing the shared key alone would leave it set.
do
  local key = bus.callbackKey()
  bus.enterContext({})
  bus.recoverAfterStop(key)
  local owner = bus.context()
  check("the cut-off callback's owner is cleared by the recovery", owner == nil or owner == false,
    "owner still set: " .. tostring(owner))
end

-- A publish paused inside a handler keeps every handler it started with when a
-- recovery resets the depth and a later publish runs before it resumes.
do
  local order = {}
  bus.subscribe("pause_a", function(p)
    order[#order + 1] = "a1"
    if p.pause then coroutine.yield() end
    order[#order + 1] = "a2"
  end)
  bus.subscribe("pause_a", function() order[#order + 1] = "a3" end)
  bus.subscribe("pause_b", function() order[#order + 1] = "b1" end)
  bus.subscribe("pause_b", function() order[#order + 1] = "b2" end)
  local paused = coroutine.create(function() bus.publish("pause_a", {pause = true}) end)
  coroutine.resume(paused)
  bus.recoverAfterStop(bus.callbackKey())
  bus.publish("pause_b", {})
  coroutine.resume(paused)
  local got = table.concat(order, " ")
  check("a publish paused before a recovery still reaches every handler", got == "a1 b1 b2 a2 a3",
    "order: " .. got)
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
