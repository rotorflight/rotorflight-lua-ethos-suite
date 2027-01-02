-- Real engine + real widget tests; no FC, BLE or GUI required. Run with lua5.4.
local source = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root = (source:match("^(.*)bin/activelook_alerts/") or "./") .. "src/rfsuite/"
local decoderModules = {}
package.loaded["rfsuite.lib.require"] = function(path)
  if not decoderModules[path] then decoderModules[path] = assert(loadfile(root .. path))() end
  return decoderModules[path]
end
local config = assert(loadfile(root .. "lib/activelook_config.lua"))()
local alerts = assert(loadfile(root .. "lib/activelook_alerts.lua"))()
local checks = 0
local function check(label, condition)
  checks = checks + 1
  assert(condition, label)
end
local function near(a, b) return math.abs(a - b) < 0.00001 end
local function fixture(options)
  options = options or {}
  options.enabled = true
  options.low_fuel_seconds = options.low_fuel_seconds or 8 -- Explicit duration for the timing scenarios below.
  local settings = config.withDefaults(options)
  local engine = alerts.new(settings)
  local data = {connected = true, isArmed = true, fuelPercent = 70, tempEsc = 30, escTempLimit = 90, governorState = 4}
  local function sample(now, changes, phase)
    if changes then for k, v in pairs(changes) do data[k] = v end end
    alerts.update(engine, data, phase or "inflight", now)
    return alerts.current(engine, now)
  end
  return engine, data, sample, settings
end

-- Normalization keeps valid values and copy isolation while coercing persisted input.
do
  local defaults = config.withDefaults()
  local copy = config.withDefaults(defaults)
  check("normalization returns an independent table", copy ~= defaults)
  for key, value in pairs(config.DEFAULTS) do
    check("default preserved: " .. key, defaults[key] == value and copy[key] == value)
    if type(value) == "boolean" then
      for _, input in ipairs({true, false, "true", "false", 1, 0, "1", "0", "invalid"}) do
        local expected = value
        if input == true or input == "true" or input == 1 or input == "1" then expected = true end
        if input == false or input == "false" or input == 0 or input == "0" then expected = false end
        check("boolean coercion: " .. key, config.withDefaults({[key] = input})[key] == expected)
      end
    end
  end
  for _, enabled in ipairs({true, false, "true", "false"}) do
    local legacy = config.withDefaults({esc_status_warning = enabled, esc_status_errors = "false", esc_status_warnings = 0})
    check("legacy empty filters keep automatic alerts off", not legacy.esc_status_warning and legacy.esc_status_errors and legacy.esc_status_warnings)
    check("legacy filter migration is idempotent", config.normalize(legacy) == legacy and not legacy.esc_status_warning)
  end
  local owned = {low_fuel_seconds = "99", layout_inflight = "invalid", inflight_1 = "invalid", legacy = 42}
  local separate = config.withDefaults(owned)
  check("public normalization leaves input untouched", owned.low_fuel_seconds == "99" and owned.enabled == nil)
  check("owned normalization returns the same table", config.normalize(owned) == owned)
  for key, value in pairs(separate) do
    check("owned normalization matches copied normalization: " .. key, owned[key] == value)
  end
  for key, default in pairs(config.DEFAULTS) do
    if config.layoutKeyToChoice(default) ~= 1 or default == config.LAYOUT_KEYS[1] then
      for _, value in ipairs(config.LAYOUT_KEYS) do
        check("layout choices survive: " .. key, config.withDefaults({[key] = value})[key] == value)
      end
    elseif type(default) == "string" and default ~= "" then
      for _, value in ipairs(config.SENSOR_KEYS) do
        check("sensor choices survive: " .. key, config.withDefaults({[key] = value})[key] == value)
      end
    end
  end
  local numbers = {
    low_fuel_seconds = {3, 30}, low_fuel_repeats = {1, 10},
    esc_temp_limit = {60, 300}, esc_temp_seconds = {3, 30}, esc_temp_repeats = {0, 10},
    esc_status_seconds = {3, 30}, esc_status_repeats = {1, 10},
    rf_link_limit = {1, 100}, rf_link_percent_limit = {1, 100},
    rf_link_seconds = {3, 30}, rf_link_repeats = {1, 10},
    governor_lost_seconds = {3, 30}, governor_status_seconds = {1, 5},
    offset_x = {-20, 20}, offset_y = {-20, 20},
  }
  for key, bounds in pairs(numbers) do
    local lo, hi = bounds[1], bounds[2]
    for _, value in ipairs({lo, hi, lo + 0.6, lo - 1, hi + 1, math.huge, -math.huge, 0/0}) do
      local expected = value
      if value ~= value or value == math.huge or value == -math.huge then expected = lo end
      expected = math.floor(math.max(lo, math.min(hi, expected)) + 0.5)
      check("numeric bounds and rounding: " .. key, config.withDefaults({[key] = value})[key] == expected)
    end
    check("numeric string: " .. key, config.withDefaults({[key] = tostring(hi)})[key] == hi)
  end
  local invalid = config.withDefaults({layout_inflight = "invalid", inflight_1 = "invalid", display_switch = false, legacy = 42})
  check("invalid layout and sensor fall back", invalid.layout_inflight == config.DEFAULTS.layout_inflight and invalid.inflight_1 == config.DEFAULTS.inflight_1)
  check("switch coercion and unknown keys preserved", invalid.display_switch == "" and invalid.legacy == 42)
end

-- Low Fuel: same zero threshold, first-reading seed, duration, repeat gap and cap.
do
  local e, data, sample = fixture({low_fuel_warning = true, low_fuel_repeats = 2})
  check("first zero seeds without alert", sample(0, {fuelPercent = 0}) == nil)
  check("next zero starts low fuel", sample(0.5).kind == "low_fuel")
  check("warning icon starts visible", alerts.current(e, 0.5).blinkOn)
  check("warning icon blinks after one second", not alerts.current(e, 1.5).blinkOn)
  check("warning ends after eight display seconds", alerts.current(e, 8.5) == nil)
  check("repeat gap preserved", alerts.current(e, 16.4) == nil)
  check("second show", alerts.current(e, 16.5).kind == "low_fuel" and e.fuel.count == 2)
  check("repeat cap", alerts.current(e, 24.5) == nil and alerts.current(e, 40) == nil)
  sample(41, {fuelPercent = 20})
  check("recovery rearms low fuel", sample(42, {fuelPercent = 0}).kind == "low_fuel")
end

