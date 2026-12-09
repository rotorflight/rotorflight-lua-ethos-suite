-- Behaviour check for issue #2840: unplugging the flight pack announced Low voltage and
-- Battery empty for as long as the ESC capacitors took to fall below 1 V, and Main power
-- lost only after that.
--
-- Run it:
--     lua5.4 bin/main_power_unplug/verify_main_power_unplug.lua
--
-- What it drives:
--   * lib/main_power.lua on its own: the per-cell threshold and its latch, and the unplug
--     pattern (the pack falls while the current reads idle) with the cases that must not
--     look like it -- a pack at rest, a spool-up sag, a model whose current reads 0 always.
--   * The real tasks/audio_events.lua fed from lib/main_power.lua the way tasks/session.lua
--     feeds it (one evaluation per telemetry tick, the result published as
--     mainPowerLost/mainPowerFalling), over a recorded-shape discharge: a 6S pack at rest,
--     then unplugged, the voltage decaying exponentially with the capacitors, quantised to
--     0.1 V like the telemetry. The pilot must hear Main power lost first and no battery
--     warning at all while the pack is gone.
--   * tasks/session.lua: that it evaluates on every telemetry tick with the cell count, the
--     current, the clock and the arm state, publishes the second flag and clears the latch
--     with the connection. Read from the source, because the session task needs the whole
--     radio around it to run.
--
-- A check that cannot fail proves nothing: the last section strips the new detection from
-- a copy of the library and the hold-back from a copy of the audio task, and requires the
-- discharge to go red with each.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")
local LIB_PATH = SUITE .. "/lib/main_power.lua"
local AUDIO_PATH = SUITE .. "/tasks/audio_events.lua"
local SESSION_PATH = SUITE .. "/tasks/session.lua"

local checks, failures = 0, 0
local out = print

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    out(string.format("  ok    %s", label))
  else
    failures = failures + 1
    out(string.format("  FAIL  %s", label))
    if detail then out("        " .. tostring(detail)) end
  end
end

-- CRLF to LF: the repository is worked on with core.autocrlf=true, and the source pins
-- below must not pass or fail with the checkout settings of whoever runs this.
local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local content = f:read("*a")
  f:close()
  return (content:gsub("\r\n", "\n"))
end

local function loadLib(source)
  return assert(load(source or readFile(LIB_PATH), "@" .. LIB_PATH))()
end

local mp = loadLib()

-- Telemetry resolution.
local function q(v) return math.floor(v * 10 + 0.5) / 10 end

-- ---------------------------------------------------------------------------
out("per-cell threshold")
-- ---------------------------------------------------------------------------

check("no cell count: the 1.0 V threshold", mp.threshold(nil) == 1.0)
check("zero cells: the 1.0 V threshold", mp.threshold(0) == 1.0)
check("6S: 12.0 V", mp.threshold(6) == 12.0)
check("1S: 2.0 V", mp.threshold(1) == 2.0)

do
  local latch = mp.newLatch()
  mp.evaluate(22.2, 5.0, latch, 6)
  check("6S at 12.5 V is not lost", (mp.evaluate(12.5, 5.0, latch, 6)) == false)
  check("6S at 12.0 V is lost (no clock, no current: the per-cell test alone)",
    (mp.evaluate(12.0, 5.0, latch, 6)) == true)
  check("6S at 12.0 V without a BEC is not lost", (mp.evaluate(12.0, nil, latch, 6)) == false)
  check("back to 22.2 V is not lost", (mp.evaluate(22.2, 5.0, latch, 6)) == false)
end

do
  -- A cell count set too high: 12S configured, a 6S pack plugged in. It never reads a
  -- voltage plausible for 12 cells, so the per-cell test stays off and a healthy pack
  -- discharging through 20 V is not called lost.
  local latch = mp.newLatch()
  mp.evaluate(25.0, 5.0, latch, 12)
  check("12S configured, 6S pack at 20 V is not lost", (mp.evaluate(20.0, 5.0, latch, 12)) == false)
  check("... and the 1.0 V test still works for it", (mp.evaluate(0.5, 5.0, latch, 12)) == true)
