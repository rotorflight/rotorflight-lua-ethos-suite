-- Behaviour check for lib/flight_stats.lua (#2344): the session's flight phase and the
-- flight extremes, which the dashboard used to keep in the widget.
--
-- Run it:
--     lua5.4 bin/flight_stats/verify_flight_stats.lua
--
-- The module is fed a session-shaped table tick by tick (connected, isArmed, mcuId,
-- governorState, throttlePercent and the recorded values) and the phase, the extremes
-- and the headspeed variance are checked. The reset rules (reconnect, a different
-- craft, a new flight) are the ones dashboard.lua's update() applied before #2344.
-- There is no radio channel here (CATEGORY_CHANNEL is nil), so flight is read from the
-- governor state or the telemetry throttle.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. detail .. ")") or ""))
end

CATEGORY_CHANNEL = nil

-- The sensor reader the session passes: the same values the dashboard shows. No
-- transport is set here, so it reads the session fields and never a live source.
local READ = assert(loadfile(ROOT .. "/src/rfsuite/lib/live_sensors.lua"))().read

-- A fresh copy of the module, so each section starts from clean state.
local function newFlightStats()
  package.loaded["rfsuite.lib.flight_stats"] = nil
  return assert(loadfile(ROOT .. "/src/rfsuite/lib/flight_stats.lua"))().new()
end

-- One tick with a session-shaped table. `values` adds recorded values or overrides.
-- Every tick is 0.5 s, the cadence of the powered gate, so four ticks are its 2 s.
local clock = 0
local function tick(fs, connected, armed, values, mcu)
  local s = {connected = connected, isArmed = armed, mcuId = mcu or "craft-A",
    governorState = nil, throttlePercent = 0}
  for k, v in pairs(values or {}) do s[k] = v end
  clock = clock + 0.5
  return fs:update(s, READ, clock)
end

local function sample(rpm, current, extra)
  local v = {voltage = 22.2, consumption = 100, current = current, rpm = rpm,
    linkQuality = 90, tempEsc = 40, tempMcu = 30, becVoltage = 6.0, fuelPercent = 80}
  for k, x in pairs(extra or {}) do v[k] = x end
  return v
end

print("a flight, a link loss, a reconnect")
do
  local fs = newFlightStats()
  check("disarmed with the link up is preflight", tick(fs, true, false) == "preflight")
  check("armed on the ground is armed", tick(fs, true, true) == "armed")
  check("throttle above 35 is inflight",
    tick(fs, true, true, sample(2000, 30, {throttlePercent = 60})) == "inflight")
  check("the in-flight values are recorded, the rpm minimum waits for the powered gate",
    fs.stats.maxRpm == 2000 and fs.stats.minRpm == nil and fs.stats.minVoltage == 22.2)
  check("armed with the throttle low after flight holds inflight",
    tick(fs, true, true, sample(1900, 10)) == "inflight")
  check("the values taken while holding are recorded", fs.stats.rpm.count == 2 and fs.stats.maxRpm == 2000)
  check("disarming after flight is postflight", tick(fs, true, false) == "postflight")
  check("values in postflight are not recorded",
    tick(fs, true, false, sample(500, 5)) == "postflight" and fs.stats.rpm.count == 2)
  check("link loss after flight is offline", tick(fs, false, false) == "offline")
  check("offline keeps the extremes", fs.stats.maxRpm == 2000)
  check("reconnect closes the flight: preflight", tick(fs, true, false) == "preflight")
  check("reconnect clears the extremes", fs.stats.maxRpm == nil)
end

print("a new flight and a different craft")
do
  local fs = newFlightStats()
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60}))
  tick(fs, true, false)
  tick(fs, true, true)
  check("a second flight starts from its own extremes",
    tick(fs, true, true, sample(2400, 40, {throttlePercent = 60})) == "inflight"
    and fs.stats.maxRpm == 2400 and fs.stats.rpm.count == 1)
  tick(fs, false, false)
  check("a different craft drops the phase", tick(fs, true, false, nil, "craft-B") == "preflight")
  check("a different craft drops the extremes", fs.stats.maxRpm == nil)
  check("a different craft drops the headspeed variance", fs.headspeedVariancePct == nil)