do
  local settings = config.withDefaults({low_fuel_use_audio_limit = true, low_fuel_repeats = 7})
  check("Fuel inherits audio repeat budget", config.alertRepeats(settings, {smartfuelrepeats = 4}, "low_fuel") == 4)
  check("ESC zero preserves unlimited audio repeats", config.alertRepeats(settings, {temp_esc_repeats = 0}, "esc_temp") == 0)
  check("ESC inherits finite audio repeat budget", config.alertRepeats(settings, {temp_esc_repeats = 3}, "esc_temp") == 3)
  settings.esc_temp_use_audio_limit = false
  check("ESC own repeat budget remains independent", config.alertRepeats(settings, {temp_esc_repeats = 0}, "esc_temp") == 2)
  local e, data, sample = fixture({esc_temp_warning = true, esc_temp_seconds = 3})
  sample(0, {tempEsc = 100, escTempRepeats = 0})
  check("unlimited ESC starts after debounce", sample(2).kind == "esc_temp")
  for i = 1, 12 do
    check("unlimited ESC gap " .. i, sample(2 + i * 6 - 3) == nil)
    check("unlimited ESC repeat " .. i, sample(2 + i * 6).kind == "esc_temp")
  end
  sample(75, {tempEsc = 80})
  sample(90)
  check("recovery cancels unlimited repeats", e.temp.nextAt == nil and e.temp.condition == false)
end

-- Every manual preview works without enabling the automatic warning.
do
  local e, data, sample = fixture()
  sample(0)
  for _, kind in ipairs({"low_fuel", "esc_temp", "governor_lost", "governor_status"}) do
    alerts.setPreview(e, kind, 1)
    check("manual preview " .. kind, alerts.current(e, 1).kind == kind)
  end
  check("governor preview starts with autorotation", alerts.current(e, 1).governorState == 7)
  check("governor preview cycles bailout", alerts.current(e, 3).governorState == 8)
  check("governor preview cycles autorotation", alerts.current(e, 5).governorState == 7)
  check("governor preview cycles back", alerts.current(e, 7).governorState == 8)
  alerts.setPreview(e, nil, 8)
  check("closing preview restores automatic state", alerts.current(e, 8) == nil)
end

-- Preemption: only visible time counts; no FIFO queue of obsolete governor statuses.
do
  local e, data, sample = fixture({low_fuel_warning = true, low_fuel_repeats = 2,
    esc_temp_warning = true, esc_temp_seconds = 3, esc_temp_repeats = 1,
    governor_lost_warning = true, governor_lost_seconds = 3, governor_status_overlays = true})
  sample(0)
  sample(1, {fuelPercent = 0})
  check("temperature debounce starts without interruption", sample(2, {tempEsc = 95}).kind == "low_fuel")
  check("temperature preempts after debounce", sample(4).kind == "esc_temp")
  check("fuel remaining retained", near(e.fuel.remaining, 5))
  check("lost HS preempts temperature", sample(5, {governorState = 6}).kind == "governor_lost")
  check("temperature remaining retained", near(e.temp.remaining, 2))
  check("status cannot cover critical alert", sample(6, {governorState = 8}).kind == "governor_lost")
  check("temperature resumes", alerts.current(e, 8).kind == "esc_temp")
  check("fuel resumes without losing its budget", alerts.current(e, 10).kind == "low_fuel" and near(e.fuel.remaining, 5))
  check("no stale governor status after alarms", alerts.current(e, 15) == nil)
  check("fuel repeats only after resumed display completes", alerts.current(e, 23).kind == "low_fuel" and e.fuel.count == 2)
end

-- Temperature: Celsius threshold, 2s persistence, 5C hysteresis and finite data.
do
  local e, data, sample = fixture({esc_temp_warning = true, esc_temp_seconds = 3, esc_temp_repeats = 1})
  check("temperature starts pending", sample(0, {tempEsc = 95}) == nil)
  check("brief spike does not alert", sample(1, {tempEsc = 89}) == nil)
  sample(2, {tempEsc = 95})
  check("not before delay", sample(3.9) == nil)
  check("threshold delay elapsed", sample(4).kind == "esc_temp")
  check("duration ends", alerts.current(e, 7) == nil)
  check("unchanged high value does not retrigger", sample(8) == nil)
  check("inside hysteresis does not rearm", sample(9, {tempEsc = 89}) == nil and sample(12, {tempEsc = 95}) == nil)
  sample(13, {tempEsc = 85}); sample(14, {tempEsc = 95})
  check("hysteresis recovery permits new episode", sample(16).kind == "esc_temp")
  data.tempEsc = nil; sample(17); check("missing temperature cancels repeats", e.temp.nextAt == nil)
  sample(20, {tempEsc = 0/0}); sample(23, {tempEsc = math.huge})
  check("invalid temperature is not a new alarm", alerts.current(e, 30) == nil)
end

-- Governor: first sample seeds, real edges only, bounded display and repeatable new loss.
do
  local e, data, sample = fixture({governor_lost_warning = true, governor_lost_seconds = 3, governor_status_overlays = true})
  check("first lost state is a baseline", sample(0, {governorState = 6}) == nil)
  sample(1, {governorState = 4})
  check("new lost state triggers", sample(2, {governorState = 6}).kind == "governor_lost")
  sample(3); check("same state does not restart duration", sample(5) == nil)
  check("same state stays quiet", sample(6) == nil)
  sample(7, {governorState = 4}); check("re-entry triggers again", sample(8, {governorState = 6}).kind == "governor_lost")
  check("disarm clears critical", sample(9, {isArmed = false}, "postflight") == nil)
  check("missing governor cannot trigger", sample(10, {isArmed = true, governorState = 0/0}) == nil)
end

do
  local e, data, sample = fixture({governor_status_overlays = true})
  check("first spoolup does not invent a transition", sample(0, {governorState = 2}, "armed") == nil)
  sample(1, {governorState = 4})
  check("spoolup edge does not display status", sample(2, {governorState = 2}, "armed") == nil)
  check("autorotation edge displays status", sample(2.1, {governorState = 7}).governorState == 7)
  sample(3, nil, "armed")
  check("same-state status expires", sample(4.2, nil, "armed") == nil)
  sample(4.5, {governorState = 4})
  check("autorotation edge", sample(5, {governorState = 7}).governorState == 7)
  check("latest status replaces previous", sample(5.5, {governorState = 8}).governorState == 8)
  check("flight end clears status", sample(6, {isArmed = false}, "postflight") == nil)
end

