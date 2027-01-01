-- Behaviour check for the craft name box after the connection ends (#3025).
--
-- The claim: once the connection has ended, the box shows the model's name, not the
-- craft name of the connection that ended. That holds in both states the session can
-- be in: the name is still held (a flight was running, so session.lua keeps the
-- aircraft identity until the flight ends) and the name has been cleared (no flight).
--
-- Run it:
--     lua bin/craft_name_disconnect/verify_craft_name_disconnect.lua
--
-- Drives the real widgets/dashboard/objects/text/craftname.lua (render.wakeup) with the
-- session fields the real session sets. Against the code before this change, and
-- against master, the disconnect checks fail.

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

form = setmetatable({
  openDialog = function() end,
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
-- Drive the dashboard (sets up the widget context the craft name box uses)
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
local setupOk, setupErr = pcall(descriptor.wakeup, state)
check("the dashboard widget's setup wakeup runs", setupOk, setupErr)

-- ---------------------------------------------------------------------------
-- The craft name box
-- ---------------------------------------------------------------------------

local rfsuite = requireModule("widgets/dashboard/context.lua")

-- The module takes model into a local when it loads, so the stub comes first.
model = {name = function() return "Rotorflight" end}
local craft = requireModule("widgets/dashboard/objects/text/craftname.lua")
local cbox = {}
local function showCraft()
  local ok, err = pcall(craft.wakeup, cbox)
  if not ok then print("        wakeup error: " .. tostring(err)) end
  return cbox._currentDisplayValue
end

rfsuite.session.isConnected = true
rfsuite.session.craftName = "Heli A"
local before = showCraft()
check("connected: the craft name is shown", before == "Heli A", "shown=" .. tostring(before))

-- The connection ends while a flight is running. session.lua keeps the aircraft
-- identity until the flight ends, so the name is still held here.
rfsuite.session.isConnected = false
local held = showCraft()
check("disconnected during a flight: the craft name of that connection is not shown",
  held ~= "Heli A", "shown=" .. tostring(held))
check("disconnected during a flight: the model's name is shown",
  held == "Rotorflight", "shown=" .. tostring(held))

-- The connection ends with no flight running. session.lua has cleared the name.
rfsuite.session.craftName = nil
local after = showCraft()
check("disconnected without a flight: the model's name is shown",
  after == "Rotorflight", "shown=" .. tostring(after))

-- A new connection shows its own name.
rfsuite.session.isConnected = true
rfsuite.session.craftName = "Heli B"
local again = showCraft()
check("reconnected: the new craft name is shown", again == "Heli B", "shown=" .. tostring(again))

model = nil

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
