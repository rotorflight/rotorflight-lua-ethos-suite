-- Behaviour check for a restart that a save asked for and that was not seen (#2863).
--
-- Run it:
--     lua5.4 bin/restart_owed/verify_restart_owed.lua [--self-test]
--
-- What it drives, and why:
--   A page whose save restarts the flight controller (rebootAfterSave, or
--   rebootIfChanged when a value changed) takes what it wrote as its clean data
--   in commitSave() before it decides on the restart. When the restart is then
--   skipped (the model is armed) or not seen (the wait gives up after 20 s, or
--   the page closes during it), the page is clean and the board reads back the
--   stored values, so nothing remembered the restart: Save stayed disabled, and
--   a save without a change did not restart. The settings the board takes at
--   start-up were stored but not in effect, and the pilot was not told.
--
--   The harness loads the real src/rfsuite/app/page_runtime.lua with a bus that
--   answers every read and write at once, and a session.update that carries the
--   board's MCU id. It pins:
--     * a restart skipped while armed stays owed: after disarming, Save is
--       available on the clean page and an unchanged save restarts the board;
--     * a restart that was sent and not seen (the wait timed out) stays owed;
--     * a page closed during the wait leaves the restart owed;
--     * a seen restart settles it, also one sent by another page;
--     * another board and another page do not take it over;
--     * a board that has not given its MCU id keeps nothing;
--     * control: a restart that was seen owes nothing, so the next unchanged
--       page keeps Save disabled;
--     * a Save on a clean page whose only debt is the restart sends MSP_REBOOT
--       alone: no page write and no MSP_EEPROM_WRITE, so values another page
--       changed in RAM are not committed (#2874). A changed save still writes
--       the page and commits, as control.
--   The queue half loads the real tasks/msp/queue.lua and common.lua with a
--   transport that can refuse a frame: msg.sent must mean a frame was handed
--   to the transport, not merely that mspSendRequest() armed mspTxBuf. A reboot
--   dropped between those two points leaves the restart owed on reconnect; one
--   handed off and never acknowledged still settles on a seen restart.
--
-- Which checks are gates, and how --self-test proves it:
--   "Save is available on the clean page" goes red when canSave() does not ask
--   for the owed restart, and the "an unchanged save restarts" checks go red when
--   performSave() does not add it to its decision. --self-test loads copies with
--   one of those lines spliced back to its pre-fix form and requires the gates to
--   go red. The clean-page splice writes a clean page's values and EEPROM again,
--   and the queue splice reintroduces msg.sent at buffer-arm time.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")
local RUNTIME_PATH = SUITE .. "/app/page_runtime.lua"
local QUEUE_PATH = SUITE .. "/tasks/msp/queue.lua"

local checks, failures = 0, 0
local out = print
local quiet = false

local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  if quiet then return ok end
  if ok then
    out(string.format("  ok    %s", label))
  else
    out(string.format("  FAIL  %s", label))
    if detail then out("        " .. tostring(detail)) end
  end
  return ok
end

-- ── Ethos environment ──────────────────────────────────────────────────────

local SUITE_PREFIX = SUITE .. "/"
package.path = SUITE_PREFIX .. "?.lua;" .. package.path
_G.PREFIX = SUITE_PREFIX

local realLoadfile = loadfile
_G.loadfile = function(path, ...)
  if type(path) == "string" and path:match("%.lua$") then
    local absolute = path:sub(1, 1) == "/" and path or (SUITE_PREFIX .. path)
    return realLoadfile(absolute, ...)
  end
  return realLoadfile(path, ...)
end

_G.print = function() end
_G.model = { get = function() return 0 end, name = function() return "stub" end }
_G.system = {
  getVersion = function() return { simulation = false, radio = { name = "stub" } } end,
  killEvents = function() end,
}
_G.radio = { getActiveProfileId = function() return 1 end, getProfileId = function() return 1 end }

-- The reboot wait measures with os.clock(); the timeout case moves it on.
local fakeClock = 0
os.clock = function() return fakeClock end

local function widgetStub(name)
  return {
    name = name,
    focus = function() end,
    enable = function() end,
    value = function() end,
    setValue = function() end,
    setText = function() end,
    getValue = function() return 0 end,
    show = function() end,
    hide = function() end,
  }
end

_G.form = {
  addButton = function() return widgetStub("button") end,
  addTextButton = function() return widgetStub("textbutton") end,
  addStaticText = function() return widgetStub("text") end,
  addLine = function() return 1 end,
  clear = function() end,
  height = function() return 320 end,
  openDialog = function() return widgetStub("dialog") end,
  openProgressDialog = function() return widgetStub("progressdialog") end,
}

for i, name in ipairs({"TEXT_LEFT", "LEFT", "CENTERED", "RIGHT", "TOP_LEFT", "FONT_XS", "FONT_S",
    "FONT_M", "FONT_L", "FONT_XL", "EVT_CLOSE", "EVT_KEY", "EVT_EXIT_BREAK", "EVT_KEY_DOWN_BREAK",
    "KEY_ENTER_LONG", "KEY_RTN_BREAK", "KEY_EXIT_BREAK", "KEY_ENTER_BREAK"}) do
  _G[name] = i
end

_G.lcd = {
  getWindowSize = function() return 800, 480 end,
  invalidate = function() end,
  drawLine = function() end,
  color = function() end,
  GREY = function(v) return v end,
  RGB = function(r, g, b) return r, g, b end,
}

-- ── shared seams ───────────────────────────────────────────────────────────

local sessionHandlers = {}
local reboots = 0
-- Page value writes and MSP_EEPROM_WRITE frames the bus has seen (#2874)
local pageWrites, eepromWrites = 0, 0
local onRebootPublish = nil
-- What the page last told its header's Save button
local saveButtonEnabled = nil

-- The session as tasks/session.lua publishes it: the MCU id, and the handshake
-- flag that says this connection has read it.
local session = { connected = true, apiVersion = true, isArmed = false, board = "BOARD-A" }

local function publishSession()
  for _, handler in ipairs(sessionHandlers) do
    handler({
      pidProfile = 1,
      isArmed = session.isArmed,
      mcuId = session.board,
      connected = session.connected,
      handshake = { apiVersion = session.apiVersion, mcuId = session.board ~= nil and session.apiVersion },
    })
  end
end

local STATUS_BYTES = {}
for i = 1, 30 do STATUS_BYTES[i] = 0 end
package.loaded["rfsuite.lib.msp_status"] = {
  buildReadMessage = function(onData, onError)
    return {
      kind = "status",
      errorHandler = onError,
      processReply = function()
        onData({current_pid_profile_index = 0, current_control_rate_profile_index = 0})
      end,
    }
  end,
}
package.loaded["rfsuite.lib.bus"] = {
  subscribe = function(topic, handler)
    if topic == "session.update" then sessionHandlers[#sessionHandlers + 1] = handler end
  end,
  unsubscribe = function(topic, handler)
    if topic ~= "session.update" then return end
    for i = #sessionHandlers, 1, -1 do
      if sessionHandlers[i] == handler then table.remove(sessionHandlers, i) end
    end
  end,
  publish = function(topic, message)
    if topic ~= "msp.request" or type(message) ~= "table" then return end
    if message.kind == "status" then
      message.processReply(message, STATUS_BYTES)
      return
    end
    if message.pageWrite then pageWrites = pageWrites + 1 end
    if message.isEeprom then eepromWrites = eepromWrites + 1 end
    if message.isReboot then
      -- A board that restarts does not answer the command that restarts it.
      reboots = reboots + 1
      if onRebootPublish then onRebootPublish(message) end
      return
    end
    -- Every read answers the same values, so a read after a save reads back
    -- what the save wrote, as a board that stored it does.
    if message.onData then message.onData({gov_mode = 1}) end
  end,
}
package.loaded["rfsuite.lib.memstats"] = { print = function() end }
package.loaded["rfsuite.lib.debug_log"] = {
  print = function() end,
  format = function() end,
  msp = function() end,
  enabled = function() return false end,
  mspEnabled = function() return false end,
}
package.loaded["rfsuite.lib.settings_store"] = {
  saveConfirmEnabled = function() return false end,
  reloadConfirmEnabled = function() return false end,
  load = function() return {} end,
  save = function() end,
  DEFAULTS = {},
}
package.loaded["rfsuite.lib.msp_eeprom"] = {
  buildWriteMessage = function(onWritten, onError)
    return { isEeprom = true, onData = onWritten, onError = onError }
  end,
}
package.loaded["rfsuite.lib.msp_reboot"] = {
  buildWriteMessage = function(onWritten, onError)
    return { isReboot = true, onData = onWritten, onError = onError }
  end,
}
package.loaded["rfsuite.app.header"] = {
  build = function()
    return {
      setTitle = function() end,
      setSaveEnabled = function(enabled) saveButtonEnabled = enabled end,
      setReloadEnabled = function() end,
      setToolEnabled = function() end,
      focusMenu = function() end,
      focusSave = function() end,
      focusReload = function() end,
      focusTool = function() end,
    }
  end,
}
package.loaded["rfsuite.app.progress_dialog"] = {
  SPEED = { DEFAULT = 1.0, FAST = 2.0, SLOW = 0.75, VSLOW = 0.5 },
  open = function(opts)
    local d = { dialogTitle = opts.title, closed = false }
    function d:value() end
    function d:close() self.closed = true end
    function d:closeAllowed() end
    function d:message() end
    function d:wakeup() end
    return d
  end,
}

-- ── loading page_runtime ───────────────────────────────────────────────────

local function readSource(path)
  local f = assert(io.open(path, "r"))
  local source = f:read("*a")
  f:close()
  -- The splices below are written with LF only; a CRLF checkout must not
  -- stop them from applying.
  return (source:gsub("\r\n", "\n"))
end

-- A fresh copy of the module, so each run starts with nothing owed. The owed
-- restarts table lives in package.loaded on purpose, to outlive the module, so
-- it has to be cleared here too or a spliced run inherits the previous one's
-- entries.
local function loadRuntime(source, name)
  package.loaded["rfsuite.app.page_runtime"] = nil
  package.loaded["rfsuite.shared.owed_restarts"] = nil
  local class = assert(load(source, "@" .. name))()
  return class
end

-- ── one page ───────────────────────────────────────────────────────────────

-- A page on the given class. config: rebootAfterSave / rebootIfChanged / logTag.
local function openPage(class, config)
  local opts = {}
  local function setter(name)
    return function(handler) opts[name] = handler end
  end
  opts.setEventHandler = setter("setEventHandler")
  opts.setWakeupHandler = setter("setWakeupHandler")
  opts.setPaintHandler = setter("setPaintHandler")
  opts.setCleanupHandler = setter("setCleanupHandler")
  opts.onBack = function() end

  local runtime = class.new({
    pageTitle = "RestartOwedHarness",
    logTag = config.logTag or "owed-page",
    profileField = "none",
    mspModule = {
      buildReadMessage = function(onData, onError)
        return { onData = onData, onError = onError }
      end,
      buildWriteMessage = function(_, onData, onError)
        return { pageWrite = true, onData = onData, onError = onError }
      end,
    },
    opts = opts,
    rebootAfterSave = config.rebootAfterSave,
    rebootIfChanged = config.rebootIfChanged,
  })
  runtime:buildChrome()
  runtime:registerField("gov_mode", widgetStub("field"))

  local page = { runtime = runtime }
  function page.tick()
    if opts.setWakeupHandler then opts.setWakeupHandler() end
  end
  -- A board change reloads the page (#2869): the reload's success is applied by the
  -- next wakeup, so the page is settled after two ticks.
  function page.settle()
    page.tick()
    page.tick()
  end
  function page.load()
    publishSession()
    runtime:loadInitial()
    page.tick()
    page.tick()
  end
  -- A save of a changed value, as a pilot's edit makes it
  function page.saveChanged()
    runtime.data.gov_mode = (runtime.data.gov_mode or 0) + 1
    runtime:markDirty()
    runtime:performSave(function() end)
    page.tick()
  end
  -- Save pressed with nothing changed: performSave() itself refuses it while
  -- canSave() is false, as the disabled Save button does.
  function page.saveUnchanged()
    runtime:performSave(function() end)
    page.tick()
  end
  function page.canSave()
    return runtime:canSave() == true
  end
  function page.waiting()
    return runtime.rebootWait ~= nil
  end
  return page
end

-- The board drops and answers a fresh handshake: a restart that is seen.
local function restartSeen(page)
  session.connected = false
  session.apiVersion = false
  publishSession()
  page.tick()
  session.connected = true
  session.apiVersion = true
  publishSession()
  page.tick()
  page.tick()
end

-- The wait gives up: the board never dropped.
local function restartNotSeen(page)
  fakeClock = fakeClock + 21
  page.tick()
  page.tick()
end

local function reset()
  sessionHandlers = {}
  reboots = 0
  pageWrites, eepromWrites = 0, 0
  onRebootPublish = nil
  saveButtonEnabled = nil
  fakeClock = 0
  session.connected = true
  session.apiVersion = true
  session.isArmed = false
  session.board = "BOARD-A"
end

-- ── scenarios ──────────────────────────────────────────────────────────────

-- Each returns a table of observations; run() turns them into checks.

local function armedSkip(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  session.isArmed = true
  publishSession()
  page.saveChanged()
  local r = { rebootsWhileArmed = reboots }
  session.isArmed = false
  publishSession()
  page.tick()
  r.dirtyAfterSave = page.runtime.dirty == true
  r.canSaveClean = page.canSave()
  r.buttonEnabled = saveButtonEnabled == true
  page.saveUnchanged()
  r.rebootsUnchanged = reboots
  r.waiting = page.waiting()
  restartSeen(page)
  r.canSaveAfterSeen = page.canSave()
  r.buttonAfterSeen = saveButtonEnabled == true
  local before = reboots
  page.saveUnchanged()
  r.rebootsAfterSeen = reboots - before
  return r
end

local function timedOut(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  page.saveChanged()
  local r = { rebootsFirst = reboots, waitingFirst = page.waiting() }
  restartNotSeen(page)
  r.waitEnded = not page.waiting()
  r.canSaveClean = page.canSave()
  page.saveUnchanged()
  r.rebootsUnchanged = reboots - r.rebootsFirst
  restartSeen(page)
  r.canSaveAfterSeen = page.canSave()
  return r
end

local function closedDuringWait(class)
  reset()
  local page = openPage(class, { rebootAfterSave = true })
  page.load()
  page.saveChanged()
  local r = { rebootsFirst = reboots }
  page.runtime:dispose()
  local again = openPage(class, { rebootAfterSave = true })
  again.load()
  r.canSaveReopened = again.canSave()
  return r
end

local function otherBoardAndPage(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  session.isArmed = true
  publishSession()
  page.saveChanged()
  session.isArmed = false
  publishSession()
  page.tick()
  local r = { owedOnA = page.canSave() }

  -- The same page on another board
  session.board = "BOARD-B"
  publishSession()
  page.tick()
  r.canSaveOnB = page.canSave()
  local before = reboots
  page.saveUnchanged()
  r.rebootsOnB = reboots - before

  -- Back on the first board: still owed there
  session.board = "BOARD-A"
  publishSession()
  page.settle()
  r.owedBackOnA = page.canSave()

  -- Another page on the first board
  page.runtime:dispose()
  local other = openPage(class, { rebootIfChanged = true, logTag = "other-page" })
  other.load()
  r.canSaveOtherPage = other.canSave()
  other.runtime:dispose()

  -- A seen restart from a third page (rebootAfterSave) settles the board
  local third = openPage(class, { rebootAfterSave = true, logTag = "third-page" })
  third.load()
  third.saveChanged()
  restartSeen(third)
  third.runtime:dispose()
  local first = openPage(class, { rebootIfChanged = true })
  first.load()
  r.owedAfterOtherPageRestart = first.canSave()
  return r
end

local function noBoardId(class)
  reset()
  session.board = nil
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  session.isArmed = true
  publishSession()
  page.saveChanged()
  session.isArmed = false
  session.board = "BOARD-A"
  publishSession()
  page.tick()
  return { canSaveClean = page.canSave() }
end

local function seenControl(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  page.saveChanged()
  local r = { rebootsFirst = reboots }
  restartSeen(page)
  r.canSaveClean = page.canSave()
  page.saveUnchanged()
  r.rebootsUnchanged = reboots - r.rebootsFirst
  return r
end

local function unsentReboot(class)
  -- 1. Synchronous queue_full before send
  reset()
  onRebootPublish = function(msg)
    local err = msg.errorHandler or msg.onError
    if err then err("queue_full") end
  end
  local page = openPage(class, { rebootAfterSave = true })
  page.load()
  page.saveChanged()
  local r = { waitingAfterQueueFull = page.waiting() }
  restartSeen(page)
  r.owedAfterQueueFullReconnect = page.canSave()

  -- 2. Cleared while still queued (sent == nil) after beginRebootWait() opened
  reset()
  local queuedMsg
  onRebootPublish = function(msg) queuedMsg = msg end
  local p2 = openPage(class, { rebootAfterSave = true })
  p2.load()
  p2.saveChanged()
  r.waitingBeforeClear = p2.waiting()
  ;(queuedMsg.errorHandler or queuedMsg.onError)("cleared")
  p2.tick()
  r.waitingAfterUnsentClear = p2.waiting()
  restartSeen(p2)
  r.owedAfterUnsentClearReconnect = p2.canSave()

  -- 3. Cleared after send (sent == true): reboot may have happened, keep waiting
  reset()
  local sentMsg
  onRebootPublish = function(msg)
    msg.sent = true
    sentMsg = msg
  end
  local p3 = openPage(class, { rebootAfterSave = true })
  p3.load()
  p3.saveChanged()
  ;(sentMsg.errorHandler or sentMsg.onError)("cleared")
  p3.tick()
  r.waitingAfterSentClear = p3.waiting()
  restartSeen(p3)
  r.owedAfterSentClearReconnect = p3.canSave()
  return r
end

local function otherBoardDuringWait(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  page.saveChanged()
  local r = { waitingAfterSave = page.waiting() }
  session.connected = false
  session.apiVersion = false
  publishSession()
  page.tick()
  -- Another board answers before the timeout expires
  session.board = "BOARD-B"
  session.connected = true
  session.apiVersion = true
  publishSession()
  page.tick()
  page.tick()
  r.stillWaitingOnB = page.waiting()
  restartNotSeen(page)
  session.board = "BOARD-A"
  publishSession()
  page.settle()
  r.owedOnAAfterTimeout = page.canSave()
  return r
end

-- A Save on a clean page whose only debt is the restart (#2874). It retries the
-- restart and writes nothing: no page values, no MSP_EEPROM_WRITE, so the values
-- another page changed in RAM are not committed to EEPROM.
local function cleanSaveRestartsOnly(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  page.saveChanged()
  restartNotSeen(page)
  local r = { canSaveOwed = page.canSave() }
  local rebootsBefore, pagesBefore, eepromBefore = reboots, pageWrites, eepromWrites
  page.saveUnchanged()
  r.rebootsDelta = reboots - rebootsBefore
  r.pageWritesDelta = pageWrites - pagesBefore
  r.eepromDelta = eepromWrites - eepromBefore
  r.waiting = page.waiting()
  restartSeen(page)
  r.canSaveAfterSeen = page.canSave()
  return r
end

-- Control: a changed save still writes the page and commits EEPROM.
local function changedSaveWrites(class)
  reset()
  local page = openPage(class, { rebootIfChanged = true })
  page.load()
  local pagesBefore, eepromBefore = pageWrites, eepromWrites
  page.saveChanged()
  local r = { pageWrites = pageWrites - pagesBefore, eepromWrites = eepromWrites - eepromBefore }
  -- The restart is seen, so no debt outlives this scenario (owedRestarts is shared by the run)
  restartSeen(page)
  return r
end

-- ── run ────────────────────────────────────────────────────────────────────

-- Returns the number of failed gate checks for the class
local function run(class)
  local failedBefore = failures
  local gateFailures = 0
  local function gate(label, ok, detail)
    if not check(label, ok, detail) then gateFailures = gateFailures + 1 end
  end

  if not quiet then out("a restart skipped while armed stays owed") end
  local a = armedSkip(class)
  check("no restart is sent while armed", a.rebootsWhileArmed == 0, "reboots=" .. a.rebootsWhileArmed)
  check("the save leaves the page clean", a.dirtyAfterSave == false)
  gate("after disarming, Save is available on the clean page", a.canSaveClean == true)
  gate("and the header's Save button is enabled", a.buttonEnabled == true)
  gate("an unchanged save restarts the board", a.rebootsUnchanged == 1, "reboots=" .. a.rebootsUnchanged)
  check("and waits for it to come back", a.waiting == true)
  check("once the restart is seen, Save is disabled again",
    a.canSaveAfterSeen == false and a.buttonAfterSeen == false)
  check("and an unchanged save restarts nothing", a.rebootsAfterSeen == 0, "reboots=" .. a.rebootsAfterSeen)

  if not quiet then out("a restart that was sent and not seen stays owed") end
  local t = timedOut(class)
  check("the changed save restarts the board", t.rebootsFirst == 1 and t.waitingFirst == true)
  check("the wait gives up on its bound", t.waitEnded == true)
  gate("Save is available on the clean page after the timeout", t.canSaveClean == true)
  gate("an unchanged save restarts the board again", t.rebootsUnchanged == 1, "reboots=" .. t.rebootsUnchanged)
  check("a seen restart settles it", t.canSaveAfterSeen == false)

  if not quiet then out("a page closed during the wait") end
  local c = closedDuringWait(class)
  check("the save sent the restart", c.rebootsFirst == 1)
  gate("the reopened page still owes the restart", c.canSaveReopened == true)

  if not quiet then out("the restart is owed by that board, to that page") end
  local o = otherBoardAndPage(class)
  gate("owed on the board it was written to", o.owedOnA == true)
  check("another board does not take it over", o.canSaveOnB == false)
  check("an unchanged save there restarts nothing", o.rebootsOnB == 0, "reboots=" .. o.rebootsOnB)
  gate("still owed when the first board is back", o.owedBackOnA == true)
  check("another page does not owe it", o.canSaveOtherPage == false)
  check("a seen restart sent by another page settles it", o.owedAfterOtherPageRestart == false)

  if not quiet then out("a clean page's save with an owed restart only restarts") end
  local w = cleanSaveRestartsOnly(class)
  gate("Save on the clean page with the restart owed is available", w.canSaveOwed == true)
  gate("that save sends MSP_REBOOT", w.rebootsDelta == 1, "reboots=" .. w.rebootsDelta)
  gate("that save writes no page values", w.pageWritesDelta == 0, "page writes=" .. w.pageWritesDelta)
  gate("that save sends no MSP_EEPROM_WRITE", w.eepromDelta == 0, "EEPROM writes=" .. w.eepromDelta)
  check("and waits for that restart", w.waiting == true)
  check("a seen restart settles it", w.canSaveAfterSeen == false)
  local cw = changedSaveWrites(class)
  check("control: a changed save writes the page values", cw.pageWrites >= 1, "page writes=" .. cw.pageWrites)
  check("control: a changed save sends MSP_EEPROM_WRITE once", cw.eepromWrites == 1,
    "EEPROM writes=" .. cw.eepromWrites)

  if not quiet then out("a board without an MCU id keeps nothing") end
  local n = noBoardId(class)
  check("nothing is owed for a save before the board gave its id", n.canSaveClean == false)

  if not quiet then out("control: a restart that was seen owes nothing") end
  local s = seenControl(class)
  check("the changed save restarts the board", s.rebootsFirst == 1)
  check("Save stays disabled on the clean page", s.canSaveClean == false)
  check("an unchanged save restarts nothing", s.rebootsUnchanged == 0, "reboots=" .. s.rebootsUnchanged)

  if not quiet then out("an unsent MSP_REBOOT does not settle the owed restart") end
  local u = unsentReboot(class)
  gate("queue_full aborts the reboot wait", u.waitingAfterQueueFull == false)
  gate("a reconnect after queue_full leaves the restart owed", u.owedAfterQueueFullReconnect == true)
  check("the wait opens before an in-queue clear", u.waitingBeforeClear == true)
  gate("an unsent cleared MSP_REBOOT ends the wait", u.waitingAfterUnsentClear == false)
  gate("a reconnect after an unsent clear leaves the restart owed", u.owedAfterUnsentClearReconnect == true)
  check("a sent cleared MSP_REBOOT keeps waiting", u.waitingAfterSentClear == true)
  check("a reconnect after a sent clear settles the restart", u.owedAfterSentClearReconnect == false)

  if not quiet then out("another board answering during the wait does not settle the first") end
  local ob = otherBoardDuringWait(class)
  check("the wait starts on save", ob.waitingAfterSave == true)
  gate("another board reconnecting does not finish the wait", ob.stillWaitingOnB == true)
  gate("after timeout, the first board still owes its restart", ob.owedOnAAfterTimeout == true)

  return gateFailures, failures - failedBefore
end

-- The queue half: the real framing engine and queue, a transport that can
-- refuse a frame. msg.sent is the seam between the queue and rebootNotSent().
local function queueHandoff(queueSource, class, name)
  local failedBefore = failures
  local function gate(label, ok, detail) check(label, ok, detail) end

  local function rig(refuse)
    local common = assert(loadfile("tasks/msp/common.lua"))()
    local handed = 0
    common.setTransport({
      maxTxBufferSize = 6,
      maxRxBufferSize = 6,
      mspSend = function()
        if refuse then return false end
        handed = handed + 1
        return true
      end,
      mspPoll = function() return nil end,
    })
    local Queue = assert(load(queueSource, "@" .. name))()
    local queue = Queue.new(common)
    local errors = {}
    local msg = {
      command = 0xB0,
      payload = {},
      errorHandler = function(reason) errors[#errors + 1] = reason end,
    }
    assert(queue:add(msg))
    queue:wakeup()
    return queue, msg, errors, handed
  end

  local aQueue, aMsg, aErrors, aHanded = rig(true)
  gate("a refused frame is not handed to the transport", aHanded == 0)
  gate("a refused frame does not mark MSP_REBOOT sent", aMsg.sent == nil)
  aQueue:clear()
  gate("the teardown reports the reboot as cleared", aErrors[1] == "cleared", tostring(aErrors[1]))

  local bQueue, bMsg, bErrors, bHanded = rig(false)
  gate("an accepted frame is handed to the transport", bHanded == 1)
  gate("a handed-off frame marks MSP_REBOOT sent", bMsg.sent == true)
  bQueue:clear()
  gate("a handoff followed by teardown still reports cleared", bErrors[1] == "cleared", tostring(bErrors[1]))

  local function owedAfterClear(sent)
    reset()
    local published
    onRebootPublish = function(m) published = m end
    local page = openPage(class, { rebootAfterSave = true })
    page.load()
    page.saveChanged()
    published.sent = sent or nil
    ;(published.errorHandler or published.onError)("cleared")
    page.tick()
    local waiting = page.waiting()
    restartSeen(page)
    return waiting, page.canSave()
  end

  local waitingUnsent, owedUnsent = owedAfterClear(aMsg.sent)
  gate("an unsent reboot cleared by teardown does not keep waiting", waitingUnsent == false)
  gate("a reconnect after that clear leaves the restart owed", owedUnsent == true)
  local waitingSent, owedSent = owedAfterClear(bMsg.sent)
  check("a handed-off reboot cleared by teardown keeps waiting", waitingSent == true)
  check("a reconnect after that handoff settles the restart", owedSent == false)

  return failures - failedBefore
end

local source = readSource(RUNTIME_PATH)
local queueSource = readSource(QUEUE_PATH)
run(loadRuntime(source, "page_runtime.lua"))
queueHandoff(queueSource, loadRuntime(source, "page_runtime.lua"), "queue.lua")

local selfTest = false
for _, a in ipairs(arg or {}) do
  if a == "--self-test" then selfTest = true end
end

if selfTest then
  out("")
  out("--self-test: the gates must go red on the pre-fix lines")
  local splices = {
    {
      label = "performSave() writing a clean page again",
      from = "  if self.dirty ~= true then\n    if not restartIfRequested() then closeSave() end\n    return\n  end\n\n  writeSource(1)",
      to = "  writeSource(1)",
    },
    {
      label = "canSave() without the owed restart",
      from = "and (self.dirty == true or self:restartOwed())",
      to = "and self.dirty == true",
    },
    {
      label = "performSave() without the owed restart",
      from = "shouldReboot = shouldReboot or changedReboot or owedReboot",
      to = "shouldReboot = shouldReboot or changedReboot",
    },
    {
      label = "performSave() ignoring unsent MSP_REBOOT failures",
      from = "if rebootNotSent(rebootMsg, reason) then",
      to = "if false then",
    },
    {
      label = "updateRebootWait() without matching the rebooted board",
      from = "if wait.sawDisconnect and self.connected == true and self.handshakeApiVersion == true and sameBoard then",
      to = "if wait.sawDisconnect and self.connected == true and self.handshakeApiVersion == true then",
    },
  }
  local before = failures
  for _, splice in ipairs(splices) do
    local spliced, n = source:gsub(splice.from:gsub("%p", "%%%0"), (splice.to:gsub("%%", "%%%%")), 1)
    assert(n == 1, "splice did not apply: " .. splice.label)
    quiet = true
    local savedChecks, savedFailures = checks, failures
    local gateFailures = run(loadRuntime(spliced, "page_runtime_spliced.lua"))
    checks, failures, quiet = savedChecks, savedFailures, false
    check("the gates go red with " .. splice.label, gateFailures > 0,
      "every gate stayed green on the spliced copy")
  end

  local queueSplices = {
    {
      label = "msg.sent set when mspSendRequest arms the buffer",
      from = '    if common.mspSendRequest(msg.command, payload, msg.isWrite) then',
      to = '    if common.mspSendRequest(msg.command, payload, msg.isWrite) then\n'
        .. '      msg.sent = true',
    },
  }
  for _, splice in ipairs(queueSplices) do
    local spliced, n = queueSource:gsub(splice.from:gsub("%p", "%%%0"), (splice.to:gsub("%%", "%%%%")), 1)
    assert(n == 1, "splice did not apply: " .. splice.label)
    quiet = true
    local savedChecks, savedFailures = checks, failures
    local gateFailures = queueHandoff(spliced,
      loadRuntime(source, "page_runtime_queue_spliced.lua"), "queue_spliced.lua")
    checks, failures, quiet = savedChecks, savedFailures, false
    check("the gates go red with " .. splice.label, gateFailures > 0,
      "every gate stayed green on the spliced copy")
  end
  assert(failures >= before)
end

out("")
out(string.rep("-", 60))
out(string.format("checks: %d   failures: %d", checks, failures))
if failures > 0 then
  out("")
  out("FAILED")
  os.exit(1)
end
out("ALL CHECKS PASSED")
