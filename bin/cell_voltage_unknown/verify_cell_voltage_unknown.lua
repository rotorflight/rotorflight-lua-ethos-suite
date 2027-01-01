-- Behaviour check for the cell voltage of a telemetry text box when the cell count
-- is not known (#3011).
--
-- Built on the bar harness (bin/bar_disconnect). The claim: without a cell count the
-- pack voltage is not shown as the voltage of one cell. With a cell count the cell
-- voltage is shown as before.
--
-- Behaviour check for the dashboard battery/fuel bar after telemetry loss (#2534).
--
-- Run it:
--     lua5.4 bin/bar_disconnect/verify_bar_disconnect.lua
--
-- Drives the real widgets/dashboard/objects/gauge/bar.lua (render.wakeup) with a
-- fake telemetry source. The claim: when the sensor drops out before flight, the bar
-- shows the loading state instead of the last percentage; once a flight is under way
-- the last reading is held, in flight as well as in postflight, so a momentary
-- telemetry gap does not blank a gauge the pilot is flying on. Against unpatched
-- master the preflight claims fail.

-- Not established here: that a momentary loss in flight is short. The harness shows
-- that the reading SURVIVES a drop in "inflight" and across a second drop; it does
-- not measure how long the source stays away, which is the flight controller's
-- telemetry rate and not this gauge's business.

-- Against unpatched upstream/master the preflight checks must fail; that run is
-- the proof that the checks can go red.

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
-- Drive the real bar gauge
-- ---------------------------------------------------------------------------

local rfsuite = requireModule("widgets/dashboard/context.lua")
rfsuite.tasks = rfsuite.tasks or {}
local sensors = {}
rfsuite.tasks.telemetry = {
  sensorTable = {smartfuel = {unit_string = "%"}},
  getSensor = function(name)
    local s = sensors[name]
    if s then return s[1], nil, s[3] end
    return nil, nil, nil
  end,
}
rfsuite.flightmode = {current = "preflight"}

local bar = requireModule("widgets/dashboard/objects/gauge/bar.lua")

-- #3011: the cell voltage of a text box whose cell count is not known.
local context = requireModule("widgets/dashboard/context.lua")
local utils = context.widgets.dashboard.utils
local telemetryText = requireModule("widgets/dashboard/objects/text/telemetry.lua")
local function cellBox()
  return {source = "voltage", decimals = 2, unit = "V", transform = function(v) return utils.maxVoltageToCellVoltage(v, 2) end}
end
local function shown(widgetCells)
  context.setWidget(widgetCells and {batteryConfig = {cellCount = widgetCells}} or {batteryConfig = {}})
  sensors.voltage = {25.2, nil, "V"}
  local b = cellBox()
  local ok, err = pcall(telemetryText.wakeup, b)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return b._currentDisplayValue
end
local LOADING_SHOWN = {[".."] = true, ["."] = true, ["..."] = true}
local withCells = shown(6)
check("with 6 cells the cell voltage is shown", withCells ~= nil and tonumber(withCells) ~= nil and math.abs(tonumber(withCells) - 4.2) < 0.01,
  "shown=" .. tostring(withCells))
local noCells = shown(nil)
check("without a cell count the pack voltage is not shown as a cell",
  noCells ~= 25.2 and noCells ~= "25.20" and tonumber(noCells) ~= 25.2,
  "shown=" .. tostring(noCells))
check("without a cell count the box shows its dots or nothing",
  noCells == nil or LOADING_SHOWN[tostring(noCells)] == true,
  "shown=" .. tostring(noCells))

check("the bar gauge module loads", type(bar) == "table" and type(bar.wakeup) == "function")

local box = {source = "smartfuel", min = 0, max = 100}

local function wake()
  local ok, err = pcall(bar.wakeup, box)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return box._cache or {}
end

local LOADING = {[".."] = true, ["."] = true, ["..."] = true}

-- 1. Connected before flight: the value is shown.
sensors.smartfuel = {85, nil, "%"}
local c = wake()
check("connected: the bar shows 85", c.value == 85, "value=" .. tostring(c.value))

-- 2. The pack is unplugged before flight: the bar must not keep 85.
sensors.smartfuel = nil
c = wake()
check("disconnected before flight: the bar does not keep the last 85%",
  c.value ~= 85, "value=" .. tostring(c.value))
check("disconnected before flight: the bar shows the loading state",
  LOADING[tostring(c.displayValue)] == true, "displayValue=" .. tostring(c.displayValue))

-- 3. Reconnected before flight: the new value is shown.
sensors.smartfuel = {60, nil, "%"}
rfsuite.flightmode.current = "preflight"
c = wake()
check("reconnected: the bar shows 60", c.value == 60, "value=" .. tostring(c.value))

-- 4. In flight the last reading is HELD, so a momentary telemetry gap does not
--    blank a gauge the pilot is flying on, and does not discard the reading.
rfsuite.flightmode.current = "inflight"
sensors.smartfuel = nil
c = wake()
check("inflight: a dropped sensor keeps the last 60%", c.value == 60, "value=" .. tostring(c.value))
check("inflight: a dropped sensor does not show the loading state",
  LOADING[tostring(c.displayValue)] ~= true, "displayValue=" .. tostring(c.displayValue))
c = wake()
check("inflight: the value survives a second drop", c.value == 60, "value=" .. tostring(c.value))

-- 5. Postflight keeps the last value on purpose (flight statistics for review).
rfsuite.flightmode.current = "postflight"
sensors.smartfuel = nil
c = wake()
check("postflight: the last value 60 is kept for review", c.value == 60, "value=" .. tostring(c.value))

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
