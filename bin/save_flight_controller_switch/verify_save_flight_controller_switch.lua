-- Behaviour check for #2869: a page left open over a lost link must not save
-- its values to another flight controller.
--
-- Run it:
--     lua5.4 bin/save_flight_controller_switch/verify_save_flight_controller_switch.lua
--
-- What it drives: the real src/rfsuite/app/pages/tail_rotor.lua through the real
-- app/page_runtime.lua, with the real codecs (lib/msp_pid_profile.lua,
-- lib/msp_governor_profile.lua, lib/msp_status.lua) against two mocked boards,
-- each with its own records. The session reports the board the way
-- tasks/session.lua does: mcuId, and the handshake's own confirmation for the
-- current connection (a flight in progress keeps the previous mcuId across a
-- reconnect until the new board's UID is read).
--
-- What it pins:
--   * the same board back after a lost link: Save waits for the link, the edits
--     are kept and nothing is reloaded;
--   * another board answers: Save is refused, the page reads that board, and a
--     save writes to that board only;
--   * the previous board's id still held while the new board's handshake is
--     pending: Save is refused and nothing is reloaded from it;
--   * the board changes while a read is in flight: the stale reply is not
--     saveable, and the page reads the new board;
--   * a clean page loaded before its board was identified binds to the board once it is;
--     with edits, nothing is reloaded and Save waits for a manual Reload;
--   * the board comes back while a dialog holds the reload: no reload runs;
--   * an editor built from data stays with its board: another board is refused, and
--     nothing reloads it. Reload works only while that board answers; an editor read
--     before any board was identified gets Reload once one is confirmed;
--   * a page that builds its fields once (bindsControls, app/pages/configuration.lua)
--     is held to its board the same way.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")
local SUITE_PREFIX = SUITE .. "/"

local checks, failures = 0, 0
local out = print

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    out(string.format("  ok    %s", label))
  else
    failures = failures + 1
    out(string.format("  FAIL  %s", label))
    if detail then out("        " .. tostring(detail)) end
  end
end

-- ── Ethos environment ──────────────────────────────────────────────────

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
_G.radio = { getActiveProfileId = function() return 1 end, getProfileId = function() return 1 end }
_G.system = {
  getVersion = function() return { simulation = false, radio = { name = "stub" } } end,
  playHaptic = function() end,
}
_G.lcd = {
  loadMask = function(p) return {path = p} end,
  getWindowSize = function() return 800, 480 end,
  getTextSize = function(text) return #tostring(text) * 8, 16 end,
  font = function() end,
  color = function() end,
  RGB = function(r, g, b, a) return r, g, b, a end,
  drawFilledRectangle = function() end,
  drawText = function() end,
  invalidate = function() end,
}

local function newWidget(name)
  local w = { name = name }
  setmetatable(w, { __index = function() return function() return w end end })
  w.enable = function(_, v) w.enabled = v end
  return w
end

local lineCounter = 0
local dialogs = {}
_G.form = {
  addLine = function() lineCounter = lineCounter + 1; return lineCounter end,
  getFieldSlots = function(_, hints)
    local slots = {}
    for i = 1, #hints do slots[i] = { x = (i - 1) * 60, y = 0, w = 60, h = 20 } end
    return slots
  end,
  addStaticText = function() return newWidget("text") end,
  addButton = function() return newWidget("button") end,
  addTextButton = function() return newWidget("textbutton") end,
  addNumberField = function() return newWidget("number") end,
  addChoiceField = function() return newWidget("choice") end,
  addBooleanField = function() return newWidget("boolean") end,
  clear = function() end,
  height = function() return 320 end,
  openDialog = function(d)
    dialogs[#dialogs + 1] = d and d.message or ""
    return newWidget("dialog")
  end,
  openProgressDialog = function() return newWidget("progressdialog") end,
}

_G.TIME_LEFT, _G.TEXT_LEFT, _G.LEFT, _G.CENTERED, _G.RIGHT, _G.TOP_LEFT = 1, 2, 3, 4, 5, 6
_G.FONT_XS, _G.FONT_S, _G.FONT_M, _G.FONT_L, _G.FONT_XL = 10, 20, 30, 40, 50
_G.EVT_CLOSE, _G.EVT_KEY, _G.EVT_EXIT_BREAK, _G.EVT_KEY_DOWN_BREAK = 1, 2, 3, 4
_G.KEY_ENTER_LONG, _G.KEY_RTN_BREAK, _G.KEY_EXIT_BREAK, _G.KEY_ENTER_BREAK = 5, 6, 7, 8

-- ── the boards ─────────────────────────────────────────────────────────

local STATUS, PID_READ, PID_WRITE, GOV_READ, GOV_WRITE, EEPROM = 101, 94, 95, 148, 149, 250
local WRITE_TO_READ = { [PID_WRITE] = PID_READ, [GOV_WRITE] = GOV_READ }

local codecs = {
  [PID_READ] = assert(loadfile("lib/msp_pid_profile.lua"))(),
  [GOV_READ] = assert(loadfile("lib/msp_governor_profile.lua"))(),
}
local statusCodec = assert(loadfile("lib/msp_status.lua"))()

local function copy(t)
  local c = {}
  for i, v in ipairs(t) do c[i] = v end
  return c
end

local function fixture(cmd)
  return copy(codecs[cmd].buildReadMessage(function() end).simulatorResponse)
end

local function encode(cmd, values)
  local message = codecs[cmd].buildWriteMessage(values, function() end, function() end)
  return copy(message.payload)
end

-- A board holds one record per PID profile; profile 1 carries the given values.
local function newBoard(stopGain, tta)
  local pid = codecs[PID_READ].decode(fixture(PID_READ))
  pid.yaw_cw_stop_gain = stopGain
  local gov = codecs[GOV_READ].decode(fixture(GOV_READ))
  gov.governor_tta_gain = tta
  local board = { active = 1, profiles = {} }
  for p = 1, 2 do
    board.profiles[p] = { [PID_READ] = encode(PID_READ, pid), [GOV_READ] = encode(GOV_READ, gov) }
  end
  return board
end

local A_MCU, B_MCU = "AAAA0001", "BBBB0002"
local A_STOP, A_TTA = 30, 40
local B_STOP, B_TTA = 60, 80
local NEW_STOP_GAIN, NEW_TTA = 77, 33

local boardA, boardB
-- The board that answers MSP requests right now.
local fc

local function setBoard(board) fc = board end

local function statusReply()
  local buf = copy(statusCodec.buildReadMessage(function() end).simulatorResponse)
  buf[24] = fc.active - 1   -- current_pid_profile_index
  buf[26] = 0               -- current_control_rate_profile_index
  return buf
end

-- Whether profile 1 of `board` holds the given values.
local function holds(board, stop, tta)
  local pid = codecs[PID_READ].decode(copy(board.profiles[1][PID_READ]))
  local gov = codecs[GOV_READ].decode(copy(board.profiles[1][GOV_READ]))
  return pid.yaw_cw_stop_gain == stop and gov.governor_tta_gain == tta
end

-- ── module stubs ───────────────────────────────────────────────────────

local queue, sessionHandlers = {}, {}
package.loaded["rfsuite.lib.bus"] = {
  subscribe = function(topic, handler)
    if topic == "session.update" then sessionHandlers[#sessionHandlers + 1] = handler end
  end,
  unsubscribe = function() end,
  publish = function(topic, message)
    if topic == "msp.request" and type(message) == "table" then queue[#queue + 1] = message end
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
}
package.loaded["rfsuite.app.close_key"] = { shouldHandleClose = function() return false end }
package.loaded["rfsuite.app.progress_dialog"] = {
  SPEED = { DEFAULT = 1.0, FAST = 2.0, SLOW = 0.75, VSLOW = 0.5 },
  open = function() return { value = function() end, close = function() end, message = function() end } end,
}

-- Answers the queued requests in order, as the radio's queue would. hook(msg)
-- runs first and may return "error" (the request fails). wakeup, when given,
-- runs before each request, as the page's own tick would.
local function pump(hook, wakeup)
  local sent = {}
  for _ = 1, 200 do
    if wakeup then wakeup() end
    if #queue == 0 then
      if wakeup then wakeup() end
      if #queue == 0 then break end
    end
    local m = table.remove(queue, 1)
    sent[#sent + 1] = m.command
    local action
    if hook then action = hook(m) end
    if action == "error" then
      m.errorHandler("timeout")
    elseif m.command == STATUS then
      m.processReply(m, statusReply())
    elseif WRITE_TO_READ[m.command] then
      fc.profiles[fc.active][WRITE_TO_READ[m.command]] = copy(m.payload)
      m.processReply(m, {})
    elseif codecs[m.command] then
      m.processReply(m, copy(fc.profiles[fc.active][m.command]))
    else
      m.processReply(m, {})   -- EEPROM
    end
  end
  return sent
end

local function has(list, value)
  for _, v in ipairs(list) do if v == value then return true end end
  return false
end

-- ── the page ───────────────────────────────────────────────────────────

local PageRuntime = assert(loadfile("app/page_runtime.lua"))()
package.loaded["rfsuite.app.page_runtime"] = PageRuntime
local realNew = PageRuntime.new
local lastRuntime
PageRuntime.new = function(config)
  lastRuntime = realNew(config)
  return lastRuntime
end

-- The session as tasks/session.lua reports it. handshake.mcuId is the
-- handshake's confirmation on this connection.
local session = { pidProfile = 1, rateProfile = 1, isArmed = false, connected = true }
local function publishSession()
  for _, h in ipairs(sessionHandlers) do h(session) end
end

local function setLink(mcuId, confirmed, connected)
  session.mcuId = mcuId
  session.handshake = { mcuId = confirmed, apiVersion = true }
  session.connected = connected ~= false
  publishSession()
end

local function openTailRotor(mcuId, confirmed)
  boardA = newBoard(A_STOP, A_TTA)
  boardB = newBoard(B_STOP, B_TTA)
  fc = boardA
  queue, sessionHandlers = {}, {}
  for i = #dialogs, 1, -1 do dialogs[i] = nil end
  lastRuntime = nil
  session.mcuId = mcuId
  session.handshake = { mcuId = confirmed, apiVersion = true }
  session.connected = true
  local page = assert(loadfile("app/pages/tail_rotor.lua"))()
  local opts = {}
  opts.onBack = function() end
  opts.setEventHandler = function(fn) opts.event = fn end
  opts.setWakeupHandler = function(fn) opts.wakeup = fn end
  opts.setPaintHandler = function() end
  opts.setCleanupHandler = function(fn) opts.cleanup = fn end
  page.open(opts)
  publishSession()
  pump(nil, opts.wakeup)
  return lastRuntime, opts
end

local function edit(rt)
  rt.data.pid.yaw_cw_stop_gain = NEW_STOP_GAIN
  rt.data.governor.governor_tta_gain = NEW_TTA
  rt:markDirty()
end

-- A header that records the Reload button's state, for a runtime built without buildChrome().
local function stubHeader(rt)
  local header = {}
  rt.headerHandle = {
    setReloadEnabled = function(on) header.reload = on end,
    setSaveEnabled = function(on) header.save = on end,
    setToolEnabled = function() end,
    setTitle = function() end,
  }
  return header
end

local function readSource(path)
  local f = assert(io.open(SUITE_PREFIX .. path, "rb"))
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local function save(rt, opts)
  rt:performSave(function() end)
  return pump(nil, opts.wakeup)
end

-- ── cases ──────────────────────────────────────────────────────────────

out("Tail Rotor: the same board back after a lost link")
do
  local rt, opts = openTailRotor(A_MCU, true)
  check("the page loaded from board A", rt.loaded == true and rt.loadedMcuId == A_MCU,
    tostring(rt.loadedMcuId))
  edit(rt)
  setLink(nil, false, false)
  check("Save is refused while the link is down", rt:canSave() == false)
  setLink(A_MCU, true, true)
  check("no reload is pending for the same board", rt.pendingReload == false)
  opts.wakeup()
  check("no read is sent for the same board", #queue == 0, #queue)
  check("the edits are kept", rt.data.pid.yaw_cw_stop_gain == NEW_STOP_GAIN and rt.dirty == true)
  check("Save is enabled again", rt:canSave() == true)
  local sent = save(rt, opts)
  check("the save writes to board A", holds(boardA, NEW_STOP_GAIN, NEW_TTA), table.concat(sent, ","))
  check("board B is untouched", holds(boardB, B_STOP, B_TTA))
  if opts.cleanup then opts.cleanup() end
end

out("Tail Rotor: another board answers after the page was loaded")
do
  local rt, opts = openTailRotor(A_MCU, true)
  edit(rt)
  setBoard(boardB)
  setLink(B_MCU, true, true)
  check("Save is refused for the other board", rt:canSave() == false)
  check("a reload from the other board is pending", rt.pendingBoardReload == true)
  pump(nil, opts.wakeup)
  check("the page reads board B", rt.loaded == true and rt.loadedMcuId == B_MCU, tostring(rt.loadedMcuId))
  check("the edits made for board A are not carried over",
    rt.data.pid.yaw_cw_stop_gain == B_STOP and rt.dirty == false)
  check("Save is refused until the page is edited again", rt:canSave() == false)
  rt.data.pid.yaw_cw_stop_gain = NEW_STOP_GAIN
  rt:markDirty()
  local sent = save(rt, opts)
  check("the save writes to board B", holds(boardB, NEW_STOP_GAIN, B_TTA), table.concat(sent, ","))
  check("board A is untouched", holds(boardA, A_STOP, A_TTA))
  if opts.cleanup then opts.cleanup() end
end

out("Tail Rotor: the new board is connected, its UID not yet read")
do
  local rt, opts = openTailRotor(A_MCU, true)
  edit(rt)
  setBoard(boardB)
  setLink(A_MCU, false, true)
  check("Save is refused while the new board is unidentified", rt:canSave() == false)
  check("nothing is reloaded from it yet", rt.pendingReload == false and rt.pendingBoardReload == false)
  setLink(B_MCU, true, true)
  check("a reload from the identified board is pending", rt.pendingBoardReload == true)
  pump(nil, opts.wakeup)
  check("the page reads board B", rt.loadedMcuId == B_MCU and rt.data.pid.yaw_cw_stop_gain == B_STOP)
  if opts.cleanup then opts.cleanup() end
end

out("Tail Rotor: the board changes while a read is in flight")
do
  local rt, opts = openTailRotor(A_MCU, true)
  -- The reads leave for board A; the link moves to B before the replies arrive.
  rt:loadData()
  setLink(B_MCU, true, true)
  check("the page is not loaded during the read", rt.loaded == false)
  -- Board A answers the reads. The reply is applied by the page's wakeup (queueUiAction),
  -- and nothing else is pending at that point: the mid-read check is what reloads.
  pump(nil, nil)
  check("the reply is not applied before the wakeup", rt.loaded == false)
  setBoard(boardB)
  opts.wakeup()
  check("board A's reply starts a reload at once", #queue > 0 and rt.loaded == false,
    "queued " .. #queue)
  pump(nil, opts.wakeup)
  check("the page reads board B", rt.loadedMcuId == B_MCU and rt.data.pid.yaw_cw_stop_gain == B_STOP,
    tostring(rt.loadedMcuId))
  check("Save is refused until the page is edited", rt:canSave() == false)
  if opts.cleanup then opts.cleanup() end
end

out("Tail Rotor: a clean page loaded before its board is identified binds to it")
do
  local rt, opts = openTailRotor(nil, false)
  check("the page loaded with no board identified", rt.loaded == true and rt.loadedMcuId == nil)
  setLink(A_MCU, true, true)
  check("a reload binds the clean page to board A", rt.pendingBoardReload == true)
  pump(nil, opts.wakeup)
  check("the page is bound to board A", rt.loadedMcuId == A_MCU and rt.data.pid.yaw_cw_stop_gain == A_STOP)
  if opts.cleanup then opts.cleanup() end
end

out("Tail Rotor: edits made before the board is identified are kept")
do
  local rt, opts = openTailRotor(nil, false)
  edit(rt)
  check("Save is refused while no board is identified", rt:canSave() == false)
  setLink(A_MCU, true, true)
  check("no reload is asked for, so the edits are not discarded",
    rt.pendingBoardReload == false and rt.pendingReload == false)
  pump(nil, opts.wakeup)
  check("the edits are kept", rt.data.pid.yaw_cw_stop_gain == NEW_STOP_GAIN and rt.dirty == true)
  check("Save stays refused until a manual Reload binds the page", rt:canSave() == false)
  rt:loadData()
  pump(nil, opts.wakeup)
  check("a manual Reload binds the page to board A",
    rt.loadedMcuId == A_MCU and rt.data.pid.yaw_cw_stop_gain == A_STOP and rt.dirty == false)
  if opts.cleanup then opts.cleanup() end
end

out("Tail Rotor: the board comes back while a dialog holds the reload")
do
  local rt, opts = openTailRotor(A_MCU, true)
  rt.activeDialog = {}
  setLink(B_MCU, true, true)
  check("a reload from board B is asked for", rt.pendingBoardReload == true)
  setLink(A_MCU, true, true)
  rt.activeDialog = nil
  opts.wakeup()
  check("board A answers again: no reload is run", #queue == 0 and rt.loadedMcuId == A_MCU, "queued " .. #queue)
  check("the page still holds board A's data", rt.loaded == true and rt.loadedMcuId == A_MCU)
  if opts.cleanup then opts.cleanup() end
end

out("A page built from data stays with the board it was read from")
do
  -- The vendor ESC editors: their controls are built from the data read for one board,
  -- so another board neither reloads the page nor lets Save write to it.
  queue, sessionHandlers = {}, {}
  local rt = PageRuntime.new({
    pageTitle = "Test",
    mspModule = codecs[PID_READ],
    initialData = codecs[PID_READ].decode(fixture(PID_READ)),
    initialMcuId = A_MCU,
    opts = { onBack = function() end, setEventHandler = function() end, setWakeupHandler = function() end,
      setPaintHandler = function() end, setCleanupHandler = function() end },
  })
  local header = stubHeader(rt)
  rt:loadInitial()
  check("the editor is bound to the board its data was read from", rt.loaded == true and rt.loadedMcuId == A_MCU)
  setLink(A_MCU, true, true)
  rt:onSessionUpdate(session)
  check("Reload is on while board A answers", header.reload == true and rt:canReload() == true,
    tostring(header.reload))
  rt:markDirty()
  setLink(B_MCU, true, true)
  rt:onSessionUpdate(session)
  check("another board is seen", rt.mcuId == B_MCU)
  check("Save is refused for board B", rt:canSave() == false)
  check("no reload is asked for", rt.pendingReload == false and rt.pendingBoardReload == false)
  check("Reload is off for board B", header.reload == false and rt:canReload() == false,
    tostring(header.reload))
  check("the page's data is kept", rt.dirty == true)
  setLink(nil, false, false)
  rt:onSessionUpdate(session)
  check("Reload is off with no board answering", header.reload == false and rt:canReload() == false,
    tostring(header.reload))
  setLink(A_MCU, true, true)
  rt:onSessionUpdate(session)
  check("Reload is on again once board A answers", header.reload == true and rt:canReload() == true,
    tostring(header.reload))
end

out("An editor read before any board was identified")
do
  -- Its data carries no board: the first board confirmed is the one a Reload reads.
  queue, sessionHandlers = {}, {}
  local rt = PageRuntime.new({
    pageTitle = "Test",
    mspModule = codecs[PID_READ],
    initialData = codecs[PID_READ].decode(fixture(PID_READ)),
    initialMcuId = nil,
    opts = { onBack = function() end, setEventHandler = function() end, setWakeupHandler = function() end,
      setPaintHandler = function() end, setCleanupHandler = function() end },
  })
  local header = stubHeader(rt)
  rt:loadInitial()
  setLink(nil, false, true)
  rt:onSessionUpdate(session)
  check("Reload is off until a board is confirmed", header.reload == false, tostring(header.reload))
  setLink(B_MCU, true, true)
  rt:onSessionUpdate(session)
  check("Reload is on once a board is confirmed", header.reload == true and rt:canReload() == true,
    tostring(header.reload))
end

out("A page that builds its fields once from its first read (bindsControls)")
do
  -- app/pages/configuration.lua: its fields come from the first read, so another
  -- board neither reloads it nor lets Save or Reload reach it.
  queue, sessionHandlers = {}, {}
  local rt = PageRuntime.new({
    pageTitle = "Test",
    mspModule = codecs[PID_READ],
    bindsControls = true,
    opts = { onBack = function() end, setEventHandler = function() end, setWakeupHandler = function() end,
      setPaintHandler = function() end, setCleanupHandler = function() end },
  })
  local header = stubHeader(rt)
  rt.loaded, rt.data = true, codecs[PID_READ].decode(fixture(PID_READ))
  rt.loadedMcuId = A_MCU
  setLink(A_MCU, true, true)
  rt:onSessionUpdate(session)
  rt:setBusy(false)
  check("the page binds its controls", rt.bindsControls == true)
  check("Reload is on for the board it was read from", header.reload == true, tostring(header.reload))
  rt:markDirty()
  setLink(B_MCU, true, true)
  rt:onSessionUpdate(session)
  check("no reload from board B is asked for", rt.pendingReload == false and rt.pendingBoardReload == false)
  check("Save is refused for board B", rt:canSave() == false)
  check("Reload is off for board B", header.reload == false and rt:canReload() == false,
    tostring(header.reload))
  local src = readSource("app/pages/configuration.lua")
  check("Configuration opts in to bindsControls", src:find("\n%s*bindsControls = true,") ~= nil)
end

out("A local-settings page is not bound to a board")
do
  -- Saves to the radio, not to a board, so another board neither blocks Save nor reloads it.
  queue, sessionHandlers = {}, {}
  local rt = PageRuntime.new({
    pageTitle = "Test",
    mspModule = codecs[PID_READ],
    localSettings = true,
    opts = { onBack = function() end, setEventHandler = function() end, setWakeupHandler = function() end,
      setPaintHandler = function() end, setCleanupHandler = function() end },
  })
  rt.loaded, rt.data = true, codecs[PID_READ].decode(fixture(PID_READ))
  rt.loadedMcuId = A_MCU
  rt:markDirty()
  setLink(B_MCU, true, true)
  -- No buildChrome() here, so no handler is subscribed: hand the update to the runtime.
  rt:onSessionUpdate(session)
  check("the runtime sees board B", rt.mcuId == B_MCU, tostring(rt.mcuId))
  check("Save stays enabled for another board", rt:canSave() == true)
  check("no reload is pending", rt.pendingReload == false and rt.pendingBoardReload == false)
end

out(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
