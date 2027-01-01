-- Focus keep-alive for the dashboard widget (Ethos 10-second focus timeout).
--
-- Run it:
--     lua5.4 bin/focus_timeout/verify_focus_timeout.lua
--
-- What it drives, and why:
--   * The real widgets/dashboard.lua, through the descriptor the radio calls
--     (create, wakeup, event). lcd.resetFocusTimeout is replaced by a counter.
--   * The claim the change makes: every touch and key press restarts Ethos'
--     focus timeout, and so does an open toolbar, info panel or battery picker
--     in wakeup(). On an idle dashboard with nothing open, wakeup() does not
--     restart it, so Ethos still takes the focus away there.
--   * Older firmware without lcd.resetFocusTimeout must not fail.
--
-- Not established here: that Ethos counts the 10 seconds from the last reset,
-- and that the focus comes back on a reset. The stub lcd has no focus state.
-- That is checked on the radio, see the PR body.
--
-- Against unpatched upstream/master the reset checks must fail; that run is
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

-- Every call to lcd.resetFocusTimeout is counted.
local resets = 0
lcd.resetFocusTimeout = function() resets = resets + 1 end

-- The stub lcd answers every unknown field with a no-op function. Make this one
-- key resolve to nil, so that the firmware without the API is really absent.
do
  local meta = getmetatable(lcd)
  local noop = meta.__index
  meta.__index = function(t, k)
    if k == "resetFocusTimeout" then return nil end
    return noop(t, k)
  end
end

-- ---------------------------------------------------------------------------
-- Drive the dashboard
-- ---------------------------------------------------------------------------

local dashboard = requireModule("widgets/dashboard.lua")
dashboard.init({})
local descriptor = _G.__widget
check("the dashboard widget registered itself", descriptor ~= nil)
if descriptor == nil then
  print(string.format("\n%d checks, %d failed", checks, failures))
  os.exit(1)
end

local state = descriptor.create()
pcall(descriptor.wakeup, state)
state.connected = true
state.apiVersionSupported = true
state.isArmed = false

local function key(value) descriptor.event(state, EVT_KEY, value) end
local function touch(value, x, y) return descriptor.event(state, EVT_TOUCH, value, x, y) end

-- Counts the resets a single step makes.
local function resetsFrom(step)
  local before = resets
  step()
  return resets - before
end

-- Idle: nothing open, no input. A wakeup must not restart the timeout.
descriptor.wakeup(state)
check("idle wakeup does not restart the focus timeout",
  resetsFrom(function() descriptor.wakeup(state) end) == 0)

-- Input restarts it, whatever the input.
check("a key press restarts the focus timeout",
  resetsFrom(function() key(KEY_ENTER_BREAK) end) >= 1)
check("a touch start restarts the focus timeout",
  resetsFrom(function() touch(TOUCH_START, 100, 100) end) >= 1)
check("a touch end restarts the focus timeout",
  resetsFrom(function() touch(TOUCH_END, 100, 100) end) >= 1)

-- The toolbar, open by PAGE long press: wakeup keeps the focus while it is open.
key(KEY_PAGE_LONG)
check("the toolbar is open after PAGE long press", state.toolbarVisible == true)
check("an open toolbar restarts the focus timeout in wakeup",
  resetsFrom(function() descriptor.wakeup(state) end) >= 1)
state.toolbarVisible = false

-- The info panel and the battery picker do not time out, so they keep it too.
state.infoPanelVisible = true
check("an open info panel restarts the focus timeout in wakeup",
  resetsFrom(function() descriptor.wakeup(state) end) >= 1)
state.infoPanelVisible = false

state.batteryPicker = {}
check("an open battery picker restarts the focus timeout in wakeup",
  resetsFrom(function() descriptor.wakeup(state) end) >= 1)
state.batteryPicker = nil

-- After closing, an idle wakeup no longer restarts it.
check("idle wakeup after closing the overlays does not restart it",
  resetsFrom(function() descriptor.wakeup(state) end) == 0)

-- An open overlay on a dashboard without focus does not restart the timeout:
-- the PAGE and Exit keys need the focus anyway, and the timer may be shared.
state.infoPanelVisible = true
lcd.hasFocus = function() return false end
check("an open overlay without focus does not restart the focus timeout",
  resetsFrom(function() descriptor.wakeup(state) end) == 0)
lcd.hasFocus = function() return true end
state.infoPanelVisible = false

-- A firmware without lcd.resetFocusTimeout: input and wakeup still work.
lcd.resetFocusTimeout = nil
check("the API is absent in the compatibility case", lcd.resetFocusTimeout == nil)
local ok = pcall(function()
  key(KEY_ENTER_BREAK)
  touch(TOUCH_START, 100, 100)
  touch(TOUCH_END, 100, 100)
  descriptor.wakeup(state)
end)
check("without lcd.resetFocusTimeout, input and wakeup run without error", ok)

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