end

print("what counts as flight")
do
  local g = newFlightStats()
  tick(g, true, true)
  check("governor state 4 is in flight with the throttle low", tick(g, true, true, {governorState = 4}) == "inflight")
  local g2 = newFlightStats()
  tick(g2, true, true)
  check("governor state 2 is not in flight", tick(g2, true, true, {governorState = 2}) == "armed")
  local d = newFlightStats()
  tick(d, true, false)
  check("a disconnect without a flight is preflight, not offline", tick(d, false, false) == "preflight")
end

print("recorded values")
do
  local r = newFlightStats()
  tick(r, true, true)
  for _, rpm in ipairs({1000, 1200, 1400}) do
    tick(r, true, true, sample(rpm, rpm / 100, {governorState = 4}))
  end
  check("rpm average of 1000, 1200, 1400 is 1200", r.stats.rpm.avg == 1200)
  check("rpm max, and no rpm minimum before 2 s under power", r.stats.maxRpm == 1400 and r.stats.minRpm == nil)
  check("current has three samples", r.stats.current.count == 3)
  check("headspeed variance is 17 percent for 1400 against the average 1200", r.headspeedVariancePct == 17)
  check("watts is voltage times current", r.stats.maxWatts == 22.2 * 14)
  check("every recorded value has min, max and an average entry",
    r.stats.minFuelPercent == 80 and r.stats.maxBecVoltage == 6.0 and r.stats.temp_esc.avg == 40
    and r.stats.link.count == 3 and r.stats.minConsumption == 100)
  check("rpm has one sample per tick: the headspeed alias is not counted twice",
    r.stats.rpm.count == 3)

  local c = newFlightStats()
  tick(c, true, true)
  tick(c, true, true, sample(1500, 10, {governorState = 4, batteryConfig = {cellCount = 6}}))
  check("cell voltage is the pack voltage over the cell count (22.2 V, 6 cells)",
    c.stats.minCellVoltage ~= nil and math.abs(c.stats.minCellVoltage - 3.7) < 1e-9)
  check("no cell count, no cell voltage", r.stats.minCellVoltage == nil)

  -- Auto-detect (batteryConfig.cellCount 0) takes the cell count the radio reads from Cel#
  -- (session.telemetryCellCount), as EdgeTX does; a configured count is taken before it.
  local auto = newFlightStats()
  tick(auto, true, true)
  tick(auto, true, true, sample(1500, 10, {governorState = 4, batteryConfig = {cellCount = 0}, telemetryCellCount = 6}))
  check("auto-detect uses the Cel# count (22.2 V over 6 cells)",
    auto.stats.minCellVoltage ~= nil and math.abs(auto.stats.minCellVoltage - 3.7) < 1e-9,
    tostring(auto.stats.minCellVoltage))
  local configured = newFlightStats()
  tick(configured, true, true)
  tick(configured, true, true, sample(1500, 10, {governorState = 4, batteryConfig = {cellCount = 4}, telemetryCellCount = 6}))
  check("a configured count is taken before Cel# (22.2 V over 4 cells)",
    configured.stats.minCellVoltage ~= nil and math.abs(configured.stats.minCellVoltage - 5.55) < 1e-9,
    tostring(configured.stats.minCellVoltage))
  local unknown = newFlightStats()
  tick(unknown, true, true)
  tick(unknown, true, true, sample(1500, 10, {governorState = 4, batteryConfig = {cellCount = 0}}))
  check("auto-detect without Cel# has no cell voltage", unknown.stats.minCellVoltage == nil)

  local before = r.stats.rpm.count
  tick(r, true, true, {governorState = 4, rpm = nil})
  check("a missing value is skipped, not recorded as zero", r.stats.rpm.count == before)

  r:reset()
  check("reset flight clears the phase and the extremes",
    r.phase == "preflight" and r.stats.maxRpm == nil and r.headspeedVariancePct == nil)
end


