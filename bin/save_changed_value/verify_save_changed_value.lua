-- A save must not take a value the pilot changes while it runs into the saved state (#2935).
--
-- Run it:
--     lua5.4 bin/save_changed_value/verify_save_changed_value.lua
--
-- Built on the real app/page_runtime.lua. The MSP writes and the EEPROM commit are held back,
-- so the test can change a value while a save is still running, then answer the writes. The
-- payload each write is built from is recorded: that is what the FC receives. The saved state
-- must be that payload for every source, and a change made during the save still counts as
-- unsaved. A codec that writes its outcome into its own values (the tail motor output's moved
-- and output) must not make a save without a pilot change look unsaved.
-- Against the unfixed runtime the saved state is the copy taken when the save starts, which is
-- not what the FC received for a source that is written later in the save.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")

local checks, failures = 0, 0
local out = print

local BANNER_TEXT = "@i18n(app.msg_save_not_commited)@"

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

-- ── Ethos environment ──────────────────────────────────────────────────────

local SUITE_PREFIX = SUITE .. "/"
package.path = SUITE_PREFIX .. "?.lua;" .. package.path
_G.PREFIX = SUITE_PREFIX

local realLoadfile = loadfile

-- requireModule() calls loadfile() with a path that carries no directory part;
-- on the radio the working directory is src/rfsuite.
_G.loadfile = function(path, ...)
  if type(path) == "string" and path:match("%.lua$") then
    local absolute = path:sub(1, 1) == "/" and path or (SUITE_PREFIX .. path)
    return realLoadfile(absolute, ...)
  end
  return realLoadfile(path, ...)
end

_G.package = package
_G.package.loaded = package.loaded
_G.os = os
_G.math = math
_G.string = string
_G.table = table
_G.print = function() end
_G.model = { get = function() return 0 end, name = function() return "stub" end }
_G.radio = { getActiveProfileId = function() return 1 end, getProfileId = function() return 1 end }

-- Controllable clock: the banner window is measured with os.clock().
local fakeClock = 100
os.clock = function() return fakeClock end

local hapticCount = 0
local hapticEnabled = true
_G.system = {
  getVersion = function() return { simulation = false, radio = { name = "stub" } } end,
  playHaptic = function()
    if hapticEnabled then hapticCount = hapticCount + 1 end
  end,
}

-- Spy on the paint surface. The banner is drawn with lcd, not a form line.
local drawnTexts = {}
local invalidations = 0
_G.lcd = {
  loadMask = function(p) return {path = p} end,
  getWindowSize = function() return 800, 480 end,
  getTextSize = function(text) return #tostring(text) * 8, 16 end,
  font = function() end,
  color = function() end,
  RGB = function(r, g, b, a) return r, g, b, a end,
  drawFilledRectangle = function() end,
  drawText = function(x, y, text) drawnTexts[#drawnTexts + 1] = tostring(text) end,
  invalidate = function() invalidations = invalidations + 1 end,
}

local function newWidget(name)
  local w = { name = name }
  w.focus = function() end
  w.enable = function() end
  w.value = function() end
  w.setValue = function() end
  return w
end

local openDialogs = 0
local lineCounter = 0
_G.form = {
  addLine = function() lineCounter = lineCounter + 1; return lineCounter end,
  getFieldSlots = function(line, hints)
    local slots = {}
    local x = 0
    for i = 1, #hints do
      slots[i] = { x = x, y = 0, w = 60, h = 20 }
      x = x + 60
    end
    return slots
  end,
  addStaticText = function() return newWidget("text") end,
  addButton = function() return newWidget("button") end,
  addTextButton = function() return newWidget("textbutton") end,
  addNumberField = function() local f = newWidget("number"); f.suffix = function() return f end; return f end,
  clear = function() end,
  height = function() return 320 end,
  openDialog = function() openDialogs = openDialogs + 1; return newWidget("dialog") end,
  openProgressDialog = function() return newWidget("progressdialog") end,
}

_G.TIME_LEFT = 1
_G.TEXT_LEFT = 2
_G.LEFT = 3
_G.CENTERED = 4
_G.RIGHT = 5
_G.TOP_LEFT = 6
_G.FONT_XS = 10
_G.FONT_S = 20
_G.FONT_M = 30
_G.FONT_L = 40
_G.FONT_XL = 50
_G.EVT_CLOSE = 0x01
_G.EVT_KEY = 0x02
_G.EVT_EXIT_BREAK = 0x03
_G.EVT_KEY_DOWN_BREAK = 0x04
_G.KEY_ENTER_LONG = 0x05
_G.KEY_RTN_BREAK = 0x06
_G.KEY_EXIT_BREAK = 0x07
_G.KEY_ENTER_BREAK = 0x08

-- ── shared seams ───────────────────────────────────────────────────────────

local sessionHandlers = {}
local eepromFails = false

local function resetScene()
  fakeClock = 100
  sessionHandlers = {}
  eepromFails = false
  hapticCount = 0
  hapticEnabled = true
  drawnTexts = {}
  invalidations = 0
  openDialogs = 0
end

local function publishSession(armed)
  for _, handler in ipairs(sessionHandlers) do
    handler({ pidProfile = 1, isArmed = armed, mcuId = "0123456789", handshake = { mcuId = true, apiVersion = true } })
  end
end

-- ── module stubs ───────────────────────────────────────────────────────────

-- MSP_STATUS: app/page_runtime.lua checks the active profile before each write
-- of a profile page (#2809). The FC answers profile 1, the one the page loaded.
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
deferred = {}
package.loaded["rfsuite.lib.bus"] = {
  subscribe = function(topic, handler)
    if topic == "session.update" then sessionHandlers[#sessionHandlers + 1] = handler end
  end,
  unsubscribe = function() end,
  publish = function(topic, message)
    if topic ~= "msp.request" or type(message) ~= "table" then return end
    if message.kind == "status" then
      message.processReply(message, STATUS_BYTES)
    elseif message.kind == "read" then
      if message.onData then message.onData({}) end
    elseif message.kind == "eeprom" then
      if eepromFails then
        if message.onError then message.onError("armed_blocked") end
      else
        deferred[#deferred + 1] = message
      end
    elseif message.kind == "write" then
      deferred[#deferred + 1] = message
    end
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
  open = function()
    return {
      value = function() end,
      close = function() end,
    }
  end,
}
package.loaded["rfsuite.lib.msp_eeprom"] = {
  buildWriteMessage = function(onWritten, onError)
    return { kind = "eeprom", onData = onWritten, onError = onError }
  end,
}
package.loaded["rfsuite.lib.msp_reboot"] = {
  buildWriteMessage = function(onWritten, onError)
    return { kind = "reboot", onData = onWritten, onError = onError }
  end,
}

-- What the FC receives: the values each write is built from, copied when the codec builds it.
local sentPayloads = {}
local function copyTable(t)
  if type(t) ~= "table" then return t end
  local out = {}
  for k, v in pairs(t) do out[k] = copyTable(v) end
  return out
end

local function mspModuleStub()
  return {
    buildReadMessage = function(onData, onError)
      return { kind = "read", onData = onData, onError = onError }
    end,
    buildWriteMessage = function(values, onWritten, onError)
      sentPayloads[#sentPayloads + 1] = copyTable(values)
      return { kind = "write", onData = onWritten, onError = onError }
    end,
  }
end


-- ── driving a page ─────────────────────────────────────────────────────────

local function newPage(PageRuntimeClass, config)
  local opts = {}
  local paintHandler
  opts.onBack = function() end
  opts.setEventHandler = function(fn) opts.event = fn end
  opts.setWakeupHandler = function(fn) opts.wakeup = fn end
  opts.setPaintHandler = function(fn) paintHandler = fn end
  opts.setCleanupHandler = function(fn) opts.cleanup = fn end

  local full = {
    pageTitle = "ArmedHarness",
    logTag = "armed-harness",
    profileField = "pidProfile",
    mspModule = config.mspModule or mspModuleStub(),
    sources = config.sources,
    opts = opts,
    isMspPage = config.isMspPage,
    localSettings = config.localSettings,
  }
  local runtime = PageRuntimeClass.new(full)
  runtime.mcuId = "0123456789"  -- a confirmed board: the page saves to it (#2869)
  runtime:buildChrome()
  runtime:registerField("default", newWidget("field"))

  local function tick()
    if opts.wakeup then opts.wakeup() end
  end
  local function paint()
    if paintHandler then paintHandler() end
  end
  return runtime, tick, paint
end


local function answerDeferred(tick)
  for _ = 1, 30 do
    if #deferred == 0 then break end
    local message = table.remove(deferred, 1)
    if message.onData then message.onData() end
    tick()
  end
end

local PageRuntimeClass = dofile(ROOT .. "/src/rfsuite/app/page_runtime.lua")

-- A codec like msp_tail_motor_output: it writes moved before the write, and the reply sets
-- moved and output in the same table. OUTCOME_FIELDS names those fields.
local function outcomeStub()
  return {
    OUTCOME_FIELDS = { "moved", "output" },
    buildReadMessage = function(onData, onError)
      return { kind = "read", onData = onData, onError = onError }
    end,
    buildWriteMessage = function(values, onWritten, onError)
      values.moved = false
      sentPayloads[#sentPayloads + 1] = copyTable(values)
      return {
        kind = "write",
        onData = function()
          values.moved = true
          values.output = 7
          onWritten()
        end,
        onError = onError,
      }
    end,
  }
end

-- 1. One source. The value the FC receives is the one before the change made during the save.
resetScene()
local runtime, tick, paint = newPage(PageRuntimeClass, {isMspPage = true, localSettings = nil})
runtime:loadInitial()
tick()
publishSession(false)
tick()

runtime.data.probe = 1
runtime:captureCleanData()
runtime:markDirty()
check("the page is dirty before the save", runtime:canSave(), string.format("loaded=%s dirty=%s busy=%s dialog=%s", tostring(runtime.loaded), tostring(runtime.dirty), tostring(runtime.busy), tostring(runtime.activeDialog)))

sentPayloads = {}
runtime:performSave(function() end)
check("the save is running, with writes waiting", #deferred > 0, "pending: " .. #deferred)

runtime.data.probe = 2
answerDeferred(tick)

check("the FC receives the value before the change (1)",
  #sentPayloads == 1 and sentPayloads[1].probe == 1,
  "sent probe = " .. tostring(sentPayloads[1] and sentPayloads[1].probe))
check("the saved state keeps the value the FC received (1)",
  runtime.cleanData ~= nil and runtime.cleanData.probe == 1,
  "saved state probe = " .. tostring(runtime.cleanData and runtime.cleanData.probe))
check("the change made during the save still counts as unsaved",
  runtime.dirty == true,
  "dirty = " .. tostring(runtime.dirty))

-- 2. A codec's outcome fields, written into the page's data by the write itself. No pilot
-- change: the save must leave the page clean.
resetScene()
local tailRuntime, tailTick = newPage(PageRuntimeClass, {
  isMspPage = true, localSettings = nil,
  sources = { { key = "tail", mspModule = outcomeStub() } },
})
tailRuntime:loadInitial()
tailTick()
publishSession(false)
tailTick()

tailRuntime.data.tail.value = 1
tailRuntime:captureCleanData()
tailRuntime:markDirty()
sentPayloads = {}
tailRuntime:performSave(function() end)
answerDeferred(tailTick)

check("a save without a pilot change leaves a page with a codec's outcome clean",
  tailRuntime.dirty == false,
  "dirty = " .. tostring(tailRuntime.dirty))
check("the outcome fields are not in the value the FC received",
  #sentPayloads == 1 and sentPayloads[1].output == nil and sentPayloads[1].value == 1,
  "sent output = " .. tostring(sentPayloads[1] and sentPayloads[1].output))

-- 3. Two sources. b is changed before its write is built, so the FC receives b = 2; the pilot
-- changes b back to 1 before the save ends. The saved state must be what the FC received.
resetScene()
local plain = mspModuleStub()
local pairRuntime, pairTick = newPage(PageRuntimeClass, {
  isMspPage = true, localSettings = nil,
  sources = { { key = "a", mspModule = plain }, { key = "b", mspModule = plain } },
})
pairRuntime:loadInitial()
pairTick()
publishSession(false)
pairTick()

pairRuntime.data.a.v = 1
pairRuntime.data.b.v = 1
pairRuntime:captureCleanData()
pairRuntime:markDirty()
sentPayloads = {}
pairRuntime:performSave(function() end)
check("the two-source save is running, with a's write waiting", #deferred == 1, "pending: " .. #deferred)

pairRuntime.data.b.v = 2            -- the pilot changes b while a's write is in flight
local first = table.remove(deferred, 1)
first.onData()                       -- a is acknowledged: b's payload is built now, from b = 2
pairRuntime.data.b.v = 1            -- the pilot changes b back before the save ends
answerDeferred(pairTick)

check("the FC receives b = 2, built after the change",
  sentPayloads[2] ~= nil and sentPayloads[2].v == 2,
  "sent b = " .. tostring(sentPayloads[2] and sentPayloads[2].v))
check("the saved state takes b as the FC received it (2)",
  pairRuntime.cleanData ~= nil and pairRuntime.cleanData.b ~= nil and pairRuntime.cleanData.b.v == 2,
  "saved state b = " .. tostring(pairRuntime.cleanData and pairRuntime.cleanData.b and pairRuntime.cleanData.b.v))
check("the change back to 1 still counts as unsaved",
  pairRuntime.dirty == true,
  "dirty = " .. tostring(pairRuntime.dirty))

-- 4. A codec that leaves a read position in the values it is given, as the ESC codecs do in
-- their raw block (AM32, Goosky, Bluejay; #2935). The copy of what was sent is taken after the
-- build, so the page's data and the saved state agree, and no pilot change is left unsaved.
resetScene()
local rawStub = {
  buildReadMessage = function(onData, onError)
    return { kind = "read", onData = onData, onError = onError }
  end,
  buildWriteMessage = function(values, onWritten, onError)
    values._raw.offset = 1
    sentPayloads[#sentPayloads + 1] = copyTable(values)
    return { kind = "write", onData = onWritten, onError = onError }
  end,
}
local rawRuntime, rawTick = newPage(PageRuntimeClass, {
  isMspPage = true, localSettings = nil,
  sources = { { key = "esc", mspModule = rawStub } },
})
rawRuntime:loadInitial()
rawTick()
publishSession(false)
rawTick()

rawRuntime.data.esc.value = 1
-- The raw block as the read left it: its read position is not the one the write leaves.
rawRuntime.data.esc._raw = { offset = 30 }
rawRuntime:captureCleanData()
rawRuntime:markDirty()
rawRuntime:performSave(function() end)
answerDeferred(rawTick)
check("a codec's read position left in the values does not leave the page unsaved",
  rawRuntime.dirty == false,
  "dirty = " .. tostring(rawRuntime.dirty))

-- 5. A change made during the save that the page's data does not show yet, as the mixer pages
-- keep their values apart until beforeSave (#2935). It stays unsaved.
resetScene()
local mixRuntime, mixTick = newPage(PageRuntimeClass, {isMspPage = true, localSettings = nil})
mixRuntime:loadInitial()
mixTick()
publishSession(false)
mixTick()

mixRuntime.data.probe = 1
mixRuntime:captureCleanData()
mixRuntime:markDirty()
mixRuntime:performSave(function() end)
mixRuntime:markDirty()
answerDeferred(mixTick)
check("a change noted during the save, with no change in the data, stays unsaved",
  mixRuntime.dirty == true,
  "dirty = " .. tostring(mixRuntime.dirty))

out(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
