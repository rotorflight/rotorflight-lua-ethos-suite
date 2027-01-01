-- Behaviour check for the consumption line of the battery bar and the battery ring when
-- no consumption is sent (#3009).
--
-- Run it:
--     lua5.4 bin/battery_consumption_dash/verify_battery_consumption_dash.lua
--
-- Drives the real widgets/dashboard/objects/gauge/bar.lua and ring.lua (render.wakeup)
-- with a fake telemetry source. The claims:
--   * Without a consumption sent, the second line of the battadv bar and the ring's mAh
--     text show a dash, not "0 mah" or "0mah"; a sent value is shown as before.
--   * A fractional consumption is rounded and shown, and does not raise an error.
--   * In flight a momentary loss of the consumption keeps the last value on both
--     gauges, as the bar keeps its percentage (#2534). Before flight it is a dash.
--
-- Not established here: how the telemetry layer resolves an unfed source. Ethos can
-- return 0 for a stale source, which this check cannot tell from a real 0 mAh.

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
-- The session's figures of this flight: the largest value each sensor has sent since the
-- flight started (getSensorStats), cleared for the next flight.
local sentMax = {}
rfsuite.tasks.telemetry = {
  sensorTable = {smartfuel = {unit_string = "%"}},
  getSensor = function(name)
    local s = sensors[name]
    if s then
      if sentMax[name] == nil or s[1] > sentMax[name] then sentMax[name] = s[1] end
      return s[1], nil, s[3]
    end
    return nil, nil, nil
  end,
  getSensorStats = function(name)
    if sentMax[name] == nil then return nil end
    return {max = sentMax[name]}
  end,
}
rfsuite.flightmode = {current = "preflight"}
-- A new flight of another model: the session forgets the last flight's figures, and the box
-- is not drawn before the flight, so it is not wakened here.
local function newFlightOfAnotherModel()
  sentMax = {}
  rfsuite.flightmode.current = "preflight"
end
-- This model's flight starts: its figures start from nothing.
local function flightStarts()
  sentMax = {}
  rfsuite.flightmode.current = "inflight"
end

local bar = requireModule("widgets/dashboard/objects/gauge/bar.lua")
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

-- #3009: no consumption sent -> a dash; a sent value -> its number.
local boxB = {source = "smartfuel", min = 0, max = 100, battadv = true}
local function wakeB()
  local ok, err = pcall(bar.wakeup, boxB)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return boxB._batteryLines or {}
end
sensors.smartfuel = {80, nil, "%"}
rfsuite.flightmode.current = "preflight"
sensors.smartconsumption = nil
local lines2 = wakeB()
check("no consumption sent: the second line is a dash, not 0 mah",
  lines2.line2 == "-", "line2=" .. tostring(lines2.line2))
sensors.smartconsumption = {1234, nil, "mAh"}
lines2 = wakeB()
check("a sent consumption is shown as before",
  lines2.line2 == "1234 mah", "line2=" .. tostring(lines2.line2))

-- A fractional consumption is rounded, shown, and does not raise an error (%d).
sensors.smartconsumption = {1234.7, nil, "mAh"}
lines2 = wakeB()
check("a fractional consumption is rounded and shown, without an error",
  lines2.line2 == "1235 mah", "line2=" .. tostring(lines2.line2))

-- In flight a momentary loss keeps the last consumption; before flight it is a dash.
flightStarts()
sensors.smartconsumption = {500, nil, "mAh"}
lines2 = wakeB()
sensors.smartconsumption = nil
lines2 = wakeB()
check("inflight: a dropped consumption keeps the last 500 mah",
  lines2.line2 == "500 mah", "line2=" .. tostring(lines2.line2))
-- Another model flies next. Its box is not drawn before the flight, so it is not woken in
-- preflight: a gap in its flight is a dash, not the 500 mah of the last model (#3031).
newFlightOfAnotherModel()
flightStarts()
sensors.smartconsumption = nil
lines2 = wakeB()
check("a second model's flight: a dropped consumption is a dash, not the last model's 500 mah",
  lines2.line2 == "-", "line2=" .. tostring(lines2.line2))
rfsuite.flightmode.current = "preflight"
lines2 = wakeB()
check("preflight: a dropped consumption is a dash, not the last value",
  lines2.line2 == "-", "line2=" .. tostring(lines2.line2))
flightStarts()
lines2 = wakeB()
check("inflight after a preflight gap: a dash, nothing to hold",
  lines2.line2 == "-", "line2=" .. tostring(lines2.line2))


-- The ring's mAh text follows the same rules (ring.lua).
local ring = requireModule("widgets/dashboard/objects/gauge/ring.lua")
check("the ring gauge module loads", type(ring) == "table" and type(ring.wakeup) == "function")
local boxR = {source = "smartfuel", min = 0, max = 100, ringbatt = true}
local function wakeR()
  local ok, err = pcall(ring.wakeup, boxR)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return boxR._cache or {}
end
sensors.fuel = {80, nil, "%"}
rfsuite.flightmode.current = "preflight"
sensors.consumption = nil
local r = wakeR()
check("ring, no consumption sent: the mAh text is a dash",
  r.mahUnit == "-", "mahUnit=" .. tostring(r.mahUnit))
sensors.consumption = {1234.7, nil, "mAh"}
r = wakeR()
check("ring, a fractional consumption is rounded and shown",
  r.mahUnit == "1235mah", "mahUnit=" .. tostring(r.mahUnit))
flightStarts()
sensors.consumption = {1234.7, nil, "mAh"}
r = wakeR()
sensors.consumption = nil
r = wakeR()
check("ring, inflight: a dropped consumption keeps the last value",
  r.mahUnit == "1235mah", "mahUnit=" .. tostring(r.mahUnit))

-- Another model flies with its box not drawn before the flight: a gap is a dash (#3031).
newFlightOfAnotherModel()
flightStarts()
sensors.consumption = nil
r = wakeR()
check("ring, a second model's flight: a dropped consumption is a dash, not the last figure",
  r.mahUnit == "-", "mahUnit=" .. tostring(r.mahUnit))
rfsuite.flightmode.current = "preflight"
r = wakeR()
check("ring, preflight: a dropped consumption is a dash",
  r.mahUnit == "-", "mahUnit=" .. tostring(r.mahUnit))

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
