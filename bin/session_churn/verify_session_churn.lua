-- Allocation and behaviour check for the session task's two busiest paths.
--
-- Run it:
--     lua5.4 bin/session_churn/verify_session_churn.lua [--self-test]
--
-- tasks/session.lua calls flight_timer.update() on every 50 ms tick, and
-- publishes session.update a few times a second while connected. Both used to
-- build tables they threw away at once:
--   * flight_timer.update() built a three-field snapshot before and after
--     every step, two tables per tick even with no link;
--   * flush() copied the battery config (two tables), the model stats and the
--     handshake on every publish, although they change only at connect, on a
--     save or on a profile switch.
--
-- This pins:
--   * update() returns one table, filled in place, whose fields match current(),
--     and reports a change exactly when a rounded value or the count flag moves;
--     current() still returns a table of its own;
--   * a copy is handed out again while its source holds the same values, and a
--     changed source gets a new copy with the new values, the old one untouched
--     (Wingflight and Gripora: the decoded System Status and config words, by
--     the decoded table, which a decode replaces);
--   * with the real task running, consecutive session.update payloads share the
--     handshake copy while the handshake does not change;
--   * update() and an unchanged copy allocate nothing, while the removed code,
--     run through the same measurement, allocates above the bound.
--
-- Measuring: the collector's pause is pushed to 1000 and a ballast array keeps
-- the live heap far above the loop's garbage, so no collection runs inside a
-- measurement (see bin/allocation_churn/verify_allocation_churn.lua). With
-- --self-test only the removed code is measured, to show the bounds can fail.

local NS = "rfsuite"

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local DIR = scriptDir()
local H = dofile(DIR .. "/../perf/instruction_harness.lua")
local TASKS = H.ROOT .. "/tasks"

local SELF_TEST = arg[1] == "--self-test"
local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    H.print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    H.print(string.format("  FAIL  %s", label))
    if detail then H.print("        " .. tostring(detail)) end
  end
end

local ITERATIONS = 5000
local ballast = {}
for i = 1, 400000 do ballast[i] = i end

local function bytesPerCall(fn)
  collectgarbage("collect")
  collectgarbage("collect")
  local liveBefore = collectgarbage("count")
  local previousPause = collectgarbage("setpause", 1000)
  local before = collectgarbage("count")
  for i = 1, ITERATIONS do fn(i) end
  local after = collectgarbage("count")
  collectgarbage("setpause", previousPause)
  collectgarbage("collect")
  if collectgarbage("count") > liveBefore + 4096 then return nil end
  return (after - before) * 1024 / ITERATIONS
end

-- The current code under `bound`, the removed code over it.
local function checkAllocation(label, fn, bound, removedFn)
  local removed = bytesPerCall(removedFn)
  if SELF_TEST then
    check(string.format("%s: the removed code allocates over %d B a call", label, bound),
      removed and removed > bound, removed and string.format("%.1f B", removed) or "measurement discarded")
    return
  end
  local actual = bytesPerCall(fn)
  check(string.format("%s: at most %d B a call", label, bound),
    actual ~= nil and actual <= bound and removed ~= nil and removed > bound,
    string.format("now %s B, removed code %s B",
      actual and string.format("%.1f", actual) or "?", removed and string.format("%.1f", removed) or "?"))
end

-- ---------------------------------------------------------------------------
-- tasks/flight_timer.lua
-- ---------------------------------------------------------------------------
H.print("flight_timer.update()")
local timer = dofile(TASKS .. "/flight_timer.lua")

local _, first = timer.update(true, false, 0)
local _, second = timer.update(true, false, 0.05)
check("update() hands out the same table every call", type(first) == "table" and first == second)
check("current() returns a table of its own", timer.current() ~= first and timer.current() ~= timer.current())

-- Armed from t = 1: the live time moves once a rounded second has passed.
local now = 1
local transitions, mismatched, wrongFlag = 0, 0, 0
local prev = timer.current()
for _ = 1, 600 do
  local c, snap = timer.update(true, true, now)
  local cur = timer.current()
  if snap.timerLive ~= cur.timerLive or snap.timerSession ~= cur.timerSession
      or snap.timerFlightCounted ~= cur.timerFlightCounted then
    mismatched = mismatched + 1
  end
  local moved = cur.timerLive ~= prev.timerLive or cur.timerSession ~= prev.timerSession
    or cur.timerFlightCounted ~= prev.timerFlightCounted
  if c ~= moved then wrongFlag = wrongFlag + 1 end
  if c then transitions = transitions + 1 end
  prev = cur
  now = now + 0.05
