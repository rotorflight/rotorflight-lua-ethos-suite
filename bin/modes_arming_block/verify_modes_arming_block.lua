-- Behaviour check for #2949: Controls > Modes must not let a model arm while Save writes a
-- mode range the switch stands in. Saving with the switch in a range arms the model at once,
-- because the ranges are written one after another with nothing blocking arming meanwhile.
--
-- Run it (from the repository root):
--     lua5.4 bin/modes_arming_block/verify_modes_arming_block.lua
--     lua5.4 bin/modes_arming_block/verify_modes_arming_block.lua --self-test
--
-- What it drives: the real src/rfsuite/app/pages/modes.lua and the real
-- src/rfsuite/lib/msp_arming_disabled.lua. The page's UI (form, header, dialogs) and the MSP
-- link are fakes. The fake link keeps the messages in the order they were sent, as the MSP
-- queue does, and answers each one OK or failed as the test says.
--
-- What it pins:
--   1. Save sends the arming block (MSP_SET_ARMING_DISABLED 1) before the first range write,
--      writes the ranges and the EEPROM behind it, and releases it last;
--   2. a refused block, a refused range write, a refused EEPROM write and a page closed
--      mid-save each still release arming, and the block is never sent without a release;
--   3. an armed model, or one whose arm state is not known yet, gets no block at all (the
--      block disarms an armed model) and Save is off;
--   4. a release the link refused is sent again from wakeup, at most once a second.
--
-- --self-test removes the block, then the release after a failure, and requires the checks to
-- go red for each.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local PAGE = ROOT .. "/src/rfsuite/app/pages/modes.lua"
local ARMING = ROOT .. "/src/rfsuite/lib/msp_arming_disabled.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local failures, checks = 0, 0
local silent = false
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    if not silent then print("FAIL  " .. label .. (detail and ("  -- " .. detail) or "")) end
  end
end

-- The page reads os.clock to pace a resent release. The harness sets the time.
local now = 0
os.clock = function() return now end

-- Fakes ---------------------------------------------------------------------------------------

local queue = {}        -- MSP messages the page sent and the link has not answered
local log = {}          -- messages the link has answered, in order
local lines = {}        -- the form lines of the last render
local dialogs = {}      -- form.openDialog arguments
local numberSetters = {} -- the range fields' setters of the last render
local subscribers = {}  -- bus subscribers by topic
local headerOpts, headerHandle, wakeupFn, cleanupFn

-- Any call returns another proxy, so the page's form code runs without a radio.
local function proxy()
  return setmetatable({}, {__index = function() return function() return proxy() end end})
end

local form = setmetatable({}, {__index = function() return function() return proxy() end end})
function form.clear()
  lines = {}
  numberSetters = {}
