-- Behaviour check for #3030: a page that opens a sub-page on the same options keeps its own
-- cleanup when the sub-page closes.
--
-- Run it (from the repository root):
--     lua5.4 bin/cleanup_slot_sub_page/verify_cleanup_slot_sub_page.lua
--     lua5.4 bin/cleanup_slot_sub_page/verify_cleanup_slot_sub_page.lua --self-test
--
-- What it drives: the real src/rfsuite/app/page_runtime.lua. The host is modelled on
-- app/tool.lua: one cleanup slot, whose setter returns the handler it replaces, and closed the
-- way the tool closes (the slot is cleared, then its handler runs). The sub-page runtime is
-- built on the same options, as app/pages/servos_pwm.lua builds its editor.
--
-- It pins:
--   1. the sub-page's dispose (Back to the list) gives the slot back to the list's handler;
--   2. closing the tool from the sub-page runs the list's handler once, after the sub-page's
--      own teardown, and leaves the slot empty;
--   2b. a sub-page whose teardown raises still lets the list's handler run; the error reaches
--      the host;
--   3. closing the tool from a list with no sub-page still runs the list's handler once;
--   4. a page with no parent still tears down on close, and leaves the slot empty;
--   5. app/tool.lua's setter returns the handler it replaces, and the setup wizard empties its
--      slot on dispose (source checks).
--
-- --self-test takes each piece out of page_runtime.lua (the hand-back, the parent capture, the
-- chained parent call, the guarded teardown, the slot clear on close), and requires the matching checks
-- to go red.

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

local function mspModuleStub()
  return {
    buildReadMessage = function(onData, onError)
      return { kind = "read", onData = onData, onError = onError }
    end,
    buildWriteMessage = function(_, onWritten, onError)
      return { kind = "write", onData = onWritten, onError = onError }
    end,
  }
end


-- ── the host ───────────────────────────────────────────────────────────────

local PAGE_PATH = ROOT .. "/src/rfsuite/app/page_runtime.lua"
local TOOL_PATH = ROOT .. "/src/rfsuite/app/tool.lua"
local WIZARD_PATH = ROOT .. "/src/rfsuite/app/pages/setup_wizard.lua"

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

--- The host's options. The cleanup setter returns the handler it replaces, as the setter in
--- app/tool.lua does.
local function newHost()
  local opts = {}
  local slot = nil
  opts.onBack = function() end
  opts.setEventHandler = function(fn) opts.event = fn end
  opts.setWakeupHandler = function(fn) opts.wakeup = fn end
  opts.setPaintHandler = function(fn) opts.paint = fn end
  -- Returns the handler it replaces, as app/tool.lua's setter does (#3030).
  opts.setCleanupHandler = function(handler)
    local previous = slot
    slot = handler
    return previous
  end
  --- The tool closes: the slot is cleared first, then its handler runs (app/tool.lua).
  opts.close = function()
    local cleanup = slot
    slot = nil
    if cleanup then cleanup() end
  end
  opts.slot = function() return slot end
  return opts
end

--- A runtime on the given options, built the way a page is built. `onDispose` is the
--- page's own teardown hook, which a scene can make raise.
local function newOn(PageRuntimeClass, opts, name, onDispose)
  local runtime = PageRuntimeClass.new({
    pageTitle = name,
    logTag = name,
    profileField = "pidProfile",
    mspModule = mspModuleStub(),
    opts = opts,
    onDispose = onDispose,
  })
  runtime.mcuId = "0123456789"
  runtime:buildChrome()
  runtime:registerField("default", newWidget("field"))
  return runtime
end

local function countOf(log, label)
  local n = 0
  for _, entry in ipairs(log) do
    if entry == label then n = n + 1 end
  end
  return n
end

-- ── run ────────────────────────────────────────────────────────────────────

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