end
check("its fields match current() on every tick", mismatched == 0, mismatched .. " ticks differ")
check("it reports a change exactly when a value moved", wrongFlag == 0, wrongFlag .. " ticks wrong")
check("it reports a change once per rounded second, not per tick", transitions >= 28 and transitions <= 32,
  transitions .. " changes in 30 s")
local counted = timer.current().timerFlightCounted
check("the flight is counted after 25 s", counted == true)
local c2, s2 = timer.update(true, false, now)
check("disarming is reported as a change", c2 == true and s2.timerLive == timer.current().timerLive)

-- Allocation: an armed tick, against the removed shape (a snapshot either side).
local allocTimer = dofile(TASKS .. "/flight_timer.lua")
local tick = 1000
allocTimer.update(true, true, tick)
local function rounded(v) return math.floor((tonumber(v) or 0) + 0.5) end
checkAllocation("flight_timer.update() on an armed tick", function()
  tick = tick + 0.05
  allocTimer.update(true, true, tick)
end, 16, function()
  tick = tick + 0.05
  local before = {timerLive = rounded(tick), timerSession = rounded(tick), timerFlightCounted = true}
  allocTimer.update(true, true, tick)
  local after = {timerLive = rounded(tick), timerSession = rounded(tick), timerFlightCounted = true}
  return before, after
end)

-- ---------------------------------------------------------------------------
-- tasks/session.lua: the copies flush() publishes
-- ---------------------------------------------------------------------------
H.print("session.update copies")
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
local bus = assert(package.loaded[NS .. ".bus"], "bus not loaded")
local payloads, maxPayloads = {}, 400
bus.subscribe("session.update", function(s)
  if #payloads < maxPayloads then payloads[#payloads + 1] = s end
end)
H.linkUp = true
task.init()
for i = 1, 300 do H.advance(0.05); H.sensorValue = 12 + (i % 7) * 0.1; task.wakeup() end

-- The first upvalue called `name` reachable from the functions in `roots`.
local function upvalueFrom(roots, name)
  local seen = {}
  local function walk(fn, depth)
    if depth > 6 or seen[fn] then return nil end
    seen[fn] = true
    for i = 1, 255 do
      local n, v = debug.getupvalue(fn, i)
      if not n then break end
      if n == name then return v end
      if type(v) == "function" then
        local found = walk(v, depth + 1)
        if found then return found end
      end
    end
  end
  for _, fn in pairs(roots) do
    if type(fn) == "function" then
      local found = walk(fn, 0)
      if found then return found end
    end
  end
end
-- Rotorflight loads the session through lib/require.lua; Wingflight and Gripora
-- loadfile() it, so there it is found as the background task's `session`.
local session = package.loaded[NS .. ".tasks.session"] or upvalueFrom(task, "session")
assert(type(session) == "table", "tasks/session.lua not loaded")
local function findUpvalue(name) return upvalueFrom(session, name) end
local copyBatteryConfig = findUpvalue("copyBatteryConfig")
local copyStats = findUpvalue("copyStats")
local copyHandshake = findUpvalue("copyHandshake")
check("tasks/session.lua still has its three copy functions",
  type(copyBatteryConfig) == "function" and type(copyStats) == "function" and type(copyHandshake) == "function")

-- Battery config: the field list and the six profile capacities.
local config = {batteryCapacity = 5000, cellCount = 6, vbatMinCell = 330, vbatMaxCell = 430,
  vbatFullCell = 410, vbatWarningCell = 350, consumptionWarningPercentage = 30,
  profiles = {[0] = 5000, 4000, 3000, 2200, 1800, 1500}}
local b1 = copyBatteryConfig(config)
local b2 = copyBatteryConfig(config)
check("an unchanged battery config gets the same copy", b1 == b2 and b1 ~= config)
config.cellCount = 12
local b3 = copyBatteryConfig(config)
check("a changed cell count gets a new copy, the old one untouched",
  b3 ~= b1 and b3.cellCount == 12 and b1.cellCount == 6)
