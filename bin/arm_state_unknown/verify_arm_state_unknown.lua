-- The Bastion dashboard shows the arm state only when it was read (#2991).
--
-- Drives the real Bastion theme through the dashboard paint path with a recording lcd.
-- The claim: with no arm state read (no arm flags, no governor, no isArmed from the
-- flight controller) the theme draws its neutral "STATE --", neither DISARMED nor ARMED.
-- A read disarmed or armed state shows that state. A model that was armed and whose
-- answer was lost stays ARMED, as the dashboard controls treat it (armedUnconfirmed, #2505).
--
-- Run it:
--     lua5.4 bin/arm_state_unknown/verify_arm_state_unknown.lua
--
-- Against unpatched upstream/master the unread-state checks must fail; that run is the
-- proof that the checks can go red. The ActiveLook armed value is not drawn here: it is
-- checked by bin/activelook_preview/verify_renderer.py.
--
-- Not established here: how the theme sits on a 480x320 radio. The stub lcd does not
-- rasterise. That is the Ethos simulator check named in the PR body.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local function resolvePath(name)
  -- Some themes (DanielRC) load their shared file by its radio path.
  local radio = name:match("^SCRIPTS:/rfsuite/(.*)$")
  if radio then return SUITE .. "/" .. radio end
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

local rects, texts, color = {}, {}, nil
local winW, winH = 480, 320
lcd = setmetatable({
  RGB = function(r, g, b) return {r = r or 0, g = g or 0, b = b or 0} end,
  color = function(c) color = c end,
  drawFilledRectangle = function(x, y, w, h)
    rects[#rects + 1] = {x = x, y = y, w = w, h = h, color = color}
  end,
  drawText = function(x, y, text)
    texts[#texts + 1] = {x = x, y = y, text = tostring(text), color = color}
  end,
  font = function() end,
  getTextSize = function(text) return #tostring(text) * 7, 14 end,
  getWindowSize = function() return winW, winH end,
  -- No focus: the dashboard draws its focus frame only with focus.
  hasFocus = function() return false end,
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

-- Widget storage (Ethos storage.read / storage.write), kept in memory for the check.
local stored = {}
storage = {
  read = function(key) return stored[key] end,
  write = function(key, value) stored[key] = value end,
}

form = setmetatable({}, {__index = function() return function() end end})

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
local settingsStore = requireModule("lib/settings_store.lua")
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
state.batteryConfig = {profiles = {[0] = {capacity = 3300}}}
state.batteryProfile = 0
descriptor.wakeup(state)

-- One full paint, retried over wakeups until the theme has drawn something.
-- Returns false, and records a failed check, when the paint raises or never draws.
-- The drawing checks after it must not pass against an empty or partial record.
-- The splash the dashboard shows while it is still loading (#2973) is not the theme:
-- a frame drawn with dashboardShowLoading set is discarded, and the next one recorded
-- from empty.
local function paintFrame()
  for _ = 1, 20 do
    rects, texts = {}, {}
    local ok, err = pcall(descriptor.paint, state)
    if not ok then
      check("paint: the dashboard paints without error", false, err)
      return false
    end
    if #rects > 0 and state.dashboardShowLoading ~= true then return true end
    descriptor.wakeup(state)
  end
  check("paint: the dashboard draws within 20 wakeups", false)
  return false
end

local function textShown(s)
  for _, t in ipairs(texts) do
    if t.text == s then return true end
  end
  return false
end

local function setArmed(value)
  bus.publish("session.update", {
    connected = true,
    isArmed = value,
    batteryConfig = state.batteryConfig,
    batteryProfile = state.batteryProfile,
  })
  descriptor.wakeup(state)
end

-- Bastion is picked the way Settings > Dashboard publishes it, on the default settings.
local function selectBastion()
  local snapshot = settingsStore.withDefaults({})
  snapshot.dashboard = snapshot.dashboard or {}
  snapshot.dashboard.use_same_theme = true
  snapshot.dashboard.theme_preflight = "system/bastion"
  snapshot.dashboard.theme_inflight = "system/bastion"
  snapshot.dashboard.theme_postflight = "system/bastion"
  bus.publish("settings.update", snapshot)
  descriptor.wakeup(state)
end
selectBastion()

-- 1. Connected, no arm state read: the neutral label, and neither state.
setArmed(nil)
local painted = paintFrame()
check("bastion: an unread arm state shows the neutral STATE --", painted and textShown("STATE --"),
  "texts=" .. #texts)
check("bastion: an unread arm state does not show DISARMED", painted and not textShown("DISARMED"))
check("bastion: an unread arm state does not show ARMED", painted and not textShown("ARMED"))

-- 2. A read state shows that state.
setArmed(false)
painted = paintFrame()
check("bastion: a read disarmed state shows DISARMED", painted and textShown("DISARMED"))
setArmed(true)
painted = paintFrame()
check("bastion: a read armed state shows ARMED", painted and textShown("ARMED"))

-- 3. Armed, then the answer is lost: the model may still be armed, so it stays ARMED.
bus.publish("session.update", {connected = true, batteryConfig = state.batteryConfig, batteryProfile = state.batteryProfile})
descriptor.wakeup(state)
painted = paintFrame()
check("bastion: an armed model whose answer is lost still shows ARMED", painted and textShown("ARMED"))
check("bastion: an armed model whose answer is lost does not show DISARMED", painted and not textShown("DISARMED"))

-- 4. A fresh disarmed answer clears that: the neutral label returns until a state is read.
setArmed(false)
setArmed(nil)
painted = paintFrame()
check("bastion: after a disarm, an unread arm state shows the neutral STATE --",
  painted and textShown("STATE --") and not textShown("ARMED"))

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
