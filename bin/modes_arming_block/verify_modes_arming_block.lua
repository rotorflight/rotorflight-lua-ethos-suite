-- Behaviour check for #2949: Controls > Modes must not let a model arm while Save writes a
-- mode range the switch stands in. Saving with the switch in a range arms the model at once,
-- because the ranges are written one after another with nothing blocking arming meanwhile.
--
-- Run it (from the repository root):
--     lua5.4 bin/modes_arming_block/verify_modes_arming_block.lua
--     lua5.4 bin/modes_arming_block/verify_modes_arming_block.lua --self-test
--
-- What it drives: the real src/rfsuite/app/pages/modes.lua, the real
-- src/rfsuite/lib/msp_arming_disabled.lua, and the session task's release retry, which the
-- harness calls once per tick as tasks/session.lua does. The page's UI (form, header, dialogs)
-- and the MSP link are fakes. The fake link keeps the messages in the order they were sent, as
-- the MSP queue does, and answers each one OK or failed as the test says. Every test starts
-- from a fresh page and a fresh copy of the lib, so no release state carries over.
--
-- What it pins:
--   1. Save sends the arming block (MSP_SET_ARMING_DISABLED 1) before the first range write,
--      writes the ranges and the EEPROM behind it, and releases it last;
--   2. a refused block, a refused range write and a refused EEPROM write each still release
--      arming, and the block is never sent without a release;
--   3. an armed model, or one whose arm state is not known yet, gets no block at all (the
--      block disarms an armed model) and Save is off;
--   4. a release the link refused is resent by the session tick, at most once a second, and
--      only while no new block is held;
--   5. a page closed mid-save runs the save to the end and releases arming, and a page closed
--      with a release still owed is not the end of that release: the session tick resends it;
--   6. tests 13 to 17 pin the library directly: a refusal from before a newer block on its link
--      does not reopen arming under that block; a block on another link does not erase the
--      release owed on the first link; two saves on one link share one bit; a release that
--      the transport change drops stays owed on its own link; and after a model switch on the
--      same link, the old controller's release is not sent to the new one.
--
-- --self-test changes the code under test and requires the checks to go red for each change:
-- the block is not sent, a failure does not release, a closed page stops the save, the session
-- tick does not resend, a new block clears the owed release of another link, a release goes out
-- on any link, the first of two saves releases the shared bit, and a stale refusal reopens arming.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local PAGE = ROOT .. "/src/rfsuite/app/pages/modes.lua"
local ARMING = ROOT .. "/src/rfsuite/lib/msp_arming_disabled.lua"
local HOLD = ROOT .. "/src/rfsuite/lib/msp_arming_hold.lua"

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

-- The page and the release retry read os.clock. The harness sets the time.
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

-- The flight controller's arming state, as the status read reports it. The MSP block sets bit 16
-- (arming-disable flag 16, "MSP"). A block the link answers with OK is applied, unless the test
-- says it is lost on the way: the answer then comes back without the bit ever being set.
local fcBlocked, blockApplied = false, true
local mspStatusFake = {
  buildReadMessage = function(onData, onErr)
    return {command = 101, processReply = function()
      onData({arming_disable_flags = fcBlocked and (1 << 16) or 0})
    end, errorHandler = onErr}
  end,
  simulatorResponse = function() return {} end,
}

