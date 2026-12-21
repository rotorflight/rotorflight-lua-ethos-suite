-- Behaviour check for issue #2843: with the flight controller's SmartFuel mode off, a voltage or
-- charge drop rate of 0 stopped the radio's own fuel estimate from falling.
--
-- Run it from the repository root:
--     lua5.4 bin/smartfuel_zero_rate/verify_smartfuel_zero_rate.lua
--
-- What it drives, and why:
--   * The real src/rfsuite/lib/smartfuel_calc.lua and lib/smartfuel_reserve.lua on a controllable
--     clock, at the session's 0.5 s cadence. The pack and the ramp are those of the issue: 6S,
--     3.30 V min, 4.10 V full, 1000 mAh, 30 % reserve; 24.60 V settled and disarmed, then armed,
--     24.60 V to 22.80 V in 120 s, held 20 s.
--   * The flight controller sets no limit at a rate of 0 (slewDownLimit() in the firmware's
--     maths.h limits only if rate > 0), so a rate of 0 must let the estimate follow the voltage
--     at least as far as the default rates do.
--
-- Pinned:
--   * voltage rate 0, armed or not, and charge rate 0 armed: the estimate falls, and ends no
--     higher than with the default rates;
--   * charge rate 0 with consumption rising to 200 mAh: the voltage half still counts, so the
--     estimate ends below the consumption estimate alone;
--   * the default rates still limit the fall (the estimate at 22.80 V is above the one with no
--     limit), and a call with no time elapsed does not let the value drop.
--
-- Can-fail: against master (the rate multiplied by dt and passed as maxDrop, 0 holding the value)
-- five checks fail: with a rate of 0 the estimate stays at 100 % (71 % on consumption alone).

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")
local SUITE_PREFIX = SUITE .. "/"
local CALC_PATH = SUITE .. "/lib/smartfuel_calc.lua"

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

local clock = {t = 0}
os.clock = function() return clock.t end

local realLoadfile = loadfile
package.loaded["rfsuite.lib.require"] = function(name)
  if name == "lib/debug_log.lua" then
    return {print = function() end, format = function() end, msp = function() end, enabled = function() return false end}
  end
  return assert(realLoadfile(SUITE_PREFIX .. name))()
end

local SmartFuel = assert(realLoadfile(CALC_PATH))()

-- One run of the issue's ramp. Returns the fuel at the first sample reading 22.80 V and at the end.
local function run(voltageRate, chargeRate, armed, consumptionTo)
  clock.t = 0
  local est = SmartFuel.new()
  local function step(voltage, isArmed, consumption)
    clock.t = clock.t + 0.5
    return est:update({
      voltage = voltage, cellCount = 6, packCapacity = 1000, minV = 3.3, fullV = 4.1,
      warningPercent = 30, isArmed = isArmed, consumption = consumption,
      voltageFallPerSecond = voltageRate, chargeDropPerSecond = chargeRate,
    })
  end
  local start
  for _ = 1, 20 do
    start = step(24.60, false, consumptionTo and 0 or nil) or start
  end
  local atLow, last
  local steps = 240
  for i = 1, steps do
    local v = 24.60 - (24.60 - 22.80) * i / steps
    local used = consumptionTo and consumptionTo * i / steps or nil
    last = step(v, armed, used) or last
  end
  atLow = last
  for _ = 1, 40 do
    last = step(22.80, armed, consumptionTo) or last
  end
  return start, atLow, last
end

local function fmt(a, b, c) return string.format("start %s, at 22.80 V %s, end %s", tostring(a), tostring(b), tostring(c)) end

print("SmartFuel: a drop rate of 0 sets no limit, as on the flight controller (#2843)")

local dStart, dLow, dEnd = run(0.01, 0.005, true)
check("the default rates: the estimate starts full and falls", dStart == 100 and dEnd < dStart, fmt(dStart, dLow, dEnd))

local s, l, e = run(0, 0.005, true)
check("voltage rate 0, armed: the estimate falls, at least as far as with the defaults",
  e < s and e <= dEnd, fmt(s, l, e))

s, l, e = run(0, 0.005, false)
check("voltage rate 0, disarmed: the estimate falls", e < s and e <= dEnd, fmt(s, l, e))

s, l, e = run(0.01, 0, true)
check("charge rate 0, armed: the estimate falls, at least as far as with the defaults",
  e < s and e <= dEnd, fmt(s, l, e))

-- With 200 mAh of 1000 used, consumption alone leaves 0.80 before the reserve: 71 %.
s, l, e = run(0.01, 0, true, 200)
check("charge rate 0 with 200 mAh used: the voltage half still counts, below consumption alone (71 %)",
  e < 71, fmt(s, l, e))

local nStart, nLow = run(0, 0, true)
check("the default rates still limit the fall: at 22.80 V higher than with no limit",
  dLow > nLow, string.format("defaults %s, no limit %s", tostring(dLow), tostring(nLow)))

do
  clock.t = 0
  local est = SmartFuel.new()
  local inputs = {
    voltage = 24.60, cellCount = 6, packCapacity = 1000, minV = 3.3, fullV = 4.1,
    warningPercent = 30, isArmed = true, voltageFallPerSecond = 0.01, chargeDropPerSecond = 0.005,
  }
  local before
  for _ = 1, 20 do clock.t = clock.t + 0.5; before = est:update(inputs) or before end
  inputs.voltage = 22.80
  local after = est:update(inputs) -- the clock has not moved
  check("a call with no time elapsed does not let the estimate drop", after == before,
    string.format("before %s, after %s", tostring(before), tostring(after)))
end

print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