print("powered gate for the rpm and current minima")
do
  -- With a governor: spool-up readings never make the minimum.
  local g = newFlightStats()
  tick(g, true, true)
  -- Spool-up (governor 2) with the throttle up: in flight, but not under power yet.
  tick(g, true, true, sample(300, 0, {governorState = 2, throttlePercent = 60}))
  tick(g, true, true, sample(600, 0, {governorState = 2, throttlePercent = 60}))
  for _ = 1, 3 do tick(g, true, true, sample(1500, 20, {governorState = 4})) end
  check("ACTIVE for less than 2 s: no minimum yet", g.stats.minRpm == nil and g.stats.minCurrent == nil)
  tick(g, true, true, sample(1500, 20, {governorState = 4}))
  check("ACTIVE for 2 s: no minimum yet, the reading is offered once the gate has held 2 s more",
    g.stats.minRpm == nil and g.stats.minCurrent == nil)
  for _ = 1, 4 do tick(g, true, true, sample(1500, 20, {governorState = 4})) end
  check("ACTIVE for 4 s: the minimum is the flight's, not the spool-up's",
    g.stats.minRpm == 1500 and g.stats.minCurrent == 20, "minRpm=" .. tostring(g.stats.minRpm))
  check("the entry minimum the dashboard reads is gated the same way",
    g.stats.rpm.min == 1500 and g.stats.current.min == 20)
  check("the maximum keeps the whole flight phase", g.stats.maxRpm == 1500 and g.stats.rpm.count == 10)
  for _ = 1, 5 do tick(g, true, true, sample(1400, 25, {governorState = 4})) end
  check("a lower reading under power lowers the minimum", g.stats.minRpm == 1400 and g.stats.minCurrent == 20)
  tick(g, true, true, sample(800, 2, {governorState = 5}))
  check("throttle hold closes the gate: 800 rpm is not a minimum", g.stats.minRpm == 1400 and g.stats.minCurrent == 20)
  check("other minima are not gated", g.stats.minVoltage == 22.2)

  -- A zero rpm reading is not a headspeed.
  local z = newFlightStats()
  tick(z, true, true)
  -- Bypass (governor 9) is flight by the throttle, not by the governor state.
  for _ = 1, 4 do tick(z, true, true, sample(1500, 10, {governorState = 9, throttlePercent = 60})) end
  tick(z, true, true, sample(0, 10, {governorState = 9, throttlePercent = 60}))
  for _ = 1, 4 do tick(z, true, true, sample(1500, 10, {governorState = 9, throttlePercent = 60})) end
  check("BYPASS counts as powered, and 0 rpm is never the minimum", z.stats.minRpm == 1500)

  -- Without a governor state: driven for 4 s, and a reading is offered 2 s later, only if it
  -- was itself under the gate when taken.
  local f = newFlightStats()
  tick(f, true, true)
  for _ = 1, 11 do tick(f, true, true, sample(1500, 10, {throttlePercent = 60})) end
  check("no governor: eleven driven ticks, no minimum yet", f.stats.minRpm == nil)
  tick(f, true, true, sample(1500, 10, {throttlePercent = 60}))
  check("no governor: driven 4 s plus 2 s, the minimum is taken", f.stats.minRpm == 1500)
  for _ = 1, 3 do tick(f, true, true, sample(600, 10, {throttlePercent = 60})) end
  tick(f, true, true, sample(600, 0, {throttlePercent = 0}))
  check("no governor: the head slowing at the end of a driven stretch never counts", f.stats.minRpm == 1500)

  -- Without a governor state, a spool-up ramp under throttle is not under power yet: its
  -- readings below the steady head never set the minimum or the profile band.
  local r = newFlightStats()
  tick(r, true, true)
  local ramp = {900, 1000, 1100, 1200, 1300, 1400}
  for _ = 1, 9 do ramp[#ramp + 1] = 1500 end
  for _, rpm in ipairs(ramp) do tick(r, true, true, sample(rpm, 10, {throttlePercent = 60, pidProfile = 1})) end
  check("no governor: the spool-up ramp sets neither the minimum nor the profile 1 band",
    r.stats.minRpm == 1500 and r.bands.minRpmP1 == 1500 and r.bands.maxRpmP1 == 1500,
    string.format("minRpm=%s minP1=%s maxP1=%s", tostring(r.stats.minRpm),
      tostring(r.bands.minRpmP1), tostring(r.bands.maxRpmP1)))

  -- The same for the current: the ramp's readings before the first offered one never set its minimum.
  local c = newFlightStats()
  tick(c, true, true)
  local amps = {2, 4, 6, 8, 10, 12, 14, 16}
  for _ = 1, 10 do amps[#amps + 1] = 20 end
  for _, a in ipairs(amps) do tick(c, true, true, sample(1500, a, {throttlePercent = 60})) end
  check("no governor: the current ramp of a spool-up does not set the current minimum",
    c.stats.minCurrent == 16 and c.stats.current.min == 16,
    string.format("minCurrent=%s", tostring(c.stats.minCurrent)))

  -- A new flight closes the gate again.
  tick(g, true, false)
  tick(g, true, true)
  tick(g, true, true, sample(1300, 5, {governorState = 4}))
  check("a new flight starts with the gate closed", g.stats.minRpm == nil and g.stats.maxRpm == 1300)
end

-- #2913: the throttle is cut, and the governor state still says ACTIVE for n more ticks (the
-- state reaches the radio late). The current and headspeed of those ticks fall under the cut;
-- they must not be booked as the flight's minima. A reading is offered only when the gate still
-- finds the rotor under power four samples (2 s) later, so a state that arrives within 2 s of the
-- cut keeps them out.
print("a throttle cut with a late governor state")
for n = 1, 4 do
  local late = newFlightStats()
  for _ = 1, 8 do tick(late, true, true, sample(1500, 20, {governorState = 4, throttlePercent = 60})) end
  for _ = 1, n do tick(late, true, true, sample(900, 2, {governorState = 4, throttlePercent = 10})) end
  for _ = 1, 8 do tick(late, true, true, sample(900, 2, {governorState = 5, throttlePercent = 10})) end
  check(string.format("state %d tick(s) late: the minimum current is the powered 20 A, not the cut's 2 A", n),
    late.stats.minCurrent == 20, "minCurrent=" .. tostring(late.stats.minCurrent))
  check(string.format("state %d tick(s) late: the minimum headspeed is the powered 1500 rpm, not the cut's 900", n),
    late.stats.minRpm == 1500, "minRpm=" .. tostring(late.stats.minRpm))
end

print("layouts")
do
  package.loaded["rfsuite.lib.flight_stats"] = nil
  local m = assert(loadfile(ROOT .. "/src/rfsuite/lib/flight_stats.lua"))()
  check("armed draws preflight, offline draws postflight",
    m.layoutPhase("armed") == "preflight" and m.layoutPhase("offline") == "postflight"
    and m.layoutPhase("inflight") == "inflight")
end

-- Issue #2663: the post-flight tiles show the voltage and cell count taken when the
-- flight ended. The live values after landing belong to the next pack.
print("the voltage and cell count at landing")
do
  local fs = newFlightStats()
  tick(fs, true, false)
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60, voltage = 22.2}))
  check("nothing has landed while the flight is on", fs.stats.landing == nil)
  check("disarming after flight is postflight",
    tick(fs, true, false, {voltage = 21.0, batteryConfig = {cellCount = 6}}) == "postflight")
  check("the landing keeps the voltage and cell count taken at the disarm",
    fs.stats.landing ~= nil and fs.stats.landing.voltage == 21.0 and fs.stats.landing.cells == 6,
    fs.stats.landing and (tostring(fs.stats.landing.voltage) .. "/" .. tostring(fs.stats.landing.cells)) or "nil")
  tick(fs, true, false, {voltage = 24.6, batteryConfig = {cellCount = 4}})
  check("the next pack, plugged in after landing, does not change the landing",
    fs.stats.landing.voltage == 21.0 and fs.stats.landing.cells == 6)
  tick(fs, false, false)
  check("offline keeps the landing", fs.stats.landing ~= nil and fs.stats.landing.voltage == 21.0)
  tick(fs, true, false)
  check("reconnect closes the flight and clears the landing", fs.stats.landing == nil)
