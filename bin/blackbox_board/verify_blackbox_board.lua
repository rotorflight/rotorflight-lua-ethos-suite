-- Behaviour check for #2869 (review of PR #2876): a Blackbox page that is reloaded from
-- another board must not save to that board when its configuration read fails.
--
-- Run it (from the repository root):
--     lua bin/blackbox_board/verify_blackbox_board.lua
--
-- What it drives: the real src/rfsuite/app/pages/blackbox_edit_page.lua with the real bus
-- and board_id library. The codecs, header, dialogs and EEPROM write are stand-ins that
-- record their calls; the test answers each read by hand.
--
-- What it pins:
--   1. control: a page loaded from board A saves to board A;
--   2. board B answers and Reload's configuration read fails: the page stays unloaded,
--      Save is off, and a Save writes nothing to B (the values on the page are A's);
--   3. a successful reload from board B binds the page to B, and Save writes to B.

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

local realLoadfile = loadfile
loadfile = function(path, ...)
  if type(path) == "string" then path = resolvePath(path) end
  return realLoadfile(path, ...)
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
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

local function noop() end
local function anyStub()
  return setmetatable({}, {__index = function() return function() return anyStub() end end,
    __call = function() return anyStub() end})
end

lcd = anyStub()
system = anyStub()
model = anyStub()
local dialogs = {}
form = setmetatable({openDialog = function(d) dialogs[#dialogs + 1] = d end},
  {__index = function() return function() return anyStub() end end})

-- Stand-ins for the pieces the page takes from the radio UI and the codecs.
local headerOpts, saveEnabled = nil, nil
package.loaded["rfsuite.app.header"] = {build = function(_, opts)
  headerOpts = opts
  return {setSaveEnabled = function(on) saveEnabled = on end, setReloadEnabled = noop,
    focusSave = noop, focusReload = noop, focusMenu = noop, focusTool = noop}
end}
package.loaded["rfsuite.app.progress_dialog"] = {open = function() return {value = noop, close = noop} end}
package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return false end}
package.loaded["rfsuite.app.leave_confirm"] = {}

local function copy(t) local r = {} for k, v in pairs(t) do r[k] = v end return r end
local DEFAULT = {blackbox_supported = 1, device = 1, mode = 1, denom = 8}
package.loaded["rfsuite.lib.msp_blackbox_config"] = {
  defaultConfig = function() return copy(DEFAULT) end,
  clone = copy,
  same = function(a, b)
    for k, v in pairs(a) do if b[k] ~= v then return false end end
    for k, v in pairs(b) do if a[k] ~= v then return false end end
    return true
  end,
  buildReadMessage = function(onOk, onErr)
    return {command = "blackbox_read", ok = onOk, err = onErr}
  end,
  buildWriteMessage = function(_, onOk, onErr)
    return {command = "blackbox_write", ok = onOk, err = onErr}
  end,
}
package.loaded["rfsuite.lib.msp_dataflash_summary"] = {buildReadMessage = function(onOk, onErr)
  return {command = "dataflash", ok = onOk, err = onErr} end}
package.loaded["rfsuite.lib.msp_sdcard_summary"] = {buildReadMessage = function(onOk, onErr)
  return {command = "sdcard", ok = onOk, err = onErr} end}
package.loaded["rfsuite.lib.msp_feature_config"] = {buildReadMessage = function(onOk, onErr)
  return {command = "feature", ok = onOk, err = onErr} end}
package.loaded["rfsuite.lib.msp_eeprom"] = {buildWriteMessage = function(onOk, onErr)
  return {command = "eeprom", ok = onOk, err = onErr} end}

local bus = requireModule("lib/bus.lua")
local sent = {}
bus.subscribe("msp.request", function(m) sent[#sent + 1] = m end)

local function lastOf(command)
  for i = #sent, 1, -1 do
    if sent[i].command == command then return sent[i] end
  end
  return nil
end
local function countOf(command)
  local n = 0
  for _, m in ipairs(sent) do if m.command == command then n = n + 1 end end
  return n
end
local function setBoard(mcuId)
  bus.publish("session.update", {isArmed = false, mcuId = mcuId, handshake = {mcuId = true, apiVersion = true}})
end
-- The Save dialog's OK, as the header's Save button opens it.
local function pressSave()
  headerOpts.onSave()
  local dialog = dialogs[#dialogs]
  if dialog and dialog.buttons then dialog.buttons[1].action() end
end
local function pressReload()
  headerOpts.onReload()
  local dialog = dialogs[#dialogs]
  if dialog and dialog.buttons then dialog.buttons[1].action() end
end
-- Answers the reads of the newest load: the configuration read succeeds or fails.
local function answerLoad(configOk)
  if configOk then
    lastOf("blackbox_read").ok(copy(DEFAULT))
  else
    lastOf("blackbox_read").err()
  end
  lastOf("dataflash").ok({flags = 0})
  lastOf("sdcard").ok({flags = 0})
end

local page = requireModule("app/pages/blackbox_edit_page.lua").new({kind = "config", title = "Blackbox"})
local opts = {setWakeupHandler = noop, setEventHandler = noop, setCleanupHandler = noop, onBack = noop}

-- 1. Control: a page loaded from board A saves to board A.
setBoard("BOARD-A")
page.open(opts)
answerLoad(true)
pressSave()
check("1. a page loaded from board A saves to board A", countOf("blackbox_write") == 1,
  "writes=" .. countOf("blackbox_write"))

-- 2. Board B answers; Reload's configuration read fails.
sent, dialogs = {}, {}
setBoard("BOARD-B")
pressReload()
answerLoad(false)
check("2a. with board B's configuration read failed, Save is off", saveEnabled == false, tostring(saveEnabled))
sent, dialogs = {}, {}
pressSave()
check("2b. Save writes nothing to board B after the failed read", countOf("blackbox_write") == 0,
  "writes=" .. countOf("blackbox_write"))

-- 3. A successful reload from board B binds the page to B.
sent, dialogs = {}, {}
pressReload()
answerLoad(true)
pressSave()
check("3. after a successful reload from board B, Save writes to board B", countOf("blackbox_write") == 1,
  "writes=" .. countOf("blackbox_write"))

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
