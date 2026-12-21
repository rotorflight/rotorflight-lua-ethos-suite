-- Behaviour check for issue #2890: the Dashboard -> Toolbar settings page, wired through the
-- shared app/settings_page.lua, saves, asks on Back with unsaved changes, and drops its state
-- when Ethos closes the tool.
--
-- Run it:
--     lua5.4 bin/settings_page/verify_settings_page.lua
--
-- What it drives:
--   * The real src/rfsuite/app/pages/settings_dashboard_toolbar.lua, the real
--     app/settings_page.lua, the real bus, toolbar_targets and leave_confirm modules.
--     The store and the header are stubs; form records the fields and dialogs it gets.
--   * Save: an edited slot is saved once, published, and the button goes dark. A refused save
--     shows the save-failed dialog and publishes nothing.
--   * Back with unsaved changes asks (Save, Discard, Stay). Discard leaves the page and clears its
--     wakeup and cleanup handlers. A clean page leaves at once.
--   * Cleanup: after Ethos closes the tool, Back, Save and the slot setters do nothing, and no
--     dialog opens. Without the cleanup handler the page would keep its state alive.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  local last = 0
  for i = 1, #path do
    local ch = path:sub(i, i)
    if ch == "/" or ch == string.char(92) then last = i end
  end
  if last == 0 then return "." end
  return path:sub(1, last - 1)
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local function resolvePath(name)
  local f = io.open(name, "r")
  if f then f:close() return name end
  return SUITE .. "/" .. name
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then path = resolvePath(path) end
  if env ~= nil then return realLoadfile(path, mode, env)
  elseif mode ~= nil then return realLoadfile(path, mode)
  else return realLoadfile(path) end
end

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

-- A permissive stub: any field or call yields another permissive stub.
local function anything()
  local t = {}
  return setmetatable(t, {
    __index = function() return function() return anything() end end,
    __call = function() return anything() end,
  })
end

-- ---------------------------------------------------------------------------
-- Stubs for the parts of the UI and the store the page touches
-- ---------------------------------------------------------------------------

lcd = anything()
system = anything()
model = anything()
TEXT_LEFT = 0