end

print("the landing takes the cell count from Cel# on auto-detect")
do
  local fs = newFlightStats()
  tick(fs, true, false)
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60, voltage = 22.2}))
  tick(fs, true, false, {voltage = 21.0, batteryConfig = {cellCount = 0}, telemetryCellCount = 6})
  check("auto-detect with Cel# = 6 gives the landing 6 cells",
    fs.stats.landing ~= nil and fs.stats.landing.cells == 6,
    fs.stats.landing and tostring(fs.stats.landing.cells) or "nil")
end

print("the landing has no cell count when auto-detect has no Cel#")
do
  local fs = newFlightStats()
  tick(fs, true, false)
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60, voltage = 22.2}))
  tick(fs, true, false, {voltage = 21.0, batteryConfig = {cellCount = 0}})
  check("the landing is set, its cell count is unknown",
    fs.stats.landing ~= nil and fs.stats.landing.voltage == 21.0 and fs.stats.landing.cells == nil)
end

print("the landing is dropped when the next flight starts")
do
  local fs = newFlightStats()
  tick(fs, true, false)
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60, voltage = 22.2}))
  tick(fs, true, false, {voltage = 21.0, batteryConfig = {cellCount = 6}})
  check("the landing is set after the flight", fs.stats.landing ~= nil)
  tick(fs, true, true)
  check("arming again on the ground keeps the landing for the post-flight tiles",
    fs.stats.landing ~= nil)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60, voltage = 22.0}))
  check("the next flight clears the landing", fs.stats.landing == nil)
