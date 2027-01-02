-- Behaviour check for #3078: the fuel gauge's level takes the consumption reserve off from the
-- first level on, as the suite's own Smart Fuel sensor does.
--
-- Run it (from the repository root):
--     lua5.4 bin/live_sensor_fuel/verify_live_sensor_fuel.lua
--     lua5.4 bin/live_sensor_fuel/verify_live_sensor_fuel.lua --self-test
--
-- lib/live_sensors.lua answers the "smartfuel" name for the gauges. The suite's own level
-- (session.fuelPercent) has the reserve off. Until that is there, the fallback used to answer the
-- flight controller's level as sent, with no reserve, so the gauge showed a higher level than the
-- Smart Fuel sensor. The fallback now takes the reserve off as well, once the battery settings have
-- the consumption warning percentage.
--
-- What it drives: the real lib/live_sensors.lua through its read() with the harness's sensor stub,
-- which returns H.sensorValue as the flight controller's level.
--
-- Pinned:
--   1. with a reserve of 30 %, a level of 50 % from the flight controller reads as 29 %;
--   2. the "fuel" name reads the same;
--   3. the suite's own level, when there is one, is answered as before (86);
--   4. without battery settings, the level is answered as sent (50), as before;
--   5. a reserve of 0 leaves the level as sent;
--   6. no level from the flight controller is still no value;
--   7. with only the suite's own Smart Fuel sensor (appId 0x5FE1) present, its level (29, already
--      reserved) is answered as it is, not reduced a second time.
--
-- --self-test takes the reserve out of the fallback and requires check 1 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")
local ROOT = H.ROOT   -- src/rfsuite

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    H.print("FAIL  " .. label .. (detail and ("  -- " .. detail) or ""))
  end
end

local function loadLiveSensors(source)
  package.loaded["rfsuite.lib.live_sensors"] = nil
  if source then
    return assert(load(source, "@live_sensors.lua", "t"))()
  end
  return assert(loadfile("lib/live_sensors.lua"))()
end

-- The harness roots io.open and loadfile at src/rfsuite, so the path is relative to it.
local SOURCE = readFile("lib/live_sensors.lua")

local function widgetWith(config, fuelPercent)
  return {connected = true, mspTransport = "sport", batteryConfig = config, fuelPercent = fuelPercent}
end

local function runChecks(live)
  H.sensorValue = 50
  local value = live.read(widgetWith({consumptionWarningPercentage = 30}), "smartfuel")
  check("a level of 50 % with a reserve of 30 % reads as 29 %", value == 29, tostring(value))

  value = live.read(widgetWith({consumptionWarningPercentage = 30}), "fuel")
  check("the 'fuel' name reads the same", value == 29, tostring(value))

  value = live.read(widgetWith({consumptionWarningPercentage = 30}, 86), "smartfuel")
  check("the suite's own level is answered as before", value == 86, tostring(value))

  value = live.read(widgetWith(nil), "smartfuel")
  check("without battery settings the level is answered as sent", value == 50, tostring(value))

  value = live.read(widgetWith({consumptionWarningPercentage = 0}), "smartfuel")
  check("a reserve of 0 leaves the level as sent", value == 50, tostring(value))

  H.sensorValue = nil
  value = live.read(widgetWith({consumptionWarningPercentage = 30}), "smartfuel")
  check("no level from the flight controller is still no value", value == nil, tostring(value))
  H.sensorValue = 50
end

H.print("Live sensors, fuel level with the reserve (#3078)")
local live = loadLiveSensors(nil)
runChecks(live)

-- Check 7: only the suite's own Smart Fuel sensor resolves (the flight controller's 0x0600 is absent).
local realGetSource = system.getSource
system.getSource = function(candidate)
  if candidate.appId == 0x5FE1 then return H.newSource() end
  return nil
end
H.sensorValue = 29
local ownOnly = loadLiveSensors(nil)
local ownValue = ownOnly.read(widgetWith({consumptionWarningPercentage = 30}), "smartfuel")
check("the suite's own Smart Fuel sensor (already reserved) is not reduced again", ownValue == 29, tostring(ownValue))
system.getSource = realGetSource
H.sensorValue = 50

if SELF_TEST then
  H.print()
  H.print("--self-test: the reserve out of the fallback; check 1 must go red")
  local mutant, n = SOURCE:gsub("if warning then return reserveModule%(%)%.applyPercent%(fc, warning%), \"%%\" end",
    "if warning then return fc, \"%%\" end", 1)
  check("self-test: the reserve splice applies", n == 1, "applied " .. n)
  local before = failures
  local mutantLive = loadLiveSensors(mutant)
  runChecks(mutantLive)
  local red = failures - before
  failures = before
  check("self-test: the reserve checks go red without the reserve", red > 0, "failed " .. red)
end

H.print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