-- The modules the page requires. The arming lib is the real one, loaded fresh per test.
local armingSource, pageSource, holdSource
local realArming
local modules = {
  ["lib/bus.lua"] = bus,
  ["lib/board_id.lua"] = boardId,
  ["app/close_key.lua"] = closeKey,
  ["app/header.lua"] = header,
  ["lib/msp_eeprom.lua"] = eeprom,
  ["app/progress_dialog.lua"] = progressDialog,
  ["lib/msp_modes.lua"] = mspModes,
  ["lib/msp_status.lua"] = mspStatusFake,
  ["lib/mspcodec.lua"] = assert(loadfile(ROOT .. "/src/rfsuite/lib/mspcodec.lua", "t"))(),
  ["app/leave_confirm.lua"] = leaveConfirm,
  -- The real release helper: it only touches package.loaded.
  ["app/page_modules.lua"] = assert(loadfile(ROOT .. "/src/rfsuite/app/page_modules.lua", "t"))(),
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
      if m.command == 99 and blockApplied then fcBlocked = m.payload[1] == 1 end
      m.processReply()
    end
  end
end

-- One tick of the session task: it resends an owed release, as tasks/session.lua wakeup does.
local function sessionTick()
  realArming.retryOwed(function(m) queue[#queue + 1] = m end)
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

local function loadPage(source)
  return assert(load(source, "@modes.lua", "t"))()
end

local pageModule

-- Opens the page on a fresh copy of the lib and the page, and loads its ranges. The link
-- answers everything.
local function openPage()
  package.loaded["rfsuite.lib.msp_arming_disabled"] = nil
  package.loaded["rfsuite.lib.msp_arming_hold"] = nil
  modules["lib/msp_arming_disabled.lua"] = assert(load(armingSource, "@msp_arming_disabled.lua", "t"))()
  -- The pages' half. It reaches the core through require, and the core's functions through it.
  realArming = assert(load(holdSource, "@msp_arming_hold.lua", "t"))()
  modules["lib/msp_arming_hold.lua"] = realArming
  realArming.setLink("sport", 0, "A")
  pageModule = loadPage(pageSource)

  queue, log, lines, dialogs, numberSetters, subscribers = {}, {}, {}, {}, {}, {}
  fcBlocked, blockApplied = false, true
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

local FULL_SAVE = "ARM_BLOCK 1 > 101 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > EEPROM_WRITE > ARM_BLOCK 0"

local function runTests()
  -- 1. The block goes first, the writes and the EEPROM write run behind it, and the release comes last.
  readyPage({isArmed = false, armedUnconfirmed = false})
  pressSave()
  check("1a. a disarmed model: the block is the only message until the link answers it",
    seqOf(queue) == "ARM_BLOCK 1", "queued: " .. seqOf(queue))
  pump(nil)
  check("1b. the block, the two ranges, the EEPROM write, then the release",
    seqOf(log) == FULL_SAVE, "got: " .. seqOf(log))
  wakeupFn()
  check("1c. a successful save shows no error and Save is off again (nothing left to save)",
    not hasLine("save_error") and headerHandle.saveEnabled == false,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))

  -- 2. An armed model is never sent a block it could not take.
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
  wakeupFn()
  check("3c. an unconfirmed arm state: the page does not blame 'disarm first', it says the state is unknown",
    hasLine("modes.err_arm_unknown") and not hasLine("tune_advisor.err_armed"))
  subscribers["session.update"]({isArmed = false, armedUnconfirmed = false})
  check("3d. a fresh disarmed answer turns Save back on", headerHandle.saveEnabled == true,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))

  -- 3e. An arm state that was never read (no latch either): the same as unknown, no block.
  readyPage({isArmed = nil})
  check("3e. an arm state never read: Save is off", headerHandle.saveEnabled == false,
    "saveEnabled=" .. tostring(headerHandle.saveEnabled))
  pressSave()
  pump(nil)
  check("3f. an arm state never read: no block is sent", seqOf(log) == "", "got: " .. seqOf(log))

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

  -- 4d. The block is answered OK, but the flight controller does not hold it: a block lost on the
  -- way, or an answer that came late from an earlier release (both are command 99). The status
  -- read shows no block, so no range is written, and the release goes out.
  readyPage({isArmed = false})
  blockApplied = false
  pressSave()
  pump(nil)
  check("4d. a block the flight controller does not hold: no range is written, and it is released",
    seqOf(log) == "ARM_BLOCK 1 > 101 > ARM_BLOCK 0", "got: " .. seqOf(log))
  wakeupFn()
  check("4e. a block the flight controller does not hold: the page says so", hasLine("does not hold the arming block"))
  blockApplied = true

  -- 4g. The Ethos simulator answers the read-back from the real status fixture: after an acknowledged
  -- block it reports the bit, and after the release it does not. Uses the real lib/msp_status.lua.
  openPage()
  queue[#queue + 1] = realArming.buildWriteMessage(true)
  pump(nil)
  local statusReal = assert(load(readFile(ROOT .. "/src/rfsuite/lib/msp_status.lua"), "@msp_status.lua", "t"))()
  local afterBlock = statusReal.decode(statusReal.simulatorResponse(realArming.blockAcknowledged() and (1 << 16) or 0))
  check("4g. the simulator's read-back shows the block after an acknowledged block",
    (afterBlock.arming_disable_flags & (1 << 16)) ~= 0, "flags: " .. tostring(afterBlock.arming_disable_flags))
  queue[#queue + 1] = realArming.buildWriteMessage(false)
  pump(nil)
  local afterRelease = statusReal.decode(statusReal.simulatorResponse(realArming.blockAcknowledged() and (1 << 16) or 0))
  check("4h. the simulator's read-back shows no block after the release",
    (afterRelease.arming_disable_flags & (1 << 16)) == 0, "flags: " .. tostring(afterRelease.arming_disable_flags))

  -- 4f. The status read is refused: the same as a block that is not held, nothing is written.
  readyPage({isArmed = false})
  pressSave()
  pump(failing(function(m) return m.command == 101 end))
  check("4f. a refused status read: no range is written, and the block is released",
    seqOf(log) == "ARM_BLOCK 1 > 101 > ARM_BLOCK 0", "got: " .. seqOf(log))

  -- 5. A refused range write: the writes stop, the EEPROM write is not sent, the block is released.
  readyPage({isArmed = false})
  pressSave()
  pump(failing(function(m) return m.command == "SET_MODE_RANGE" and m.slot == 2 end))
  check("5a. a refused range write: the EEPROM write is not sent, and the block is released",
    seqOf(log) == "ARM_BLOCK 1 > 101 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > ARM_BLOCK 0", "got: " .. seqOf(log))
  wakeupFn()
  check("5b. a refused range write: the page names the slot", hasLine("SET_MODE_RANGE failed at slot 2"))

  -- 6. A refused EEPROM write: the block is released behind it.
  readyPage({isArmed = false})
  pressSave()
  pump(failing(function(m) return m.command == "EEPROM_WRITE" end))
  check("6a. a refused EEPROM write: the block is released behind it",
    seqOf(log) == "ARM_BLOCK 1 > 101 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > EEPROM_WRITE > ARM_BLOCK 0", "got: " .. seqOf(log))
  wakeupFn()
  check("6b. a refused EEPROM write: the page shows the failure", hasLine("Save failed"))

  -- 7. A release the link refuses is resent by the session tick, once a second at most, and
  -- the page itself does not resend it.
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
  check("7a. the first release is refused", refused and seqOf(log) == FULL_SAVE, "got: " .. seqOf(log))
  wakeupFn()
  check("7b. the page does not resend the release itself", seqOf(queue) == "", "queued: " .. seqOf(queue))
  sessionTick()
  check("7c. no second release within a second of the first", seqOf(queue) == "", "queued: " .. seqOf(queue))
  now = 1.0
  sessionTick()
  check("7d. after a second the session tick sends the refused release again", seqOf(queue) == "ARM_BLOCK 0",
    "queued: " .. seqOf(queue))
  pump(nil)
  now = 5.0
  sessionTick()
  local releases = 0
  for _, m in ipairs(log) do
    if m.command == 99 and m.payload[1] == 0 then releases = releases + 1 end
  end
  check("7e. once the release is answered it is not sent again", releases == 2 and seqOf(queue) == "",
    "releases=" .. tostring(releases) .. " queued: " .. seqOf(queue))

  -- 8. A page closed mid-save: the save runs to the end, so the ranges are not left half
  -- written in the flight controller, and the block is released behind the EEPROM write.
  readyPage({isArmed = false})
  pressSave()
  cleanupFn()
  pump(nil)
  check("8a. a page closed mid-save: the save runs to the end and the block is released",
    seqOf(log) == FULL_SAVE, "got: " .. seqOf(log))

  -- 9. A release refused, then the page closed: the session tick still resends it.
  readyPage({isArmed = false})
  pressSave()
  refused = false
  pump(function(m)
    if m.command == 99 and m.payload[1] == 0 and not refused then
      refused = true
      return "fail"
    end
    return nil
  end)
  cleanupFn()
  sessionTick()
  check("9a. a page closed with a release owed: nothing is sent within a second", seqOf(queue) == "",
    "queued: " .. seqOf(queue))
  now = 1.0
  sessionTick()
  check("9b. a page closed with a release owed: the session tick sends it after a second",
    seqOf(queue) == "ARM_BLOCK 0", "queued: " .. seqOf(queue))
  pump(nil)
  now = 2.0
  sessionTick()
  check("9c. once accepted, the release is not sent again", seqOf(queue) == "", "queued: " .. seqOf(queue))

  -- 10. A release still owed while a new save takes the block: the tick does not reopen arming
  -- under that block, and the new save's own release closes it.
  readyPage({isArmed = false})
  pressSave()
  refused = false
  pump(function(m)
    if m.command == 99 and m.payload[1] == 0 and not refused then
      refused = true
      return "fail"
    end
    return nil
  end)
  wakeupFn()
  numberSetters[1](1450)
  wakeupFn()
  log = {}
  now = 5.0
  pressSave()
  check("10a. the second save sends its block first", seqOf(queue) == "ARM_BLOCK 1", "queued: " .. seqOf(queue))
  sessionTick()
  check("10b. while the new block is held, the session tick sends no release", seqOf(queue) == "ARM_BLOCK 1",
    "queued: " .. seqOf(queue))
  pump(nil)
  check("10c. the second save runs its writes behind its block and releases it last",
    seqOf(log) == FULL_SAVE, "got: " .. seqOf(log))

  -- 11. The link changes mid-save: the release is due on the link the block was taken on, so
  -- it is not sent on the new link. It goes out once the owner link is back.
  readyPage({isArmed = false})
  pressSave()
  realArming.setLink("crsf", 1, "A")
  pump(nil)
  check("11a. a release due off the owner link is not sent there",
    seqOf(log) == "ARM_BLOCK 1 > 101 > SET_MODE_RANGE#1 > SET_MODE_RANGE#2 > EEPROM_WRITE" and seqOf(queue) == "",
    "log: " .. seqOf(log) .. " queued: " .. seqOf(queue))
  now = 1.0
  sessionTick()
  check("11b. still off the owner link: nothing is sent", seqOf(queue) == "", "queued: " .. seqOf(queue))
  realArming.setLink("sport", 0, "A")
  sessionTick()
  check("11c. back on the owner link, the owed release goes out", seqOf(queue) == "ARM_BLOCK 0",
    "queued: " .. seqOf(queue))
  pump(nil)

  -- 12. A release refused on the owner link is owed; a link that is not the owner never resends it.
  readyPage({isArmed = false})
  pressSave()
  refused = false
  pump(function(m)
    if m.command == 99 and m.payload[1] == 0 and not refused then
      refused = true
      return "fail"
    end
    return nil
  end)
  realArming.setLink("crsf", 1, "A")
  now = 5.0
  sessionTick()
  check("12a. a refused release is not resent on another link", seqOf(queue) == "", "queued: " .. seqOf(queue))
  realArming.setLink("sport", 0, "A")
  sessionTick()
  check("12b. the owner link resends it", seqOf(queue) == "ARM_BLOCK 0", "queued: " .. seqOf(queue))
  pump(nil)

  -- 13. A release refused after a newer block was sent does not reopen arming under that block.
  openPage()
  local _, firstKey = realArming.hold(nil, nil)
  local staleRelease = nil
  realArming.release(function(m) staleRelease = m end, firstKey)
  realArming.hold(nil, nil)
  check("13b. the stale release was sent on the owner link", staleRelease ~= nil)
  if staleRelease then staleRelease.errorHandler() end
  queue = {}
  now = 5.0
  sessionTick()
  check("13a. a stale refusal does not make the release owed again", seqOf(queue) == "",
    "queued: " .. seqOf(queue))

  -- 14. A transport change in the middle of a save. The background task sets the new link
  -- before it clears the queue, so the failure callbacks that run in the clear see it: their
  -- release is owed on the old link and is not queued for the new transport.
  openPage()
  now = 5.0
  local _, key14 = realArming.hold(nil, nil)
  local released14 = nil
  realArming.release(function(m) released14 = m end, key14)
  check("14a. the release goes out on the owner link", released14 ~= nil)
  realArming.setLink("crsf", 1, "A")
  if released14 then released14.errorHandler() end
  now = 6.0
  sessionTick()
  check("14b. the clear's release is not sent on the new link", seqOf(queue) == "", "queued: " .. seqOf(queue))
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("14c. back on the owner link, the owed release goes out", seqOf(queue) == "ARM_BLOCK 0",
    "queued: " .. seqOf(queue))
  queue = {}

  -- 15. Two saves on one link share one bit: the first save's release is not sent while the
  -- second save still holds the block, and the last release goes out once.
  openPage()
  local _, key15a = realArming.hold(nil, nil)
  local _, key15b = realArming.hold(nil, nil)
  local sent15 = {}
  realArming.release(function(m) sent15[#sent15 + 1] = m end, key15a)
  check("15a. the first of two holds releases nothing", #sent15 == 0, "sent: " .. #sent15)
  realArming.release(function(m) sent15[#sent15 + 1] = m end, key15b)
  check("15b. the last hold releases the bit once", #sent15 == 1 and sent15[1].payload[1] == 0,
    "sent: " .. #sent15)

  -- 16. A block taken on another link does not erase the release still owed on the first link.
  openPage()
  now = 5.0
  local _, key16 = realArming.hold(nil, nil)
  local refused16 = nil
  realArming.release(function(m) refused16 = m end, key16)
  if refused16 then refused16.errorHandler() end
  realArming.setLink("crsf", 1, "A")
  realArming.hold(nil, nil)
  now = 6.0
  sessionTick()
  check("16a. while the session is on the other link, nothing is sent for the first link",
    seqOf(queue) == "", "queued: " .. seqOf(queue))
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("16b. back on the first link, its owed release goes out although the other link is blocked",
    seqOf(queue) == "ARM_BLOCK 0", "queued: " .. seqOf(queue))
  queue = {}

  -- 17. A model switch on the same link: the new model's controller has another MCU id. The
  -- switch clears the identity first (the session's disconnect resets its handshake), so the
  -- release owed for the old controller is not sent during the switch, nor to the new
  -- controller on the same link. It goes out when the old controller is back on the link.
  openPage()
  now = 5.0
  local _, key17 = realArming.hold(nil, nil)
  local released17 = nil
  realArming.release(function(m) released17 = m end, key17)
  if released17 then released17.errorHandler() end
  realArming.setLink("sport", 0, nil)
  now = 6.0
  sessionTick()
  check("17a. during the model switch no release is sent", seqOf(queue) == "", "queued: " .. seqOf(queue))
  realArming.setLink("sport", 0, "B")
  now = 7.0
  sessionTick()
  check("17b. the new model's controller on the same link gets no release", seqOf(queue) == "",
    "queued: " .. seqOf(queue))
  realArming.setLink("sport", 0, "A")
  now = 8.0
  sessionTick()
  check("17c. back on the original controller, the owed release goes out", seqOf(queue) == "ARM_BLOCK 0",
    "queued: " .. seqOf(queue))
  queue = {}

  -- 18. The Setup Wizard blocks right after a reconnect, before the flight controller has told
  -- its MCU id. A release still owed for that controller must not go out behind the block: the
  -- block is the newer one, and it is sent on the same link (the wizard's block is attributed to
  -- the controller whose id is read next).
  openPage()
  now = 5.0
  local _, key18 = realArming.hold(nil, nil)
  realArming.setLink("sport", 0, nil)
  realArming.release(function() end, key18)
  queue[#queue + 1] = realArming.buildWriteMessage(true, nil, nil)
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("18a. an owed release does not go out behind a block sent before the id was read",
    seqOf(queue) == "ARM_BLOCK 1", "queued: " .. seqOf(queue))
  queue = {}

  -- 18b. The save's own block is on the link, the link drops, and its release is owed under the
  -- controller's id. The wizard then blocks before the id is read. The wizard's block is the
  -- newer one: the release owed for the earlier block must not go out behind it.
  openPage()
  now = 5.0
  local _, save18b = realArming.hold(nil, nil)
  realArming.setLink("sport", 0, nil)
  realArming.release(function() end, save18b)
  queue[#queue + 1] = realArming.buildWriteMessage(true, nil, nil)
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("18b. a release owed for an earlier block does not go out behind the wizard's block",
    seqOf(queue) == "ARM_BLOCK 1", "queued: " .. seqOf(queue))
  queue = {}

  -- 19. The Setup Wizard holds the block as a save does: a save that ends while the wizard is
  -- open does not release it, and only the wizard's own release does.
  openPage()
  now = 5.0
  local sent19 = {}
  local _, wizard19 = realArming.hold(nil, nil)
  local _, save19 = realArming.hold(nil, nil)
  realArming.release(function(m) sent19[#sent19 + 1] = m end, save19)
  check("19a. a save ending while the wizard holds the block releases nothing", #sent19 == 0,
    "sent: " .. #sent19)
  realArming.release(function(m) sent19[#sent19 + 1] = m end, wizard19)
  check("19b. the wizard's own release goes out once it lets go", #sent19 == 1 and sent19[1].payload[1] == 0,
    "sent: " .. #sent19)

  -- 20. The wizard blocks before the id is read; the id read next is its controller. A save on
  -- that controller ending afterwards does not release the wizard's block.
  openPage()
  now = 5.0
  realArming.setLink("sport", 0, nil)
  local _, wizard20 = realArming.hold(nil, nil)
  realArming.setLink("sport", 0, "A")
  local sent20 = {}
  local _, save20 = realArming.hold(nil, nil)
  realArming.release(function(m) sent20[#sent20 + 1] = m end, save20)
  check("20a. after the id is read, a save ending does not release the wizard's early block",
    #sent20 == 0, "sent: " .. #sent20)
  realArming.release(function(m) sent20[#sent20 + 1] = m end, wizard20)
  check("20b. the wizard's release of the early block goes out", #sent20 == 1 and sent20[1].payload[1] == 0,
    "sent: " .. #sent20)

  -- 21. The wizard closes while no id is known: its release is owed on the link, and it goes out
  -- once the controller on the link is identified again.
  openPage()
  now = 5.0
  realArming.setLink("sport", 0, nil)
  local _, wizard21 = realArming.hold(nil, nil)
  local sent21 = {}
  realArming.release(function(m) sent21[#sent21 + 1] = m end, wizard21)
  check("21a. a wizard closing before the id is read sends nothing yet", #sent21 == 0, "sent: " .. #sent21)
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("21b. the owed release goes out once the controller is identified",
    seqOf(queue) == "ARM_BLOCK 0", "queued: " .. seqOf(queue))
  queue = {}

  -- 22. A save needs the controller the session has identified on the link. Between a link
  -- change and the next session update the page still holds the old board: no block is sent.
  readyPage({isArmed = false, armedUnconfirmed = false})
  realArming.setLink("sport", 0, nil)
  pressSave()
  pump(nil)
  check("22a. no identified controller on the link: no block and no write is sent",
    seqOf(log) == "" and seqOf(queue) == "", "queued: " .. seqOf(queue) .. " log: " .. seqOf(log))
  realArming.setLink("sport", 0, "A")
  pressSave()
  check("22b. once the controller is identified again, the save sends its block",
    seqOf(queue) == "ARM_BLOCK 1", "queued: " .. seqOf(queue))
  pump(nil)
  queue = {}
  -- 23. The wizard is open, the link drops and comes back. The wizard sends its block again and
  -- is closed, both before the MCU id is read. The release must still go out, and a debt that is
  -- owed after that block is not erased when the id is read.
  openPage()
  now = 5.0
  local _, wizard23 = realArming.hold(nil, nil)
  realArming.setLink("sport", 0, nil)
  realArming.buildWriteMessage(true)
  realArming.release(function() end, wizard23)
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("23a. a wizard closed before the id is read again is still released",
    seqOf(queue) == "ARM_BLOCK 0", "queued: " .. seqOf(queue))
  queue = {}

  -- 23b. The same through the Setup Wizard's own call, reblock: its block is sent again before the
  -- id is read, and the wizard is closed after that.
  openPage()
  now = 5.0
  local _, wizard23x = realArming.hold(nil, nil)
  realArming.setLink("sport", 0, nil)
  local _, wizard23b = realArming.reblock(wizard23x)
  realArming.release(function() end, wizard23b)
  realArming.setLink("sport", 0, "A")
  now = 7.0
  sessionTick()
  check("23b. a reblock before the id is read, then a close: the release still goes out",
    seqOf(queue) == "ARM_BLOCK 0", "queued: " .. seqOf(queue))
  queue = {}

  -- 27. A release is owed until it is answered: sent, not answered, then the session tick sends it again.
  openPage()
  now = 5.0
  local _, key27 = realArming.hold(nil, nil)
  realArming.release(function(m) queue[#queue + 1] = m end, key27)
  local sent27 = seqOf(queue)
  queue = {}
  now = 12.0
  sessionTick()
  check("27a. a release not yet answered is sent again by the session tick, after its in-flight window",
    sent27 == "ARM_BLOCK 0" and seqOf(queue) == "ARM_BLOCK 0", "first: " .. sent27 .. ", then: " .. seqOf(queue))
  pump(nil)
  queue = {}
  now = 14.0
  sessionTick()
  check("27b. once answered, the session tick sends nothing more", seqOf(queue) == "", "queued: " .. seqOf(queue))

  -- 27c. A release that is never answered is not handed to the queue again every second: the queue
  -- does not deduplicate, and each unanswered request holds its place for several reply windows.
  openPage()
  now = 5.0
  local _, key27c = realArming.hold(nil, nil)
  realArming.release(function(m) queue[#queue + 1] = m end, key27c)
  queue = {}
  for t = 6, 17 do
    now = t
    sessionTick()
  end
  check("27c. an unanswered release is handed to the queue again only after the in-flight window",
    #queue <= 2, "published in 12 ticks: " .. #queue)
  queue = {}

  -- 24. The wizard is open on A, B answers on the same link and takes the block sent again.
  -- Closing the wizard must release B.
  openPage()
  now = 5.0
  local _, wizard24 = realArming.hold(nil, nil)
  realArming.setLink("sport", 0, nil)
  local _, wizard24b = realArming.reblock(wizard24)
  realArming.setLink("sport", 0, "B")
  local sent24 = {}
  realArming.release(function(m) sent24[#sent24 + 1] = m end, wizard24b)
  check("24a. the controller that took the block sent again is released", #sent24 == 1, "sent: " .. #sent24)
  realArming.setLink("sport", 0, "A")
  queue = {}
end

-- Run ------------------------------------------------------------------------------------------

local function mutate(source, old, new)
  local s, e = source:find(old, 1, true)
  assert(s, "self-test mutation target not found")
  assert(not source:find(old, e + 1, true), "self-test mutation target is not unique")
  return source:sub(1, s - 1) .. new .. source:sub(e + 1)
end

local BLOCK_CALL = "    local blockMessage\n    blockMessage, armingBlockKey = armingDisabled.hold(writeNext,\n      function() fail(\"SET_ARMING_DISABLED failed\") end)\n    bus.publish(\"msp.request\", blockMessage)\n"
local FAIL_RELEASE = "    local function fail(reason)\n      releaseArmingBlock()\n"
local WRITE_NEXT_HEAD = "    local function writeNext()\n      if not confirmed then\n"
local RETRY_GUARD = "  if next(owed) == nil or os.clock() - sentAt < RETRY_SECONDS then return end\n"
local BLOCK_CLEARS_OWED = "    epochs[key] = (epochs[key] or 0) + 1\n    owed[key] = nil\n"
local OWN_LINK = "local function onLink(key)\n  return curProtocol ~= nil and curBoard ~= nil and key == linkKey(curProtocol, curModule, curBoard)\nend\n"
local KEY_BOARD = " .. \"/\" .. tostring(mcuId)\nend\n"
local SHARED_BIT = "  if n > 0 then\n"
local STALE_EPOCH = "    if (epochs[key] or 0) == myEpoch then owed[key] = nextSeq() end\n"
local ORDER_SUPERSEDES = "    if (owed[to] or 0) < p.blockSeq then owed[to] = nil end\n"
local BLOCK_KEEPS_OLD_HOLD = "  if token == nil or token.key == I.linkKey(I.current()) then\n"
local READBACK_FLAG = "          if (flags & ARMING_BLOCK_MSP_BIT) ~= 0 then\n"
local READBACK_HEAD = "      if not confirmed then\n        confirmed = true\n"

armingSource = readFile(ARMING)
holdSource = readFile(HOLD)
pageSource = readFile(PAGE)

if SELF_TEST then
  local mutants = {
    {name = "the block is not sent", page = mutate(pageSource, BLOCK_CALL, "    writeNext()\n"), lib = armingSource},
    {name = "a failure does not release the block", page = mutate(pageSource, FAIL_RELEASE, "    local function fail(reason)\n"), lib = armingSource},
    {name = "a page closed mid-save stops the save", page = mutate(pageSource, WRITE_NEXT_HEAD,
      "    local function writeNext()\n      if disposed then\n        releaseArmingBlock()\n        return\n      end\n      if not confirmed then\n"), lib = armingSource},
    {name = "the session tick does not resend an owed release", page = pageSource,
      lib = mutate(armingSource, RETRY_GUARD, "  do return end\n")},
    {name = "a new block does not clear the owed release of its link", page = pageSource,
      lib = mutate(armingSource, BLOCK_CLEARS_OWED, "    epochs[key] = (epochs[key] or 0) + 1\n")},
    {name = "a block on another link clears every owed release", page = pageSource,
      lib = mutate(armingSource, BLOCK_CLEARS_OWED, "    epochs[key] = (epochs[key] or 0) + 1\n    owed = {}\n")},
    {name = "a release goes out on any link", page = pageSource,
      lib = mutate(armingSource, OWN_LINK, "local function onLink(key)\n  return true\nend\n")},
    {name = "the link key ignores the flight controller", page = pageSource,
      lib = mutate(armingSource, KEY_BOARD, "\nend\n")},
    {name = "the first of two saves releases the shared bit", page = pageSource,
      lib = armingSource, hold = mutate(holdSource, SHARED_BIT, "  if false then\n")},
    {name = "a refusal from before a newer block reopens arming", page = pageSource,
      lib = mutate(armingSource, STALE_EPOCH, "    owed[key] = nextSeq()\n")},
    {name = "a block sent before the id was read does not supersede the owed release", page = pageSource,
      lib = mutate(armingSource, ORDER_SUPERSEDES, "    if false then owed[to] = nil end\n")},
    {name = "a release owed after a block sent before the id is erased on attribution", page = pageSource,
      lib = mutate(armingSource, ORDER_SUPERSEDES, "    owed[to] = nil\n")},
    {name = "a wizard block on another controller keeps the old hold", page = pageSource,
      lib = armingSource, hold = mutate(holdSource, BLOCK_KEEPS_OLD_HOLD, "  if true then\n")},
    {name = "the block is not read back before the first range", page = mutate(pageSource,
      READBACK_FLAG, "          if true then\n"), lib = armingSource},
    {name = "the status read is skipped before the first range", page = mutate(pageSource,
      READBACK_HEAD, "      if false then\n        confirmed = true\n"), lib = armingSource},
    {name = "a save does not need the identified controller", page = mutate(pageSource,
      "boardId.same(loadedMcuId, mcuId) and armingDisabled.identified() end", "boardId.same(loadedMcuId, mcuId) end"),
      lib = armingSource},
  }
  local holdDefault = holdSource
  for _, mutant in ipairs(mutants) do
    silent = true
    local before = failures
    armingSource, pageSource, holdSource = mutant.lib, mutant.page, mutant.hold or holdDefault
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

runTests()

if failures > 0 then
  print(string.format("\nFAILED: %d of %d checks failed", failures, checks))
  os.exit(1)
else
  print(string.format("ALL %d CHECKS PASSED", checks))
end