end

-- A link that has not yet confirmed the owner's UID may be another flight controller (#2345): its
-- samples are not counted in the flight's extremes until the UID matches.
print("samples of a link whose UID is not confirmed are not counted")
do
  local fs = newFlightStats()
  tick(fs, true, false)
  tick(fs, true, true)
  tick(fs, true, true, {throttlePercent = 60, tempEsc = 40})
  local mode = tick(fs, true, true, {throttlePercent = 60, tempEsc = 90, flightLinkUnconfirmed = true})
  check("the flight stays in flight while the UID is unconfirmed", mode == "inflight", tostring(mode))
  check("an unconfirmed sample is not in the flight's maximum",
    fs.stats.maxTempEsc == 40, tostring(fs.stats.maxTempEsc))
  tick(fs, true, true, {throttlePercent = 60, tempEsc = 70, flightLinkUnconfirmed = false})
  check("once the UID matches, samples count again", fs.stats.maxTempEsc == 70, tostring(fs.stats.maxTempEsc))
end

-- Issue #2372: the headspeed band of each PID profile (maxRpmP1..3, minRpmP1..3). Both ends
-- are gated on the powered state; profiles 4 to 6 feed the overall extremes only; without a
-- governor state a reading is booked to the profile it was taken on, four samples later.
print("headspeed band per PID profile")
do
  local g = newFlightStats()
  tick(g, true, true)
  for _ = 1, 3 do tick(g, true, true, sample(1500, 20, {governorState = 4, pidProfile = 1})) end
  check("not under power yet: no band on profile 1",
    g.bands.maxRpmP1 == nil and g.bands.minRpmP1 == nil)
  tick(g, true, true, sample(1500, 20, {governorState = 4, pidProfile = 1}))
  check("under power: the band maximum starts at the reading, its minimum waits two seconds",
    g.bands.maxRpmP1 == 1500 and g.bands.minRpmP1 == nil)
  for _ = 1, 4 do tick(g, true, true, sample(1500, 20, {governorState = 4, pidProfile = 1})) end
  check("under power for 2 s more: the profile 1 minimum is booked too",
    g.bands.maxRpmP1 == 1500 and g.bands.minRpmP1 == 1500)
  tick(g, true, true, sample(1600, 20, {governorState = 4, pidProfile = 1}))
  for _ = 1, 4 do tick(g, true, true, sample(1600, 20, {governorState = 4, pidProfile = 1})) end
  check("the profile 1 maximum rises, its minimum stays",
    g.bands.maxRpmP1 == 1600 and g.bands.minRpmP1 == 1500)

  tick(g, true, true, sample(300, 0, {governorState = 2, pidProfile = 3}))
  check("spool-up on profile 3 makes no band, neither end",
    g.bands.maxRpmP3 == nil and g.bands.minRpmP3 == nil and g.stats.maxRpm == 1600)
  for _ = 1, 8 do tick(g, true, true, sample(1700, 20, {governorState = 4, pidProfile = 1})) end
  check("back under power: profile 1 takes its maximum from the reading",
    g.bands.maxRpmP1 == 1700 and g.bands.minRpmP1 == 1500)

  tick(g, true, true, sample(2400, 20, {governorState = 4, pidProfile = 4}))
  check("profile 4 feeds the overall maximum only",
    g.stats.maxRpm == 2400 and g.bands.maxRpmP4 == nil and g.bands.minRpmP4 == nil)

  for _ = 1, 5 do tick(g, true, true, sample(1000, 20, {governorState = 4, pidProfile = 2})) end
  check("profile 2 has its own band, profile 1 keeps its own",
    g.bands.maxRpmP2 == 1000 and g.bands.minRpmP2 == 1000
    and g.bands.maxRpmP1 == 1700 and g.bands.minRpmP1 == 1500)
  check("the overall minimum is still the lowest powered reading",
    g.stats.minRpm == 1000)
  tick(g, true, false)
  tick(g, true, true)
  tick(g, true, true, sample(1300, 5, {governorState = 4, pidProfile = 1}))
  check("a new flight clears the profile bands",
    g.bands.maxRpmP1 == nil and g.bands.minRpmP1 == nil and g.bands.maxRpmP2 == nil)

  local n = newFlightStats()
  tick(n, true, true)
  for _ = 1, 8 do tick(n, true, true, sample(1500, 10, {throttlePercent = 60, pidProfile = 1})) end
  for _ = 1, 8 do tick(n, true, true, sample(1000, 10, {throttlePercent = 60, pidProfile = 2})) end
  check("no governor: profile 1 band is the 1500 flown on profile 1",
    n.bands.maxRpmP1 == 1500 and n.bands.minRpmP1 == 1500)
  check("no governor: the 1500 read before the switch is not booked to profile 2",
    n.bands.maxRpmP2 == 1000 and n.bands.minRpmP2 == 1000)

  local f = newFlightStats()
  tick(f, true, true)
  for _ = 1, 12 do tick(f, true, true, sample(1500, 10, {throttlePercent = 60})) end
  check("no profile reported: no band, the overall minimum is still taken",
    f.bands.maxRpmP1 == nil and f.stats.minRpm == 1500)
