-- Per-flight-controller model preferences stored on the radio.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local ini = requireModule("lib/ini.lua")
local tableClone = requireModule("lib/table_clone.lua")
local settingsStore = requireModule("lib/settings_store.lua")

local ROOT_DIR = "SCRIPTS:/rfsuite.user"
local MODELS_DIR = ROOT_DIR .. "/models"

local DEFAULTS = {
  general = {
    flightcount = 0,
    lastflighttime = 0,
    totalflighttime = 0,
    batterylocalcalculation = 1,
  },
  battery = {
    smartfuel_model_type = 0,
    smartfuel_source = 0,
    stabilize_delay = 1500,
    stable_window = 15,
    voltage_fall_limit = 5,
    fuel_drop_rate = 10,
    sag_multiplier_percent = 70,
    sag_multiplier = 0.7,
    calc_local = 0,
    alert_type = 0,
    becalertvalue = 6.5,
    rxalertvalue = 7.5,
    flighttime = 300,
    -- The speed controller's own current limit in whole amps. 0 is "not set": an
    -- ESC family that reports no limit, and no page has stored one yet (#2355).
    esc_current_limit = 0,
    -- Who stored that figure: "page" (an ESC page read it from its ESC), "preferences" (typed
    -- in on Setup > Power > Preferences), or "" with no figure on file. Only a page's figure is
    -- cleared by a page that finds its ESC reports no limit (#2744).
    esc_current_limit_origin = "",
  },
  -- The ESC temperature levels of this model, Warning and Critical, in Celsius (#2880). The alert
  -- itself is switched on in Audio > Events; the levels are the aircraft's, as in the EdgeTX suite.
  esc_temp = {
    warn = 90,
    critical = 110,
  },
  -- What the flight controller calls itself (MSP_NAME), kept next to its preferences so
  -- the radio can name a model with no link up (lib/known_models.lua). Empty until a
  -- connection has delivered both the UID and the name.
  craft = {
    name = "",
  },
}

local CRAFT_NAME_MAX = 32

-- The ESC temperature levels, in Celsius, as the EdgeTX suite bounds them (#2880).
local ESC_TEMP_MIN = 60
local ESC_TEMP_MAX = 300

local model_preferences = {}

model_preferences.MODELS_DIR = MODELS_DIR

local function safeMkdir(path)
  if os and os.mkdir then pcall(os.mkdir, path) end
end

local function sanitizeId(value)
  value = tostring(value or "unknown")
  value = value:gsub("[^%w%._%-]", "_")
  if value == "" then value = "unknown" end
  return value
end

local function clampNumber(value, default, min, max)
  value = tonumber(value)
  if not value then value = default end
  if value < min then value = min end
  if value > max then value = max end
  return math.floor(value + 0.5)
end

local function clampDecimal(value, default, min, max)
  value = tonumber(value)
  if not value then value = default end
  if value < min then value = min end
  if value > max then value = max end
  return math.floor((value * 10) + 0.5) / 10
end

-- Control characters out, ends trimmed, length capped. The firmware name is raw bytes.
local function cleanName(value)
  if value == nil then return "" end
  local name = tostring(value):gsub("[%c\127]", "")
  return (name:match("^%s*(.-)%s*$")):sub(1, CRAFT_NAME_MAX)
end

-- lib/ini.lua reads "007", "0x10" and "1e3" back as numbers and "true" as a boolean, so a
-- name written bare would not survive a round trip. On disk it sits inside quotes; in
-- memory it is the plain string, and only load()/save() cross that border.
local function unquoteName(raw)
  raw = tostring(raw or "")
  local inner = raw:match('^"(.*)"$')
  if inner ~= nil then return inner end
  return raw
end

local function toDisk(prefs)
  local disk = ini.merge_ini_tables(prefs, {})
  disk.craft.name = '"' .. disk.craft.name .. '"'
  return disk
end

local function normalize(prefs)
  prefs.craft = prefs.craft or {}
  prefs.craft.name = cleanName(prefs.craft.name)

  prefs.general = prefs.general or {}
  prefs.general.flightcount = clampNumber(prefs.general.flightcount, DEFAULTS.general.flightcount, 0, 1000000000)
  prefs.general.lastflighttime = clampNumber(prefs.general.lastflighttime, DEFAULTS.general.lastflighttime, 0, 1000000000)
  prefs.general.totalflighttime = clampNumber(prefs.general.totalflighttime, DEFAULTS.general.totalflighttime, 0, 1000000000)
  prefs.general.batterylocalcalculation = clampNumber(prefs.general.batterylocalcalculation, DEFAULTS.general.batterylocalcalculation, 0, 1)

  prefs.battery = prefs.battery or {}
  prefs.battery.smartfuel_model_type = clampNumber(prefs.battery.smartfuel_model_type, DEFAULTS.battery.smartfuel_model_type, 0, 2)
  prefs.battery.flighttime = clampNumber(prefs.battery.flighttime, DEFAULTS.battery.flighttime, 0, 3600)
  prefs.battery.alert_type = clampNumber(prefs.battery.alert_type, DEFAULTS.battery.alert_type, 0, 2)
  prefs.battery.becalertvalue = clampDecimal(prefs.battery.becalertvalue, DEFAULTS.battery.becalertvalue, 3.0, 15.0)
  prefs.battery.rxalertvalue = clampDecimal(prefs.battery.rxalertvalue, DEFAULTS.battery.rxalertvalue, 3.0, 15.0)
  prefs.battery.esc_current_limit = clampNumber(prefs.battery.esc_current_limit, DEFAULTS.battery.esc_current_limit, 0, 1000)
  local origin = prefs.battery.esc_current_limit_origin
  if origin ~= "page" and origin ~= "preferences" then origin = "" end
  prefs.battery.esc_current_limit_origin = origin

  prefs.esc_temp = prefs.esc_temp or {}
  -- One decimal, so a level typed in Fahrenheit reads back as typed (195 °F is 90.6 °C, not 91).
  prefs.esc_temp.warn = clampDecimal(prefs.esc_temp.warn, DEFAULTS.esc_temp.warn, ESC_TEMP_MIN, ESC_TEMP_MAX)
  prefs.esc_temp.critical = clampDecimal(prefs.esc_temp.critical, DEFAULTS.esc_temp.critical, ESC_TEMP_MIN, ESC_TEMP_MAX)
  -- A critical level below the warning one is pulled up to it: the pair is ordered, not refused.
  if prefs.esc_temp.critical < prefs.esc_temp.warn then prefs.esc_temp.critical = prefs.esc_temp.warn end
  return prefs
end

function model_preferences.pathFor(mcuId)
  return MODELS_DIR .. "/" .. sanitizeId(mcuId) .. ".ini"
end

-- The tables load() handed out for a file that is there but was not read (#2923). Their owner
-- keeps them, and a later read of the file can succeed while they are still in use: a save of
-- such a table would then write the defaults over what the session never read. So a table from
-- an unread file stays refused, and so does each table derived from it by withDefaults (the
-- setters of this module). Weak keys: a table that is no longer used is collected.
local refusedSnapshots = setmetatable({}, {__mode = "k"})

function model_preferences.withDefaults(prefs)
  local normalized = normalize(ini.merge_ini_tables(prefs or {}, DEFAULTS))
  if prefs and refusedSnapshots[prefs] then refusedSnapshots[normalized] = true end
  return normalized
end

-- A model file that is there but could not be read this session (#2923). The defaults are used
-- for the session, and nothing is written over the file: neither the migration on load nor a
-- save from the session, which keeps the same table. Only a missing file gets the defaults
-- written. The rule is ini.is_missing, the one settings_store.lua uses: ENOENT (errno 2, or 44 with
-- the message on the Ethos simulator). A failed open with neither a code nor a message is missing
-- too; "Permission denied" without a code is not.
local unreadable = {}

local isMissing = ini.is_missing

-- Returns the stored table, and whether the file is there but could not be read. When the
-- reader cannot open the file, open_reader says why (its error and code).
local function readExisting(path)
  local data, err = ini.load_ini_file(path)
  if data == nil then
    local reader, openError, code = ini.open_reader(path)
    if reader then
      -- It opens now, so the first read did not get it: refuse the write all the same.
      ini.close_reader(reader)
      return {}, true
    end
    if isMissing(code, openError) then return {}, false end
    return {}, true
  end
  if err then return data, true end
  return data, false
end

function model_preferences.load(mcuId)
  safeMkdir(ROOT_DIR)
  safeMkdir(MODELS_DIR)

  local path = model_preferences.pathFor(mcuId)
  local existing, readFailed = readExisting(path)
  unreadable[path] = readFailed or nil
  if existing.craft and existing.craft.name ~= nil then
    existing.craft.name = unquoteName(existing.craft.name)
  end
  local prefs = model_preferences.withDefaults(existing)
  if readFailed then refusedSnapshots[prefs] = true end
  local changed = not ini.ini_tables_equal(existing, DEFAULTS)
  local legacy = nil
  if existing.battery == nil or existing.battery.bec_alert == nil or existing.esc_temp == nil then
    legacy = settingsStore.audioEvents(settingsStore.load())
  end
  if existing.battery == nil or existing.battery.bec_alert == nil then
    model_preferences.migrateAlerts(prefs, legacy)
    changed = true
  end
  if existing.esc_temp == nil then
    model_preferences.migrateEscTemp(prefs, legacy)
    changed = true
  end
  if changed and not readFailed then
    ini.save_ini_file(path, toDisk(prefs))
  end
  return prefs, path
end

function model_preferences.save(path, prefs)
  -- A file that could not be read is not written over (#2923). The path's mark goes with the next
  -- successful read of the path; a table from the refused read keeps its own mark.
  if unreadable[path] or refusedSnapshots[prefs] then return false end
  safeMkdir(ROOT_DIR)
  safeMkdir(MODELS_DIR)
  return ini.save_ini_file(path, toDisk(model_preferences.withDefaults(prefs)))
end

-- Record the name the flight controller reported. Returns the prefs and whether they
-- changed, so the caller writes only when it has to. An empty name never replaces a
-- stored one: a board that answered with nothing has not been renamed to nothing.
function model_preferences.setCraftName(prefs, name)
  prefs = model_preferences.withDefaults(prefs)
  name = cleanName(name)
  if name == "" or name == prefs.craft.name then return prefs, false end
  prefs.craft.name = name
  return prefs, true
end

-- The same name read out of a table lib/ini.lua returned for a store that is not loaded
-- (lib/known_models.lua), so the quoting stays in this file.
function model_preferences.craftNameOf(raw)
  local name = cleanName(unquoteName(raw and raw.craft and raw.craft.name))
  if name ~= "" then return name end
  return nil
end

function model_preferences.clone(prefs)
  return tableClone.nested(model_preferences.withDefaults(prefs))
end

function model_preferences.stats(prefs)
  prefs = model_preferences.withDefaults(prefs)
  return {
    flightcount = prefs.general.flightcount,
    lastflighttime = prefs.general.lastflighttime,
    totalflighttime = prefs.general.totalflighttime,
  }
end

function model_preferences.setStats(prefs, stats)
  prefs = model_preferences.withDefaults(prefs)
  stats = stats or {}
  prefs.general.flightcount = clampNumber(stats.flightcount, prefs.general.flightcount, 0, 1000000000)
  prefs.general.lastflighttime = clampNumber(stats.lastflighttime, prefs.general.lastflighttime, 0, 1000000000)
  prefs.general.totalflighttime = clampNumber(stats.totalflighttime, prefs.general.totalflighttime, 0, 1000000000)
  return prefs
end

function model_preferences.timerTarget(prefs)
  prefs = model_preferences.withDefaults(prefs)
  return clampNumber(prefs.battery.flighttime, DEFAULTS.battery.flighttime, 0, 3600)
end

function model_preferences.setTimerTarget(prefs, value)
  prefs = model_preferences.withDefaults(prefs)
  prefs.battery.flighttime = clampNumber(value, prefs.battery.flighttime, 0, 3600)
  return prefs
end

function model_preferences.smartfuelModelType(prefs)
  prefs = model_preferences.withDefaults(prefs)
  return clampNumber(prefs.battery.smartfuel_model_type, DEFAULTS.battery.smartfuel_model_type, 0, 2)
end

function model_preferences.setSmartfuelModelType(prefs, value)
  prefs = model_preferences.withDefaults(prefs)
  prefs.battery.smartfuel_model_type = clampNumber(value, prefs.battery.smartfuel_model_type, 0, 2)
  return prefs
end

-- The BEC and RX voltage alerts of this model (Setup > Power > Alerts). Each has its own switch
-- and threshold, so both can be on at once, as they were in Audio > Events before (issue #2880).
function model_preferences.powerAlerts(prefs)
  prefs = model_preferences.withDefaults(prefs)
  return {
    flighttime = clampNumber(prefs.battery.flighttime, DEFAULTS.battery.flighttime, 0, 3600),
    becAlert = prefs.battery.bec_alert == true,
    rxAlert = prefs.battery.rx_alert == true,
    becalertvalue = clampDecimal(prefs.battery.becalertvalue, DEFAULTS.battery.becalertvalue, 3.0, 15.0),
    rxalertvalue = clampDecimal(prefs.battery.rxalertvalue, DEFAULTS.battery.rxalertvalue, 3.0, 15.0),
    escTempWarn = prefs.esc_temp.warn,
    escTempCritical = prefs.esc_temp.critical,
  }
end

function model_preferences.setPowerAlerts(prefs, alerts)
  prefs = model_preferences.withDefaults(prefs)
  alerts = alerts or {}
  prefs.battery.flighttime = clampNumber(alerts.flighttime, prefs.battery.flighttime, 0, 3600)
  prefs.battery.bec_alert = alerts.becAlert == true
  prefs.battery.rx_alert = alerts.rxAlert == true
  prefs.battery.becalertvalue = clampDecimal(alerts.becalertvalue, prefs.battery.becalertvalue, 3.0, 15.0)
  prefs.battery.rxalertvalue = clampDecimal(alerts.rxalertvalue, prefs.battery.rxalertvalue, 3.0, 15.0)
  prefs.esc_temp.warn = clampDecimal(alerts.escTempWarn, prefs.esc_temp.warn, ESC_TEMP_MIN, ESC_TEMP_MAX)
  prefs.esc_temp.critical = clampDecimal(alerts.escTempCritical, prefs.esc_temp.critical, ESC_TEMP_MIN, ESC_TEMP_MAX)
  return prefs
end

-- Moves the BEC and RX alert settings into this model, once. A model file without a bec_alert
-- key has never been through here. Until now the alerts were read from the radio-wide Audio >
-- Events store (legacy below); the Setup > Power > Alerts values (alert_type, becalertvalue,
-- rxalertvalue) were saved and never read. So the pilot's choices in both places carry over: an
-- alert that was on in Audio > Events, or chosen on the Setup page, is on for this model, and the
-- threshold it was set to is kept. Repeat and vibration stay in Audio > Events.
function model_preferences.migrateAlerts(prefs, legacy)
  local battery = prefs.battery
  legacy = legacy or {}
  battery.bec_alert = legacy.bec_voltage == true or battery.alert_type == 1
  battery.rx_alert = legacy.rx_voltage == true or battery.alert_type == 2
  if legacy.bec_voltage == true then
    battery.becalertvalue = clampDecimal(legacy.becalertvalue, battery.becalertvalue, 3.0, 15.0)
  end
  if legacy.rx_voltage == true then
    battery.rxalertvalue = clampDecimal(legacy.rxalertvalue, battery.rxalertvalue, 3.0, 15.0)
  end
  return prefs
end

-- Moves the ESC temperature alert into this model, once. Until now the warning level was one
-- radio-wide value (Audio > Events, escalertvalue) that every model shared, so each model takes
-- it as its own warning level and nothing changes for the pilot. The critical level is new: the
-- EdgeTX default, pulled up to the warning level where that is higher.
function model_preferences.migrateEscTemp(prefs, legacy)
  legacy = legacy or {}
  prefs.esc_temp.warn = clampDecimal(legacy.escalertvalue, DEFAULTS.esc_temp.warn, ESC_TEMP_MIN, ESC_TEMP_MAX)
  prefs.esc_temp.critical = math.max(DEFAULTS.esc_temp.critical, prefs.esc_temp.warn)
  return prefs
end

-- The speed controller's current limit in whole amps, or nil where none is on file. Zero is how
-- "not set" is stored, so it is never a limit: read back as one, every current would be an
-- overload.
function model_preferences.escCurrentLimit(prefs)
  prefs = model_preferences.withDefaults(prefs)
  local amps = clampNumber(prefs.battery.esc_current_limit, DEFAULTS.battery.esc_current_limit, 0, 1000)
  if amps == 0 then return nil end
  return amps
end

-- Who stored the figure: "page", "preferences", or "" when none is on file.
function model_preferences.escCurrentLimitOrigin(prefs)
  return model_preferences.withDefaults(prefs).battery.esc_current_limit_origin
end

-- Stores the limit in whole amps, with its origin ("page" or "preferences"; "page" when not
-- given). nil or zero clears it back to "not set", and the origin with it.
function model_preferences.setEscCurrentLimit(prefs, amps, origin)
  prefs = model_preferences.withDefaults(prefs)
  prefs.battery.esc_current_limit = clampNumber(amps, 0, 0, 1000)
  if prefs.battery.esc_current_limit == 0 then
    prefs.battery.esc_current_limit_origin = ""
  elseif origin == "preferences" then
    prefs.battery.esc_current_limit_origin = "preferences"
  else
    prefs.battery.esc_current_limit_origin = "page"
  end
  return prefs
end

return model_preferences