config.profiles[3] = 2500
local b4 = copyBatteryConfig(config)
check("a changed profile capacity gets a new copy", b4 ~= b3 and b4.profiles[3] == 2500 and b3.profiles[3] == 2200)
check("the copy carries every profile 0..5", b4.profiles[0] == 5000 and b4.profiles[5] == 1500)
config.profiles = nil
local b5 = copyBatteryConfig(config)
check("a config without profiles gets a copy without them", b5 ~= b4 and b5.profiles == nil)
config.profiles = {[0] = 1000}
local b6 = copyBatteryConfig(config)
check("and profiles coming back get a new copy", b6 ~= b5 and b6.profiles[0] == 1000)
check("no config, no copy", copyBatteryConfig(nil) == nil)

local stats = {flightcount = 3, lastflighttime = 120, totalflighttime = 600}
local s1 = copyStats(stats)
check("unchanged model stats get the same copy", s1 == copyStats(stats))
stats.flightcount = 4
local s3 = copyStats(stats)
check("changed model stats get a new copy", s3 ~= s1 and s3.flightcount == 4 and s1.flightcount == 3)

local hs = {apiVersion = true, fcVariant = true, mcuId = false}
local h1 = copyHandshake(hs)
check("an unchanged handshake gets the same copy", h1 == copyHandshake(hs) and h1.mcuId == false)
hs.mcuId = true
local h3 = copyHandshake(hs)
check("a changed handshake gets a new copy", h3 ~= h1 and h3.mcuId == true and h1.mcuId == false)
hs.rxMap = 1
check("a truthy non-true value still copies as false, unchanged",
  copyHandshake(hs) == h3 and h3.rxMap == false)

-- Wingflight and Gripora also publish copies of the decoded System Status and
-- config words. Both are replaced on every decode, never edited in place.
local copyStatus = findUpvalue("copyStatus")
local copyConfig = findUpvalue("copyConfig")
if copyStatus or copyConfig then
  check("both decoded-word copies are there", type(copyStatus) == "function" and type(copyConfig) == "function")
  for name, copyFn in pairs({status = copyStatus, config = copyConfig}) do
    local decoded = {raw = 5, armed = true, logic = {1, 2}}
    local c1 = copyFn(decoded)
    check("the same decoded " .. name .. " gets the same copy", c1 == copyFn(decoded) and c1 ~= decoded
      and c1.logic ~= decoded.logic and c1.logic[2] == 2)
    local replaced = {raw = 6, armed = false}
    local c2 = copyFn(replaced)
    check("a newly decoded " .. name .. " gets a new copy", c2 ~= c1 and c2.raw == 6 and c1.raw == 5)
    check("no decoded " .. name .. ", no copy", copyFn(nil) == nil)
  end
end

-- The real flush, with telemetry moving: one handshake copy across publishes.
local sharedRuns, published = 0, #payloads
for i = 2, #payloads do
  local a, b = payloads[i - 1].handshake, payloads[i].handshake
  if a and a == b then sharedRuns = sharedRuns + 1 end
end
check("session.update was published while telemetry moved", published >= 50, published .. " payloads")
check("consecutive payloads share the handshake copy", sharedRuns >= published - 20,
  sharedRuns .. " of " .. (published - 1))

-- Allocation: copies of an unchanged source, against building a fresh one.
local fresh = {batteryCapacity = 5000, cellCount = 6, vbatMinCell = 330, vbatMaxCell = 430,
  vbatFullCell = 410, vbatWarningCell = 350, consumptionWarningPercentage = 30,
  profiles = {[0] = 5000, 4000, 3000, 2200, 1800, 1500}}
local freshStats = {flightcount = 3, lastflighttime = 120, totalflighttime = 600}
local freshHs = {apiVersion = true, fcVariant = true, mcuId = true, craftName = true}
local freshStatus = {raw = 7, logic = {1}}
checkAllocation("the copies of an unchanged source", function()
  copyBatteryConfig(fresh)
  copyStats(freshStats)
  copyHandshake(freshHs)
  if copyStatus then copyStatus(freshStatus); copyConfig(freshStatus) end
end, 16, function()
  local profiles = {}
  for i = 0, 5 do profiles[i] = fresh.profiles[i] end
  return {batteryCapacity = fresh.batteryCapacity, cellCount = fresh.cellCount, profiles = profiles},
    {flightcount = freshStats.flightcount}, {apiVersion = freshHs.apiVersion == true}
end)

H.print(string.format("%s: %d checks, %d failure(s)", failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
