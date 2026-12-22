-- Behaviour check for the header's info button and the Info page it opens (issue #2898; the
-- button opened a connection dialog before, issue #2318).
--
-- Run it:
--     lua5.4 bin/connection_details/verify_connection_details.lua
--     lua5.4 bin/connection_details/verify_connection_details.lua --self-test
--
-- What it drives, and why:
--   * app/header.lua, real: the info button sits on the right half of the sixth slot on every
--     screen. A menu screen passes onInfo and the press calls it. A page does not: the press leaves
--     the page by its own Back and asks for the Info page while Back runs, so the menu screen the
--     page returns to can take the request (app/menu_container.lua). A page that asks first (unsaved
--     changes) does not reach a menu screen, and the request is gone once Back returns. A screen
--     whose Back stays inside the page passes info = false and gets a disabled button.
--   * app/pages/info.lua, real, with app/settings_page.lua real under it: the Connection rows
--     show the link, the handshake's progress, the craft name, the firmware and the API version
--     from session.update, a dash for what the session does not hold, and a row is written only
--     when what it shows has changed. The page's own info button is disabled, and its level
--     choice lights Save as any field on a settings page does.
--   * The i18n markers are resolved from bin/i18n/json/en.json, as the build does, so the text
--     checked is the one the pilot reads.
--
-- The user level on the Info page, and the way the menu takes the request, are checked by
-- bin/user_level/verify_user_level.lua. How the page looks on the radio is a simulator check
-- (AGENTS.md section 11), not run here.
--
-- --self-test plants a header that forgets to clear the request after Back, and requires the
-- request checks to go red.

local SELF_TEST = false
for _, a in ipairs(arg or {}) do
  if a == "--self-test" then SELF_TEST = true end
end

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local function resolvePath(name)
  local f = io.open(name, "r")
  if f then f:close() return name end
  return SUITE .. "/" .. name
end

-- The header source, with the planted fault when --self-test asks for it.
local function headerChunk(planted)
  local f = assert(io.open(SUITE .. "/app/header.lua", "rb"))
  local text = f:read("a")
  f:close()
  if planted then
    local patched, n = text:gsub("(    local ok, err = pcall%(opts%.onBack%))\r?\n    infoRequested = false", "%1")
    assert(n == 1, "self-test: the line that clears the request was not found")
    text = patched
  end
  return assert(load(text, "@app/header.lua"))
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then path = resolvePath(path) end
  if env ~= nil then return realLoadfile(path, mode, env)
  elseif mode ~= nil then return realLoadfile(path, mode)
  else return realLoadfile(path) end
end

local plantFault = false
local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk
  if name == "app/header.lua" then
    chunk = headerChunk(plantFault)
  else
    local err
    chunk, err = loadfile(resolvePath(name))
    if not chunk then error(err) end
  end
  local ok, result = pcall(chunk)
  if not ok then error(result) end
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule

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

local function noop() end
local function anyStub()
  return setmetatable({}, {__index = function() return function() return anyStub() end end,
    __call = function() return anyStub() end})
end

-- The English strings, read from the locale source the build uses.
local EN = {}
do
  local f = assert(io.open(ROOT .. "/bin/i18n/json/en.json", "rb"))
  local text = f:read("a")
  f:close()
  for key, value in text:gmatch('"([%w_]+)": {\r?\n%s*"english": "(.-)",\r?\n') do
    EN[key] = value
  end
end
local function unescape(s) return (s:gsub("\\n", "\n"):gsub('\\"', '"'):gsub("\\\\", "\\")) end
local function resolve(text)
  if type(text) ~= "string" then return text end
  return (text:gsub("@i18n%(([%w%._]+)%)@", function(key)
    local name = key:match("([%w_]+)$")
    return EN[name] and unescape(EN[name]) or ("@i18n(" .. key .. ")@")
  end))