end
function form.addLine(label)
  lines[#lines + 1] = tostring(label or "")
  return proxy()
end
function form.getFieldSlots() return {{x = 0, y = 0, w = 0, h = 38}} end
function form.addNumberField(_, _, _, _, _, setter)
  numberSetters[#numberSetters + 1] = setter
  return proxy()
end
function form.openDialog(args)
  dialogs[#dialogs + 1] = args
end

local header = {}
function header.build(_, opts)
  headerOpts = opts
  headerHandle = {saveEnabled = nil}
  headerHandle.setSaveEnabled = function(v) headerHandle.saveEnabled = v end
  headerHandle.setReloadEnabled = function() end
  headerHandle.focusSave = function() end
  headerHandle.focusMenu = function() end
  headerHandle.focusReload = function() end
  return headerHandle
end

local bus = {
  publish = function(topic, msg)
    if topic == "msp.request" then queue[#queue + 1] = msg end
  end,
  subscribe = function(topic, fn) subscribers[topic] = fn end,
  unsubscribe = function(topic) subscribers[topic] = nil end,
}

local boardId = {same = function() return true end, confirmed = function() return nil end}
local closeKey = {shouldHandleClose = function() return false end}
local leaveConfirm = {args = function(a) return a end, open = function() return proxy() end}
local progressDialog = {SPEED = {SLOW = 1}, open = function() return proxy() end}

local eeprom = {
  buildWriteMessage = function(onOk, onErr)
    return {command = "EEPROM_WRITE", processReply = onOk, errorHandler = onErr}
  end,
}

local function readMessage(command, makeData)
  return function(onData, onErr)
    return {command = command, processReply = function() onData(makeData()) end, errorHandler = onErr}
  end
end

local mspModes = {
  buildBoxIdsReadMessage = readMessage("BOXIDS", function() return {0} end),
  buildBoxNamesReadMessage = readMessage("BOXNAMES", function() return {"ARM"} end),
  buildModeRangesReadMessage = readMessage("MODE_RANGES", function()
    return {
      {id = 0, auxChannelIndex = 0, range = {start = 1300, ["end"] = 1700}},
      {id = 0, auxChannelIndex = 1, range = {start = 1000, ["end"] = 1100}},
    }
  end),
  buildModeRangesExtraReadMessage = readMessage("MODE_RANGES_EXTRA", function()
    return {{id = 0, modeLogic = 0, linkedTo = 0}, {id = 0, modeLogic = 0, linkedTo = 0}}
  end),
  buildSetModeRangeMessage = function(slot, _, _, onWritten, onErr)
    return {command = "SET_MODE_RANGE", slot = slot, processReply = onWritten, errorHandler = onErr}
  end,
}

-- The real arming-block codec, as the wizard uses it.
local realArming = assert(loadfile(ARMING))()

local modules = {
  ["lib/bus.lua"] = bus,
  ["lib/board_id.lua"] = boardId,
  ["app/close_key.lua"] = closeKey,
  ["app/header.lua"] = header,
  ["lib/msp_eeprom.lua"] = eeprom,
  ["app/progress_dialog.lua"] = progressDialog,
  ["lib/msp_modes.lua"] = mspModes,
  ["app/leave_confirm.lua"] = leaveConfirm,
  ["lib/msp_arming_disabled.lua"] = realArming,
}
package.loaded["rfsuite.lib.require"] = function(name)
  local m = modules[name]
  if m == nil then error("unexpected require: " .. tostring(name)) end
  return m
end

-- The page reads these as globals, as the radio provides them.
_G.form = form
FONT_S, CENTERED, TEXT_LEFT = 0, 0, 0
lcd = {getWindowSize = function() return 480, 320 end}

-- The link -----------------------------------------------------------------------------------

local function nameOf(m)
  if m.command == 99 then return "ARM_BLOCK " .. tostring(m.payload[1]) end
  if m.command == "SET_MODE_RANGE" then return "SET_MODE_RANGE#" .. tostring(m.slot) end
  return tostring(m.command)
end

local function seqOf(list)
  local out = {}
  for i, m in ipairs(list) do out[i] = nameOf(m) end
  return table.concat(out, " > ")
end

-- Answers every queued message, including the ones the answers queue. answer(m) returns
-- "fail" to refuse a message; anything else is OK.
local function pump(answer)
  local guard = 0
  while #queue > 0 do
    guard = guard + 1
    if guard > 200 then error("the link did not settle") end
    local m = table.remove(queue, 1)
    log[#log + 1] = m
    if answer and answer(m) == "fail" then
      m.errorHandler()
    else
      m.processReply()
    end
  end
end

local function hasLine(text)
  for _, l in ipairs(lines) do
    if l:find(text, 1, true) then return true end
  end
  return false
end

local function failing(pred)
  return function(m)
    if pred(m) then return "fail" end
    return nil
  end
end

-- Scenes ---------------------------------------------------------------------------------------

local pageModule

-- Opens the page and loads its ranges. The link answers everything.
local function openPage()
  queue, log, lines, dialogs, numberSetters, subscribers = {}, {}, {}, {}, {}, {}
  now = 0
  pageModule.open({
    onBack = function() end,
    setWakeupHandler = function(fn) wakeupFn = fn end,
    setCleanupHandler = function(fn) cleanupFn = fn end,
    setEventHandler = function() end,
  })
  pump(nil)
end

-- A loaded page, with a session update delivered and one range changed, so Save is pending.
local function readyPage(update)
  openPage()
  if update then subscribers["session.update"](update) end
  wakeupFn()
  numberSetters[1](1400)
  wakeupFn()
  log = {}
end

-- Save as the header's Save button and the dialog's OK do it. The link is not pumped here.
local function pressSave()
  headerOpts.onSave()
  local dlg = dialogs[#dialogs]
  if dlg and dlg.buttons and dlg.buttons[1] then dlg.buttons[1].action() end
end

local function runTests()
  -- 1. The block goes first, the writes and the EEPROM write run behind it, and the release comes last.
  readyPage({isArmed = false, armedUnconfirmed = false})
  pressSave()
  check("1a. a disarmed model: the block is the only message until the link answers it",
    seqOf(queue) == "ARM_BLOCK 1", "queued: " .. seqOf(queue))
  pump(nil)
  check("1b. the block, the two ranges, the EEPROM write, then the release",
    seqOf(log) == "ARM_BLOCK 1 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > EEPROM_WRITE > ARM_BLOCK 0",
    "got: " .. seqOf(log))
  wakeupFn()
  check("1c. a successful save shows no error and Save is off again (nothing left to save)",
    not hasLine("save_error") and headerHandle.saveEnabled == false,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))

  -- 2. The arm state is never sent a block it could not take.
  readyPage({isArmed = true})
  check("2a. an armed model: Save is off", headerHandle.saveEnabled == false, "saveEnabled=" .. tostring(headerHandle.saveEnabled))
  pressSave()
  pump(nil)
  check("2b. an armed model: no block and no write is sent", seqOf(log) == "", "got: " .. seqOf(log))
  wakeupFn()
  check("2c. an armed model: the page says why the save did not run", hasLine("tune_advisor.err_armed"))

  -- 3. Arm state not known yet: no block either, until a fresh answer says disarmed.
  readyPage({isArmed = nil, armedUnconfirmed = true})
  check("3a. an unconfirmed arm state: Save is off", headerHandle.saveEnabled == false,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))
  pressSave()
  pump(nil)
  check("3b. an unconfirmed arm state: no block and no write is sent", seqOf(log) == "", "got: " .. seqOf(log))
  subscribers["session.update"]({isArmed = false, armedUnconfirmed = false})
  check("3c. a fresh disarmed answer turns Save back on", headerHandle.saveEnabled == true,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))

  -- 4. A refused block: nothing is written, the block is released, and the pilot can retry.
  readyPage({isArmed = false})
  pressSave()
  pump(failing(function(m) return m.command == 99 and m.payload[1] == 1 end))
  check("4a. a refused block: no range write follows, and the block is released",
    seqOf(log) == "ARM_BLOCK 1 > ARM_BLOCK 0", "got: " .. seqOf(log))
  wakeupFn()
  check("4b. a refused block: the page shows the failure", hasLine("SET_ARMING_DISABLED failed"))
  check("4c. a refused block: Save is on again, the changes are still there", headerHandle.saveEnabled == true,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))

  -- 5. A refused range write: the writes stop, the EEPROM write is not sent, the block is released.
  readyPage({isArmed = false})
  pressSave()
  pump(failing(function(m) return m.command == "SET_MODE_RANGE" and m.slot == 2 end))
  check("5a. a refused range write: the EEPROM write is not sent, and the block is released",
    seqOf(log) == "ARM_BLOCK 1 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > ARM_BLOCK 0", "got: " .. seqOf(log))
  wakeupFn()
  check("5b. a refused range write: the page names the slot", hasLine("SET_MODE_RANGE failed at slot 2"))

  -- 6. A refused EEPROM write: the block is released behind it.
  readyPage({isArmed = false})
  pressSave()
  pump(failing(function(m) return m.command == "EEPROM_WRITE" end))
  check("6a. a refused EEPROM write: the block is released behind it",
    seqOf(log) == "ARM_BLOCK 1 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > EEPROM_WRITE > ARM_BLOCK 0", "got: " .. seqOf(log))
  wakeupFn()
  check("6b. a refused EEPROM write: the page shows the failure", hasLine("Save failed"))

  -- 7. A release the link refuses is sent again from wakeup, once a second at most.
  readyPage({isArmed = false})
  pressSave()
  local refused = false
  pump(function(m)
    if m.command == 99 and m.payload[1] == 0 and not refused then
      refused = true
      return "fail"
    end
    return nil
  end)
  check("7a. the first release is refused", refused and seqOf(log) == "ARM_BLOCK 1 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > EEPROM_WRITE > ARM_BLOCK 0",
    "got: " .. seqOf(log))
  wakeupFn()
  check("7b. no second release within a second of the first", seqOf(queue) == "", "queued: " .. seqOf(queue))
  now = 1.0
  wakeupFn()
  check("7c. after a second the refused release is sent again", seqOf(queue) == "ARM_BLOCK 0",
    "queued: " .. seqOf(queue))
  pump(nil)
  now = 5.0
  wakeupFn()
  local releases = 0
  for _, m in ipairs(log) do
    if m.command == 99 and m.payload[1] == 0 then releases = releases + 1 end
  end
  check("7d. once the release is answered it is not sent again", releases == 2 and seqOf(queue) == "",
    "releases=" .. tostring(releases) .. " queued: " .. seqOf(queue))

  -- 8. The page is closed while the block is still in flight: the save stops, and the block is released.
  readyPage({isArmed = false})
  pressSave()
  cleanupFn()
  pump(nil)
  check("8a. a page closed mid-save: no write is sent, and the block is released",
    seqOf(log) == "ARM_BLOCK 1 > ARM_BLOCK 0", "got: " .. seqOf(log))
end

-- Run ------------------------------------------------------------------------------------------

local function loadPage(source)
  return assert(load(source, "@modes.lua", "t"))()
end

local function mutate(source, old, new)
  local s, e = source:find(old, 1, true)
  assert(s, "self-test mutation target not found")
  assert(not source:find(old, e + 1, true), "self-test mutation target is not unique")
  return source:sub(1, s - 1) .. new .. source:sub(e + 1)
end

local BLOCK_CALL = "    armingBlockHeld = true\n    bus.publish(\"msp.request\", armingDisabled.buildWriteMessage(true, writeNext,\n      function() fail(\"SET_ARMING_DISABLED failed\") end))\n"
local FAIL_RELEASE = "    local function fail(reason)\n      releaseArmingBlock()\n"

local pageSource = readFile(PAGE)

if SELF_TEST then
  local mutants = {
    {name = "the block is not sent", source = mutate(pageSource, BLOCK_CALL, "    writeNext()\n")},
    {name = "a failure does not release the block", source = mutate(pageSource, FAIL_RELEASE, "    local function fail(reason)\n")},
  }
  for _, mutant in ipairs(mutants) do
    silent = true
    local before = failures
    pageModule = loadPage(mutant.source)
    runTests()
    local caught = failures - before
    silent = false
    if caught == 0 then
      print("SELF-TEST FAILED: the mutant '" .. mutant.name .. "' produced no failure")
      os.exit(1)
    end
    print(string.format("self-test ok: mutant '%s' caught %d failure(s)", mutant.name, caught))
  end
  os.exit(0)
end

pageModule = loadPage(pageSource)
runTests()

if failures > 0 then
  print(string.format("\nFAILED: %d of %d checks failed", failures, checks))
  os.exit(1)
else
  print(string.format("ALL %d CHECKS PASSED", checks))
end