end

do
  -- The latch follows the cell count: a battery profile change starts it over.
  local latch = mp.newLatch()
  mp.evaluate(25.0, 5.0, latch, 6)
  mp.evaluate(25.0, 5.0, latch, 12)
  check("a cell count change clears the per-cell latch", latch.cellPackSeen == false)
end

-- ---------------------------------------------------------------------------
out("the unplug pattern")
-- ---------------------------------------------------------------------------

-- Feeds `samples(t)` every 0.5 s from t0 to t1 and returns when lost and falling first
-- turned true (nil if never), and the voltage at the first loss.
local function run(opts, lib)
  local L = lib or mp
  local latch = opts.latch or L.newLatch()
  local firstLost, firstFalling, lostAt
  local t = opts.t0 or 0
  while t <= opts.t1 + 1e-9 do
    local v, current, armed = opts.samples(t)
    local lost, falling = L.evaluate(v, opts.bec or 5.0, latch, opts.cells or 6, current, t, armed)
    if lost and not firstLost then firstLost = t; lostAt = v end
    if falling and not firstFalling then firstFalling = t end
    t = t + 0.5
  end
  return firstLost, firstFalling, lostAt, latch
end

do
  -- The issue: disarmed, 0 A, the capacitors decay with a 20 s time constant from t = 5.
  local lost, falling, lostAt = run({t1 = 60, samples = function(t)
    if t < 5 then return 22.2, 0, false end
    return q(22.2 * math.exp(-(t - 5) / 20)), 0, false
  end})
  check("unplugged: the fall is seen", falling ~= nil)
  check("unplugged: lost within 3 s of the unplug", lost ~= nil and lost <= 8.0,
    "lost at t=" .. tostring(lost))
  check("unplugged: lost while the pack still reads far above 2 V per cell",
    lostAt ~= nil and lostAt > 18.0, "voltage at loss " .. tostring(lostAt))
end

do
  -- A slow discharge (120 s time constant) is found too, before the pack falls below the
  -- 3.5 V/cell warning level plus the 2 s hold Low voltage needs.
  local lost = run({t1 = 120, samples = function(t)
    if t < 5 then return 22.2, 0, false end
    return q(22.2 * math.exp(-(t - 5) / 120)), 0, false
  end})
  -- 22.2 * exp(-x/120) = 21.0 at x = 6.7 s, so Low voltage would fire at t = 13.7.
  check("slow unplug: lost before Low voltage could fire", lost ~= nil and lost < 13.7,
    "lost at t=" .. tostring(lost))
end

do
  -- With no current sensor at all, disarmed: no motor load is possible, so the fall alone
  -- is the evidence.
  local lost = run({t1 = 30, samples = function(t)
    if t < 5 then return 22.2, nil, false end
    return q(22.2 * math.exp(-(t - 5) / 20)), nil, false
  end})
  check("disarmed without a current sensor: still found", lost ~= nil and lost <= 8.0)
end

do
  -- A pack at rest for ten minutes, the reading toggling over the 0.1 V step.
  local lost, falling = run({t1 = 600, samples = function(t)
    local i = math.floor(t * 2)
    return (i % 3 == 0) and 22.1 or 22.2, 0, false
  end})
  check("a pack at rest is never falling", falling == nil)
  check("a pack at rest is never lost", lost == nil)
end

do
  -- A pack recovering after landing: it rises, it does not fall.
  local lost, falling = run({t1 = 120, samples = function(t)
    return q(21.0 + 1.0 * (1 - math.exp(-t / 30))), 0, false
  end})
  check("a pack recovering at rest is never falling", falling == nil and lost == nil)
end