do
  local e, data, sample, settings = fixture({low_fuel_warning = true})
  sample(0); sample(1, {fuelPercent = 0})
  alerts.setPreview(e, "low_fuel", 2)
  check("low-fuel settings preview is unlimited", alerts.current(e, 100).kind == "low_fuel")
  alerts.setPreview(e, nil, 100)
  check("preview did not consume automatic budget", alerts.current(e, 100).kind == "low_fuel" and near(e.fuel.remaining, 7))
  check("link loss clears automatic display", sample(101, {connected = false}) == nil)
  check("reconnect zero seeds again", sample(102, {connected = true}) == nil)
  data.fuelPercent = nil
  check("missing fuel cannot trigger", sample(103) == nil)
  data.fuelPercent = 0
  sample(104)
  settings.low_fuel_warning = false; alerts.configure(e, settings)
  check("disabling a warning cancels it", alerts.current(e, 105) == nil)
  alerts.setPreview(e, "low_fuel", 106)
  check("manual preview works while warning disabled", alerts.current(e, 106).kind == "low_fuel")
end

-- RF link: native positive RSSI dB, delay/hysteresis, missing data, highest priority.
do
  local e, data, sample = fixture({rf_link_warning = true, rf_link_repeats = 1,
    low_fuel_warning = true, governor_status_overlays = true})
  sample(0, {linkQuality = 70})
  sample(1, {fuelPercent = 0})
  sample(2, {linkQuality = 40})
  check("RF debounce keeps lower warning visible", sample(3).kind == "low_fuel")
  check("RF link preempts after two seconds", sample(4).kind == "rf_link")
  check("RF preemption preserves fuel time", near(e.fuel.remaining, 5))
  sample(5, {governorState = 8})
  check("RF warning suppresses stale governor status", e.status.remaining == 0)
  check("fuel resumes after link display", sample(9).kind == "low_fuel" and near(e.fuel.remaining, 5))
  check("RF episode stays bounded", sample(14) == nil and sample(15) == nil)
  sample(16, {linkQuality = 44}); sample(17, {linkQuality = 40})
  check("RF hysteresis prevents retrigger", sample(19) == nil)
  sample(20, {linkQuality = 47}); sample(21, {linkQuality = 42})
  check("RF recovery rearms warning", sample(23).kind == "rf_link")
  check("disarm clears RF warning", sample(24, {isArmed = false}, "postflight") == nil)
end
do
  local e, data, sample = fixture({rf_link_warning = true, rf_link_repeats = 1, governor_lost_warning = true, governor_lost_seconds = 3})
  sample(0, {linkQuality = 40}); sample(2)
  check("RF takes priority over headspeed loss", sample(3, {governorState = 6}).kind == "rf_link")
  check("headspeed warning resumes afterwards", sample(7).kind == "governor_lost")
  check("disconnect clears RF and critical warnings", sample(8, {connected = false}) == nil and e.link.remaining == 0)
  local defaults = config.withDefaults({})
  check("RF warning is opt-in", not defaults.rf_link_warning and defaults.rf_link_limit == 42 and defaults.rf_link_seconds == 5)
end
do
  local e, data, sample = fixture({rf_link_warning = true})
  for _, value in ipairs({-1, 101, math.huge, 0/0}) do
    sample(0, {linkQuality = value}); check("invalid RSSI cannot trigger", sample(3) == nil)
  end
  data.linkQuality = nil; check("missing RSSI cannot trigger", sample(4) == nil)
  sample(5, {linkQuality = 40}); data.linkQuality = nil; sample(6)
  sample(7, {linkQuality = 40}); check("missing RSSI resets pending delay", sample(8) == nil)
  check("valid low RSSI can trigger afterwards", sample(9).kind == "rf_link")
  alerts.setPreview(e, "rf_link", 10)
  check("RF manual preview is supported", alerts.current(e, 100).kind == "rf_link")
end

-- Percentage telemetry uses its own threshold, never the RSSI limit.
do
  local e, data, sample = fixture({rf_link_warning = true, rf_link_repeats = 1})
  sample(0, {linkQuality = 90, linkQualityIsPercent = true})
  check("healthy percentage does not trigger", sample(3) == nil)
  sample(4, {linkQuality = 79})
  check("VFR uses 80 percent limit rather than 42 dB", sample(6).kind == "rf_link")
  sample(7, {linkQuality = 83}); sample(11)
  check("percentage hysteresis prevents restart", sample(12, {linkQuality = 79}) == nil)
  sample(13, {linkQuality = 85}); sample(14, {linkQuality = 80})
  check("percentage recovery rearms alarm", sample(16).kind == "rf_link")
end

-- No heap churn in the engine's unchanged telemetry/timer path.
do
  local e, data, sample = fixture()
  sample(0)
  collectgarbage("collect"); collectgarbage("stop")
  local before = collectgarbage("count")
  for i = 1, 1000 do alerts.update(e, data, "inflight", i); alerts.current(e, i) end
  local growth = collectgarbage("count") - before
  collectgarbage("restart")
  check("unchanged engine updates allocate no growing structures", growth < 2)
end

-- Settings compatibility and limit source.
do
  local warningDefaults = config.withDefaults({})
  check("all warning durations default to five seconds", warningDefaults.low_fuel_seconds == 5
    and warningDefaults.esc_temp_seconds == 5 and warningDefaults.governor_lost_seconds == 5
    and config.clampAlertSeconds(nil) == 5)
  local defaults = config.withDefaults({inflight_fuel_icon = "true", low_fuel_seconds = 12})
  check("existing settings preserved", defaults.inflight_fuel_icon and defaults.low_fuel_seconds == 12)
  check("all new automatic functions default off", not defaults.esc_temp_warning and not defaults.governor_lost_warning and not defaults.governor_status_overlays)
  check("reuse the model's ESC warning level", config.escTempLimit(defaults, {escTempWarn = 100}) == 100)
  defaults.esc_temp_use_audio_limit = false; defaults.esc_temp_limit = 95
  check("own Celsius threshold", config.escTempLimit(defaults, {escTempWarn = 100}) == 95)
  local clamped = config.withDefaults({esc_temp_limit = 900, governor_status_seconds = 100, governor_lost_seconds = 0})
  check("new settings clamped", clamped.esc_temp_limit == 300 and clamped.governor_status_seconds == 5 and clamped.governor_lost_seconds == 3)
end

