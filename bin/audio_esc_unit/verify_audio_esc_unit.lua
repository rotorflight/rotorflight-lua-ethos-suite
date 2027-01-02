-- Behaviour check for the ESC temperature levels on Setup -> Power -> Alerts (#2880, #2662):
-- on a radio set to Fahrenheit the Warning and Critical levels are shown and typed in Fahrenheit,
-- with a °F suffix and the range converted, while what is saved is Celsius to one decimal. So a
-- value typed in °F reads back as typed after a save and a reopen.
--
-- Run it:
--     lua5.4 bin/audio_esc_unit/verify_audio_esc_unit.lua
--     lua5.4 bin/audio_esc_unit/verify_audio_esc_unit.lua --self-test
--
-- Drives the real app/pages/power_alerts.lua. The form widgets, the header, the bus, the
-- settings store and the model preferences are stubbed; the model preferences stub keeps what
-- the page saves, so a reopen reads it back as the real module would store it.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SRC = ROOT .. "/src/rfsuite"
local PAGE_PATH = SRC .. "/app/pages/power_alerts.lua"

TEXT_LEFT = 0

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. detail .. ")") or ""))
end

local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local function deepcopy(t)
  if type(t) ~= "table" then return t end
  local out = {}
  for k, v in pairs(t) do out[k] = deepcopy(v) end
  return out
end

-- ---------------------------------------------------------------------------
-- Stubs. The per-scenario state: the radio's unit, the model's saved levels, the
-- fields the page built, the bus handlers, and the last dialog the page opened.
-- ---------------------------------------------------------------------------
local store = {general = {temperature_unit = 0}}
local levels = {warn = 90, critical = 110}
local lastSaved = nil
local published = {}
local fields = {}
local handlers = {}
local dialog = nil
local headerOpts = nil