end

-- Issue #2372 and the RAM budget: the profile path adds no allocation per tick. The
-- collector is stopped, so the heap growth is every byte the ticks allocate.
print("no allocation per tick")
do
  local m = newFlightStats()
  local s = {connected = true, isArmed = true, mcuId = "craft-A", governorState = 4,
    throttlePercent = 60, voltage = 22.2, rpm = 1500, current = 20, pidProfile = 1}
  local function step(i)
    s.rpm = 1400 + (i % 9) * 20
    s.pidProfile = 1 + (i // 50) % 3
    clock = clock + 0.5
    m:update(s, READ, clock)
  end
  for i = 1, 200 do step(i) end
  collectgarbage("stop")
  local before = collectgarbage("count")
  for i = 201, 2200 do step(i) end
  local grown = collectgarbage("count") - before
  collectgarbage("restart")
  check("2000 flight ticks with profile switches allocate nothing",
    grown < 0.5, string.format("%.2f KB", grown))
  check("the bands were kept during those ticks",
    m.bands.maxRpmP1 ~= nil and m.bands.maxRpmP2 ~= nil and m.bands.maxRpmP3 ~= nil)
end

print("the flight log's claim on the record (#2345)")
do
  local fs = newFlightStats()
  tick(fs, true, false)
  check("a preflight record does not hold a flight", fs:holdsFlight() == false)
  tick(fs, true, true)
  check("arming does not hold a flight", fs:holdsFlight() == false)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60}))
  check("a flight that flew holds its flight", fs:holdsFlight() == true)
  tick(fs, true, false)
  check("disarming keeps the flight", fs:holdsFlight() == true)
  tick(fs, true, true)
  check("re-arming claims no flight", fs:holdsFlight() == false)
  tick(fs, true, false)
  check("a short arm-and-disarm after a flight holds no flight", fs:holdsFlight() == false)
end