-- Shared decoder, event retention, priority, bounded repeats and preview isolation.
do
  local e, data, sample, settings = fixture({esc_status_warning = true, esc_status_seconds = 3,
    esc_status_repeats = 2, rf_link_warning = true, governor_lost_warning = true,
    low_fuel_warning = true, esc_temp_warning = true})
  check("ESC OK is silent", sample(0, {escSignature = 0x4B, escStatusWord = 0}) == nil)
  local warning = sample(1, {escStatusWord = 8})
  check("shared decoder warning", warning.kind == "esc_status" and warning.level == 2)
  local critical = sample(2, {escStatusWord = 64, linkQuality = 30})
  check("warning to error starts new event", critical.level == 3 and critical.remaining == 3 and critical.count == 1)
  check("same word spends rather than restarts budget", sample(3).remaining == 2)
  check("RF interrupts ESC error", sample(4).kind == "rf_link")
  sample(4.1, {escStatusWord = 0})
  check("recovery cancels repeats but retains pending display", not e.esc.condition and e.esc.nextAt == nil and e.esc.remaining > 0)
  check("ESC resumes after RF", sample(9, {linkQuality = 90}).kind == "esc_status")
  check("interrupted ESC warning resumes after recovered error", sample(12).level == 2)
  check("recovered events finish without repeats", sample(15) == nil and sample(20) == nil)
  sample(21, {escStatusWord = 8, tempEsc = 100})
  check("temperature outranks ESC warning", sample(23).kind == "esc_temp")
  check("ESC error outranks temperature", sample(24, {escStatusWord = 64}).level == 3)
  sample(25, {governorState = 6})
  check("ESC error outranks lost headspeed", alerts.current(e, 25).kind == "esc_status")
  check("downgrade retains initial ESC error", sample(26, {escStatusWord = 8}).level == 3)
  check("lost headspeed outranks ESC warning after error finishes", sample(27).kind == "governor_lost")
  check("disarm clears ESC event", sample(27.1, {isArmed = false}) == nil and e.esc.remaining == 0)
  sample(28, {isArmed = true, escStatusWord = 64})
  check("disconnect clears ESC event", sample(29, {connected = false}) == nil and e.esc.remaining == 0)
  alerts.setPreview(e, "esc_status", 30)
  check("preview without telemetry never says OK", sample(30).kind == "esc_status" and alerts.current(e,30).text == nil)
  sample(31, {connected = true, isArmed = false, escStatusWord = 64})
  check("preview displays decoded error on bench", alerts.current(e,31).level == 3 and e.esc.count == 0)
  sample(32, {escStatusWord = 0})
  check("preview healthy status is neutral", alerts.current(e,32).level == 1)
  alerts.setPreview(e, nil, 33)
  check("preview closes to normal layout", alerts.current(e,33) == nil)
end
do
  local e, data, sample = fixture({esc_status_warning = true, esc_status_seconds = 3})
  for _, sig in ipairs({0x01, 0xC8, 0x9B, 0xC1, 0xC2, 0xCC, 0xFF}) do
    check("unsupported/transient signature is silent " .. sig, sample(0, {escSignature = sig, escStatusWord = 64}) == nil)
  end
  data.escSignature = 0x4B
  for _, word in ipairs({false, "invalid", 0/0, math.huge, -math.huge, 1.5, 4294967296, -2147483649}) do
    check("invalid ESC data is silent", sample(1, {escStatusWord = word}) == nil)
  end
  data.escStatusWord = nil
  check("missing status is silent", sample(2) == nil)
  sample(3, {escStatusWord = 64})
  check("first error display completes", sample(6) == nil)
  check("repeat gap", sample(8.9) == nil)
  check("second error display", sample(9).kind == "esc_status" and e.esc.count == 2)
  check("identical error cannot exceed budget", sample(12) == nil and sample(100) == nil)
  sample(101, {escStatusWord = 0})
  check("new episode rearms", sample(102, {escStatusWord = 64}).count == 1)
  local settings = e.settings
  settings.esc_status_errors = false
  alerts.configure(e, settings)
  check("error filter cancels display", sample(103) == nil)
  settings.esc_status_warnings = false
  check("warning filter suppresses warning", sample(104, {escStatusWord = 8}) == nil)
  settings.esc_status_warning = false
  check("master switch suppresses error", sample(105, {escStatusWord = 64}) == nil)
end
do
  local e, data, sample = fixture({esc_status_warning = true, esc_status_seconds = 3})
  sample(0, {escSignature = 0x4B, escStatusWord = 64})
  sample(3)
  check("ESC repeat starts while condition holds", sample(6).count == 2)
  check("recovery stops an ongoing repeat", sample(7, {escStatusWord = 0}) == nil and e.esc.remaining == 0)
end
do
  local e, data, sample = fixture({esc_status_warning = true})
  sample(0, {escSignature = 0x4B, escStatusWord = 64})
  collectgarbage("collect"); collectgarbage("stop")
  local before = collectgarbage("count")
  local started = os.clock()
  for i = 1, 10000 do alerts.update(e, data, "inflight", i / 1000); alerts.current(e, i / 1000) end
  local growth = collectgarbage("count") - before
  collectgarbage("restart")
  check("unchanged ESC telemetry allocates no growing structures", growth < 2)
  print(string.format("ESC unchanged path: 10000 updates, heap growth %.3f KiB, %.3f ms", growth, (os.clock() - started) * 1000))
end

do
  local e, data, sample = fixture({esc_status_warning = true, rf_link_warning = true, rf_link_repeats = 1,
    esc_status_seconds = 3, low_fuel_warning = true})
  sample(0, {linkQuality = 20})
  sample(2)
  sample(3, {escSignature = 0x4B, escStatusWord = 64, fuelPercent = 0})
  sample(3.1, {escStatusWord = 0})
  check("one-sample ESC event survives behind RF", e.esc.remaining == 3 and not e.esc.condition)
  check("short ESC event gets its first display", sample(7, {linkQuality = 90}).kind == "esc_status")
  check("fuel resumes after short ESC event", sample(10).kind == "low_fuel")
  check("short event never repeats", e.esc.nextAt == nil)
  sample(11, {isArmed = false})
  check("flight end clears all ESC budgets", e.esc.remaining == 0 and e.esc.nextAt == nil)
end

-- A downgraded warning must not erase an error's initial visible budget.
do
  for _, signature in ipairs({0x4B, 0xA0}) do
    local errorWord = signature == 0x4B and 64 or 16
    local warningWord = signature == 0x4B and 8 or 2
    local e, data, sample = fixture({esc_status_warning = true, esc_status_seconds = 3})
    sample(0, {escSignature = signature, escStatusWord = errorWord})
    local errorText = e.esc.text
    check("downgrade preserves pending error " .. signature, sample(1, {escStatusWord = warningWord}).text == errorText and e.esc.remaining == 2)
    sample(2, {escStatusWord = 0})
    check("warning follows completed initial error " .. signature, sample(3).level == 2)
    check("recovered error and warning do not repeat " .. signature, sample(6) == nil and sample(20) == nil)
    sample(21, {escStatusWord = errorWord})
    sample(22, {escStatusWord = warningWord})
    check("disarm clears both severity budgets " .. signature, sample(23, {isArmed = false}) == nil and e.esc.remaining == 0 and e.escWarning.remaining == 0)
  end
