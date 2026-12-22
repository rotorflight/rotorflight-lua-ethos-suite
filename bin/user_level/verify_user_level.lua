-- Behaviour check for the user levels (issue #2898): Beginner, Intermediate and Advanced decide
-- how much of the menu shows, and the level applies the moment it is chosen.
--
-- Run it:
--     lua5.4 bin/user_level/verify_user_level.lua
--     lua5.4 bin/user_level/verify_user_level.lua --self-test
--
-- What it drives, and why:
--   1. lib/settings_store.lua, real, on a settings file of its own (the radio's
--      SCRIPTS:/rfsuite.user/ is mapped to a temporary file): no file is a new install and starts on
--      Beginner, and the first save keeps it; a file written before the levels (no user_level)
--      reads as Advanced, so an update hides nothing; an unknown value reads as Advanced.
--   2. app/menu_data.lua, real: every minLevel is 2 or 3; at no level does a submenu tile show
--      that opens onto an empty screen; a few pages are pinned to the level the issue gives them;
--      and app/armed_gating.lua locks exactly the same entries with and without the minLevel
--      fields (minLevel is a field of its own because visibleWhen would unlock an entry).
--   3. app/menu_container.lua, real, with the real header and tile grid, on a small menu: the
--      tiles a level shows; the info button on a menu screen opens the Info page over it and Back
--      returns to that screen; the info button on a clean page leaves the page and opens the Info
--      page over the menu screen it returns to; on a page that asks first it opens nothing.
--   4. app/pages/info.lua, real: the level choice shows the stored level, writes a new one at once
--      (with the rest of the file unchanged) and publishes settings.update; choosing the same
--      level writes nothing; a refused write reports the failure and keeps the old level.
--   5. app/pages/settings_general.lua through the real app/settings_page.lua: the same choice
--      writes the level at once, leaves another unsaved edit unsaved (Save stays lit), and a later
--      Save writes that edit without putting the old level back.
--
-- The way app/tool.lua hands settings.update to menu_container is driven by the tool harnesses in
-- bin/tool_ui, which run the real tool on a settings file without user_level (Advanced).
--
-- --self-test plants a menu_container that ignores minLevel and requires the level checks of
-- part 3 to go red.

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

-- ---------------------------------------------------------------------------
-- The radio's user folder, mapped to temporary files
-- ---------------------------------------------------------------------------

local USER_DIR = "SCRIPTS:/rfsuite.user/"
local SETTINGS = USER_DIR .. "settings.ini"
local tmpBase = os.tmpname()
os.remove(tmpBase)
local mapped = {}
local function mapPath(path)
  if type(path) == "string" and path:sub(1, #USER_DIR) == USER_DIR then
    local real = tmpBase .. "_" .. path:sub(#USER_DIR + 1)
    mapped[real] = true
    return real
  end
  return path
end
local refuseWrites = false
local realOpen, realRename, realRemove, realExit = io.open, os.rename, os.remove, os.exit
io.open = function(path, mode, ...)
  local real = mapPath(path)
  if refuseWrites and real ~= path and mode and mode:find("[wa]") then
    return nil, "refused by the harness"
  end
  return realOpen(real, mode, ...)
end
os.rename = function(a, b) return realRename(mapPath(a), mapPath(b)) end
os.remove = function(path) return realRemove(mapPath(path)) end
local function removeMapped()
  for real in pairs(mapped) do realRemove(real) end
end
os.exit = function(...)
  removeMapped()
  return realExit(...)
end

local function writeSettings(text)
  if text == nil then
    os.remove(SETTINGS)
    return
  end
  local f = assert(io.open(SETTINGS, "wb"))
  f:write(text)
  f:close()
end
local function readSettings()
  local f = io.open(SETTINGS, "rb")
  if not f then return nil end
  local text = f:read("a")
  f:close()
  return text
end
local function iniValue(text, key)
  return text and text:match("\n" .. key .. "=([^\r\n]*)") or nil
end

-- ---------------------------------------------------------------------------
-- Loader and stubs
-- ---------------------------------------------------------------------------

local function resolvePath(name)
  local f = realOpen(name, "r")
  if f then f:close() return name end
  return SUITE .. "/" .. name
end

-- menu_container's source, with the planted fault when --self-test asks for it.
local plantFault = false
local function menuContainerChunk()
  local f = assert(realOpen(SUITE .. "/app/menu_container.lua", "rb"))
  local text = f:read("a")
  f:close()
  if plantFault then
    local patched, n = text:gsub("if entry%.minLevel and entry%.minLevel > userLevel then return false end", "")
    assert(n == 1, "self-test: the minLevel test in isEntryVisible was not found")
    text = patched
  end
  return assert(load(text, "@app/menu_container.lua"))
end

local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk
  if name == "app/menu_container.lua" then
    chunk = menuContainerChunk()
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

lcd = setmetatable({
  loadMask = function(p) return {path = p} end,
  getTextSize = function(t) return #tostring(t) * 6, 10 end,
  getWindowSize = function() return 800, 480 end,
  font = noop,
}, {__index = function() return noop end})
local exits = 0
system = setmetatable({exit = function() exits = exits + 1 end, getVersion = function() return {simulation = true} end},
  {__index = function() return noop end})
LEFT, TEXT_LEFT = 0, 0

-- A form that records what a screen adds.
local buttons, lines, choices, dialogs = {}, {}, {}, {}
local function resetForm() buttons, lines, choices = {}, {}, {} end
form = {
  clear = resetForm,
  invalidate = noop,
  openDialog = function(opts) dialogs[#dialogs + 1] = opts return opts end,
  height = function() return 40 end,
  addLine = function(label)
    local line = {label = label}
    lines[#lines + 1] = line
    return line
  end,
  getFieldSlots = function() return {{x = 0, y = 0, w = 100, h = 30}, {x = 500, y = 0, w = 50, h = 30},
    {x = 550, y = 0, w = 50, h = 30}, {x = 600, y = 0, w = 50, h = 30},
    {x = 650, y = 0, w = 50, h = 30}, {x = 700, y = 0, w = 50, h = 30}} end,
  addStaticText = function(line, _, text)
    local field = {line = line, shown = text}
    function field:value(v) self.shown = v end
    function field:color() end
    return field
  end,
  addChoiceField = function(line, _, list, get, set)
    local field = {line = line, list = list, get = get, set = set}
    choices[#choices + 1] = field
    return field
  end,
  addBooleanField = function() return {} end,
  addExpansionPanel = function()
    return {open = noop, addLine = function(_, label) return form.addLine(label) end}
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
package.loaded["rfsuite.lib.memstats"] = {print = noop}
local failureReports = 0
package.loaded["rfsuite.app.settings_save"] = {reportFailure = function() failureReports = failureReports + 1 end}

local bus = requireModule("lib/bus.lua")
local published = {}
bus.subscribe("settings.update", function(s) published[#published + 1] = s end)

local function freshStore()
  package.loaded["rfsuite.lib.settings_store"] = nil
  return requireModule("lib/settings_store.lua")
end

-- The screen's tiles: the buttons with a text (the header's are icons only).
local function tileTitles()
  local out = {}
  for i = 1, #buttons do
    if buttons[i].opts.text then out[#out + 1] = buttons[i].opts.text end
  end
  return table.concat(out, ",")
end
local function tile(title)
  for i = #buttons, 1, -1 do
    if buttons[i].opts.text == title then return buttons[i] end
  end
  return nil
end
-- Every header builds Menu, Save, Reload, Tool, Info in that order.
local function headerButton(index) return buttons[index] end
local INFO, SAVE = 5, 2

-- ---------------------------------------------------------------------------
-- 1. The stored level
-- ---------------------------------------------------------------------------

print("1. the stored level")
do
  writeSettings(nil)
  local store = freshStore()
  local s = store.load()
  check("no settings file: a new install starts on Beginner",
    s.general.user_level == "beginner" and store.userLevelRank(s) == 1, tostring(s.general.user_level))
  local publishedSettings = store.commit(s)
  check("the first save writes the level, so the file keeps Beginner",
    publishedSettings and iniValue(readSettings(), "user_level") == "beginner", readSettings())
  check("read back from that file, the level is still Beginner",
    freshStore().load().general.user_level == "beginner")

  writeSettings("[general]\ntxbatt_type=1\n")
  s = freshStore().load()
  check("a settings file from before the levels (no user_level) reads as Advanced",
    s.general.user_level == "advanced" and freshStore().userLevelRank(s) == 3, tostring(s.general.user_level))

  writeSettings("[general]\nuser_level=intermediate\n")
  check("a stored Intermediate reads as Intermediate", freshStore().userLevelRank(freshStore().load()) == 2)

  writeSettings("[general]\nuser_level=expert\n")
  check("an unknown value reads as Advanced", freshStore().load().general.user_level == "advanced")

  local store2 = freshStore()
  check("userLevelRank without settings is Advanced", store2.userLevelRank(nil) == 3 and store2.userLevelRank({}) == 3)
  check("the levels are Beginner, Intermediate, Advanced in that order",
    table.concat(store2.USER_LEVELS, ",") == "beginner,intermediate,advanced")
end

-- ---------------------------------------------------------------------------
-- 2. The real menu tree
-- ---------------------------------------------------------------------------

print("2. the real menu tree")
local menuData = requireModule("app/menu_data.lua")
local ROOT_ENTRIES, MENUS = menuData.ROOT_ENTRIES, menuData.MENUS

local function eachEntry(fn)
  local function walk(entries, path, depth)
    if depth > 16 then return end
    for _, e in ipairs(entries or {}) do
      local here = path .. "/" .. tostring(e.menuId or e.script or e.title)
      fn(e, here)
      if e.menuId and MENUS[e.menuId] then walk(MENUS[e.menuId].entries, here, depth + 1) end
    end
  end
  walk(ROOT_ENTRIES, "", 0)
end

do
  local bad = {}
  eachEntry(function(e, path)
    if e.minLevel ~= nil and e.minLevel ~= 2 and e.minLevel ~= 3 then bad[#bad + 1] = path end
  end)
  check("every minLevel is 2 (Intermediate) or 3 (Advanced)", #bad == 0, table.concat(bad, " "))

  local function shows(e, level) return (e.minLevel or 1) <= level end
  local function hasVisible(menuId, level, depth)
    if depth > 16 then return false end
    for _, child in ipairs(MENUS[menuId].entries or {}) do
      if shows(child, level) and (child.script or (child.menuId and hasVisible(child.menuId, level, depth + 1))) then
        return true
      end
    end
    return false
  end
  for level = 1, 3 do
    local empty = {}
    eachEntry(function(e, path)
      if e.menuId and MENUS[e.menuId] and shows(e, level) and not hasVisible(e.menuId, level, 0) then
        empty[#empty + 1] = path
      end
    end)
    check(string.format("at level %d no submenu tile opens onto an empty screen", level), #empty == 0,
      table.concat(empty, " "))
  end

  local function levelOf(script)
    local found = nil
    eachEntry(function(e) if e.script == script then found = e.minLevel or 1 end end)
    return found
  end
  local pins = {
    {"app/pages/rates.lua", 1}, {"app/pages/tune_advisor.lua", 1}, {"app/pages/pids.lua", 2},
    {"app/pages/filters.lua", 3},
    {"app/pages/developer_settings.lua", 3}, {"app/pages/settings_general.lua", 1},
  }
  for _, pin in ipairs(pins) do
    check(string.format("%s needs level %d", pin[1], pin[2]), levelOf(pin[1]) == pin[2], tostring(levelOf(pin[1])))
  end

  -- The same tree without minLevel: armed_gating must lock exactly the same entries.
  local function copyTree(strip)
    local seen = {}
    local function copy(v)
      if type(v) ~= "table" then return v end
      if seen[v] then return seen[v] end
      local out = {}
      seen[v] = out
      for k, x in pairs(v) do
        if not (strip and k == "minLevel") then out[k] = copy(x) end
      end
      return out
    end
    return copy({root = ROOT_ENTRIES, menus = MENUS})
  end
  local function locks(tree)
    package.loaded["rfsuite.app.armed_gating"] = nil
    requireModule("app/armed_gating.lua").resolve(tree.root, tree.menus)
    local out = {}
    local function walk(entries, path, depth)
      if depth > 16 then return end
      for _, e in ipairs(entries or {}) do
        local here = path .. "/" .. tostring(e.menuId or e.script or e.title)
        out[#out + 1] = here .. "=" .. tostring(e.lockedWhileArmed)
        if e.menuId and tree.menus[e.menuId] then walk(tree.menus[e.menuId].entries, here, depth + 1) end
      end
    end
    walk(tree.root, "", 0)
    return table.concat(out, "\n")
  end
  local with, without = locks(copyTree(false)), locks(copyTree(true))
  check("armed_gating locks the same entries with and without minLevel", with == without)
end

-- ---------------------------------------------------------------------------
-- 3. menu_container: what a level shows, and the info button
-- ---------------------------------------------------------------------------

-- Fake leaf pages, served to menu_container's loadfile() of a page.
local opened = {}
local pageStyle = "clean"
local pages = {
  ["app/pages/leaf.lua"] = function()
    return {open = function(opts)
      opened[#opened + 1] = "leaf"
      form.clear()
      local header = requireModule("app/header.lua")
      header.build("Leaf", {onSave = noop, onBack = function()
        if pageStyle == "clean" then opts.onBack() end
        -- "asks": a page with unsaved changes opens its leave dialog and stays.
      end})
    end}
  end,
}
local realLoadfile = loadfile
local infoOpts = nil
loadfile = function(path, ...)
  if pages[path] then return pages[path] end
  if path == "app/pages/info.lua" then
    -- Recorded, then the real page.
    local chunk = assert(realLoadfile(SUITE .. "/app/pages/info.lua"))
    return function()
      local info = chunk()
      return {open = function(opts)
        opened[#opened + 1] = "info"
        infoOpts = opts
        info.open(opts)
      end}
    end
  end
  return realLoadfile(path, ...)
end

local MENU_ROOT = {
  {title = "Basic", script = "app/pages/leaf.lua"},
  {title = "Middle", script = "app/pages/leaf.lua", minLevel = 2},
  {title = "Expert", script = "app/pages/leaf.lua", minLevel = 3},
  {title = "Sub", menuId = "sub", minLevel = 2},
}
local MENU_TREE = {sub = {title = "Sub", entries = {
  {title = "Inner", script = "app/pages/leaf.lua", minLevel = 2},
  {title = "Deep", script = "app/pages/leaf.lua", minLevel = 3},
}}}

local function runMenuChecks()
  local levelOk = true
  local function levelCheck(label, ok, detail)
    levelOk = check(label, ok, detail) and levelOk
  end
  package.loaded["rfsuite.app.menu_container"] = nil
  package.loaded["rfsuite.app.header"] = nil
  package.loaded["rfsuite.app.diagnostics_common"] = nil
  local container = requireModule("app/menu_container.lua")
  local nav = requireModule("app/navigation.lua").new()
  local function openRoot()
    container.openRoot(nav, MENU_ROOT, noop, noop, noop, noop, MENU_TREE, nil, nil)
  end

  openRoot()
  levelCheck("without a level set every tile shows (Advanced)", tileTitles() == "Basic,Middle,Expert,Sub", tileTitles())
  container.setUserLevel(1)
  openRoot()
  levelCheck("Beginner shows only the tiles without minLevel", tileTitles() == "Basic", tileTitles())
  container.setUserLevel(2)
  openRoot()
  levelCheck("Intermediate adds the minLevel 2 tiles", tileTitles() == "Basic,Middle,Sub", tileTitles())
  tile("Sub").opts.press()
  levelCheck("inside a submenu the level applies too", tileTitles() == "Inner", tileTitles())
  headerButton(1).opts.press()
  container.setUserLevel(3)
  openRoot()
  levelCheck("Advanced shows every tile", tileTitles() == "Basic,Middle,Expert,Sub", tileTitles())

  -- The info button on a menu screen.
  writeSettings("[general]\nuser_level=advanced\n")
  freshStore()
  nav = requireModule("app/navigation.lua").new()
  openRoot()
  opened = {}
  headerButton(INFO).opts.press()
  check("on a menu screen the info button opens the Info page", opened[#opened] == "info")
  infoOpts.onBack()
  check("Back from the Info page returns to the menu screen it was opened on",
    tileTitles() == "Basic,Middle,Expert,Sub" and exits == 0, tileTitles())

  -- The info button on a clean page.
  opened = {}
  pageStyle = "clean"
  tile("Basic").opts.press()
  check("a tile opens its page", opened[#opened] == "leaf")
  headerButton(INFO).opts.press()
  check("on a clean page the info button leaves the page and opens the Info page",
    opened[#opened] == "info" and #opened == 2, table.concat(opened, ","))
  infoOpts.onBack()
  check("Back from that Info page lands on the menu screen, not on the page",
    tileTitles() == "Basic,Middle,Expert,Sub" and exits == 0, tileTitles())

  -- On a page that asks first.
  opened = {}
  pageStyle = "asks"
  tile("Basic").opts.press()
  headerButton(INFO).opts.press()
  check("on a page that asks first the info button opens nothing", #opened == 1, table.concat(opened, ","))
  pageStyle = "clean"
  local leave = headerButton(1).opts.press
  leave()
  check("a later Back from that page opens the menu, not the Info page",
    #opened == 1 and tileTitles() == "Basic,Middle,Expert,Sub", table.concat(opened, ",") .. " / " .. tileTitles())
  return levelOk
end

print("3. menu_container")
local menuLevelOk = runMenuChecks()

-- ---------------------------------------------------------------------------
-- 4. The level on the Info page
-- ---------------------------------------------------------------------------

print("4. the Info page")
do
  writeSettings("[general]\ntxbatt_type=2\n")
  freshStore()
  package.loaded["rfsuite.app.diagnostics_common"] = nil
  package.loaded["rfsuite.app.header"] = nil
  resetForm()
  local info = assert(realLoadfile(SUITE .. "/app/pages/info.lua"))()
  info.open({onBack = noop, setEventHandler = noop, setWakeupHandler = noop, setCleanupHandler = noop})
  local level = choices[1]
  check("the choice shows the stored level (a file without user_level: Advanced)", level.get() == 3)

  published = {}
  level.set(2)
  local text = readSettings()
  check("choosing Intermediate writes it at once", iniValue(text, "user_level") == "intermediate", text)
  check("the rest of the file stays as it was", iniValue(text, "txbatt_type") == "2", text)
  check("settings.update carries the new level",
    #published == 1 and published[1].general.user_level == "intermediate")
  check("the choice now shows Intermediate", level.get() == 2)

  published = {}
  level.set(2)
  check("choosing the level it already has writes and publishes nothing", #published == 0)

  published = {}
  failureReports = 0
  refuseWrites = true
  level.set(1)
  refuseWrites = false
  check("a refused write reports the failure, publishes nothing and keeps the old level",
    failureReports == 1 and #published == 0 and level.get() == 2
      and iniValue(readSettings(), "user_level") == "intermediate",
    "reports=" .. failureReports .. " published=" .. #published .. " shown=" .. tostring(level.get()))

  level.set(1)
  check("after a refused write the next choice is written",
    iniValue(readSettings(), "user_level") == "beginner" and level.get() == 1)
end

-- ---------------------------------------------------------------------------
-- 5. The level in Settings -> General
-- ---------------------------------------------------------------------------

print("5. Settings / General")
do
  writeSettings("[general]\ntxbatt_type=0\nuser_level=advanced\n")
  freshStore()
  package.loaded["rfsuite.app.settings_page"] = nil
  package.loaded["rfsuite.app.header"] = nil
  resetForm()
  dialogs = {}
  local page = assert(realLoadfile(SUITE .. "/app/pages/settings_general.lua"))()
  page.open({onBack = noop, setEventHandler = noop, setWakeupHandler = noop, setCleanupHandler = noop})
  local level, txbatt = choices[1], choices[2]
  check("the user level is the page's first field and shows the stored level",
    level.line.label:find("user_level", 1, true) ~= nil and level.get() == 3)

  txbatt.set(2)
  check("an ordinary edit lights Save", headerButton(SAVE).enabled == true)

  published = {}
  level.set(1)
  local text = readSettings()
  check("choosing Beginner writes it at once", iniValue(text, "user_level") == "beginner", text)
  check("the other unsaved edit is not written with it", iniValue(text, "txbatt_type") == "0", text)
  check("settings.update carries the new level", #published == 1 and published[1].general.user_level == "beginner")
  check("Save stays lit for the edit that is still unsaved", headerButton(SAVE).enabled == true)
  check("the choice now shows Beginner", level.get() == 1)

  headerButton(SAVE).opts.press()
  local confirm = dialogs[#dialogs]
  if confirm and confirm.buttons then confirm.buttons[1].action() end
  text = readSettings()
  check("Save writes the edit and keeps the level chosen before",
    iniValue(text, "txbatt_type") == "2" and iniValue(text, "user_level") == "beginner", text)
  check("after Save nothing is left unsaved", headerButton(SAVE).enabled == false)
end

-- ---------------------------------------------------------------------------
-- self-test
-- ---------------------------------------------------------------------------

if SELF_TEST then
  print("")
  print("self-test: a menu_container that ignores minLevel")
  local realChecks, realFailures = checks, failures
  plantFault = true
  local plantedOk = runMenuChecks()
  plantFault = false
  checks, failures = realChecks, realFailures
  if plantedOk then
    print("SELF-TEST FAILED -- the level checks stayed green with minLevel ignored")
    os.exit(1)
  end
  print("SELF-TEST PASSED -- the level checks go red when minLevel is ignored")
end

print(string.format("\n%d checks, %d failed", checks, failures))
removeMapped()
os.exit((failures == 0 and menuLevelOk) and 0 or 1)