local stubs = {
  ["lib/bus.lua"] = {
    publish = function(topic) published[#published + 1] = topic end,
    subscribe = function(topic, fn) handlers[topic] = fn end,
    unsubscribe = function(topic) handlers[topic] = nil end,
  },
  ["app/close_key.lua"] = {shouldHandleClose = function() return false end},
  ["app/header.lua"] = {build = function(_, opts)
    headerOpts = opts
    return {
      setSaveEnabled = function() end, setReloadEnabled = function() end,
      focusSave = function() end, focusReload = function() end,
    }
  end},
  ["app/settings_save.lua"] = {reportFailure = function() error("the save was refused") end},
  ["app/leave_confirm.lua"] = {args = function(a) return a end},
  ["lib/settings_store.lua"] = {
    load = function() return store end,
    temperatureUnit = function(settings) return settings.general.temperature_unit end,
  },
  ["lib/model_preferences.lua"] = {
    load = function() return {}, "stub.ini" end,
    powerAlerts = function()
      return {flighttime = 300, becAlert = false, rxAlert = false, becalertvalue = 6.5,
        rxalertvalue = 7.5, escTempWarn = levels.warn, escTempCritical = levels.critical}
    end,
    setPowerAlerts = function(prefs, alerts)
      lastSaved = deepcopy(alerts)
      levels.warn = alerts.escTempWarn
      -- As lib/model_preferences.lua: a critical level below the warning level is raised to it.
      levels.critical = math.max(alerts.escTempCritical, alerts.escTempWarn)
      return prefs
    end,
    save = function() return true end,
  },
}

package.loaded["rfsuite.lib.require"] = function(name)
  if stubs[name] then return stubs[name] end
  return assert(loadfile(SRC .. "/" .. name))()
end

form = {
  clear = function() end,
  invalidate = function() end,
  addLine = function(label) return {label = label} end,
  addNumberField = function(line, _, minimum, maximum, getter, setter)
    local field = {label = line.label, min = minimum, max = maximum, get = getter, set = setter}
    function field:suffix(text) self.suffixText = text end
    function field:decimals(n) self.decimalsValue = n end
    function field:enable(on) self.enabled = on end
    fields[#fields + 1] = field
    return field
  end,
  addBooleanField = function(_, _, getter, setter)
    return {get = getter, set = setter, enable = function() end}
  end,
  openDialog = function(args) dialog = args end,
}

-- Opens the page for a radio unit (0 Celsius, 1 Fahrenheit) and a model with the given levels,
-- the way the page does once the flight controller has answered.
local function openPage(unit, warn, critical, source)
  store = {general = {temperature_unit = unit}}
  levels = {warn = warn, critical = critical}
  lastSaved = nil
  fields = {}
  handlers = {}
  local page = source and assert(load(source, "@" .. PAGE_PATH))() or dofile(PAGE_PATH)
  page.open({})
  handlers["session.update"]({mcuId = "model-1"})
  return fields
end

local function fieldAt(list, key)
  for _, field in ipairs(list) do
    if field.label and field.label:find(key, 1, true) then return field end
  end
  return nil
end

-- Save as the pilot does: the header's Save, then OK in the dialog.
local function saveNow()
  dialog = nil
  headerOpts.onSave()
  if dialog and dialog.buttons then dialog.buttons[1].action() end
end

-- ---------------------------------------------------------------------------
-- Fahrenheit: shown and typed in °F, saved in °C to one decimal.
-- ---------------------------------------------------------------------------
print("Fahrenheit radio")
do
  local list = openPage(1, 90, 110)
  local warn = fieldAt(list, "esc_temp_warning")
  check("the warning level is shown with a °F suffix", warn and warn.suffixText == "°F",
    "suffix=" .. tostring(warn and warn.suffixText))
  check("the range is 140 to 572 °F (60 to 300 °C)", warn and warn.min == 140 and warn.max == 572,
    "range=" .. tostring(warn and warn.min) .. ".." .. tostring(warn and warn.max))
  check("the stored 90 °C is shown as 194 °F", warn and warn.get() == 194, "shown=" .. tostring(warn and warn.get()))
  local critical = fieldAt(list, "esc_temp_critical")
  check("the stored 110 °C is shown as 230 °F", critical and critical.get() == 230,
    "shown=" .. tostring(critical and critical.get()))

  warn.set(212)
  saveNow()
  check("typing 212 °F saves 100 °C", lastSaved and math.abs(lastSaved.escTempWarn - 100) < 1e-9,
    "saved=" .. tostring(lastSaved and lastSaved.escTempWarn))

  list = openPage(1, levels.warn, levels.critical)
  check("and reads back as 212 °F after a reopen", fieldAt(list, "esc_temp_warning").get() == 212,
    "shown=" .. tostring(fieldAt(list, "esc_temp_warning").get()))

  fieldAt(list, "esc_temp_warning").set(195)
  saveNow()
  check("typing 195 °F saves 90.6 °C, one decimal, not a rounded 91",
    lastSaved and math.abs(lastSaved.escTempWarn - 90.6) < 1e-9,
    "saved=" .. tostring(lastSaved and lastSaved.escTempWarn))
  list = openPage(1, levels.warn, levels.critical)
  check("and 195 °F reads back as 195 °F", fieldAt(list, "esc_temp_warning").get() == 195,
    "shown=" .. tostring(fieldAt(list, "esc_temp_warning").get()))

  -- 248 °F is 120 °C, a value the model does not hold yet (its default is 110 °C = 230 °F).
  -- Saving an unchanged value leaves the page clean and saves nothing, so the check would pass
  -- even if the critical setter did nothing.
  fieldAt(list, "esc_temp_critical").set(248)
  saveNow()
  check("typing 248 °F saves 120 °C", lastSaved and math.abs(lastSaved.escTempCritical - 120) < 1e-9,
    "saved=" .. tostring(lastSaved and lastSaved.escTempCritical))
  list = openPage(1, levels.warn, levels.critical)
  check("the critical level round-trips at 248 °F", fieldAt(list, "esc_temp_critical").get() == 248,
    "shown=" .. tostring(fieldAt(list, "esc_temp_critical").get()))
end

-- ---------------------------------------------------------------------------
-- Celsius: unchanged.
-- ---------------------------------------------------------------------------
print("Celsius radio")
do
  local list = openPage(0, 90, 110)
  local warn = fieldAt(list, "esc_temp_warning")
  check("the warning level is shown with a °C suffix", warn and warn.suffixText == "°C",
    "suffix=" .. tostring(warn and warn.suffixText))
  check("the range is 60 to 300 °C", warn and warn.min == 60 and warn.max == 300,
    "range=" .. tostring(warn and warn.min) .. ".." .. tostring(warn and warn.max))
  check("the stored 90 °C is shown as 90", warn and warn.get() == 90, "shown=" .. tostring(warn and warn.get()))
  warn.set(75)
  saveNow()
  local saved = lastSaved
  check("typing 75 saves 75 °C", saved and saved.escTempWarn == 75,
    "saved=" .. tostring(saved and saved.escTempWarn))
  list = openPage(0, levels.warn, levels.critical)
  check("and reads back 75 °C after a reopen", fieldAt(list, "esc_temp_warning").get() == 75,
    "shown=" .. tostring(fieldAt(list, "esc_temp_warning").get()))
end

-- ---------------------------------------------------------------------------
-- self-test: without the conversion the Fahrenheit checks must go red.
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- Save: the page shows what was stored, and the session hears the power alerts before the
-- timer, so its timer handler saves the new alerts and not the old ones (session.lua).
-- ---------------------------------------------------------------------------
print("Save")
do
  local list = openPage(0, 90, 110)
  fieldAt(list, "esc_temp_warning").set(100)
  fieldAt(list, "esc_temp_critical").set(80)
  published = {}
  saveNow()
  check("a critical level below the warning is stored at the warning level", lastSaved and lastSaved.escTempCritical == 80
    and levels.critical == 100, "stored critical=" .. tostring(levels.critical))
  local shown = fieldAt(list, "esc_temp_critical").get()
  check("after save the page shows the stored critical level, not the typed one", shown == 100,
    "shown=" .. tostring(shown))

  -- The alerts carry the flight time, so Save publishes the alerts alone: a separate timer update
  -- would write the model file a second time (#3076).
  local alertsAt, timerAt
  for i, topic in ipairs(published) do
    if topic == "model.power_alerts.update" and not alertsAt then alertsAt = i end
    if topic == "model.timer.update" and not timerAt then timerAt = i end
  end
  check("Save publishes the power alerts, and no separate timer update",
    alertsAt ~= nil and timerAt == nil,
    "order=" .. table.concat(published, ","))
end

-- ---------------------------------------------------------------------------
-- The BEC and RX thresholds go to 15.0 V, as the radio's own Audio > Events range did.
-- ---------------------------------------------------------------------------
print("Voltage range")
do
  local list = openPage(0, 90, 110)
  local bec = fieldAt(list, "power.bec_voltage_alert")
  check("the BEC threshold goes up to 15.0 V", bec and bec.max == 150, "max=" .. tostring(bec and bec.max))
  local rx = fieldAt(list, "power.rx_voltage_alert")
  check("the RX threshold goes up to 15.0 V", rx and rx.max == 150, "max=" .. tostring(rx and rx.max))
end

local selfTest = false
for _, a in ipairs(arg or {}) do
  if a == "--self-test" then selfTest = true end
end

if selfTest then
  print()
  print("--self-test: the Fahrenheit checks must go red without the conversion")
  local source = readFile(PAGE_PATH)
  local mutated, replacements = source:gsub(
    "if fahrenheit then return math%.floor%(celsiusToFahrenheit%(celsius%) %+ 0%.5%) end",
    "if fahrenheit then return celsius end", 1)
  check("self-test: the conversion was found in the page exactly once", replacements == 1,
    "replacements=" .. replacements)
  if replacements == 1 then
    local list = openPage(1, 90, 110, mutated)
    local warn = fieldAt(list, "esc_temp_warning")
    check("self-test: without the conversion the page does not show 194 °F",
      warn and warn.get() ~= 194, "shown=" .. tostring(warn and warn.get()))
  end
end

print()
print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