end
do
  local e, data, sample = fixture({esc_status_warning = true, esc_status_seconds = 3, rf_link_warning = true, rf_link_repeats = 1})
  sample(0, {linkQuality = 20})
  sample(2)
  sample(3, {escSignature = 0x4B, escStatusWord = 64})
  sample(4, {escStatusWord = 8})
  sample(5, {escStatusWord = 0})
  check("RF preemption retains downgraded error", sample(7, {linkQuality = 90}).level == 3 and e.esc.remaining == 3)
  check("separate warning follows retained error", sample(10).level == 2)
  check("recovery ends both retained first displays", sample(13) == nil)
end

-- Persistent downgraded warnings retain their own finite repeat budget.
do
  local e, data, sample = fixture({esc_status_warning = true, esc_status_seconds = 3})
  sample(0, {escSignature = 0x4B, escStatusWord = 64})
  sample(1, {escStatusWord = 8})
  check("persistent warning waits for error", sample(3).level == 2)
  check("warning repeat gap follows visible time", sample(6) == nil)
  check("warning has its own repeat budget", sample(9).level == 2 and e.escWarning.count == 2 and e.esc.nextAt == nil)
  check("recovery stops warning repeat", sample(10, {escStatusWord = 0}) == nil)
end

-- Integrate the actual widget with session flight statistics against fake glasses.
local oldClock = os.clock
local now, draws, bitmaps = 0, 0, 0
local frame
local settings = {general = {temperature_unit = 0}, events = {},
  activelook = config.withDefaults({enabled = true, esc_temp_use_audio_limit = false, low_fuel_warning = true, low_fuel_seconds = 8, inflight_fuel_icon = true,
    esc_temp_warning = true, esc_temp_seconds = 3, governor_lost_warning = true, governor_lost_seconds = 3})}
local handlers = {}
local store = {load = function() return settings end,
  activelook = function(s) return config.withDefaults(s.activelook) end,
  temperatureUnit = function(s) return s.general.temperature_unit end}
local modules = {
  ["lib/bus.lua"] = {subscribe = function(k, f) handlers[k] = f; return f end, unsubscribe = function(k) handlers[k] = nil end},
  ["lib/settings_store.lua"] = store, ["lib/activelook_config.lua"] = config,
  ["lib/activelook_alerts.lua"] = alerts,
  ["lib/esc_status.lua"] = decoderModules["lib/esc_status.lua"],
  ["lib/engine_type.lua"] = assert(loadfile(root .. "lib/engine_type.lua"))(),
  ["lib/flight_stats.lua"] = assert(loadfile(root .. "lib/flight_stats.lua"))(),
}
package.loaded["rfsuite.lib.require"] = function(path) return assert(modules[path], path) end
local definition
system = {registerGlassesWidget = function(d) definition = d end}
glasses = {getWindowSize = function() return 304, 256 end,
  createLayout = function() return {clearAndDisplayExtended = function(self, args) frame = args; draws = draws + 1 end} end,
  bitmap = function() bitmaps = bitmaps + 1 end}
os.clock = function() return now end
local widgetSource
do
  local file = assert(io.open(root .. "widgets/activelook.lua", "rb"))
  widgetSource = file:read("a"); file:close()
  file = assert(io.open(root .. "../../bin/i18n/json/en.json", "rb"))
  local locale = file:read("a"); file:close()
  local english = {}
  for key, value in locale:gmatch('"(alert_[%w_]+)": {%s*"english": "(.-)"') do english[key] = value end
  widgetSource = widgetSource:gsub("@i18n%(widgets%.activelook%.([%w_]+)%)@", function(key)
    return assert(english[key], key)
  end)
end
assert(load(widgetSource, "@" .. root .. "widgets/activelook.lua"))().init()
local widget = definition.create()
local data = {connected = true, isArmed = true, governorState = 4, fuelPercent = 70,
  voltage = 24.8, current = 18, consumption = 1500, tempEsc = 30, rpm = 1800,
  batteryConfig = {cellCount = 6}, smartfuelModelType = 1}
local flight = modules["lib/flight_stats.lua"].new()
local readSensor = assert(loadfile(root .. "lib/live_sensors.lua"))().read
local function render(time)
  now = time
  data.flightState = flight:update(data, readSensor, now)
  handlers["session.update"](data)
  definition.wakeup(widget)
