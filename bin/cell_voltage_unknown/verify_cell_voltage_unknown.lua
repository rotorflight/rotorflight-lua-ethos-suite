-- Behaviour check for the cell voltage of a dashboard box when the cell count is not
-- known (#3011).
--
-- Drives the real telemetry text box, stats box and bar gauge with the real
-- utils.maxVoltageToCellVoltage transform. The claim: a pack voltage is not shown as the
-- voltage of one cell. With a known cell count (configured, or read from Cel# on
-- auto-detect) the cell voltage is shown. Without one, the text boxes show their dots and
-- the bar draws no fill.
--
-- Run it:
--     lua5.4 bin/cell_voltage_unknown/verify_cell_voltage_unknown.lua
--
-- Against unpatched upstream/master the checks without a cell count, and the auto-detect
-- check with Cel#, must fail; that run is the proof that the checks can go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local function resolvePath(name)
  local f = io.open(name, "r")
  if f then
    f:close()
    return name
  end
  return SUITE .. "/" .. name
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then
    path = resolvePath(path)
  end
  if env ~= nil then
    return realLoadfile(path, mode, env)
  elseif mode ~= nil then
    return realLoadfile(path, mode)
  else
    return realLoadfile(path)
  end
end

-- rfsuite.lib.require is loadfile() against Ethos' path prefixes on a radio.
local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk, err = loadfile(resolvePath(name))
  if not chunk then error(err) end
  local ok, result = pcall(chunk)
  if not ok then error(result) end
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule

-- ---------------------------------------------------------------------------
-- Ethos stubs
-- ---------------------------------------------------------------------------

FONT_XXS, FONT_XS, FONT_S, FONT_STD, FONT_L = 1, 2, 3, 4, 5
CENTERED, TEXT_LEFT = 16, 0
EVT_KEY, EVT_TOUCH = 10, 11
TOUCH_START, TOUCH_MOVE, TOUCH_END = 20, 21, 22
KEY_PAGE_LONG, KEY_ENTER_BREAK, KEY_EXIT_BREAK, KEY_RTN_BREAK, KEY_DOWN_BREAK = 30, 31, 32, 33, 34
ROTARY_LEFT, KEY_ROTARY_RIGHT = 40, 41

lcd = setmetatable({
  RGB = function(_, _, _, alpha) return {alpha = alpha or 1} end,
  color = function() end,
  drawFilledRectangle = function() end,
  drawText = function() end,
  font = function() end,
  getTextSize = function(text) return #tostring(text) * 7, 14 end,
  getWindowSize = function() return 480, 320 end,
  hasFocus = function() return true end,
  isVisible = function() return true end,
  invalidate = function() end,
}, {__index = function() return function() end end})

os.stat = function() return nil end
system = {
  registerWidget = function(w) _G.__widget = w end,
  killEvents = function() end,
  openPage = function() end,
  getMemoryUsage = function() return {mainStackAvailable = 4096} end,
  getVersion = function() return {simulation = false} end,
  voltageRange = function() return 7.2, 8.4 end,
  getSource = function() return nil end,
}
model = {bitmap = function() return nil end}

-- Every form.openDialog is recorded, so a confirm button can be pressed by the
-- check the way a pilot presses OK.
local dialogs = {}
form = setmetatable({
  openDialog = function(opts)
    if type(opts) == "table" then dialogs[#dialogs + 1] = opts end
  end,
  openProgressDialog = function()
    return {value = function() end, closeAllowed = function() end, close = function() end}
  end,
}, {__index = function() return function() end end})

local failures, checks = 0, 0

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
  return ok
end

-- ---------------------------------------------------------------------------
-- Drive the dashboard
-- ---------------------------------------------------------------------------

local dashboard = requireModule("widgets/dashboard.lua")
local bus = requireModule("lib/bus.lua")

-- Every msp.request the widget publishes, in order.
local requests = {}
bus.subscribe("msp.request", function(payload) requests[#requests + 1] = payload end)

dashboard.init({})
local descriptor = _G.__widget
check("the dashboard widget registered itself", descriptor ~= nil)
if descriptor == nil then
  print(string.format("\n%d checks, %d failed", checks, failures))
  os.exit(1)
end

local state = descriptor.create()
pcall(descriptor.wakeup, state)


-- ---------------------------------------------------------------------------
-- Drive the real text box, stats box and bar gauge with the real transform
-- ---------------------------------------------------------------------------

local rfsuite = requireModule("widgets/dashboard/context.lua")
rfsuite.tasks = rfsuite.tasks or {}
local sensors, sensorStats = {}, {}
rfsuite.tasks.telemetry = {
  sensorTable = {},
  getSensor = function(name)
    local s = sensors[name]
    if s then return s[1], nil, s[3] end
    return nil, nil, nil
  end,
  getSensorStats = function(name) return sensorStats[name] end,
}
rfsuite.flightmode = {current = "preflight"}

local context = rfsuite
local utils = context.widgets.dashboard.utils
local telemetryText = requireModule("widgets/dashboard/objects/text/telemetry.lua")
local statsText = requireModule("widgets/dashboard/objects/text/stats.lua")
local bar = requireModule("widgets/dashboard/objects/gauge/bar.lua")

-- The widget as the radio has it: the configured cell count (0 is auto-detect), and the
-- count the flight controller sends on Cel#, if any. The pack reads 25.2 V.
local function setCells(configured, fromTelemetry)
  context.setWidget({batteryConfig = {cellCount = configured}, telemetryCellCount = fromTelemetry})
  sensors.voltage = {25.2, nil, "V"}
  sensorStats.voltage = {max = 25.2, min = 25.2}
end

local function cellTransform(value)
  return utils.maxVoltageToCellVoltage(value, 2)
end

local function textShown(configured, fromTelemetry)
  setCells(configured, fromTelemetry)
  local b = {source = "voltage", decimals = 2, unit = "V", transform = cellTransform}
  local ok, err = pcall(telemetryText.wakeup, b)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return b._currentDisplayValue
end

local function statsShown(configured, fromTelemetry)
  setCells(configured, fromTelemetry)
  local b = {source = "voltage", stattype = "max", decimals = 2, transform = cellTransform}
  local ok, err = pcall(statsText.wakeup, b)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return b._currentDisplayValue
end

local function barDrawn(configured, fromTelemetry)
  setCells(configured, fromTelemetry)
  local b = {source = "voltage", min = 0, max = 30, transform = cellTransform}
  local ok, err = pcall(bar.wakeup, b)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return b._cache or {}
end

local function isCell(value, expected)
  return value ~= nil and tonumber(value) ~= nil and math.abs(tonumber(value) - expected) < 0.01
end
local DOTS = {["..."] = true}
local LOADING = {[".."] = true, ["."] = true, ["..."] = true}

-- Text box
local text6 = textShown(6, nil)
check("with 6 cells the text box shows the cell voltage 4.2", isCell(text6, 4.2), "shown=" .. tostring(text6))
local textNone = textShown(nil, nil)
check("without a cell count the text box does not show the pack voltage as a cell",
  textNone ~= 25.2 and tonumber(textNone) ~= 25.2, "shown=" .. tostring(textNone))
check("without a cell count the text box shows its dots", DOTS[tostring(textNone)] == true,
  "shown=" .. tostring(textNone))
local textAuto = textShown(0, 6)
check("auto-detect with Cel# 6 shows the cell voltage 4.2", isCell(textAuto, 4.2), "shown=" .. tostring(textAuto))
local textAutoNone = textShown(0, nil)
check("auto-detect without Cel# shows the dots, not the pack voltage",
  DOTS[tostring(textAutoNone)] == true, "shown=" .. tostring(textAutoNone))

-- Stats box (min and max cell voltage in the post-flight boxes)
local stats6 = statsShown(6, nil)
check("with 6 cells the stats box shows the cell voltage 4.2", isCell(stats6, 4.2), "shown=" .. tostring(stats6))
local statsNone = statsShown(nil, nil)
check("without a cell count the stats box shows its dots, not a blank or the pack voltage",
  DOTS[tostring(statsNone)] == true, "shown=" .. tostring(statsNone))

-- One box over a flight: in flight with 6 cells, landed with the pack gone, and in flight
-- again on a model without a cell count (#3011).
local function statsStep(box, configured, fromTelemetry, connected)
  context.setWidget({batteryConfig = {cellCount = configured}, telemetryCellCount = fromTelemetry,
    connected = connected})
  sensors.voltage = {25.2, nil, "V"}
  sensorStats.voltage = {max = 25.2, min = 25.2}
  local ok, err = pcall(statsText.wakeup, box)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return box._currentDisplayValue
end
local flight = {source = "voltage", stattype = "max", decimals = 2, transform = cellTransform}
statsStep(flight, 6, nil, true)
local landed = statsStep(flight, nil, nil, false)
check("after landing the stats box keeps the cell voltage while the pack is gone",
  isCell(landed, 4.2), "shown=" .. tostring(landed))
local nextModel = statsStep(flight, nil, nil, true)
check("in flight a model without a cell count does not show the last figure",
  DOTS[tostring(nextModel)] == true, "shown=" .. tostring(nextModel))

-- Bar gauge: with no cell count there is no reading to fill the bar with
local bar6 = barDrawn(6, nil)
check("with 6 cells the bar label shows the cell voltage 4.2", isCell(bar6.displayValue, 4.2),
  "displayValue=" .. tostring(bar6.displayValue))
local barNone = barDrawn(nil, nil)
check("without a cell count the bar draws no fill from the pack voltage", barNone.percent == 0,
  "percent=" .. tostring(barNone.percent))
check("without a cell count the bar label shows loading dots", LOADING[tostring(barNone.displayValue)] == true,
  "displayValue=" .. tostring(barNone.displayValue))

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