--- Every scene runs against a page runtime loaded from `source`, so --self-test can
--- hand it a spliced copy. The splice asserts it applied.
local function runScenes(source)
  -- page_runtime.lua returns the class cached in package.loaded, so the cache is cleared for
  -- this load: a spliced copy must not be replaced by the real one (as the motor override
  -- harness does).
  local cached = package.loaded["rfsuite.app.page_runtime"]
  package.loaded["rfsuite.app.page_runtime"] = nil
  local PageRuntimeClass = assert(load(source, "@page_runtime.lua", "t"))()
  package.loaded["rfsuite.app.page_runtime"] = cached

  resetScene()
  -- 1. Back from the sub-page gives the slot back to the list's handler.
  do
    local host = newHost()
    local log = {}
    local listCleanup = function() log[#log + 1] = "list" end
    host.setCleanupHandler(listCleanup)
    local editor = newOn(PageRuntimeClass, host, "Editor")
    editor:dispose()
    check("Back from the sub-page gives the list's handler back to the slot",
      host.slot() == listCleanup,
      "slot holds " .. tostring(host.slot()))
    host.close()
    check("the list's handler still runs when the tool closes after Back",
      countOf(log, "list") == 1,
      "list ran " .. countOf(log, "list") .. " time(s)")
  end

  -- 2. Closing the tool from the sub-page runs the list's handler once, after the sub-page.
  do
    local host = newHost()
    local log = {}
    host.setCleanupHandler(function() log[#log + 1] = "list" end)
    local editor = newOn(PageRuntimeClass, host, "Editor")
    host.close()
    check("closing the tool from the sub-page runs the list's handler once",
      countOf(log, "list") == 1,
      "list ran " .. countOf(log, "list") .. " time(s)")
    check("closing the tool from the sub-page tears the sub-page down", editor.disposed == true)
    check("and leaves the slot empty: nothing from the closed session stays in it",
      host.slot() == nil, "slot holds " .. tostring(host.slot()))
  end

  -- 2b. The sub-page's own teardown raises partway: the list's handler still runs, and the
  --     error reaches the host once, so the list's teardown is never skipped.
  do
    local host = newHost()
    local log = {}
    host.setCleanupHandler(function() log[#log + 1] = "list" end)
    local editor = newOn(PageRuntimeClass, host, "Editor", function() error("dispose raised") end)
    local closed, err = pcall(host.close)
    check("a sub-page whose teardown raises still lets the list's handler run",
      countOf(log, "list") == 1, "list ran " .. countOf(log, "list") .. " time(s)")
    check("the sub-page's error reaches the host", closed == false and tostring(err):find("dispose raised", 1, true) ~= nil,
      "close returned " .. tostring(closed) .. ", " .. tostring(err))
    check("and the slot is empty after that close", host.slot() == nil, "slot holds " .. tostring(host.slot()))
  end

  -- 3. A list with no sub-page: closing the tool runs its handler once.
  do
    local host = newHost()
    local log = {}
    host.setCleanupHandler(function() log[#log + 1] = "list" end)
    host.close()
    check("a list without a sub-page runs its handler once on close",
      countOf(log, "list") == 1,
      "list ran " .. countOf(log, "list") .. " time(s)")
  end

  -- 4. A page with no parent tears down on close, and leaves the slot empty.
  do
    local host = newHost()
    local page = newOn(PageRuntimeClass, host, "Page")
    host.close()
    check("a page with no parent tears down on close", page.disposed == true)
    check("and leaves the slot empty", host.slot() == nil, "slot holds " .. tostring(host.slot()))
  end
end

-- 5. The tool's setter returns the handler it replaces, and the wizard empties its slot when
--    it is disposed, so a jump from the wizard does not chain to a disposed wizard.
local toolSource = readFile(TOOL_PATH)
local pageSource = readFile(PAGE_PATH)
local wizardSource = readFile(WIZARD_PATH)

local function sourceChecks()
  check("app/tool.lua's cleanup setter returns the handler it replaces",
    toolSource:find("local previous = currentCleanupHandler", 1, true) ~= nil
      and toolSource:find("return previous", 1, true) ~= nil)
  check("the setup wizard's dispose empties the cleanup slot (source check)",
    wizardSource:find("if opts.setCleanupHandler then opts.setCleanupHandler(nil) end", 1, true) ~= nil)
end

sourceChecks()
runScenes(pageSource)

if SELF_TEST then
  -- Each splice must make a scene go red. The splice asserts it applied, and the counts of
  -- failures inside the spliced run are what the gate is judged on.
  local function redGate(label, pattern, replacement)
    local at = string.find(pageSource, pattern, 1, true)
    if at == nil then
      check(label .. " (splice did not apply)", false, pattern)
      return
    end
    local spliced = string.sub(pageSource, 1, at - 1) .. replacement .. string.sub(pageSource, at + #pattern)
    local saved, savedOut = failures, out
    failures = 0
    out = function() end      -- the spliced run's own FAIL lines are the gate working, not a result
    local ok = pcall(runScenes, spliced)
    out = savedOut
    local reds = failures
    failures = saved
    check(label, reds > 0 or not ok, "the spliced page passed every scene")
  end
  redGate("the hand-back gate goes red without the slot's hand-back",
    "    self.opts.setCleanupHandler(self.cleanupParent)", "    self.opts.setCleanupHandler(nil)")
  redGate("the capture gate goes red without taking the parent over from the setter",
    "    self.cleanupParent = parent", "    self.cleanupParent = nil")
  redGate("the close gate goes red without the chained parent call",
    "      if parent then parentOk, parentErr = pcall(parent) end", "")
  redGate("the error gate goes red when a raising teardown skips the parent",
    "      if runtime then disposeOk, disposeErr = pcall(runtime.dispose, runtime) end",
    "      if runtime then runtime:dispose() end")
  redGate("the slot gate goes red when the close hands the parent back into the slot",
    "      if runtime then runtime.cleanupParent = nil end", "")
end

out(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