end
local realFormat = string.format
string.format = function(fmt, ...)
  local args = {...}
  for i = 1, select("#", ...) do
    if type(args[i]) == "string" then args[i] = resolve(args[i]) end
  end
  return realFormat(resolve(fmt), table.unpack(args, 1, select("#", ...)))
end

lcd = setmetatable({loadMask = function(p) return {path = p} end, getTextSize = function() return 10, 10 end,
  getWindowSize = function() return 800, 480 end, font = noop}, {__index = function() return noop end})
system = anyStub()
model = anyStub()
LEFT = 0

-- A form that records what a screen adds: lines with their label, static texts with every value
-- they were given, choice fields, and buttons.
local buttons, lines, texts, choices = {}, {}, {}, {}
local function resetForm() buttons, lines, texts, choices = {}, {}, {}, {} end
form = {
  clear = resetForm,
  invalidate = noop,
  openDialog = noop,
  height = function() return 40 end,
  addLine = function(label)
    local line = {label = label}
    lines[#lines + 1] = line
    return line
  end,
  getFieldSlots = function() return {{x = 0, y = 0, w = 10, h = 10}, {x = 10, y = 0, w = 10, h = 10},
    {x = 20, y = 0, w = 10, h = 10}, {x = 30, y = 0, w = 10, h = 10},
    {x = 40, y = 0, w = 10, h = 10}, {x = 50, y = 0, w = 10, h = 10}} end,
  addStaticText = function(line, _, text)
    local field = {line = line, shown = text, writes = 0}
    function field:value(v) self.shown = v; self.writes = self.writes + 1 end
    texts[#texts + 1] = field
    return field
  end,
  addChoiceField = function(line, _, list, get, set)
    local field = {line = line, list = list, get = get, set = set}
    choices[#choices + 1] = field
    return field
  end,
  addButton = function(_, rect, opts)
    local b = {rect = rect, opts = opts, enabled = true}
    function b:enable(v) self.enabled = v end
    function b:focus() end
    buttons[#buttons + 1] = b
    return b
  end,
}

package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return false end}
-- The level choice on the Info page reads and writes the settings through
-- app/settings_page.lua; the file half is bin/user_level's, so the store here
-- only has to answer what settings_page asks.
local function deepCopy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = deepCopy(x) end
  return out
end
local function deepSame(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, x in pairs(a) do if not deepSame(x, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end
local LEVEL_RANK = {beginner = 1, intermediate = 2, advanced = 3}
package.loaded["rfsuite.lib.settings_store"] = {
  USER_LEVELS = {"beginner", "intermediate", "advanced"},
  load = function() return {general = {user_level = "advanced"}} end,
  clone = deepCopy,
  same = deepSame,
  userLevelRank = function(s)
    return LEVEL_RANK[s and s.general and s.general.user_level] or 3
  end,
  commit = function(s) return deepCopy(s), deepCopy(s) end,
}
package.loaded["rfsuite.app.settings_save"] = {reportFailure = noop}

local bus = requireModule("lib/bus.lua")

-- ---------------------------------------------------------------------------
-- 1. The header's info button
-- ---------------------------------------------------------------------------

local function runHeaderChecks()
  package.loaded["rfsuite.app.header"] = nil
  local header = requireModule("app/header.lua")
  local requestOk = true
  local function requestCheck(label, ok, detail)
    requestOk = check(label, ok, detail) and requestOk
  end

  print("header: the button")
  resetForm()
  header.build("Test", {onBack = noop, onSave = noop, onReload = noop, onTool = noop})
  local info = buttons[#buttons]
  -- Slot six is x=50 w=10; the info button takes its right half (#2618).
  check("a page's header ends with the info button, on the right half of the sixth slot",
    #buttons == 5 and info.rect.x == 55 and info.rect.w == 5,
    "buttons=" .. #buttons .. " x=" .. tostring(info and info.rect.x) .. " w=" .. tostring(info and info.rect.w))
  check("the info button shows the info icon and can be pressed",
    info and info.opts.icon and info.opts.icon.path == "app/gfx/nav/info.png"
      and type(info.opts.press) == "function" and info.enabled)

  print("header: on a menu screen")
  resetForm()
  local infoCalls, backCalls = 0, 0
  header.build("Menu", {onBack = function() backCalls = backCalls + 1 end,
    onInfo = function() infoCalls = infoCalls + 1 end})
  local menuInfo = buttons[#buttons]
  check("a menu screen's header has the info button on the same slot",
    menuInfo.rect.x == 55 and menuInfo.rect.w == 5 and menuInfo.enabled)
  menuInfo.opts.press()
  check("the press calls the screen's own onInfo, not its Back", infoCalls == 1 and backCalls == 0,
    "onInfo=" .. infoCalls .. " onBack=" .. backCalls)
  requestCheck("a menu screen's press leaves no request behind", header.takeInfoRequest() == false)

  print("header: on a page")
  resetForm()
  local seenDuringBack, secondTake = nil, nil
  header.build("Page", {onSave = noop, onBack = function()
    -- What the menu screen the page returns to does in openScreen().
    seenDuringBack = header.takeInfoRequest()
    secondTake = header.takeInfoRequest()
  end})
  buttons[#buttons].opts.press()
  check("the press leaves the page by its Back, and the screen it returns to sees the request",
    seenDuringBack == true, "takeInfoRequest() during Back = " .. tostring(seenDuringBack))
  check("the request is taken once: a second take inside the same Back is false", secondTake == false)

  resetForm()
  local asked = false
  header.build("Dirty page", {onSave = noop, onBack = function()
    -- A page with unsaved changes opens its leave dialog and stays.
    asked = true
  end})
  buttons[#buttons].opts.press()
  requestCheck("a page that asks first does not keep the request for a later Back",
    asked and header.takeInfoRequest() == false)

  resetForm()
  local backs = 0
  header.build("Sub-screen", {onSave = noop, info = false, onBack = function() backs = backs + 1 end})
  local disabled = buttons[#buttons]
  disabled.opts.press()
  check("info = false: the button is there, disabled, and its press does not run Back",
    disabled.rect.x == 55 and disabled.enabled == false and backs == 0, "enabled=" .. tostring(disabled.enabled)
      .. " backs=" .. backs)
  resetForm()
  header.build("Sub-menu", {onBack = noop, info = false})
  check("info = false disables the button on a header without Save, Reload or Tool too",
    buttons[#buttons].enabled == false)

  return requestOk
end

local headerRequestOk = runHeaderChecks()

-- ---------------------------------------------------------------------------
-- 2. The Info page's Connection rows
-- ---------------------------------------------------------------------------

print("info page")
package.loaded["rfsuite.app.header"] = nil
package.loaded["rfsuite.app.diagnostics_common"] = nil
local infoPage = assert(loadfile("app/pages/info.lua"))()

local function rowFor(label)
  for i = 1, #texts do
    if resolve(texts[i].line.label) == label then return texts[i] end
  end
  return nil
end
local function shown(label)
  local row = rowFor(label)
  return row and resolve(row.shown)
end

resetForm()
local backCalls = 0
infoPage.open({onBack = function() backCalls = backCalls + 1 end,
  setEventHandler = noop, setWakeupHandler = noop, setCleanupHandler = noop})

local sectionSeen = false
for i = 1, #lines do
  if resolve(lines[i].label) == "Connection" then sectionSeen = true end
end
check("the page has a Connection section", sectionSeen)
check("the user level is the page's first line, a choice of three",
  choices[1] and resolve(choices[1].line.label) == "User level" and #choices[1].list == 3
    and lines[2] == choices[1].line)

-- The header is Menu, Save, Reload, Tool, Info.
check("the Info page's own info button is disabled", buttons[5] and buttons[5].enabled == false)
check("Save is dark while the level is the stored one", buttons[2] and buttons[2].enabled == false)
choices[1].set(2)
check("choosing another level lights Save instead of applying it",
  buttons[2].enabled == true and choices[1].get() == 2)
choices[1].set(3)
check("choosing the stored level again darkens Save", buttons[2].enabled == false)

check("before any session.update the link reads not connected and the handshake 0 of 8",
  shown("Link") == "not connected" and shown("Handshake") == "0 of 8 steps",
  "link=" .. tostring(shown("Link")) .. " handshake=" .. tostring(shown("Handshake")))

bus.publish("session.update", {connected = true, craftName = "Heli", rfVersion = "4.6.0",
  apiVersion = "12.10", handshake = {apiVersion = true, fcVariant = true, mcuId = true}})
check("a connected link says so, with the handshake's steps done out of eight",
  shown("Link") == "connected" and shown("Handshake") == "3 of 8 steps",
  "link=" .. tostring(shown("Link")) .. " handshake=" .. tostring(shown("Handshake")))
check("the rows name the craft, the firmware and the API the session holds",
  shown("Craft Name") == "Heli" and shown("Firmware") == "4.6.0" and shown("MSP Version") == "12.10",
  "craft=" .. tostring(shown("Craft Name")) .. " firmware=" .. tostring(shown("Firmware"))
    .. " api=" .. tostring(shown("MSP Version")))

local linkWrites = rowFor("Link").writes
local handshakeWrites = rowFor("Handshake").writes
local apiWrites = rowFor("MSP Version").writes
bus.publish("session.update", {connected = true, craftName = "Heli", rfVersion = "4.6.0",
  apiVersion = "12.10", handshake = {apiVersion = true, fcVariant = true, mcuId = true}})
check("the same session again writes no row",
  rowFor("Link").writes == linkWrites and rowFor("Handshake").writes == handshakeWrites
    and rowFor("MSP Version").writes == apiWrites)

bus.publish("session.update", {connected = true, fcVersion = "4.5.1", apiVersionMajor = 12,
  apiVersionMinor = 9, handshake = {apiVersion = true, fcVariant = true, mcuId = true, craftName = true,
  clockSynced = true, batteryConfig = true, smartfuelConfig = true, rxMap = true}})
check("with every handshake step done the count reaches eight of eight", shown("Handshake") == "8 of 8 steps")
check("without a Rotorflight version the firmware row shows the flight controller's version",
  shown("Firmware") == "4.5.1", tostring(shown("Firmware")))
check("an API version kept as major and minor reads major.minor", shown("MSP Version") == "12.9",
  tostring(shown("MSP Version")))
check("a craft name the session no longer holds reads as a dash", shown("Craft Name") == "-",
  tostring(shown("Craft Name")))

bus.publish("session.update", {connected = false, handshake = {}})
check("a link that is down says so, and its versions read as a dash",
  shown("Link") == "not connected" and shown("Firmware") == "-" and shown("MSP Version") == "-")

do
  local done, total = infoPage.handshakeProgress(nil)
  check("no session at all counts 0 of 8, not an error", done == 0 and total == 8)
end

-- Back through the page's header: the page unsubscribes before it leaves.
local pageHeaderBack = buttons[1]
pageHeaderBack.opts.press()
local writesAfterBack = rowFor("Link").writes
bus.publish("session.update", {connected = true, handshake = {}})
check("Back leaves the page once and its rows take no further session.update",
  backCalls == 1 and rowFor("Link").writes == writesAfterBack, "onBack=" .. backCalls)

-- ---------------------------------------------------------------------------
-- self-test
-- ---------------------------------------------------------------------------

if SELF_TEST then
  print("")
  print("self-test: a header that keeps the request after Back")
  local realChecks, realFailures = checks, failures
  plantFault = true
  local plantedOk = runHeaderChecks()
  plantFault = false
  checks, failures = realChecks, realFailures
  if plantedOk then
    print("SELF-TEST FAILED -- the request checks stayed green with the fault planted")
    os.exit(1)
  end
  print("SELF-TEST PASSED -- the request checks go red when the request outlives Back")
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit((failures == 0 and headerRequestOk) and 0 or 1)