end
local function title() return frame.commands[1].text.text end
render(1); render(2)
check("inflight indicator shares the layout frame", bitmaps == 0 and widget.lastFuelIcon == 5
  and frame.commands[#frame.commands].bitmap.id == 5)
check("inflight indicator retains position", frame.commands[#frame.commands].bitmap.x == 0
  and frame.commands[#frame.commands].bitmap.y == 144)
local n = draws; render(2.1)
check("unchanged wakeup sends no frame", draws == n)
data.fuelPercent = 0; render(3)
check("widget renders real low-fuel overlay", title() == "BATTERY EMPTY" and widget.lastFuelIcon == nil)
local symbol
for _, c in ipairs(frame.commands) do if c.bitmap then symbol = c.bitmap.id end end
check("electric warning icon remains 21", symbol == 21)
render(4); symbol = nil
for _, c in ipairs(frame.commands) do if c.bitmap then symbol = c.bitmap.id end end
check("low-fuel icon blinks off", symbol == nil)
data.tempEsc = 95; render(5); render(7)
check("widget renders temperature warning", title() == "ESC TEMP HIGH" and frame.commands[2].text.text == "95°C")
check("automatic ESC warning includes thermometer", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 18)
settings.general.temperature_unit = 1; handlers["settings.update"](settings); render(7.1)
check("Fahrenheit rendering, Celsius trigger", frame.commands[2].text.text == "203°F" and frame.commands[#frame.commands].text.text == "LIMIT 194°F")
data.governorState = 6; render(8)
check("widget renders critical lost HS", title() == "WARNING!" and frame.commands[3].text.text == "RPM 1800")
render(11); check("widget resumes interrupted temperature", title() == "ESC TEMP HIGH")
render(13.1); check("widget resumes interrupted low fuel", title() == "BATTERY EMPTY")
data.fuelPercent = 50; data.tempEsc = 70; data.governorState = 4; render(14); render(30)
check("widget returns to normal layout and fuel indicator", title() ~= "BATTERY EMPTY" and title() ~= "ESC TEMP HIGH" and widget.lastFuelIcon == 4)
handlers["activelook.control"]({previewMode = "low_fuel"}); render(31)
check("settings preview retained", title() == "BATTERY EMPTY")
handlers["activelook.control"]({reset = true}); render(32)
check("save/reset keeps settings preview", title() == "BATTERY EMPTY")
handlers["activelook.control"]({previewMode = nil}); render(33)
check("leaving preview restores normal layout", title() ~= "BATTERY EMPTY")
data.isArmed = false; render(34)
check("disarm clears engine alert", widget.alertState.active == nil)
now = 35
handlers["activelook.control"]({previewMode = "esc_temp"}); render(35)
check("ESC preview works disarmed with live temperature", title() == "ESC TEMP HIGH" and frame.commands[2].text.text == "158°F")
local temperatureX = frame.commands[2].text.x
check("ESC preview draws thermometer ID 18", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 18)
local beforeBlink = draws
render(35.3); check("unchanged ESC preview sends no frame", draws == beforeBlink)
render(36)
check("ESC thermometer blinks off after one second", #frame.commands == 3 and frame.commands[2].text.x == temperatureX)
render(37)
check("ESC thermometer blinks on without shifting text", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 18
  and frame.commands[2].text.x == temperatureX)
settings.activelook.esc_temp_icon = false
handlers["settings.update"](settings); render(37.2)
check("ESC symbol can be disabled in preview", #frame.commands == 3)
local withoutSymbol = draws
render(38.2); check("disabled ESC icon does not cause blink redraws", draws == withoutSymbol)
settings.activelook.esc_temp_icon = true
handlers["settings.update"](settings); render(39.2)
check("ESC icon can be re-enabled", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 18)
handlers["activelook.control"]({previewMode = "governor_lost"}); render(40)
check("LOST HS preview shows live RPM without thermometer", title() == "WARNING!" and #frame.commands == 3 and frame.commands[3].text.text == "RPM 1800")
handlers["activelook.control"]({previewMode = "governor_status"}); render(41)
check("status preview starts with autorotation", frame.commands[2].text.text == "AUTOROTATION")
render(43); check("status preview renders bailout", frame.commands[2].text.text == "BAILOUT")
render(45); check("status preview cycles back to autorotation", frame.commands[2].text.text == "AUTOROTATION")
handlers["activelook.control"]({previewMode = nil}); render(46)
check("all preview types return to phase layout", title() ~= "GOVERNOR" and title() ~= "WARNING!")

now = 47; data.linkQuality = 38
handlers["activelook.control"]({previewMode = "rf_link"}); render(47)
check("RF preview renders native dB telemetry and threshold", title() == "RF LINK LOW"
  and frame.commands[2].text.text == "38dB" and frame.commands[#frame.commands].text.text == "LIMIT 42dB")
data.linkQualityIsPercent = true; data.linkQuality = 76; render(47.2)
check("RF preview uses percent value and matching limit", frame.commands[2].text.text == "76%" and frame.commands[#frame.commands].text.text == "LIMIT 80%")
check("RF preview includes symbol 16", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 16)
local linkX = frame.commands[2].text.x
local linkFrames = draws; render(47.4)
check("RF preview without changes does not redraw", draws == linkFrames)
render(48)
check("RF symbol blinks off after one second without moving text", #frame.commands == 3 and frame.commands[2].text.x == linkX)
render(49)
check("RF symbol blinks on after two seconds", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 16)

settings.activelook.rf_link_icon = false; handlers["settings.update"](settings); render(49.1)
check("RF symbol can be disabled without hiding warning", title() == "RF LINK LOW" and #frame.commands == 3
  and widget.alertSlots[2].reserveIconSpace == false)
settings.activelook.rf_link_icon = true; handlers["settings.update"](settings); render(49.2)
check("RF symbol can be enabled again", frame.commands[3].bitmap and frame.commands[3].bitmap.id == 16)
handlers["activelook.control"]({previewMode = nil}); render(50)
check("RF preview closes normally", title() ~= "RF LINK LOW")

data.isArmed = true; data.governorState = 4
for _, phase in ipairs({"postflight", "armed", "offline"}) do
  now = now + 0.1
  data.flightState = phase
  handlers["session.update"](data)
  definition.wakeup(widget)
  check("widget follows session phase " .. phase, widget.flightState == phase
    and widget.lastMode == modules["lib/flight_stats.lua"].layoutPhase(phase))
end

definition.close(widget)
check("close unsubscribes and releases caches", next(handlers) == nil and widget.overlayCache == nil and widget.layout == nil)
os.clock = oldClock

-- The new page uses the same persisted settings and converts C/F only at its boundary.
do
  -- The audio limit is the model's ESC warning level (Setup > Power > Alerts). The page gets it
  -- from the session.update snapshot, as the real session publishes it; it has no global `rfsuite`.
  local pageSettings = {general = {temperature_unit = 1}, events = {}, activelook = {}}
  local fields, ordered, panels, changes, line, preview = {}, {}, {}, 0, nil, nil
  local pageCleanup, setupButton, destination
  local staticFields = {}
  modules["lib/bus.lua"].publish = function(topic, action) preview = action.previewMode end
  modules["app/pages/settings_activelook_common.lua"] = {openPage = function(title, opts, build)
    pageCleanup = build(pageSettings, function() changes = changes + 1 end, function(fn) destination = fn end)
  end}
  local function field(get, set)
    local f = {get = get, set = set, enableCalls = 0,
      enable = function(self, value) self.enabled = value; self.enableCalls = self.enableCalls + 1 end,
      suffix = function(self, value) self.unit = value end,
      help = function(self, value) self.helpText = value end}
    fields[line] = f
    ordered[#ordered + 1] = f
    return f
  end
  form = {addLine = function(label) line = label:gsub("^%s+", ""); return label end,
    addBooleanField = function(l, slot, get, set) return field(get, set) end,
    addChoiceField = function(l, slot, choices, get, set) return field(get, set) end,
    addNumberField = function(l, slot, minimum, maximum, get, set) return field(get, set) end}
  form.getFieldSlots = function() return {{x = 0, y = 0, w = 480, h = 30}} end
  lcd = {getWindowSize = function() return 480, 320 end}
  form.addStaticText = function(label, rect, text)
    local f = {text = text, calls = 0, value = function(self, value) self.text = value; self.calls = self.calls + 1 end}
    staticFields[label] = f
    return f
  end
  form.addButton = function(label, rect, args)
    setupButton = {press = args.press, enable = function(self, enabled) self.enabled = enabled end}
    return setupButton
  end
  EVT_OPEN, EVT_CLOSE = 1001, 1002
  form.addExpansionPanel = function(title)
    local panel = {title = title, event = function(self, handler) self.handler = handler end,
      open = function(self, value) self.expanded = value; if self.handler then self.handler(value and EVT_OPEN or EVT_CLOSE) end end,
      addLine = function(self, label) return form.addLine(label) end}
    panels[#panels + 1] = panel
    return panel
  end
  assert(loadfile(root .. "app/pages/settings_activelook_alerts.lua"))().open({})
  -- Disconnected, as before: the snapshot only carries the model's alert levels.
  handlers["session.update"]({powerAlerts = {escTempWarn = 100}})
  check("six independently expandable alert groups", #panels == 6)
  local availability = staticFields[""]
  local function status(value) return "@i18n(app.modules.settings.activelook_esc_" .. value .. ")@" end
  check("offline capability is explicit and setup disabled", availability.text == status("offline") and not setupButton.enabled)
  setupButton.press(); check("offline setup cannot navigate", destination == nil)
  handlers["session.update"]({connected = true, escSignature = 0xFD, escStatusWord = 0})
  check("supported ESC is available and setup disabled", availability.text == "Hobbywing V5: " .. status("available") and not setupButton.enabled)
  setupButton.press(); check("available telemetry cannot open setup", destination == nil)
  local calls = availability.calls
  handlers["session.update"]({connected = true, escSignature = 0xFD, escStatusWord = 1})
  check("unchanged availability does not update UI", availability.calls == calls)
  handlers["session.update"]({connected = true, escSignature = 0xFD})
  check("missing status is not OK or unsupported", availability.text == "Hobbywing V5: " .. status("missing") and setupButton.enabled)
  handlers["session.update"]({connected = true, escSignature = 0x9B})
  check("known unsupported protocol needs no status sample", availability.text == "Hobbywing V4: " .. status("unsupported") and not setupButton.enabled)
  handlers["session.update"]({connected = true, escSignature = 0xD0, escStatusWord = 0})
  check("opaque protocol has generic capability", availability.text == "OMP Hobby: " .. status("generic") and not setupButton.enabled)
  handlers["session.update"]({connected = true, escSignature = 0x01, escStatusWord = 0})
  check("unknown ESC is explicit", availability.text == "@i18n(widgets.escstatus.unknown)@" and not setupButton.enabled)
  handlers["session.update"]({connected = true, isArmed = true})
  setupButton.press(); check("armed setup cannot navigate", not setupButton.enabled and destination == nil)
  handlers["session.update"]({connected = true, isArmed = false})
  setupButton.press(); check("setup uses guarded leave callback", type(destination) == "function")
  local realLoadfile, childOptions = loadfile
  loadfile = function(path, ...)
    if path == "app/pages/telemetry.lua" then return function() return {open = function(opts) childOptions = opts end} end end
    return realLoadfile(path, ...)
  end
  destination()
  loadfile = realLoadfile
  check("setup opens existing telemetry page with return route", childOptions and type(childOptions.onBack) == "function")

  check("Low Fuel initially open, other groups collapsed", panels[1].expanded
    and not panels[2].expanded and not panels[3].expanded and not panels[4].expanded and not panels[5].expanded and not panels[6].expanded)

  local function f(key) return assert(fields["@i18n(app.modules.settings." .. key .. ")@"], key) end
  check("Low Fuel is the first settings group", ordered[1] == f("activelook_low_fuel_warning"))
  check("merged page retains unlimited Low Fuel preview", preview == "low_fuel")
  check("Low Fuel dependents start disabled", not ordered[2].enabled and not ordered[4].enabled and not ordered[3].enabled and not ordered[5].enabled)
  ordered[1].set(true)
  check("Low Fuel enables only its own dependents", ordered[2].enabled and ordered[4].enabled and ordered[3].enabled and ordered[5].enabled)
  ordered[4].set(12); ordered[3].set(3); ordered[5].set(false)
  ordered[2].set(true)
  check("Fuel audio locks repeats and displays audio default", not ordered[3].enabled and ordered[3].get() == 1)
  pageSettings.events.smartfuelrepeats = 4
  check("locked Fuel repeats follow changed audio settings", not ordered[3].enabled and ordered[3].get() == 4)
  ordered[2].set(false)
  check("Fuel own repeat budget is preserved", ordered[3].enabled and ordered[3].get() == 3)
  check("merged Low Fuel settings retain persisted keys", pageSettings.activelook.low_fuel_seconds == 12
    and pageSettings.activelook.low_fuel_repeats == 3 and pageSettings.activelook.low_fuel_icon == false)
  changes = 0
  panels[2]:open(true)
  check("opening ESC selects its preview and closes Low Fuel", preview == "esc_temp" and not panels[1].expanded)
  panels[3]:open(true)
  check("ESC status group previews decoded status", preview == "esc_status" and not panels[2].expanded)
  check("ESC status dependents disabled by default", not ordered[13].enabled and not ordered[14].enabled and not ordered[15].enabled)
  ordered[12].set(true)
  check("ESC status enables dependent settings", ordered[13].enabled and ordered[14].enabled and ordered[15].enabled)
  local messages = f("activelook_esc_messages")
  check("ESC dropdown defaults to both severities", messages.get() == 1)
  check("required sensor hint is available as field help", messages.helpText == "@i18n(app.modules.settings.activelook_esc_telemetry_help)@")
  for choice = 1, 3 do
    messages.set(choice)
    check("ESC choice maps to persisted flags " .. choice, pageSettings.activelook.esc_status_errors == (choice == 1 or choice == 2)
      and pageSettings.activelook.esc_status_warnings == (choice == 1 or choice == 3))
    check("ESC choice reads persisted flags " .. choice, messages.get() == choice)
  end
  pageSettings.activelook.esc_status_errors, pageSettings.activelook.esc_status_warnings = true, false
  check("legacy error-only flags map to dropdown", messages.get() == 2)
  ordered[14].set(12); ordered[15].set(3); messages.set(3)
  local savedEsc = config.withDefaults(pageSettings.activelook)
  check("ESC status settings survive normalization", savedEsc.esc_status_warning and not savedEsc.esc_status_errors and savedEsc.esc_status_seconds == 12 and savedEsc.esc_status_repeats == 3)
  panels[4]:open(true)
  check("opening LOST HS switches preview exclusively", preview == "governor_lost" and not panels[3].expanded)
  panels[5]:open(true)
  check("RF link group previews its alert", preview == "rf_link" and not panels[4].expanded)
  panels[6]:open(true)
  check("opening governor selects status preview", preview == "governor_status" and not panels[5].expanded)
  panels[6]:open(false)
  check("closing last panel restores automatic display", preview == nil)
  local linkToggle = f("activelook_rf_link_warning")
  local linkLimit = f("activelook_rf_link_limit")
  check("link warning defaults off with 42 dB threshold", not linkToggle.get() and linkLimit.get() == 42 and linkLimit.unit == "dB" and not linkLimit.enabled)
  local linkIcon = ordered[23]
  check("RF symbol defaults on but disabled with warning", linkIcon.get() and not linkIcon.enabled)
  linkToggle.set(true); linkLimit.set(45)
  check("RF symbol becomes editable with warning", linkIcon.enabled)
  linkIcon.set(false)
  check("RF symbol setting is stored", pageSettings.activelook.rf_link_icon == false)
  check("RF threshold is enabled and stored", linkLimit.enabled and pageSettings.activelook.rf_link_limit == 45)
  changes = 0
  -- The session publishes the alert levels with every snapshot (session.lua), so the earlier
  -- status-only snapshots are followed by one that carries them again.
  handlers["session.update"]({connected = true, isArmed = false, powerAlerts = {escTempWarn = 100}})
  local esc = f("activelook_esc_temp_warning")
  local audio = f("activelook_use_audio_limit")
  local limit = f("activelook_esc_temp_limit")
  local escIcon = ordered[11]
  check("ESC symbol defaults on but disabled with warning", escIcon.get() and not escIcon.enabled)
  check("ESC warning defaults off in settings", not esc.get() and not limit.enabled)
  check("audio limit shown in Fahrenheit", limit.get() == 212 and limit.unit == "°F")
  esc.set(true)
  check("shared threshold stays read-only and symbol becomes editable", audio.enabled and not limit.enabled and not ordered[9].enabled and ordered[9].get() == 0 and escIcon.enabled)
  -- The last snapshot before this point was connected and disarmed; keep that state.
  handlers["session.update"]({connected = true, isArmed = false, powerAlerts = {escTempWarn = 110}})
  pageSettings.events.temp_esc_repeats = 4
  check("locked ESC fields follow changed audio settings", not limit.enabled and not ordered[9].enabled
    and limit.get() == 230 and ordered[9].get() == 4)
  audio.set(false)
  check("ESC own repeat budget survives inheritance", ordered[9].get() == 2)
  check("own limit and repeats editable", limit.enabled and ordered[9].enabled)
  limit.set(203)
  check("Fahrenheit input saved as Celsius", pageSettings.activelook.esc_temp_limit == 95)
  check("edited own limit display", limit.get() == 203)
  local count = limit.enableCalls
  esc.set(true)
  check("unchanged enabled state is not sent twice", limit.enableCalls == count)
  check("field changes activate existing save mechanism", changes == 4)
  ordered[9].set(0)
  check("ESC independent repeats accepts zero", pageSettings.activelook.esc_temp_repeats == 0)
  local normalized = config.withDefaults(pageSettings.activelook)
  check("ESC independent zero survives normalization", normalized.esc_temp_repeats == 0
    and config.alertRepeats(normalized, pageSettings.events, "esc_temp") == 0)
  pageCleanup()
  check("capability subscription is removed on close", handlers["session.update"] == nil)
end
-- Shared chrome compares only ActiveLook, without repeatedly normalizing the entire suite.
do
  local chrome, dirty, refresh, cleanup, dialog, leaveTo
  local saves, publishes = 0, 0
  local originalLoad, originalClone, originalSave, originalSame = store.load, store.clone, store.save, store.same
  local originalCommit = store.commit
  local pageSettings = {general = {temperature_unit = 0}, events = {}, activelook = config.withDefaults({})}
  store.load = function() return pageSettings end
  store.clone = function(s)
    local out = {}
    for section, values in pairs(s) do
      out[section] = {}
      for k, v in pairs(values) do out[section][k] = v end
    end
    return out
  end
  store.same = function() error("full-suite normalization must not run in the ActiveLook dirty check") end
  store.save = function(s) saves = saves + 1; return true end
  -- The page saves through commit(): one normalization, the table to publish and its baseline.
  store.commit = function(s) saves = saves + 1; return store.clone(s), store.clone(s) end
  modules["lib/bus.lua"].publish = function() publishes = publishes + 1 end
  modules["app/close_key.lua"] = {shouldHandleClose = function() return false end}
  modules["app/header.lua"] = {build = function(title, opts)
    chrome = opts
    return {setSaveEnabled = function(value) dirty = value end}
  end}
  modules["app/settings_save.lua"] = {reportFailure = function() error("unexpected save failure") end}
  modules["app/leave_confirm.lua"] = {args = function(opts) return opts end}
  modules["app/page_modules.lua"] = {releaseShared = function() end}
  form.clear = function() end
  form.openDialog = function(args) dialog = args end
  local common = assert(loadfile(root .. "app/pages/settings_activelook_common.lua"))()
  common.openPage("Alerts", {setCleanupHandler = function(f) if f then cleanup = f end end}, function(s, update, leave)
    refresh, leaveTo = update, leave
  end)
  check("shared page starts clean", dirty == false)
  pageSettings.activelook.governor_lost_warning = true; refresh()
  check("ActiveLook edit enables Save", dirty == true)
  chrome.onSave(); dialog.buttons[1].action()
  check("save resets dirty state", saves == 1 and dirty == false)
  check("save publishes settings/reset", publishes == 2)
  local navigated = false
  pageSettings.activelook.esc_status_warning = true; refresh()
  leaveTo(function() navigated = true end)
  check("shortcut asks before discarding edits", not navigated and dialog.canSave)
  dialog.save()
  check("shortcut save stays on page", not navigated and saves == 2)
  pageSettings.activelook.esc_status_seconds = 12; refresh()
  local canLeave = true
  leaveTo(function() navigated = true end, function() return canLeave end)
  canLeave = false
  dialog.discard()
  check("navigation guard rechecks after confirmation delay", not navigated)
  canLeave = true
  dialog.discard()
  check("discard shortcut navigates after cleanup", navigated)
  cleanup(); cleanup()
  check("shared cleanup is idempotent", publishes == 5)
  store.load, store.clone, store.save, store.same = originalLoad, originalClone, originalSave, originalSame
  store.commit = originalCommit
end

print(string.format("ActiveLook alerts: %d checks passed", checks))