do
  -- Armed, the current reads 0 the whole time (no current sensor wired, a 0 sent anyway).
  -- The spool-up sags 25.0 -> 23.5 V over 2 s, then the pack runs down slowly.
  local lost, falling = run({t1 = 300, samples = function(t)
    if t < 5 then return 25.0, 0, true end
    if t < 7 then return q(25.0 - 0.75 * (t - 5)), 0, true end
    return q(23.5 - 0.01 * (t - 7)), 0, true
  end})
  check("armed with a current that never shows a load: a spool-up is not falling", falling == nil)
  check("armed with a current that never shows a load: a spool-up is not lost", lost == nil)
end

do
  -- Armed, a real current sensor whose reading lags the voltage by a second.
  local lost = run({t1 = 120, samples = function(t)
    if t < 10 then return 25.0, (t < 2) and 0 or 2.0, true end -- 2 A spinning up the servos: seen
    if t < 11 then return q(25.0 - 1.5 * (t - 10)), 0, true end -- current still reads idle
    return q(23.5 - 0.01 * (t - 11)), 40.0, true
  end})
  check("armed, current lagging by a second: a spool-up is not lost", lost == nil)
end

do
  -- Armed, a step sag that then stays flat while the current reading lags for 3 s.
  local lost, falling, _, latch = run({t1 = 20, samples = function(t)
    if t < 2 then return 25.0, 5.0, true end
    if t < 5 then return 25.0, 0, true end
    return 23.5, 0, true
  end})
  check("a step that stays flat may start a fall", falling ~= nil)
  check("a step that stays flat is never lost", lost == nil)
  check("a step that stays flat stops falling once it levels out", latch.fallSince == nil)
end

do
  -- Unplugged and confirmed, then a pack goes back in.
  local latch = mp.newLatch()
  run({latch = latch, t1 = 20, samples = function(t)
    if t < 5 then return 22.2, 0, false end
    return q(22.2 * math.exp(-(t - 5) / 20)), 0, false
  end})
  check("confirmed before the pack comes back", latch.unplugged == true)
  local lost = mp.evaluate(25.1, 5.0, latch, 6, 0, 20.5, false)
  check("a pack plugged back in ends the loss", lost == false and latch.unplugged == false)
end

do
  -- Without a BEC there is no evidence anything is powered: neither lost nor falling, so
  -- the audio task holds nothing back for it.
  local lost, falling = run({bec = -1, t1 = 30, samples = function(t)
    if t < 5 then return 22.2, 0, false end
    return q(22.2 * math.exp(-(t - 5) / 20)), 0, false
  end})
  check("no BEC: not lost and not falling", lost == nil and falling == nil)
end

-- ---------------------------------------------------------------------------
out("the confirm window, a load and the line a lost pack must read above (#2855)")
-- ---------------------------------------------------------------------------

-- The sag from the issue: 25.0 V, then 23.5 V settles, then a one-step wobble to 23.4 V
-- while the current reads idle; the load (40 A) comes at 2.5 s and the pack reads 23.0 V.
local function issueSag(armed)
  return function(t)
    if t < 0.5 then return 25.0, 5.0, armed end
    if t < 1.0 then return 25.0, 0.0, armed end
    if t < 2.0 then return 23.5, 0.0, armed end
    if t < 2.5 then return 23.4, 0.0, armed end
    if t < 3.0 then return 23.4, 40.0, armed end
    return 23.0, 40.0, armed
  end
end

do
  local lost = run({t1 = 30, samples = issueSag(true)})
  check("issue table, armed: the settled sag and its wobble are not lost", lost == nil,
    "lost at t=" .. tostring(lost))
  lost = run({t1 = 30, samples = issueSag(false)})
  check("issue table, disarmed: the settled sag and its wobble are not lost", lost == nil,
    "lost at t=" .. tostring(lost))
end

do
  -- Disarmed, 23.5 V settles at 5 s, then one step down to 23.4 V at 7 s and flat for ten
  -- minutes with the current idle: a sag, never a loss.
  local lost = run({t1 = 600, samples = function(t)
    if t < 5 then return 25.0, 0, false end
    if t < 7 then return 23.5, 0, false end
    return 23.4, 0, false
  end})
  check("a settled sag with a one-step wobble, disarmed, is never lost", lost == nil,
    "lost at t=" .. tostring(lost))