print("a held flight keeps its record across a reconnect")
do
  local fs = newFlightStats()
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60}))
  check("the flight is recorded before the drop", fs.stats.maxRpm == 2000)
  check("the link loss is offline", tick(fs, false, true) == "offline")
  check("the reconnect of a held flight stays inflight",
    tick(fs, true, true, {flightHeld = true}) == "inflight")
  check("and keeps the extremes from before the drop", fs.stats.maxRpm == 2000 and fs:holdsFlight())
end

print("a reconnect that is not a held flight starts clean")
do
  local fs = newFlightStats()
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60}))
  tick(fs, false, true)
  tick(fs, true, true, {flightHeld = false})
  check("without the hold the extremes are cleared", fs.stats.maxRpm == nil and not fs:holdsFlight())
end

print("a held flight that reconnects armed keeps its record when the arm state is unknown offline")
do
  -- The session reports isArmed as nil while the link is down, so the offline tick sees
  -- armed=false and the reconnect looks like a new arming unless the hold is honoured.
  local fs = newFlightStats()
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60}))
  check("the link loss with the arm state unknown is offline", tick(fs, false, nil) == "offline")
  check("the armed reconnect of a held flight stays inflight",
    tick(fs, true, true, {flightHeld = true}) == "inflight")
  check("and keeps the extremes from before the drop", fs.stats.maxRpm == 2000 and fs:holdsFlight())
  check("the next flying tick keeps them too",
    tick(fs, true, true, sample(1800, 30, {throttlePercent = 60})) == "inflight"
    and fs.stats.maxRpm == 2000)
end

print("a new arming after a held flight's reconnect has ended starts clean")
do
  local fs = newFlightStats()
  tick(fs, true, true)
  tick(fs, true, true, sample(2000, 30, {throttlePercent = 60}))
  tick(fs, false, nil)
  check("a reconnect armed without the hold is a new arming",
    tick(fs, true, true, {flightHeld = false}) == "armed")
  check("and clears the extremes", fs.stats.maxRpm == nil and not fs:holdsFlight())
end

print("the gate after a powered flight, a peak under power and a missing reading (#2913)")
do
  local fs = newFlightStats()
  tick(fs, true, true, {})
  for _ = 1, 8 do tick(fs, true, true, sample(1500, 10, {governorState = 4, pidProfile = 1})) end
  tick(fs, true, false, {})
  tick(fs, true, true, {})
  for _ = 1, 8 do tick(fs, true, true, sample(2200, 30, {governorState = 4, pidProfile = 1})) end
  check("a new flight books its own minima, not the last readings of the flight before",
    fs.stats.minRpm == 2200 and fs.stats.minCurrent == 30,
    "minRpm=" .. tostring(fs.stats.minRpm) .. " minCurrent=" .. tostring(fs.stats.minCurrent))
end
do
  local fs = newFlightStats()
  tick(fs, true, true, {})
  for _ = 1, 8 do tick(fs, true, true, sample(1500, 10, {governorState = 4, pidProfile = 1})) end
  tick(fs, true, true, sample(2500, 12, {governorState = 4, pidProfile = 1}))
  for _ = 1, 5 do tick(fs, true, true, sample(900, 2, {governorState = 2, pidProfile = 1})) end
  check("a peak under power keeps the band maximum when the cut follows at once",
    fs.bands.maxRpmP1 == 2500, "maxRpmP1=" .. tostring(fs.bands.maxRpmP1))
  check("the cut readings still do not set the minima",
    fs.stats.minRpm == 1500 and fs.stats.minCurrent == 10,
    "minRpm=" .. tostring(fs.stats.minRpm) .. " minCurrent=" .. tostring(fs.stats.minCurrent))
end
do
  local fs = newFlightStats()
  tick(fs, true, true, {})
  for i = 1, 8 do
    local current = 5
    if i == 5 then current = nil end
    tick(fs, true, true, sample(1500, current, {governorState = 4, pidProfile = 1}))
  end
  check("a missing current reading still moves the history on: the minimum is booked by the 8th tick",
    fs.stats.minCurrent == 5, "minCurrent=" .. tostring(fs.stats.minCurrent))
end

print(string.rep("-", 60))
print(string.format("checks: %d   failures: %d", checks, failures))
if failures > 0 then
  print("")
  print("FAILED")
  os.exit(1)
end
print("ALL CHECKS PASSED")