local dialogs, slotFields = {}, {}
form = anything()
form.clear = function() end
form.openDialog = function(opts) dialogs[#dialogs + 1] = opts end
form.addChoiceField = function(_, _, _, getter, setter)
  slotFields[#slotFields + 1] = {getter = getter, setter = setter}
  return anything()
end

local headerOpts = nil
local saveEnabledCalls = {}
local headerHandle = anything()
headerHandle.setSaveEnabled = function(v) saveEnabledCalls[#saveEnabledCalls + 1] = v end
package.loaded["rfsuite.app.header"] = {build = function(_, opts) headerOpts = opts; return headerHandle end}
package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return true end}

local function deepcopy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = deepcopy(x) end
  return out
end

local function deepsame(a, b)
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  for k, v in pairs(a) do if not deepsame(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

local store = {saveCalls = 0, cloneCalls = 0, saveResult = true, stored = {dashboard = {}, general = {}}}
store.load = function() return deepcopy(store.stored) end
store.clone = function(settings)
  store.cloneCalls = store.cloneCalls + 1
  return deepcopy(settings)
end
store.same = deepsame
-- The real commit() normalizes once and returns the table to publish and its baseline copy (issue #2892).
store.commit = function(settings)
  store.saveCalls = store.saveCalls + 1
  if not store.saveResult then return nil end
  store.stored = deepcopy(settings)
  return deepcopy(settings), deepcopy(settings)
end
store.save = function(settings) return store.commit(settings) ~= nil end
package.loaded["rfsuite.lib.settings_store"] = store

local bus = requireModule("lib/bus.lua")
local toolbarTargets = requireModule("lib/toolbar_targets.lua")
local published = 0
bus.subscribe("settings.update", function() published = published + 1 end)

local page = requireModule("app/pages/settings_dashboard_toolbar.lua")

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function failureDialogOpened()
  for _, d in ipairs(dialogs) do
    if d.title == "@i18n(app.msg_save_failed_title)@" and d.message == "@i18n(app.msg_save_failed_local_body)@" then
      return true
    end
  end
  return false
end

local function leaveDialog()
  for i = #dialogs, 1, -1 do
    if dialogs[i].title == "@i18n(app.msg_unsaved_title)@" then return dialogs[i] end
  end
  return nil
end

local function buttonByLabel(dialog, label)
  for _, b in ipairs(dialog.buttons or {}) do
    if b.label == label then return b end
  end
  return nil
end

-- A fresh run of the page. Returns the handler spies the tool would have received.
local function openPage()
  dialogs, saveEnabledCalls, slotFields = {}, {}, {}
  published, store.saveCalls, store.saveResult = 0, 0, true
  headerOpts = nil
  local spies = {onBackCalls = 0, wakeup = "unset", cleanup = nil, event = nil}
  page.open({
    onBack = function() spies.onBackCalls = spies.onBackCalls + 1 end,
    setWakeupHandler = function(fn) spies.wakeup = fn end,
    setCleanupHandler = function(fn) spies.cleanup = fn end,
    setEventHandler = function(fn) spies.event = fn end,
  })
  return spies
end

-- Changes slot 1 to a target other than the one stored, the way the pilot picks it.
local function changeSlotOne()
  local storedId = toolbarTargets.slotTarget(store.stored.dashboard, 1)
  local pos = 1
  if toolbarTargets.ORDER[1] == storedId then pos = 2 end
  slotFields[1].setter(pos)
  return toolbarTargets.ORDER[pos]
end

local lastSaveEnabled = function() return saveEnabledCalls[#saveEnabledCalls] end

-- ---------------------------------------------------------------------------
-- Open: the page starts clean and registers its handlers
-- ---------------------------------------------------------------------------

print("open")
local spies = openPage()
check("opening the page opens no dialog", #dialogs == 0)
check("the Save button starts dark", lastSaveEnabled() == false, tostring(lastSaveEnabled()))
check("the page clears the wakeup handler", spies.wakeup == nil, tostring(spies.wakeup))
check("the page registers a cleanup handler", type(spies.cleanup) == "function")
check("the page registers the physical Back handler", type(spies.event) == "function")
check("the page offers one choice per toolbar slot", #slotFields == toolbarTargets.SLOT_COUNT,
      "fields=" .. #slotFields)

-- ---------------------------------------------------------------------------
-- Save: an edit lights the button, Save stores it once and publishes it
-- ---------------------------------------------------------------------------

print("accepted save")
spies = openPage()
local newId = changeSlotOne()
check("a real edit lights the Save button", lastSaveEnabled() == true, tostring(lastSaveEnabled()))
headerOpts.onSave()
local confirm = dialogs[#dialogs]
check("Save asks for confirmation", confirm ~= nil and confirm.title == "@i18n(app.msg_save_settings)@")
local clonesBeforeSave = store.cloneCalls
if confirm and confirm.buttons and confirm.buttons[1] then confirm.buttons[1].action() end
check("the store is asked to save once", store.saveCalls == 1, "saveCalls=" .. store.saveCalls)
-- Each clone normalizes the whole schema (issue #2892). This harness only shows that the page
-- itself does not clone on Save; the normalization count of the real commit() is measured by
-- bin/perf/verify_settings_save_budget.lua.
check("the page clones nothing on Save", store.cloneCalls - clonesBeforeSave == 0,
      "clones=" .. (store.cloneCalls - clonesBeforeSave))
check("the saved slot holds the chosen target",
      store.stored.dashboard[toolbarTargets.slotKey(1)] == newId,
      tostring(store.stored.dashboard[toolbarTargets.slotKey(1)]))
check("an accepted save publishes once", published == 1, "published=" .. published)
check("an accepted save darkens the Save button", lastSaveEnabled() == false, tostring(lastSaveEnabled()))
check("an accepted save shows no failure dialog", not failureDialogOpened())

-- ---------------------------------------------------------------------------
-- Refused save: nothing is published, the button stays lit, the failure dialog opens
-- ---------------------------------------------------------------------------

print("refused save")
spies = openPage()
changeSlotOne()
store.saveResult = false
headerOpts.onSave()
dialogs[#dialogs].buttons[1].action()
check("the store was asked to save", store.saveCalls == 1, "saveCalls=" .. store.saveCalls)
check("a refused save publishes nothing", published == 0, "published=" .. published)
check("a refused save keeps the Save button lit", lastSaveEnabled() == true, tostring(lastSaveEnabled()))
check("a refused save shows the save-failed dialog", failureDialogOpened())

-- ---------------------------------------------------------------------------
-- Back: unsaved changes ask first, Discard leaves and clears the handlers
-- ---------------------------------------------------------------------------

print("back with unsaved changes")
spies = openPage()
changeSlotOne()
headerOpts.onBack()
local leave = leaveDialog()
check("Back with unsaved changes asks", leave ~= nil)
check("the question has not left the page yet", spies.onBackCalls == 0, "onBack=" .. spies.onBackCalls)
local discard = leave and buttonByLabel(leave, "@i18n(app.btn_discard)@")
check("the question offers Discard", discard ~= nil)
if discard then discard.action() end
check("Discard leaves the page", spies.onBackCalls == 1, "onBack=" .. spies.onBackCalls)
check("Discard saves nothing", store.saveCalls == 0, "saveCalls=" .. store.saveCalls)
check("leaving clears the cleanup handler", spies.cleanup == nil, tostring(spies.cleanup))

print("back with a clean page")
spies = openPage()
headerOpts.onBack()
check("a clean page opens no question", leaveDialog() == nil)
check("a clean page leaves at once", spies.onBackCalls == 1, "onBack=" .. spies.onBackCalls)

print("physical Back")
spies = openPage()
changeSlotOne()
local handled = spies.event("KEY_EXIT", 1)
check("physical Back is handled", handled == true)
check("physical Back with unsaved changes asks", leaveDialog() ~= nil)
check("physical Back does not leave straight away", spies.onBackCalls == 0, "onBack=" .. spies.onBackCalls)

-- ---------------------------------------------------------------------------
-- Cleanup: once Ethos closes the tool, the page does nothing
-- ---------------------------------------------------------------------------

print("cleanup when Ethos closes the tool")
spies = openPage()
changeSlotOne()
if spies.cleanup then spies.cleanup() end
local dialogsBefore, saveCallsBefore = #dialogs, store.saveCalls
headerOpts.onBack()
headerOpts.onSave()
slotFields[1].setter(2)
check("after cleanup Back opens no dialog", #dialogs == dialogsBefore, "dialogs=" .. #dialogs)
check("after cleanup Back does not leave again", spies.onBackCalls == 0, "onBack=" .. spies.onBackCalls)
check("after cleanup nothing is saved", store.saveCalls == saveCallsBefore, "saveCalls=" .. store.saveCalls)

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
