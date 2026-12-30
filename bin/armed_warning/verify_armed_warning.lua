-- Behaviour check for the armed warning on the dashboard (#2352).
--
-- Run it:
--     lua5.4 bin/armed_warning/verify_armed_warning.lua
--
-- Drives the real widgets/dashboard.lua paint path with a recording lcd. The claim:
-- while the model is confirmed armed, a red bar runs across the top edge with an
-- "Armed" label hanging from its centre, over whatever theme is shown. Disarmed,
-- nothing red is drawn. The setting "Armed warning" in Settings > General (default
-- on) switches the bar off; with it off, nothing red is drawn even while armed.
--
-- The setting is driven through the real app/pages/settings_general.lua: the field
-- is switched the way the pilot switches it and Save is pressed, so the dashboard
-- sees it through the same settings.update the radio publishes. The dashboard
-- widget itself has no property for it any more.
--
-- Not established here: how the bar and label sit on a 480x320 radio over each
-- theme. The stub lcd does not rasterise. That is the Ethos simulator check named
-- in the PR body.
--
-- Against unpatched upstream/master the armed checks must fail; that run is
-- the proof that the checks can go red.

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

-- themePatch[suffix] rewrites the table a theme file returns, so the check can give
-- a shipped theme another armed_badge value without a second theme on disk.
local themePatch = {}

-- Two user themes in the pilot's folder, served from memory. leftok loads its preflight
-- from the shipped Default layout. leftbroken asks for armed_badge = "left" in its init.lua,
-- but its preflight.lua returns no table, so the dashboard draws that state as Default.
local USER_DIR = "SCRIPTS:/rfsuite.user/dashboard"
local userFiles = {
  [USER_DIR .. "/leftok/init.lua"] = 'return {name = "Left, working", armed_badge = "left", preflight = "preflight.lua", inflight = "preflight.lua", postflight = "preflight.lua"}',
  [USER_DIR .. "/leftok/preflight.lua"] = 'return assert(loadfile("widgets/dashboard/themes/default/preflight.lua"))()',
  [USER_DIR .. "/leftbroken/init.lua"] = 'return {name = "Left, broken preflight", armed_badge = "left", preflight = "preflight.lua", inflight = "preflight.lua", postflight = "preflight.lua"}',
  [USER_DIR .. "/leftbroken/preflight.lua"] = "return 1",
}

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" and userFiles[path] then
    return load(userFiles[path], "=" .. path)
  end
  if type(path) == "string" then
    path = resolvePath(path)
  end
  local chunk, err
  if env ~= nil then
    chunk, err = realLoadfile(path, mode, env)
  elseif mode ~= nil then
    chunk, err = realLoadfile(path, mode)
  else
    chunk, err = realLoadfile(path)
  end
  if chunk and type(path) == "string" then
    for suffix, patch in pairs(themePatch) do
      if path:sub(-#suffix) == suffix then
        local inner = chunk
        chunk = function(...)
          local result = inner(...)
          if type(result) == "table" then patch(result) end
          return result
        end
        break
      end
    end
  end
  return chunk, err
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
-- The window the dashboard paints into: 480x320 is the X18 full screen, 784x294 the
-- X20 widget on a layout with the Ethos title bar, 800x480 the X20 full screen.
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
  -- No focus: the dashboard draws its focus frame only with focus, and a focus frame
  -- drawn on an early warm-up paint would end paintFrame() before the armed bar is drawn.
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

-- Every boolean field is recorded by the label of its line, so the check can find
-- "Armed warning" and flip it the way the pilot does.
local fields = {}
local function addLine(_, label) return {label = label} end
form.addLine = function(label) return {label = label} end
form.addExpansionPanel = function()
  return {open = function() end, addLine = addLine}
end
form.addBooleanField = function(line, _, get, set)
  fields[#fields + 1] = {label = line and line.label, get = get, set = set}
end

local function fieldByLabel(label)
  for _, f in ipairs(fields) do
    if f.label == label then return f end
  end
  return nil
end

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
-- Drive the dashboard paint with a recording lcd
-- ---------------------------------------------------------------------------

local dashboard = requireModule("widgets/dashboard.lua")
local bus = requireModule("lib/bus.lua")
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

local function setArmed(value)
  bus.publish("session.update", {
    connected = true,
    isArmed = value,
    batteryConfig = state.batteryConfig,
    batteryProfile = state.batteryProfile,
  })
  descriptor.wakeup(state)
end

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

local LABEL = "@i18n(widgets.dashboard.info_armed)@"

local function isRed(c)
  return type(c) == "table" and c.r == 214 and c.g == 40 and c.b == 40
end

-- The red bar is the full-width strip at the top, and the label hangs from it at y = 4.
-- Any other red rectangle (a frame edge, a second bar) is reported as `other`.
local function redRects()
  local found = {bar = false, label = false, other = false}
  for _, r in ipairs(rects) do
    if isRed(r.color) then
      if r.y == 0 and r.w == winW and r.h == 4 then
        found.bar = true
      elseif r.y == 4 then
        found.label = true
      else
        found.other = true
      end
    end
  end
  return found
end

-- The label hangs from the centre of the bar: its text sits where a label of its own
-- width, plus the 12 px of badge padding, centred in the 480 px window would put it,
-- and just below the 4 px bar.
-- With armed_badge = "left" the badge starts at x = 0, with "right" it ends at the
-- right edge; the text sits 6 px into the badge either way.
local function labelAt(align)
  local tw = #LABEL * 7   -- the stub's getTextSize
  local badgeW = tw + 12
  local bx = math.floor((winW - badgeW) / 2)
  if align == "left" then bx = 0 elseif align == "right" then bx = winW - badgeW end
  for _, t in ipairs(texts) do
    if t.text == LABEL then return t.x == bx + 6 and t.y == 7, string.format("label at x=%d, expected %d", t.x, bx + 6) end
  end
  return false, "no label drawn"
end

local function labelCentred() return labelAt("center") end

local function hasLabel()
  for _, t in ipairs(texts) do
    if t.text == LABEL then return true end
  end
  return false
end

-- The dashboard widget has no property for the warning any more: configure adds no
-- field and nothing is stored with the widget.
fields = {}
descriptor.configure(state)
check("widget: configure adds no Armed warning property", #fields == 0)
descriptor.write(state)
check("widget: nothing is stored with the widget", next(stored) == nil)

-- The real Settings > General page, with a stub header that lets the check press
-- Save. The store's file write and read are replaced by memory, so a save succeeds
-- without a radio file system and the page reopens with what was saved; everything
-- else on the save path is the real code.
local settingsStore = requireModule("lib/settings_store.lua")
local saved = nil
local realLoad = settingsStore.load
-- The page saves through commit() (issue #2892); save() is the same write for other callers.
-- Like the real commit(): the store keeps its own copy, and the published table is a
-- normalized copy, never the page's working table.
settingsStore.commit = function(settings)
  saved = settingsStore.clone(settings)
  return settingsStore.withDefaults(settings), settingsStore.clone(settings)
end
settingsStore.save = function(settings) return settingsStore.commit(settingsStore.clone(settings)) ~= nil end
settingsStore.load = function()
  if saved then return settingsStore.clone(saved) end
  return realLoad()
end

local headerOpts = nil
local realHeader = package.loaded["rfsuite.app.header"]
local realCloseKey = package.loaded["rfsuite.app.close_key"]
package.loaded["rfsuite.app.header"] = {
  build = function(_, opts)
    headerOpts = opts
    return {setSaveEnabled = function() end, focusSave = function() end}
  end,
}
package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return false end}
local settingsPage = assert(loadfile("app/pages/settings_general.lua"))()
package.loaded["rfsuite.app.header"] = realHeader
package.loaded["rfsuite.app.close_key"] = realCloseKey

-- Opens the page, sets "Armed warning" and presses Save, confirming the dialog.
local SETTING_LABEL = "@i18n(app.modules.settings.armed_warning)@"
local function setWarningInSettings(value)
  fields, dialogs, headerOpts = {}, {}, nil
  settingsPage.open({onBack = function() end})
  local field = fieldByLabel(SETTING_LABEL)
  if not check("settings: General has an Armed warning field", field ~= nil) then return nil end
  field.set(value)
  headerOpts.onSave()
  local confirm = dialogs[#dialogs]
  if confirm and confirm.buttons and confirm.buttons[1] then confirm.buttons[1].action() end
  descriptor.wakeup(state)
  return field
end

-- Nothing saved yet: the setting reads on.
settingsPage.open({onBack = function() end})
local field = fieldByLabel(SETTING_LABEL)
check("settings: the Armed warning field is on by default", field ~= nil and field.get() == true)

-- 1. Disarmed: no red, no label.
setArmed(false)
paintFrame()
local r = redRects()
check("disarmed: no red bar is drawn", not r.bar)
check("disarmed: no Armed label is drawn", not hasLabel() and not r.label)
check("disarmed: nothing else red is drawn", not r.other)

-- 2. Armed (property on, default): a bar across the top, the label hanging below it,
--    and no frame on the other edges.
setArmed(true)
paintFrame()
r = redRects()
check("armed: the red bar is drawn across the top edge", r.bar)
check("armed: the Armed label is drawn", hasLabel())
check("armed: the label hangs from the centre of the bar", labelCentred())
check("armed: no frame edge or other red rectangle is drawn", not r.other)

-- 3. Disarmed again: the warning goes away.
setArmed(false)
paintFrame()
r = redRects()
check("disarmed again: the red bar is gone", not r.bar and not r.label)

-- 4. Switched off in Settings > General and saved: armed draws no warning at all.
setWarningInSettings(false)
check("settings: save stores armed_warning off",
  saved ~= nil and saved.general and saved.general.armed_warning == false)
setArmed(true)
paintFrame()
r = redRects()
check("setting off, armed: no red bar is drawn", not r.bar and not r.label and not r.other)
check("setting off, armed: no Armed label is drawn", not hasLabel())

-- 5. Switched back on and saved: the warning returns.
setWarningInSettings(true)
check("settings: save stores armed_warning on",
  saved ~= nil and saved.general and saved.general.armed_warning == true)
paintFrame()
r = redRects()
check("setting on again, armed: the red bar is drawn", r.bar)

-- 6. The label's position follows the painted theme. AERC keeps its battery
--    percentage at the top centre and asks for the left (armed_badge in its init.lua);
--    a theme that asks for nothing keeps the centre. The theme is switched the way
--    Settings > Dashboard publishes it.
local function selectTheme(key)
  local snapshot = settingsStore.clone(saved)
  snapshot.dashboard = snapshot.dashboard or {}
  snapshot.dashboard.use_same_theme = true
  snapshot.dashboard.theme_preflight = key
  snapshot.dashboard.theme_inflight = key
  snapshot.dashboard.theme_postflight = key
  bus.publish("settings.update", snapshot)
  descriptor.wakeup(state)
end

-- One paint after a theme switch: wakeups until the new theme has drawn.
local function paintTheme()
  for _ = 1, 10 do
    if paintFrame() then
      if hasLabel() then return true end
    else
      return false
    end
    descriptor.wakeup(state)
  end
  return hasLabel()
end

-- The X20 widget below the Ethos title bar: no theme header, the boxes start at the top.
winW, winH = 784, 294
selectTheme("system/aerc")
paintTheme()
r = redRects()
check("AERC, armed: the red bar is drawn", r.bar)
check("AERC, armed: the label hangs from the left end of the bar", labelAt("left"))
check("AERC, armed: no other red rectangle is drawn", not r.other)

-- Full screen the theme draws its header row at the top, and the header's centre is
-- the logo: the label stays in the centre there, AERC's setting notwithstanding.
winW, winH = 800, 480
paintTheme()
check("AERC full screen with its header: the label hangs from the centre", labelCentred())
winW, winH = 784, 294
paintTheme()
check("AERC back below the title bar: the label hangs from the left again", labelAt("left"))

selectTheme("system/default")
paintTheme()
check("back on Default, armed: the label hangs from the centre again", labelCentred())

-- 7. The value rules, on AERC with its files rewritten by the check: "right" puts
--    the label at the right end, a value from the state file wins over init.lua,
--    and an unknown value keeps the centre instead of guessing.
themePatch["themes/aerc/init.lua"] = function(t) t.armed_badge = "right" end
selectTheme("system/aerc")
paintTheme()
check("armed_badge = \"right\": the label hangs from the right end", labelAt("right"))

for _, file in ipairs({"preflight.lua", "inflight.lua", "postflight.lua"}) do
  themePatch["themes/aerc/" .. file] = function(t) t.armed_badge = "left" end
end
selectTheme("system/default")
paintTheme()
selectTheme("system/aerc")
paintTheme()
check("state file armed_badge = \"left\" overrides init.lua \"right\"", labelAt("left"))

for key in pairs(themePatch) do themePatch[key] = nil end
themePatch["themes/aerc/init.lua"] = function(t) t.armed_badge = "top" end
selectTheme("system/default")
paintTheme()
selectTheme("system/aerc")
paintTheme()
check("unknown armed_badge value: the label stays in the centre", labelCentred())
themePatch["themes/aerc/init.lua"] = nil

-- 7b. A header that resolves to no boxes draws nothing: engine.lua buildRects() only
--     reserves the header when it has boxes after resolving header_boxes. The label
--     then keeps the theme's side, here "left" from aerc-n's init.lua, at full screen.
--     header_boxes is a function, as a theme may give it; a truthy value alone must
--     not count as a drawn header. aerc-n's state files are patched before their
--     first load, because the dashboard caches each state definition.
for _, file in ipairs({"preflight.lua", "inflight.lua", "postflight.lua"}) do
  themePatch["themes/aerc-n/" .. file] = function(t)
    t.header_layout = {height = 40, cols = 1, rows = 1}
    local shipped = t.header_boxes
    local calls = 0
    -- The first resolve, the engine's when it prepares the layout, finds no header.
    -- Later resolves find the shipped header. The label must follow the engine's
    -- decision, not a second resolve by the widget.
    t.header_boxes = function()
      calls = calls + 1
      if calls == 1 then return {} end
      if type(shipped) == "function" then return shipped() end
      return shipped
    end
  end
end
winW, winH = 800, 480
selectTheme("system/aerc-n")
paintTheme()
local engineMod = requireModule("widgets/dashboard/engine.lua")
check("full screen, the engine reserves no header: the label keeps the theme's side (left)",
  engineMod.headerDrawn ~= nil and engineMod.headerDrawn() == false and labelAt("left"))
for _, file in ipairs({"preflight.lua", "inflight.lua", "postflight.lua"}) do
  themePatch["themes/aerc-n/" .. file] = nil
end

-- 8. The shipped themes that keep something at the top centre, below the Ethos title
--    bar, in both armed layouts: armed on the ground draws preflight, flying draws
--    inflight. The sides were chosen from Ethos simulator screenshots (X20S): the
--    side that is clear in both layouts. Bastion is clear at the centre in preflight
--    and sets the right in its inflight.lua only. SRB-RC keeps the centre: its BEC
--    title ends left of the label.
local function setPhase(flightState)
  bus.publish("session.update", {
    connected = true,
    isArmed = true,
    flightState = flightState,
    batteryConfig = state.batteryConfig,
    batteryProfile = state.batteryProfile,
  })
  descriptor.wakeup(state)
end

local SHIPPED = {
  {"aerc", "left", "left"},
  {"aerc-n", "left", "left"},
  {"bastion", "center", "right"},
  {"danielrc", "right", "right"},
  {"kse4", "right", "right"},
  {"kse5", "left", "left"},
  {"srb-rc", "center", "center"},
  {"default", "center", "center"},
}
winW, winH = 784, 294
for _, row in ipairs(SHIPPED) do
  local theme, armedSide, flyingSide = row[1], row[2], row[3]
  selectTheme("system/" .. theme)
  setPhase("armed")
  paintTheme()
  check(theme .. ", armed on the ground: the label hangs " .. armedSide, labelAt(armedSide))
  setPhase("inflight")
  paintTheme()
  check(theme .. ", flying: the label hangs " .. flyingSide, labelAt(flyingSide))
end
setPhase("armed")

-- 7c. The side follows the theme that owns the state drawn. leftbroken asks for "left" in
--     its init.lua, but its preflight does not load, so Default's preflight is drawn and the
--     label takes Default's centre. leftok loads fine and keeps its own "left".
winW, winH = 784, 294
selectTheme("user/leftbroken")
paintTheme()
check("user theme with a broken preflight: the label follows the drawn Default state (centre)", labelCentred())
selectTheme("user/leftok")
paintTheme()
check("user theme with its own preflight: the label keeps its init.lua side (left)", labelAt("left"))
setPhase("armed")

-- A paint that raises an ordinary error draws no side of its own: the label falls back to the
-- centre, not to the side of the frame before (CodeRabbit on #2872). The engine is the module
-- dashboard.lua paints with; its paint is replaced once, and restored by the same call.
do
  local engine = requireModule("widgets/dashboard/engine.lua")
  local realPaint = engine.paint
  selectTheme("system/aerc")
  setPhase("armed")
  paintTheme()
  check("failed paint: before it, AERC hangs the label left", labelAt("left"))
  engine.paint = function()
    engine.paint = realPaint
    error("harness: ordinary paint error")
  end
  rects, texts = {}, {}
  local ok = pcall(descriptor.paint, state)
  check("failed paint: the dashboard survives it (no error out of paint)", ok)
  check("failed paint: no side kept from the frame before, the label is centred", labelCentred())
end

-- 7. A tool opening frees the dashboard, and it rebuilds behind the splash (#2973). The
--    armed bar and the footer banner do not wait for the theme: both are drawn over the
--    splash frame as over a theme frame. The footer is the Lua pass's restart notice,
--    shown while the background task reports in.
do
  local FOOTER_TEXT = "@i18n(app.msg_luac_restart)@"
  local function hasText(s)
    for _, t in ipairs(texts) do
      if t.text == s then return true end
    end
    return false
  end
  setArmed(true)
  state.luacNotice = {notice = "restart"}
  state.taskStatusAt = os.clock()
  paintFrame()
  check("theme frame, armed: the red bar is drawn", redRects().bar)
  check("theme frame: the footer banner is drawn", hasText(FOOTER_TEXT))

  bus.publish("tool.opening", {})
  check("tool opened: the dashboard rebuilds behind the splash",
    state.dashboardShowLoading == true and state.dashboardWarm ~= true)
  state.taskStatusAt = os.clock()
  rects, texts = {}, {}
  local ok, err = pcall(descriptor.paint, state)
  check("splash frame: the dashboard paints without error", ok, err)
  check("splash frame: the splash is still showing", state.dashboardShowLoading == true)
  local splash = redRects()
  check("splash frame, armed: the red bar is drawn across the top edge", splash.bar)
  check("splash frame, armed: the Armed label is drawn", hasLabel())
  check("splash frame: the footer banner is drawn", hasText(FOOTER_TEXT))

  state.luacNotice = nil
  state.taskStatusAt = os.clock()
  check("after the splash: the dashboard draws its theme again",
    paintFrame() and state.dashboardShowLoading ~= true)
end

-- 8. A partial frame and a tool opening (#2973). When the theme's paint stops at the
--    instruction limit, the engine continues from that box on the next paint and skips
--    what it drew before, so the splash must not be drawn over that partial frame. A tool
--    opening while a retry is pending starts the new engine at the first box.
--    The splash is recognised by its bar: 6 px high, on the grey (60, 60, 60) track.
do
  local function splashDrawn()
    for _, r in ipairs(rects) do
      local c = r.color
      if type(c) == "table" and c.r == 60 and c.g == 60 and c.b == 60 and r.h == 6 then return true end
    end
    return false
  end
  setArmed(false)
  state.dashboardPaintRetryPending = true
  state.dashboardPaintRetryIndex = 2
  bus.publish("tool.opening", {})
  check("tool opened during a retry: the retry cursor starts over",
    state.dashboardPaintRetryPending ~= true and state.dashboardPaintRetryIndex == nil)

  rects, texts = {}, {}
  pcall(descriptor.paint, state)
  check("rebuilding: the splash is drawn", splashDrawn())
  for _ = 1, 20 do
    if state.dashboardWarm == true then break end
    descriptor.wakeup(state)
  end
  check("rebuilding: the dashboard is warm again", state.dashboardWarm == true)

  local engine = package.loaded["rfsuite.widgets.dashboard.engine"]
  check("rebuilding: the engine is loaded again", engine ~= nil)
  if engine then
    local realPaint = engine.paint
    engine.paint = function()
      engine.paint = realPaint
      error("Max instructions count reached", 0)
    end
    rects, texts = {}, {}
    local ok = pcall(descriptor.paint, state)
    check("partial frame: paint returns without error", ok)
    check("partial frame: the engine waits to continue it", state.dashboardPaintRetryPending == true)
    check("partial frame: the splash is not drawn over it", not splashDrawn())
    check("after the retry: the dashboard draws its theme",
      paintFrame() and state.dashboardShowLoading ~= true)
  end
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
