-- Per-model ESC temperature levels (#2880): the one-time move of the radio-wide warning level
-- into each model file, the ordering of the pair, the clamps, and what the Setup > Power > Alerts
-- page reads and writes. Drives the real lib/model_preferences.lua; only the settings store and
-- the INI file access are replaced, so nothing is written to disk.

local src = debug.getinfo(1, "S").source
local dir = src:sub(1, 1) == "@" and src:sub(2) or src
dir = dir:match("^(.*)[/\\][^/\\]*$") or "."
local ROOT = dir .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

-- The settings store: the legacy radio-wide events the move reads.
local legacyEvents = {}
local storeStub = {
  load = function() return {events = legacyEvents} end,
  audioEvents = function(s) return s.events or {} end,
}

-- INI access: the real merge and equality helpers, but reads come from a table and writes are
-- recorded, so no file is touched.
local storedFile = nil
local saves = {}
local iniStub = nil

local function requireModule(name)
  if name == "lib/settings_store.lua" then return storeStub end
  if name == "lib/ini.lua" then return iniStub end
  local chunk = assert(loadfile(SUITE .. "/" .. name))
  return chunk()
end
package.loaded["rfsuite.lib.require"] = requireModule

local realIni = assert(loadfile(SUITE .. "/lib/ini.lua"))()
iniStub = setmetatable({
  load_ini_file = function() return storedFile end,
  -- storedFile nil is a missing file: the reader says so (#2923).
  open_reader = function() return nil, "No such file or directory", 2 end,
  save_ini_file = function(path, tbl) saves[#saves + 1] = tbl; return true end,
}, {__index = realIni})

local mp = assert(loadfile(SUITE .. "/lib/model_preferences.lua"))()

print("the one-time move of the warning level")
do
  local p = mp.withDefaults({})
  mp.migrateEscTemp(p, {escalertvalue = 90})
  check("a radio warning of 90 becomes the model's warning, critical stays at 110",
    p.esc_temp.warn == 90 and p.esc_temp.critical == 110,
    p.esc_temp.warn .. " / " .. p.esc_temp.critical)
  p = mp.withDefaults({})
  mp.migrateEscTemp(p, {escalertvalue = 60})
  check("a lower warning is kept as it was", p.esc_temp.warn == 60 and p.esc_temp.critical == 110,
    p.esc_temp.warn .. " / " .. p.esc_temp.critical)
  p = mp.withDefaults({})
  mp.migrateEscTemp(p, {escalertvalue = 120})
  check("a warning above the default pulls the critical level up to it, so the pair stays ordered",
    p.esc_temp.warn == 120 and p.esc_temp.critical == 120,
    p.esc_temp.warn .. " / " .. p.esc_temp.critical)
  p = mp.withDefaults({})
  mp.migrateEscTemp(p, nil)
  check("with no radio value on file the EdgeTX default of 90 applies",
    p.esc_temp.warn == 90 and p.esc_temp.critical == 110, p.esc_temp.warn .. " / " .. p.esc_temp.critical)
end

print("ordering and clamps")
do
  local p = mp.withDefaults({esc_temp = {warn = 200, critical = 150}})
  check("a critical level below the warning level is raised to it", p.esc_temp.critical == 200,
    p.esc_temp.critical)
  p = mp.withDefaults({esc_temp = {warn = 10, critical = 400}})
  check("the warning level is clamped to 60 °C", p.esc_temp.warn == 60, p.esc_temp.warn)
  check("the critical level is clamped to 300 °C", p.esc_temp.critical == 300, p.esc_temp.critical)
  p = mp.withDefaults({esc_temp = {warn = "x"}})
  check("a missing or non-numeric warning level falls back to 90", p.esc_temp.warn == 90, p.esc_temp.warn)
end

print("the Setup > Power > Alerts page's values")
do
  local p = mp.withDefaults({esc_temp = {warn = 100, critical = 130}})
  local a = mp.powerAlerts(p)
  check("powerAlerts reports the model's two levels", a.escTempWarn == 100 and a.escTempCritical == 130,
    tostring(a.escTempWarn) .. " / " .. tostring(a.escTempCritical))
  p = mp.setPowerAlerts(p, {flighttime = 300, escTempWarn = 105, escTempCritical = 115})
  check("setPowerAlerts stores both levels", p.esc_temp.warn == 105 and p.esc_temp.critical == 115,
    p.esc_temp.warn .. " / " .. p.esc_temp.critical)
  p = mp.setPowerAlerts(p, {flighttime = 300})
  check("an update without the levels keeps the stored ones",
    p.esc_temp.warn == 105 and p.esc_temp.critical == 115, p.esc_temp.warn .. " / " .. p.esc_temp.critical)
end

print("the BEC and RX thresholds keep up to 15.0 V, the range the radio's Audio > Events allowed")
do
  local p = mp.setPowerAlerts(mp.withDefaults({}), {flighttime = 300, becalertvalue = 14.5, rxalertvalue = 15.0})
  check("a BEC threshold of 14.5 V is stored as 14.5", p.battery.becalertvalue == 14.5, p.battery.becalertvalue)
  check("an RX threshold of 15.0 V is stored as 15.0", p.battery.rxalertvalue == 15.0, p.battery.rxalertvalue)
  local a = mp.powerAlerts(p)
  check("powerAlerts reports 14.5 V and 15.0 V", a.becalertvalue == 14.5 and a.rxalertvalue == 15.0,
    tostring(a.becalertvalue) .. " / " .. tostring(a.rxalertvalue))
  local m = mp.withDefaults({})
  mp.migrateAlerts(m, {bec_voltage = true, becalertvalue = 14.5, rx_voltage = true, rxalertvalue = 14.8})
  check("a legacy BEC alert at 14.5 V migrates at 14.5 V, not 14.0 V", m.battery.becalertvalue == 14.5,
    tostring(m.battery.becalertvalue))
  check("a legacy RX alert at 14.8 V migrates at 14.8 V", m.battery.rxalertvalue == 14.8,
    tostring(m.battery.rxalertvalue))
end

print("load(): the move happens once, for a model file that has no levels yet")
do
  legacyEvents = {escalertvalue = 75, bec_voltage = false, becalertvalue = 6.5, rx_voltage = false,
    rxalertvalue = 7.5}
  storeStub.load = function() return {events = legacyEvents} end

  storedFile = {battery = {bec_alert = false, rx_alert = false}, esc_temp = {warn = 100, critical = 130}}
  saves = {}
  local p = mp.load("new-model")
  check("a model file that has its levels keeps them; the radio value 75 is not applied",
    p.esc_temp.warn == 100 and p.esc_temp.critical == 130 and (#saves == 0 or saves[1].esc_temp.warn == 100),
    p.esc_temp.warn .. " / " .. p.esc_temp.critical .. ", saves " .. #saves)

  storedFile = nil
  saves = {}
  p = mp.load("fresh-model")
  check("a model with no file takes the radio's warning level as its own",
    p.esc_temp.warn == 75 and p.esc_temp.critical == 110, p.esc_temp.warn .. " / " .. p.esc_temp.critical)
  check("the move is written to the model file", #saves == 1 and saves[1].esc_temp ~= nil
    and saves[1].esc_temp.warn == 75, "saves " .. #saves)

  storedFile = {battery = {bec_alert = true}}
  saves = {}
  p = mp.load("old-model")
  check("a model file from before the levels is moved too, and written once",
    p.esc_temp.warn == 75 and #saves == 1, p.esc_temp.warn .. ", saves " .. #saves)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