end

do
  -- Armed, with a current sensor that has shown a load: 25.0 V settles at 23.5 V at 1 s, takes
  -- one more 0.2 V step to 23.3 V at 2 s, then stays flat. The armed window is 2 s long, so
  -- the step is inside it and the baseline is 23.3 V: a sag, not a loss (#2855 review).
  local lost = run({t1 = 30, samples = function(t)
    if t < 0.5 then return 25.0, 5.0, true end
    if t < 1.0 then return 25.0, 0.0, true end
    if t < 2.0 then return 23.5, 0.0, true end
    return 23.3, 0.0, true
  end})
  check("armed, a settled sag takes one more step and stays flat: not lost", lost == nil,
    "lost at t=" .. tostring(lost))
end

do
  -- The same step disarmed: no motor load is possible, so the fall is a discharge, and the
  -- 1 s window confirms it at 2 s.
  local lost = run({t1 = 30, samples = function(t)
    if t < 0.5 then return 25.0, 5.0, false end
    if t < 1.0 then return 25.0, 0.0, false end
    if t < 2.0 then return 23.5, 0.0, false end
    return 23.3, 0.0, false
  end})
  check("disarmed, the same step is lost at 2 s (the 1 s window)", lost ~= nil and lost <= 2.5,
    "lost at t=" .. tostring(lost))
end

do
  -- The arm state changes mid-fall: disarmed until 2.5 s, armed from there. The 2 s window
  -- that starts then would judge 23.7 V against 24.0 V, taken on the 1 s window; against the
  -- 23.8 V lowest of its own window it is a sag. Readings from the review of #2856.
  local lost = run({t1 = 20, samples = function(t)
    if t < 0.5 then return 25.0, 2.0, false end
    if t < 1.0 then return 24.4, 0.0, false end
    if t < 1.5 then return 24.0, 0.0, false end
    if t < 2.5 then return 23.8, 0.0, false end
    return 23.7, 0.0, true
  end})
  check("the arm state changes mid-fall: the stretch starts over, not lost", lost == nil,
    "lost at t=" .. tostring(lost))
end

do
  -- The confirmed loss that a load ends. Confirmed at 6.5 s on the 20 s decay (21.1 V to
  -- 20.6 V); the pack reads 20.6 V, so the 1 V return is not what ends it.
  local latch = mp.newLatch()
  run({latch = latch, t1 = 6.5, samples = function(t)
    if t < 5 then return 22.2, 0, false end
    return q(22.2 * math.exp(-(t - 5) / 20)), 0, false
  end})
  check("confirmed at 6.5 s, before the load test", latch.unplugged == true)
  local frozen = mp.evaluate(20.6, 5.0, latch, 6, 0, 7.0, false)
  check("a confirmed loss whose reading freezes at idle stays lost", frozen == true and latch.unplugged == true)
  local ended = mp.evaluate(20.6, 5.0, latch, 6, 40.0, 7.5, false)
  check("a load above idle ends a confirmed loss, before the pack comes back",
    ended == false and latch.unplugged == false)
end

do
  -- The line a lost pack has to read above: the per-cell line once that test applies in
  -- this connection, the 1.0 V line otherwise.
  local latch = mp.newLatch()
  mp.evaluate(22.2, 5.0, latch, 6)
  check("6S, per-cell test applies: back above 12.0 V", mp.backAboveVolts(latch, 6) == 12.0)
  local latch12 = mp.newLatch()
  mp.evaluate(22.2, 5.0, latch12, 12)
  check("12S configured, a 6S pack: back above 1.0 V", mp.backAboveVolts(latch12, 12) == 1.0)
end

-- ---------------------------------------------------------------------------
out("the audio task over an unplug")
-- ---------------------------------------------------------------------------

local realIoOpen = io.open
local savedSystem = _G.system
local savedOsClock = os.clock
local savedRequire = package.loaded["rfsuite.lib.require"]
local savedUnitVolt, savedUnitPercent = _G.UNIT_VOLT, _G.UNIT_PERCENT

-- The sound packs: the dedicated main power word is present, so it can be told apart from
-- Battery empty (lowbat.wav), which is otherwise its fallback.
local PRESENT = {
  ["SCRIPTS:/rfsuite/audio/en/default/status/alerts/mainpower.wav"] = true,
  ["SCRIPTS:/rfsuite/audio/en/default/status/alerts/mainpowerok.wav"] = true,
}
io.open = function(path, mode)
  if type(path) == "string" and path:sub(1, 8) == "SCRIPTS:" then
    if PRESENT[path] then return {close = function() end} end
    return nil
  end
  return realIoOpen(path, mode)
end

local function newAudio(events, audioSource, libSource)
  local handlers = {}
  local played = {}
  local libForAudio = loadLib(libSource)
  package.loaded["rfsuite.lib.require"] = function(name)
    if name == "lib/bus.lua" then
      return {subscribe = function(topic, fn) handlers[topic] = fn end, publish = function() end}
    elseif name == "lib/settings_store.lua" then
      return {
        load = function() return {events = events} end,
        audioEvents = function(s) return s.events or {} end,
        audioTimer = function() return {} end,
      }
    elseif name == "lib/main_power.lua" then
      return libForAudio
    elseif name == "lib/engine_type.lua" then
      return {isElectric = function() return true end}
    end
    return assert(loadfile(SUITE .. "/" .. name))()
  end
  _G.UNIT_VOLT, _G.UNIT_PERCENT = "V", "%"
  _G.system = {
    playFile = function(path) played[#played + 1] = path end,
    playNumber = function() end,
    playHaptic = function() end,
    getAudioVoice = function() return "en/default" end,
  }
  local clock = 0
  _G.os.clock = function() return clock end
  local audio = assert(load(audioSource or readFile(AUDIO_PATH), "@" .. AUDIO_PATH))()
  return {
    played = played,
    lib = libForAudio,
    step = function(t, snapshot)
      clock = t
      handlers["session.update"](snapshot)
      handlers["settings.update"]({events = events})
      audio.wakeup()
    end,
  }
end

local EVENTS = {
  voltage = true, voltage_hold = 2.0, voltage_repeat_interval = 10, voltage_callout = 0,
  main_power_lost = true,
  smartfuel = true, smartfuelcallout = 10, smartfuelrepeats = 3,
}

local function copyEvents(over)
  local e = {}
  for k, v in pairs(EVENTS) do e[k] = v end
  for k, v in pairs(over or {}) do e[k] = v end
  return e
end

-- A voltage-based SmartFuel: 3.3 V/cell is 0 %, 4.2 V/cell is 100 %.
local function fuelFor(v)
  local p = (v / 6 - 3.3) / 0.9 * 100
  if p < 0 then p = 0 elseif p > 100 then p = 100 end
  return p
end

-- The session side, as tasks/session.lua does it: one evaluation per 0.5 s tick, with the
-- cell count, the current, the clock and the arm state. Returns the sounds in the order
-- they played, reduced to their names.
local function discharge(opts)
  local a = newAudio(opts.events or copyEvents(), opts.audioSource, opts.libSource)
  local latch = a.lib.newLatch()
  local cells = opts.cells or 6
  local batt = {cellCount = cells, vbatWarningCell = 3.5}
  local t = 0
  while t <= opts.t1 + 1e-9 do
    local v = opts.voltage(t)
    local bec = opts.bec == nil and 5.0 or opts.bec
    if bec == false then bec = nil end
    local lost, falling = a.lib.evaluate(v, bec, latch, cells, 0, t, false)
    -- As tasks/session.lua publishes it: the line a lost pack has to read above.
    a.step(t, {
      connected = true, isArmed = false, voltage = v, becVoltage = bec,
      batteryConfig = batt, fuelPercent = fuelFor(v),
      mainPowerLost = lost, mainPowerFalling = falling,
      mainPowerBackAbove = a.lib.backAboveVolts(latch, cells),
    })
    t = t + 0.5
  end
  local names = {}
  for _, path in ipairs(a.played) do
    names[#names + 1] = path:match("([^/]+)%.wav$") or path
  end
  return names
end

local function count(names, name)
  local n = 0
  for _, x in ipairs(names) do if x == name then n = n + 1 end end
  return n
end

local function first(names, set)
  for _, x in ipairs(names) do if set[x] then return x end end
  return nil
end

local ALERTS = {mainpower = true, lowvoltage = true, lowbat = true}

-- The pack rests at 22.2 V, is unplugged at t = 5 and decays with the capacitors; at
-- t = 90 a fresh pack goes in.
local function issueVoltage(tau)
  return function(t)
    if t < 5 then return 22.2 end
    if t >= 90 then return 25.1 end
    return q(22.2 * math.exp(-(t - 5) / tau))
  end
end

local function unplugCase(label, opts)
  local names = discharge(opts)
  local summary = table.concat(names, ",")
  return names, summary
end

do
  local names, summary = unplugCase("fast", {t1 = 95, voltage = issueVoltage(20)})
  check("unplug (20 s decay): Main power lost is the first alert", first(names, ALERTS) == "mainpower", summary)
  check("unplug (20 s decay): no Low voltage while the pack is gone", count(names, "lowvoltage") == 0, summary)
  check("unplug (20 s decay): no Battery empty while the pack is gone", count(names, "lowbat") == 0, summary)
  check("unplug (20 s decay): Main power lost repeats while the pack is gone", count(names, "mainpower") >= 5, summary)
  check("unplug (20 s decay): the new pack is announced once", count(names, "mainpowerok") == 1, summary)
end

do
  local names, summary = unplugCase("slow", {t1 = 95, voltage = issueVoltage(120)})
  check("unplug (120 s decay): Main power lost is the first alert", first(names, ALERTS) == "mainpower", summary)
  check("unplug (120 s decay): no Low voltage and no Battery empty",
    count(names, "lowvoltage") == 0 and count(names, "lowbat") == 0, summary)
end

do
  -- Main power lost switched off: nothing is held back, the pilot keeps the battery
  -- warnings he had before.
  local names, summary = unplugCase("off", {t1 = 60, voltage = issueVoltage(20),
    events = copyEvents({main_power_lost = false})})
  check("main power alert off: Low voltage still sounds", count(names, "lowvoltage") >= 1, summary)
  check("main power alert off: no Main power lost", count(names, "mainpower") == 0, summary)
end

do
  -- No BEC reading: the main power alert cannot fire, so nothing is held back either.
  local names, summary = unplugCase("nobec", {t1 = 60, voltage = issueVoltage(20), bec = false})
  check("no BEC: Low voltage still sounds", count(names, "lowvoltage") >= 1, summary)
end

do
  -- A real low pack at rest is untouched: it goes under the warning level and stays there.
  local names, summary = unplugCase("low", {t1 = 30, voltage = function(t)
    if t < 5 then return 21.3 end
    return 20.7
  end})
  check("a low pack at rest still gets Low voltage", count(names, "lowvoltage") >= 1, summary)
  check("a low pack at rest gets no Main power lost", count(names, "mainpower") == 0, summary)
end

do
  -- A cell count set too high (12S configured) with a 6S pack: the pack is pulled out at
  -- 5 s, and a 6S pack plugged back in at 23 V at 20 s. The per-cell test never applies to
  -- it, so the return is judged against 1.0 V and announced; against 24 V (12 cells) it
  -- was never announced and Main power lost stayed on (#2855). Low voltage is off here
  -- because a 6S reading on a 12S setting is a misconfiguration, not what this checks.
  local names, summary = unplugCase("12s-back", {t1 = 30, cells = 12,
    events = copyEvents({voltage = false, smartfuel = false}),
    voltage = function(t)
      if t < 5 then return 22.2 end
      if t < 20 then return 0 end
      return 23.0
    end})
  check("12S configured, 6S pack back at 23 V: Main power lost came first", count(names, "mainpower") >= 1, summary)
  check("12S configured, 6S pack back at 23 V: the return is announced", count(names, "mainpowerok") == 1, summary)
end

-- ---------------------------------------------------------------------------
out("tasks/session.lua wiring")
-- ---------------------------------------------------------------------------

do
  local src = readFile(SESSION_PATH)
  check("updateMainPower(now) runs in the telemetry tick",
    src:find("updateBecVoltage%(sensorProtocol%)\n%s*updateMainPower%(now%)") ~= nil)
  check("evaluate() gets the cell count, the current, the clock and the arm state",
    src:find("cellCount, tonumber%(session%.current%), now, armed%)") ~= nil
    and src:find("local cellCount = tonumber%(config and config%.cellCount%)") ~= nil)
  check("the snapshot carries mainPowerFalling",
    src:find("mainPowerFalling = session%.mainPowerFalling,") ~= nil)
  check("the snapshot carries the line a lost pack has to read above (#2855)",
    src:find("mainPowerBackAbove = session%.mainPowerBackAbove,") ~= nil)
  check("updateMainPower() publishes that line from the latch and the cell count",
    src:find("local backAbove = mainPower%.backAboveVolts%(mainPowerLatch, cellCount%)") ~= nil)
  check("a disconnect resets the whole latch",
    src:find("mainPower%.resetLatch%(mainPowerLatch%)") ~= nil)
  local calls = select(2, src:gsub("\n%s*updateMainPower%(", ""))
  check("one evaluation per tick: updateMainPower() is called from one place only", calls == 1,
    calls .. " call site(s)")
end

-- ---------------------------------------------------------------------------
out("can-fail")
-- ---------------------------------------------------------------------------

do
  local libSource = readFile(LIB_PATH)
  local n2
  local stripped, n1 = libSource:gsub("if latch%.unplugged then return true, false end", "", 1)
  stripped, n2 = stripped:gsub("if latch%.cellPackSeen and voltage <= cells %* main_power%.CELL_THRESHOLD_VOLTS then", "if false then", 1)
  stripped = stripped:gsub("return false, latch%.fallSince ~= nil", "return false, false", 1)
  check("the new detection could be located in main_power.evaluate()", n1 == 1 and n2 == 1)
  local names, summary = unplugCase("strip-lib", {t1 = 95, voltage = issueVoltage(20), libSource = stripped})
  check("without it the unplug announces a battery warning first (this check can go red)",
    first(names, ALERTS) ~= "mainpower", summary)
end

do
  local audioSource = readFile(AUDIO_PATH)
  local stripped, n = audioSource:gsub("local function batteryWarningsHeld%(%)\n", "local function batteryWarningsHeld()\n  do return false end\n", 1)
  check("the hold-back could be located in tasks/audio_events.lua", n == 1)
  local names, summary = unplugCase("strip-audio", {t1 = 95, voltage = issueVoltage(20), audioSource = stripped})
  check("without it Low voltage sounds while the pack is gone (this check can go red)",
    count(names, "lowvoltage") > 0 or count(names, "lowbat") > 0, summary)
end

-- Replaces `old` by `new` in `src` as plain text, and returns the copy and the count.
local function plainReplace(src, old, new)
  local out, n, pos = {}, 0, 1
  while true do
    local s, e = src:find(old, pos, true)
    if not s then break end
    out[#out + 1] = src:sub(pos, s - 1)
    out[#out + 1] = new
    pos = e + 1
    n = n + 1
  end
  out[#out + 1] = src:sub(pos)
  return table.concat(out), n
end

do
  -- The confirm baseline: without the wobble rule, a one-step wobble after a settled sag
  -- confirms the unplug. Disarmed, the issue's table has the wobble after the window.
  local libSource = readFile(LIB_PATH)
  local stripped, n = plainReplace(libSource,
    "if voltage < latch.windowLowV - main_power.NOISE_VOLTS", "if voltage < latch.windowLowV")
  check("the confirm baseline could be located in main_power.evaluate()", n == 1)
  local lost = run({t1 = 30, samples = issueSag(false)}, loadLib(stripped))
  check("without the wobble rule the disarmed issue table is lost (this check can go red)",
    lost ~= nil, "lost at t=" .. tostring(lost))
end

do
  -- The load that ends a confirmed loss: without it the loss holds at the same reading.
  local libSource = readFile(LIB_PATH)
  local stripped, n = plainReplace(libSource,
    "if current ~= nil and current > main_power.IDLE_AMPS then\n      latch.unplugged = false",
    "if false then\n      latch.unplugged = false")
  check("the load test could be located in main_power.evaluate()", n == 1)
  local lib = loadLib(stripped)
  local latch = lib.newLatch()
  run({latch = latch, t1 = 6.5, samples = function(t)
    if t < 5 then return 22.2, 0, false end
    return q(22.2 * math.exp(-(t - 5) / 20)), 0, false
  end}, lib)
  local ended = lib.evaluate(20.6, 5.0, latch, 6, 40.0, 7.5, false)
  check("without it a load does not end a confirmed loss (this check can go red)", ended == true)
end

do
  -- The armed window: at 1 s the settled step of the armed check above is confirmed at 2 s.
  local libSource = readFile(LIB_PATH)
  local stripped, n = plainReplace(libSource,
    "main_power.CONFIRM_SECONDS_ARMED = 2.0", "main_power.CONFIRM_SECONDS_ARMED = 1.0")
  check("the armed window could be located in main_power.lua", n == 1)
  local lost = run({t1 = 30, samples = function(t)
    if t < 0.5 then return 25.0, 5.0, true end
    if t < 1.0 then return 25.0, 0.0, true end
    if t < 2.0 then return 23.5, 0.0, true end
    return 23.3, 0.0, true
  end}, loadLib(stripped))
  check("with a 1 s armed window the settled step is lost (this check can go red)", lost ~= nil,
    "lost at t=" .. tostring(lost))
end

do
  -- The arm-change restart: without it the mid-fall arm change is judged against the old baseline.
  local libSource = readFile(LIB_PATH)
  local stripped, n = plainReplace(libSource,
    "if latch.fallLongWindow ~= longWindow then", "if false then")
  check("the arm-change restart could be located in main_power.evaluate()", n == 1)
  local lost = run({t1 = 20, samples = function(t)
    if t < 0.5 then return 25.0, 2.0, false end
    if t < 1.0 then return 24.4, 0.0, false end
    if t < 1.5 then return 24.0, 0.0, false end
    if t < 2.5 then return 23.8, 0.0, false end
    return 23.7, 0.0, true
  end}, loadLib(stripped))
  check("without the restart the mid-fall arm change is lost (this check can go red)", lost ~= nil,
    "lost at t=" .. tostring(lost))
end

do
  -- The return line: the audio task judged the return against the cell count's line again.
  local audioSource = readFile(AUDIO_PATH)
  local stripped, n = plainReplace(audioSource,
    "local backAbove = tonumber(session.mainPowerBackAbove) or mainPower.THRESHOLD_VOLTS",
    "local backAbove = mainPower.threshold(session.batteryConfig and session.batteryConfig.cellCount)")
  check("the return line could be located in tasks/audio_events.lua", n == 1)
  local names, summary = unplugCase("strip-return", {t1 = 30, cells = 12,
    events = copyEvents({voltage = false, smartfuel = false}), audioSource = stripped,
    voltage = function(t)
      if t < 5 then return 22.2 end
      if t < 20 then return 0 end
      return 23.0
    end})
  check("judged against the cell count's line, the 6S return is not announced (this check can go red)",
    count(names, "mainpowerok") == 0, summary)
end

io.open = realIoOpen
_G.system = savedSystem
os.clock = savedOsClock
package.loaded["rfsuite.lib.require"] = savedRequire
_G.UNIT_VOLT, _G.UNIT_PERCENT = savedUnitVolt, savedUnitPercent

out("")
out(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
