-- Tiny file-backed settings helper for Lite-only preferences.
--
-- Self-cache the helper table so repeated loadfile() calls do not duplicate
-- defaults and parser helpers. Callers still load/save their own snapshots.

if package.loaded["rfsuite.lib.settings_store"] then
  return package.loaded["rfsuite.lib.settings_store"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local ini = requireModule("lib/ini.lua")
local activelookConfig = requireModule("lib/activelook_config.lua")
local mspApiVersion = requireModule("lib/msp_api_version.lua")
local tableClone = requireModule("lib/table_clone.lua")
local dashboardThemes = requireModule("lib/dashboard_themes.lua")
local toolbarTargets = requireModule("lib/toolbar_targets.lua")

local SETTINGS_DIR = "SCRIPTS:/rfsuite.user"
local SETTINGS_PATH = SETTINGS_DIR .. "/settings.ini"

local DEFAULTS = {
  general = {
    telemetry_logging = true,
    log_sample_interval = 1,
    txbatt_type = 0,
    temperature_unit = 0,
    -- Red "Armed" bar across the top of the dashboard while armed (#2352).
    armed_warning = true,
    -- Default true (always confirm) to match this rewrite's own prior
    -- unconditional behavior in app/page_runtime.lua's confirmSave()/
    -- confirmReload() -- adding these as real toggles must not silently
    -- change what a pilot who never opens Settings sees.
    save_confirm = true,
    reload_confirm = true,
    -- Default true, matching master's own default (main.lua) -- the
    -- battery-profile chooser auto-prompts on connect when more than one
    -- profile is configured, same as master's showBatteryTypeStartup.
    battery_profile_startup = true,
    -- Default false, matching master's own default (main.lua) -- overwriting
    -- the pilot's Ethos model name with the FC's craft name is a real,
    -- visible side effect that shouldn't happen until opted into.
    syncname = false,
    -- How much of the menu the pilot sees (issue #2898): "beginner", "intermediate" or
    -- "advanced". Beginner for a new install and for a settings file written before the levels
    -- existed alike. Only a file that is there but could not be read keeps every entry for the
    -- moment; load() decides that, see UNREAD_USER_LEVEL.
    user_level = "beginner",
  },
  -- The flight log (#2345): Tools -> Flight log -> Settings. Off by default, as in the EdgeTX
  -- suite: nothing is written to the card until the pilot switches it on. An arm shorter than
  -- min_seconds is a spool-up check rather than a flight and is not logged; 0 logs every arm.
  flightlog = {
    enabled = false,
    min_seconds = 30,
  },
  developer = {
    developer_mode = false,
    debug_logs = false,
    log_msp = false,
    memory_logs = false,
    -- Simulator-only (see tasks/session.lua's runHandshake()): which
    -- fixture to hand the MSP_API_VERSION handshake read, to exercise the
    -- dashboard's unsupported-firmware-family state on demand. "invalid"
    -- or one of lib/msp_api_version.lua's own SIMULATABLE_VERSIONS
    -- entries; defaults to the newest of those.
    simulated_api_version = mspApiVersion.SIMULATABLE_VERSIONS[#mspApiVersion.SIMULATABLE_VERSIONS],
  },
  events = {
    armflags = true,
    governor = true,
    voltage = true,
    voltage_repeat_interval = 10,
    -- Announce a main pack that has gone while the FC stays alive on a BEC or
    -- a backup battery (issue #2310). Off by default: it only means anything
    -- for a model carrying a backup guard or a separate receiver pack, and it
    -- needs both a pack voltage and a BEC voltage to be readable at all.
    main_power_lost = false,
    -- Seconds a low pack reading must hold before the alarm fires, so a
    -- momentary 3D voltage sag is not called out (issue #2309). 0 disables
    -- the filter; default 2.0.
    voltage_hold = 2.0,
    -- What the low-voltage callout speaks: 0 alert tone only, 1 total pack
    -- voltage, 2 average cell voltage (issue #2309).
    voltage_callout = 0,
    -- Announce the telemetry link going and coming back, but only while the
    -- model is armed (issue #2311). On by default: the armed gate is what keeps
    -- a bench power-down silent, so what is left is a link loss with the rotors
    -- turning -- the one event here a pilot must not have to notice himself.
    telemetry_lost = true,
    -- Announce that a flight's Tune Advisor data is saved on the radio
    -- (tasks/tune_history.lua, some 15 s after a disarm). On by default: until
    -- then the data is only in the flight controller's RAM, and unplugging the
    -- pack loses it, so this is the pilot's cue that the pack can come out.
    tune_saved = true,
    pid_profile = true,
    rate_profile = true,
    battery_profile = true,
    -- On Connect, as in the EdgeTX suite (#2880). Pack Not Full judges the pack once per connection
    -- and speaks when it is not full, below the full cell voltage less the margin (mV per cell).
    -- initial_fuel speaks the SmartFuel level once after connecting.
    pack_not_full = false,
    pack_not_full_margin = 0,
    initial_fuel = true,
    -- FC status callouts (lib/system_alerts.lua, tasks/audio_events.lua).
    status_gyro = true,
    status_gps = true,
    status_blackbox = true,
    -- Off by default: "control limit" can be chatty in 3D flight.
    status_saturation = false,
    smartfuel = true,
    smartfuelcallout = 0,
    smartfuelrepeats = 1,
    smartfuelhaptic = false,
    -- Repeats per alert episode (0 = as long as the condition holds, as before) and the vibration
    -- of each group. The defaults keep what each group did before (#2312): ESC temperature, RX
    -- voltage and a lost link vibrated; the voltage alarm did not.
    voltage_repeats = 0,
    voltage_haptic = false,
    rx_voltage_repeats = 0,
    rx_voltage_haptic = true,
    temp_esc_repeats = 0,
    temp_esc_haptic = true,
    telemetry_lost_haptic = true,
    temp_esc = false,
    -- The ESC temperature warning level moved to Setup > Power > Alerts, per model (issue #2880),
    -- with the BEC and RX alert switches and thresholds. These keys stay here only as the source
    -- of the one-time move in lib/model_preferences.lua; no Audio > Events page offers them.
    escalertvalue = 90,
    bec_voltage = false,
    becalertvalue = 6.5,
    rx_voltage = false,
    -- The value the RX alert used before the move (7.4). lib/model_preferences.lua migrateAlerts
    -- keeps it for a model that had the alert on; the per-model default is 7.5 (EdgeTX).
    rxalertvalue = 7.4,
    -- Millivolts per cell above the warning line that the pack must come back to before the low
    -- voltage alert counts as cleared (issue #2880, EdgeTX voltage_reset). 100 is 0.1 V per cell.
    voltage_reset = 100,
    -- MCU (flight controller) temperature, warning and critical levels in degrees (#2880).
    mcu_temperature = false,
    mcu_threshold = 80,
    mcu_critical = 95,
    -- ESC load: the current as a percentage of the speed controller's limit, spoken when it holds
    -- at or above a level for esc_load_hold seconds (#2880).
    esc_load = false,
    esc_load_warn = 80,
    esc_load_critical = 100,
    esc_load_hold = 5,
    -- A second, finer fuel callout below a level (#2880). 0 is off.
    fuel_finer_below = 0,
    fuel_finer_step = 5,
    -- One switch per governor state, under the governor master switch. All on, as before.
    governor_state_off = true,
    governor_state_idle = true,
    governor_state_spoolup = true,
    governor_state_recovery = true,
    governor_state_active = true,
    governor_state_thr_off = true,
    governor_state_lost_hs = true,
    governor_state_autorot = true,
    governor_state_bailout = true,
    governor_state_bypass = true,
    adj_f = false,
    adj_v = false,
    craft_name = false,
    -- Rescue start and end, each under a switch of its own (#2880, as the EdgeTX suite). Both off
    -- by default, so a radio that never opens the Rescue page announces nothing new.
    rescue_active = false,
    rescue_off = false,
  },
  timer = {
    timeraudioenable = false,
    elapsedalertmode = 0,
    prealerton = false,
    postalerton = false,
    prealertinterval = 10,
    prealertperiod = 30,
    postalertinterval = 10,
    postalertperiod = 30,
  },
  dashboard = {
    theme = "default",
    use_same_theme = true,
    theme_preflight = "system/default",
    theme_inflight = "system/default",
    theme_postflight = "system/default",
    -- Toolbar slots (lib/toolbar_targets.lua). Listed here so the save keeps them:
    -- withDefaults() drops keys that have no default. The ids come from DEFAULT_SLOTS,
    -- the one place the default layout is written down.
    toolbar_slot_1 = toolbarTargets.DEFAULT_SLOTS[1],
    toolbar_slot_2 = toolbarTargets.DEFAULT_SLOTS[2],
    toolbar_slot_3 = toolbarTargets.DEFAULT_SLOTS[3],
    toolbar_slot_4 = toolbarTargets.DEFAULT_SLOTS[4],
    toolbar_slot_5 = toolbarTargets.DEFAULT_SLOTS[5],
  },
  activelook = activelookConfig.DEFAULTS,
}

local function normalizeDashboardTheme(value, allowDisabled, default)
  if allowDisabled and (value == nil or value == "" or value == "nil" or value == 0 or value == "0") then
    return "nil"
  end

  if type(value) ~= "string" then value = default end
  value = tostring(value or "")
  if value == "" or value == "nil" then value = default end

  return dashboardThemes.path(value) or default
end

local function dashboardThemeKey(value)
  return dashboardThemes.key(value) or DEFAULTS.dashboard.theme
end

local settings_store = {
  PATH = SETTINGS_PATH,
}

local function safeMkdir(path)
  if os and os.mkdir then pcall(os.mkdir, path) end
end

local function coerceBool(value, default)
  if value == nil then return default end
  if value == true or value == "true" or value == 1 or value == "1" then return true end
  if value == false or value == "false" or value == 0 or value == "0" then return false end
  return default
end

local function clampNumber(value, default, min, max)
  value = tonumber(value)
  if not value then value = default end
  if value < min then value = min end
  if value > max then value = max end
  return value
end

local function coerceEnum(value, default, allowed)
  if type(value) == "string" and allowed[value] then return value end
  return default
end

-- The user levels (issue #2898), lowest first. A menu entry's minLevel in app/menu_data.lua is
-- an index into this list.
local USER_LEVELS = {"beginner", "intermediate", "advanced"}
local USER_LEVEL_RANK = {beginner = 1, intermediate = 2, advanced = 3}
-- The level while a settings file that is there could not be read: the pilot's own level is
-- unknown, and hiding nothing is the safe guess until a later read gets it.
local UNREAD_USER_LEVEL = "advanced"

local SIMULATED_API_VERSION_MODES = {invalid = true}
for _, version in ipairs(mspApiVersion.SIMULATABLE_VERSIONS) do
  SIMULATED_API_VERSION_MODES[version] = true
end

-- The finer fuel callout's level and step lists (#2880). 0 is off for the level.
local FUEL_FINER_BELOW_VALUES = {[0] = true, [10] = true, [15] = true, [20] = true, [25] = true, [30] = true, [40] = true, [50] = true}
local FUEL_FINER_STEP_VALUES = {[1] = true, [2] = true, [5] = true}

-- The governor states that have a switch, in the order the firmware numbers them.
local GOVERNOR_STATE_KEYS = {
  "governor_state_off", "governor_state_idle", "governor_state_spoolup", "governor_state_recovery",
  "governor_state_active", "governor_state_thr_off", "governor_state_lost_hs", "governor_state_autorot",
  "governor_state_bailout", "governor_state_bypass",
}

local function normalizeEvents(values)
  local events = tableClone.shallow(DEFAULTS.events)
  values = type(values) == "table" and values or {}
  for key, value in pairs(values) do events[key] = value end
  events.armflags = coerceBool(events.armflags, DEFAULTS.events.armflags)
  events.governor = coerceBool(events.governor, DEFAULTS.events.governor)
  events.voltage = coerceBool(events.voltage, DEFAULTS.events.voltage)
  events.voltage_repeat_interval = clampNumber(events.voltage_repeat_interval, DEFAULTS.events.voltage_repeat_interval, 5, 120)
  events.main_power_lost = coerceBool(events.main_power_lost, DEFAULTS.events.main_power_lost)
  events.voltage_hold = clampNumber(events.voltage_hold, DEFAULTS.events.voltage_hold, 0, 10)
  events.voltage_callout = clampNumber(events.voltage_callout, DEFAULTS.events.voltage_callout, 0, 2)
  events.telemetry_lost = coerceBool(events.telemetry_lost, DEFAULTS.events.telemetry_lost)
  events.tune_saved = coerceBool(events.tune_saved, DEFAULTS.events.tune_saved)
  events.pid_profile = coerceBool(events.pid_profile, DEFAULTS.events.pid_profile)
  events.rate_profile = coerceBool(events.rate_profile, DEFAULTS.events.rate_profile)
  events.battery_profile = coerceBool(events.battery_profile, DEFAULTS.events.battery_profile)
  events.pack_not_full = coerceBool(events.pack_not_full, DEFAULTS.events.pack_not_full)
  events.pack_not_full_margin = clampNumber(events.pack_not_full_margin, DEFAULTS.events.pack_not_full_margin, 0, 500)
  events.initial_fuel = coerceBool(events.initial_fuel, DEFAULTS.events.initial_fuel)
  events.status_gyro = coerceBool(events.status_gyro, DEFAULTS.events.status_gyro)
  events.status_gps = coerceBool(events.status_gps, DEFAULTS.events.status_gps)
  events.status_blackbox = coerceBool(events.status_blackbox, DEFAULTS.events.status_blackbox)
  events.status_saturation = coerceBool(events.status_saturation, DEFAULTS.events.status_saturation)
  events.smartfuel = coerceBool(events.smartfuel, DEFAULTS.events.smartfuel)
  events.smartfuelcallout = clampNumber(events.smartfuelcallout, DEFAULTS.events.smartfuelcallout, 0, 50)
  events.smartfuelrepeats = clampNumber(events.smartfuelrepeats, DEFAULTS.events.smartfuelrepeats, 1, 10)
  events.smartfuelhaptic = coerceBool(events.smartfuelhaptic, DEFAULTS.events.smartfuelhaptic)
  for _, group in ipairs({"voltage", "rx_voltage", "temp_esc"}) do
    events[group .. "_repeats"] = clampNumber(events[group .. "_repeats"], 0, 0, 10)
  end
  for _, group in ipairs({"voltage", "rx_voltage", "temp_esc", "telemetry_lost"}) do
    events[group .. "_haptic"] = coerceBool(events[group .. "_haptic"], DEFAULTS.events[group .. "_haptic"])
  end
  events.temp_esc = coerceBool(events.temp_esc, DEFAULTS.events.temp_esc)
  events.escalertvalue = clampNumber(events.escalertvalue, DEFAULTS.events.escalertvalue, 60, 300)
  events.bec_voltage = coerceBool(events.bec_voltage, DEFAULTS.events.bec_voltage)
  events.becalertvalue = clampNumber(events.becalertvalue, DEFAULTS.events.becalertvalue, 3.0, 15.0)
  events.rx_voltage = coerceBool(events.rx_voltage, DEFAULTS.events.rx_voltage)
  events.rxalertvalue = clampNumber(events.rxalertvalue, DEFAULTS.events.rxalertvalue, 3.0, 15.0)
  events.adj_f = coerceBool(events.adj_f, DEFAULTS.events.adj_f)
  events.adj_v = coerceBool(events.adj_v, DEFAULTS.events.adj_v)
  events.craft_name = coerceBool(events.craft_name, DEFAULTS.events.craft_name)
  events.rescue_active = coerceBool(events.rescue_active, DEFAULTS.events.rescue_active)
  events.rescue_off = coerceBool(events.rescue_off, DEFAULTS.events.rescue_off)
  events.voltage_reset = clampNumber(events.voltage_reset, DEFAULTS.events.voltage_reset, 50, 500)
  events.mcu_temperature = coerceBool(events.mcu_temperature, DEFAULTS.events.mcu_temperature)
  events.mcu_threshold = clampNumber(events.mcu_threshold, DEFAULTS.events.mcu_threshold, 40, 150)
  events.mcu_critical = clampNumber(events.mcu_critical, DEFAULTS.events.mcu_critical, 40, 150)
  events.esc_load = coerceBool(events.esc_load, DEFAULTS.events.esc_load)
  events.esc_load_warn = clampNumber(events.esc_load_warn, DEFAULTS.events.esc_load_warn, 10, 200)
  events.esc_load_critical = clampNumber(events.esc_load_critical, DEFAULTS.events.esc_load_critical, 10, 200)
  events.esc_load_hold = clampNumber(events.esc_load_hold, DEFAULTS.events.esc_load_hold, 0, 30)
  -- The finer fuel level is one of a fixed list; anything else reads as off (0).
  events.fuel_finer_below = FUEL_FINER_BELOW_VALUES[tonumber(events.fuel_finer_below)] and tonumber(events.fuel_finer_below) or 0
  events.fuel_finer_step = FUEL_FINER_STEP_VALUES[tonumber(events.fuel_finer_step)] and tonumber(events.fuel_finer_step) or 5
  for _, state in ipairs(GOVERNOR_STATE_KEYS) do
    events[state] = coerceBool(events[state], DEFAULTS.events[state])
  end
  return events
end

local function normalizeTimer(values)
  local timer = tableClone.shallow(DEFAULTS.timer)
  values = type(values) == "table" and values or {}
  for key, value in pairs(values) do timer[key] = value end
  timer.timeraudioenable = coerceBool(timer.timeraudioenable, DEFAULTS.timer.timeraudioenable)
  timer.elapsedalertmode = clampNumber(timer.elapsedalertmode, DEFAULTS.timer.elapsedalertmode, 0, 3)
  timer.prealerton = coerceBool(timer.prealerton, DEFAULTS.timer.prealerton)
  timer.postalerton = coerceBool(timer.postalerton, DEFAULTS.timer.postalerton)
  timer.prealertinterval = clampNumber(timer.prealertinterval, DEFAULTS.timer.prealertinterval, 10, 30)
  timer.prealertperiod = clampNumber(timer.prealertperiod, DEFAULTS.timer.prealertperiod, 30, 90)
  timer.postalertinterval = clampNumber(timer.postalertinterval, DEFAULTS.timer.postalertinterval, 10, 30)
  timer.postalertperiod = clampNumber(timer.postalertperiod, DEFAULTS.timer.postalertperiod, 30, 90)
  return timer
end

local function normalize(settings)
  settings.general = settings.general or {}
  settings.general.telemetry_logging = coerceBool(settings.general.telemetry_logging, DEFAULTS.general.telemetry_logging)
  settings.general.log_sample_interval = clampNumber(settings.general.log_sample_interval, DEFAULTS.general.log_sample_interval, 1, 10)
  settings.general.txbatt_type = clampNumber(settings.general.txbatt_type, DEFAULTS.general.txbatt_type, 0, 2)
  settings.general.temperature_unit = clampNumber(settings.general.temperature_unit, DEFAULTS.general.temperature_unit, 0, 1)
  settings.general.armed_warning = coerceBool(settings.general.armed_warning, DEFAULTS.general.armed_warning)
  settings.general.save_confirm = coerceBool(settings.general.save_confirm, DEFAULTS.general.save_confirm)
  settings.general.reload_confirm = coerceBool(settings.general.reload_confirm, DEFAULTS.general.reload_confirm)
  settings.general.battery_profile_startup = coerceBool(settings.general.battery_profile_startup, DEFAULTS.general.battery_profile_startup)
  settings.general.syncname = coerceBool(settings.general.syncname, DEFAULTS.general.syncname)
  settings.general.user_level = coerceEnum(settings.general.user_level, DEFAULTS.general.user_level, USER_LEVEL_RANK)

  settings.flightlog = settings.flightlog or {}
  settings.flightlog.enabled = coerceBool(settings.flightlog.enabled, DEFAULTS.flightlog.enabled)
  settings.flightlog.min_seconds = clampNumber(settings.flightlog.min_seconds, DEFAULTS.flightlog.min_seconds, 0, 600)

  settings.developer = settings.developer or {}
  settings.developer.developer_mode = coerceBool(settings.developer.developer_mode, DEFAULTS.developer.developer_mode)
  settings.developer.debug_logs = coerceBool(settings.developer.debug_logs, DEFAULTS.developer.debug_logs)
  settings.developer.log_msp = coerceBool(settings.developer.log_msp, DEFAULTS.developer.log_msp)
  settings.developer.memory_logs = coerceBool(settings.developer.memory_logs, DEFAULTS.developer.memory_logs)
  settings.developer.simulated_api_version = coerceEnum(settings.developer.simulated_api_version, DEFAULTS.developer.simulated_api_version, SIMULATED_API_VERSION_MODES)

  settings.events = normalizeEvents(settings.events)
  settings.timer = normalizeTimer(settings.timer)

  settings.dashboard = settings.dashboard or {}
  local defaultTheme = normalizeDashboardTheme(settings.dashboard.theme_preflight or settings.dashboard.theme, false, DEFAULTS.dashboard.theme_preflight)
  settings.dashboard.use_same_theme = coerceBool(settings.dashboard.use_same_theme, DEFAULTS.dashboard.use_same_theme)
  settings.dashboard.theme_preflight = normalizeDashboardTheme(settings.dashboard.theme_preflight or settings.dashboard.theme, false, defaultTheme)
  settings.dashboard.theme_inflight = normalizeDashboardTheme(settings.dashboard.theme_inflight or settings.dashboard.theme_preflight or settings.dashboard.theme, false, settings.dashboard.theme_preflight)
  settings.dashboard.theme_postflight = normalizeDashboardTheme(settings.dashboard.theme_postflight or settings.dashboard.theme_preflight or settings.dashboard.theme, false, settings.dashboard.theme_preflight)
  if settings.dashboard.use_same_theme then
    settings.dashboard.theme_inflight = settings.dashboard.theme_preflight
    settings.dashboard.theme_postflight = settings.dashboard.theme_preflight
  end
  settings.dashboard.theme = dashboardThemeKey(settings.dashboard.theme_preflight)

  -- withDefaults already owns a separate copy of every section.
  activelookConfig.normalize(settings.activelook)
  return settings
end

-- Sections whose keys the suite's schema does not fix, so the key check below does not prune
-- inside them: activelook decides its keys in activelook_config.withDefaults.
local SELF_SCHEMA = {activelook = true}

-- Audio switches: the schema defines which sensor keys are supported.
-- Switch values are serialized as "category,member" source identifiers.
local ALLOWED_SWITCH_KEYS = {
  altitude = true,
  bec_voltage = true,
  consumption = true,
  current = true,
  rpm = true,
  smartfuel = true,
  temp_esc = true,
  throttle_percent = true,
  voltage = true,
}

-- Each dashboard theme keeps its own preferences in a section named after the theme ("dashboard.bastion"),
-- so those sections belong to the theme and are kept whole. A section the suite no longer has is
-- still dropped.
local function themeSection(section)
  return type(section) == "string" and section:match("^dashboard%.%S+$") ~= nil
end

-- Merges what was read over the schema's defaults. What the schema does not define is dropped: a
-- section the suite no longer has, and a key an older release wrote (#2325). Saving goes through
-- here too, so a stale key leaves the file the next time settings are saved.
function settings_store.withDefaults(settings)
  local merged = tableClone.nested(DEFAULTS)
  settings = settings or {}
  for section, values in pairs(settings) do
    if type(values) == "table" and themeSection(section) then
      merged[section] = {}
      for key, value in pairs(values) do merged[section][key] = value end
    elseif section == "switches" and type(values) == "table" then
      local sw = {}
      for key, value in pairs(values) do
        if ALLOWED_SWITCH_KEYS[key] and type(value) == "string" and value:match("^%s*%-?%d+%s*,%s*%-?%d+%s*$") then
          sw[key] = value:match("^%s*(.-)%s*$")
        end
      end
      if next(sw) ~= nil then
        merged.switches = sw
      end
    elseif DEFAULTS[section] ~= nil and type(values) == "table" then
      merged[section] = merged[section] or {}
      for key, value in pairs(values) do
        if SELF_SCHEMA[section] or DEFAULTS[section][key] ~= nil then
          merged[section][key] = value
        end
      end
    end
  end
  return normalize(merged)
end

-- The settings as last read from the file, shared by every load(). Parsing and
-- normalizing the file costs about 40% of the 20000 instructions Ethos allows
-- one callback, more with every saved theme section, and a connect loads the
-- settings several times: uncached, a model switch ended in "Max instructions
-- count reached". Never handed out: load() returns a copy.
local cached = nil
local reader = nil   -- loadStep()'s half-read file
local unreadable = false -- loadStep() found no file or a read error; load() retries
local LINES_PER_STEP = 60

local function dropReader()
  if not reader then return end
  ini.close_reader(reader)
  reader = nil
end

local function closeQuietly(file)
  pcall(function() file:close() end)
end

-- Whether the radio has no settings file at all (issue #2898), asked only once
-- the file could not be opened. A failed open is not proof of that: a busy card
-- fails too, and a pilot with a stored level must not drop to Beginner, nor have
-- his next save write it. So the file must be missing -- ENOENT, or a failed open
-- with neither a code nor a message -- and no staged save may have survived
-- either: atomicWrite.commit removes the live file before its second rename, so a
-- power loss there leaves only settings.ini.tmp behind.
-- ENOENT is errno 2 in most C libraries, the test startupGlassesEnabled() below
-- makes. The Ethos simulator, a WebAssembly build, numbers it 44 and reports the
-- same message, so the message counts too.
-- The rule lives in lib/ini.lua, shared with lib/model_preferences.lua. The settings level
-- (see load) uses it; the startup glasses gate takes only ENOENT (see startupGlassesEnabled).
local isNoSuchFile = ini.is_no_such_file
local isMissing = ini.is_missing

local function isFileMissing()
  local file, message, code = io.open(SETTINGS_PATH, "rb")
  if file then
    closeQuietly(file)
    return false
  end
  if not isMissing(code, message) then return false end
  local temp = io.open(requireModule("lib/atomic_write.lua").tempPath(SETTINGS_PATH), "rb")
  if temp then
    closeQuietly(temp)
    return false
  end
  return true
end

-- The settings file is there but was not read to its end (issue #2923). A save would write
-- the defaults over it, so nothing is written until a load reads the file again. A missing file
-- is not this, even with a staged copy beside it (isFileMissing's temp check): that copy must
-- not block every later save.
local keepFile = false

-- The tables load() handed out while keepFile was set: defaults for a file that is there but was
-- not read. A page keeps such a table. A later read that succeeds clears keepFile, and a commit of
-- that table would then write the defaults over the settings the page never read (#2923). So a
-- table from an unread file stays refused: its owner reloads the file to get a table it may save.
-- Weak keys: a table that is no longer used is collected.
local refusedSnapshots = setmetatable({}, {__mode = "k"})

-- Whether a read of the settings file that gave `data` and `err` leaves a file that is there.
local function fileIsThere(data, err)
  if data ~= nil then return err ~= nil end
  local reader, openError, code = ini.open_reader(SETTINGS_PATH)
  if reader then
    ini.close_reader(reader)
    return true
  end
  return not isMissing(code, openError)
end

-- The caller owns the result and may change it.
function settings_store.load()
  if not cached then
    dropReader()
    safeMkdir(SETTINGS_DIR)
    local data, err = ini.load_ini_file(SETTINGS_PATH)
    keepFile = fileIsThere(data, err)
    local settings = settings_store.withDefaults(data or {})
    -- A file that is there but could not be read, or only part of it, may hold a level the
    -- read did not reach (issue #2898). No file, or a whole file without a level, is Beginner.
    local general = data and data.general
    local levelRead = type(general) == "table" and general.user_level ~= nil
    if not levelRead and (err or (not data and not isFileMissing())) then
      settings.general.user_level = UNREAD_USER_LEVEL
    end
    -- No file, or only part of it: good enough for now, not to be kept.
    if not data or err then
      if keepFile then refusedSnapshots[settings] = true end
      return settings
    end
    cached = settings
  end
  return tableClone.nested(cached)
end

-- One value of the settings, read without a copy: `getter` is one of the
-- accessors below (syncNameEnabled, audioEvents, ...), which return a value or
-- a table of their own, so the shared table never leaves this module. load()
-- copies every section to answer one question.
function settings_store.read(getter)
  if cached then return getter(cached) end
  return getter(settings_store.load())
end

-- One slice of the file read that load() would otherwise do in one go. Returns
-- true once load() is cheap, or when there is nothing it can read ahead. The background task calls it every tick, so the
-- file is also read again, in slices, after a save.
function settings_store.loadStep()
  if cached or unreadable then return true end
  if not reader then
    safeMkdir(SETTINGS_DIR)
    local openError, code
    reader, openError, code = ini.open_reader(SETTINGS_PATH)
    unreadable = reader == nil
    if unreadable then
      -- Refused, not missing: the same guard as load() (#2923).
      keepFile = not isMissing(code, openError)
      return true
    end
  end
  if not reader.done then
    local _, err = ini.read_lines(reader, LINES_PER_STEP)
    if err then
      reader = nil
      unreadable = true
      keepFile = true
    end
    return unreadable
  end
  local data = reader.data
  reader = nil
  cached = settings_store.withDefaults(data)
  keepFile = false
  return true
end

-- Startup only needs this flag. Loading and normalizing every setting here can
-- exhaust Ethos's init instruction budget as saved dashboard sections grow.
-- Stream without building tables, keeping the INI reader's last-value-wins rule.
-- Reads two keys of the [activelook] section: register_glasses (the ETHOS Glasses menu switch,
-- which the suite registers at boot) and enabled (the Rotorflight ActiveLook switch). Returns
-- both as booleans.
local function readStartupGlasses(file)
  local section, registerValue, enabledValue
  while true do
    local line, err = file:read("L")
    if not line then
      if err then error(err, 0) end
      break
    end
    line = line:match("^%s*(.-)%s*$")
    local heading = line:match("^%[(.+)%]$")
    if heading then
      section = heading:match("^%s*(.-)%s*$")
    elseif section == "activelook" then
      local saved = line:match("^register_glasses%s-=%s-(.*)$")
      if saved then registerValue = tonumber(saved) or saved end
      saved = line:match("^enabled%s-=%s-(.*)$")
      if saved then enabledValue = tonumber(saved) or saved end
    end
  end
  return coerceBool(registerValue, activelookConfig.DEFAULTS.register_glasses),
    coerceBool(enabledValue, activelookConfig.DEFAULTS.enabled)
end

-- Returns register_glasses and enabled, both booleans (see readStartupGlasses).
function settings_store.startupGlassesEnabled()
  local file, openError, code = io.open(SETTINGS_PATH, "rb")
  if not file then
    -- Only ENOENT means no saved preference exists (isNoSuchFile). An open that returns
    -- no code is not taken as missing here: the preference may be unreadable, and the
    -- widget must then load as before. Unknown failures must reach main.init's guarded
    -- boot diagnostic too.
    if isNoSuchFile(code, openError) then
      return activelookConfig.DEFAULTS.register_glasses, activelookConfig.DEFAULTS.enabled
    end
    error(openError or "Cannot open glasses settings file", 0)
  end
  local ok, registerValue, enabledValue = pcall(readStartupGlasses, file)
  local closed, err = file:close()
  if not ok then error(registerValue, 0) end
  -- ETHOS close() returns no values on success; standard Lua returns true.
  if closed == false or (closed == nil and err ~= nil) then
    error(err or "Cannot close glasses settings file", 0)
  end
  return registerValue, enabledValue
end

-- Writes a table that withDefaults() has already normalized.
local function writeNormalized(normalized)
  -- A file that is there but was not read is not written over (#2923).
  if keepFile then return false end
  safeMkdir(SETTINGS_DIR)
  -- Read back rather than kept: the file turns "5" into 5.
  cached = nil
  unreadable = false
  dropReader()
  return ini.save_ini_file(SETTINGS_PATH, normalized)
end

function settings_store.save(settings)
  if refusedSnapshots[settings] then return false end
  return writeNormalized(settings_store.withDefaults(settings))
end

-- A settings page's Save (issue #2892). Normalizes once: the table returned first is the
-- one to publish, the second a copy of it for the page's baseline. Returns nil when the
-- file cannot be written. Normalizing again for each copy ran a Save past the instruction
-- limit of its callback.
function settings_store.commit(settings)
  if refusedSnapshots[settings] then return nil end
  local normalized = settings_store.withDefaults(settings)
  if not writeNormalized(normalized) then return nil end
  return normalized, tableClone.nested(normalized)
end

function settings_store.clone(settings)
  return tableClone.nested(settings_store.withDefaults(settings))
end

function settings_store.same(a, b)
  a = settings_store.withDefaults(a)
  b = settings_store.withDefaults(b)
  for section, values in pairs(a) do
    for key, value in pairs(values) do
      if not b[section] or b[section][key] ~= value then return false end
    end
  end
  for section, values in pairs(b) do
    for key in pairs(values) do
      if not a[section] or a[section][key] == nil then return false end
    end
  end
  return true
end

-- `type(section) == "table" and section.key or nil` looks equivalent to an
-- explicit index but isn't: when section.key is itself boolean false, `and`
-- short-circuits to false, and `false or nil` then discards it in favor of
-- nil -- silently losing a real "off" value to whatever the caller's own
-- default happens to be. Every getter below reads a field that can
-- legitimately be false, so they go through this instead.
local function fieldValue(section, key)
  if type(section) ~= "table" then return nil end
  return section[key]
end

-- Telemetry logging (the CSV log of each flight, LOGS:/rfsuite/telemetry) is on by default; the
-- pilot can switch it off in Settings > General.
function settings_store.loggingEnabled(settings)
  local general = type(settings) == "table" and settings.general or nil
  return coerceBool(fieldValue(general, "telemetry_logging"), DEFAULTS.general.telemetry_logging) == true
end

function settings_store.loggingSampleInterval(settings)
  local general = type(settings) == "table" and settings.general or nil
  return clampNumber(fieldValue(general, "log_sample_interval"), DEFAULTS.general.log_sample_interval, 1, 10)
end

-- Whether a finished flight is written to the flight log, and the shortest flight that is.
function settings_store.flightLogPolicy(settings)
  local flightlog = type(settings) == "table" and settings.flightlog or nil
  local enabled = coerceBool(fieldValue(flightlog, "enabled"), DEFAULTS.flightlog.enabled) == true
  local minSeconds = clampNumber(fieldValue(flightlog, "min_seconds"), DEFAULTS.flightlog.min_seconds, 0, 600)
  return enabled, minSeconds
end

function settings_store.temperatureUnit(settings)
  local general = type(settings) == "table" and settings.general or nil
  return clampNumber(fieldValue(general, "temperature_unit"), DEFAULTS.general.temperature_unit, 0, 1)
end

function settings_store.saveConfirmEnabled(settings)
  local general = type(settings) == "table" and settings.general or nil
  return coerceBool(fieldValue(general, "save_confirm"), DEFAULTS.general.save_confirm) == true
end

function settings_store.reloadConfirmEnabled(settings)
  local general = type(settings) == "table" and settings.general or nil
  return coerceBool(fieldValue(general, "reload_confirm"), DEFAULTS.general.reload_confirm) == true
end

function settings_store.armedWarningEnabled(settings)
  local general = type(settings) == "table" and settings.general or nil
  return coerceBool(fieldValue(general, "armed_warning"), DEFAULTS.general.armed_warning) == true
end

function settings_store.batteryProfileStartupEnabled(settings)
  local general = type(settings) == "table" and settings.general or nil
  return coerceBool(fieldValue(general, "battery_profile_startup"), DEFAULTS.general.battery_profile_startup) == true
end

function settings_store.syncNameEnabled(settings)
  local general = type(settings) == "table" and settings.general or nil
  return coerceBool(fieldValue(general, "syncname"), DEFAULTS.general.syncname) == true
end

-- The user levels, lowest first, and the one a settings table holds as its index in that list
-- (1 beginner, 2 intermediate, 3 advanced).
settings_store.USER_LEVELS = USER_LEVELS

function settings_store.userLevelRank(settings)
  local general = type(settings) == "table" and settings.general or nil
  return USER_LEVEL_RANK[fieldValue(general, "user_level")] or USER_LEVEL_RANK[DEFAULTS.general.user_level]
end

function settings_store.developerModeEnabled(settings)
  local developer = type(settings) == "table" and settings.developer or nil
  return coerceBool(fieldValue(developer, "developer_mode"), DEFAULTS.developer.developer_mode) == true
end

function settings_store.debugLogsEnabled(settings)
  local developer = type(settings) == "table" and settings.developer or nil
  return coerceBool(fieldValue(developer, "debug_logs"), DEFAULTS.developer.debug_logs) == true
end

function settings_store.mspLogsEnabled(settings)
  local developer = type(settings) == "table" and settings.developer or nil
  return coerceBool(fieldValue(developer, "log_msp"), DEFAULTS.developer.log_msp) == true
end

function settings_store.memoryLogsEnabled(settings)
  local developer = type(settings) == "table" and settings.developer or nil
  return coerceBool(fieldValue(developer, "memory_logs"), DEFAULTS.developer.memory_logs) == true
end

function settings_store.simulatedApiVersionMode(settings)
  local developer = type(settings) == "table" and settings.developer or nil
  return coerceEnum(fieldValue(developer, "simulated_api_version"), DEFAULTS.developer.simulated_api_version, SIMULATED_API_VERSION_MODES)
end

function settings_store.audioEvents(settings)
  return normalizeEvents(type(settings) == "table" and settings.events or nil)
end

function settings_store.audioTimer(settings)
  return normalizeTimer(type(settings) == "table" and settings.timer or nil)
end

function settings_store.audioSwitches(settings)
  -- The switches section has no defaults to merge. Keep this cheap because the
  -- background audio-switch task calls it from a tight Ethos scheduler slice.
  return tableClone.shallow(type(settings) == "table" and settings.switches or nil)
end

-- A switch announcement's value as tasks/audio_switches.lua reads it: "category,member", two
-- numbers, the source the switch is. Returns both numbers, or nil for anything else. The one
-- rule for whether a switch counts: the background task loads that module only when one does.
function settings_store.parseAudioSwitch(value)
  if type(value) ~= "string" then return nil end
  local category, member = value:match("([^,]+),([^,]+)")
  category, member = tonumber(category), tonumber(member)
  if not category or not member then return nil end
  return category, member
end

-- True when at least one switch announcement is configured. Reads the section in place, without
-- a copy: the background task asks on every settings.update, mostly for pilots without switches.
function settings_store.audioSwitchesConfigured(settings)
  local switches = type(settings) == "table" and settings.switches or nil
  if type(switches) ~= "table" then return false end
  for _, value in pairs(switches) do
    if settings_store.parseAudioSwitch(value) then return true end
  end
  return false
end

function settings_store.dashboard(settings)
  settings = settings_store.withDefaults(settings)
  return tableClone.shallow(settings.dashboard)
end

-- Reads one theme's section. withDefaults() passes a theme section through without
-- normalizing it, so this reads the section directly and returns the same values (#2893).
-- The widget calls it on every settings change; normalizing the whole table cost ~4500
-- instructions a call.
function settings_store.dashboardTheme(settings, theme)
  local section = "dashboard." .. tostring(theme or "")
  local values = type(settings) == "table" and settings[section] or nil
  if type(values) ~= "table" or not themeSection(section) then values = nil end
  return tableClone.shallow(values)
end

function settings_store.setDashboardTheme(settings, theme, values)
  if type(settings) ~= "table" then return end
  local section = "dashboard." .. tostring(theme or "")
  settings[section] = tableClone.shallow(values)
end

function settings_store.activelook(settings)
  settings = settings_store.withDefaults(settings)
  return tableClone.shallow(settings.activelook)
end

package.loaded["rfsuite.lib.settings_store"] = settings_store
return settings_store
