-- Behaviour check for the governor reboot policy (#2361, #2780).
--
-- Run it:
--     lua5.4 bin/reboot_policy/verify_reboot_policy.lua
--
-- What it drives, and why:
--   * The four real Setup -> Governor pages, loaded from their paths, to read
--     the config they hand PageRuntime.new. The firmware copies
--     MSP_SET_GOVERNOR_CONFIG into the running governor only at start-up
--     (governorInit(), called once from init.c), so a save that changes a
--     governor value must restart the board or it is not flown until the next
--     power-up (#2780). A save that changes nothing must not restart: #2361
--     removed the unconditional restart, which dropped telemetry and twitched
--     the servos on every save at the field. Each page declares
--     rebootIfChanged, and none sets rebootAfterSave = true.
--   * The real page_runtime.lua with rebootIfChanged: a save that changes a
--     value publishes MSP_REBOOT, and one that writes back what was read does
--     not.
--   * The real src/rfsuite/app/page_runtime.lua, to drive a save that DOES
--     restart the board and pin what the page does while it waits. The MSP
--     answers are delivered inline (a queue that drains at once), which is
--     enough here because the subject is the UI wait, not read ordering.
--
-- Which checks are gates, and how --self-test proves it:
--   1. "every governor page restarts when a save changes a value" -- the
--      self-test splices `rebootIfChanged = true` out of a copy of one governor
--      page and requires the check to fail. "a changed governor value restarts
--      the FC" -- the self-test splices the rebootIfChanged decision out of a
--      copy of page_runtime.lua and requires it to fail.
--   2. "the restart dialog is held after the save" and "the page reloads after
--      the link returns" -- both go red on the pre-fix page_runtime, where the
--      save path closed the dialog and reported the save done immediately. The
--      self-test loads a copy of page_runtime.lua with `self_.pendingReboot =
--      true` spliced to `false` -- the one line that arms the wait -- and
--      requires both checks to fail.
--   The remaining checks are pinned as controls: a page whose rebootAfterSave
--   is false must NOT hold a dialog, an armed save must NOT publish a reboot,
--   and a board that never returns must still end the wait. Those are what stop
--   the wait from becoming unconditional.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")

local checks, failures = 0, 0
local out = print

-- The i18n tag, not its resolved text: tags are substituted by the deploy step,
-- so the Lua-under-test carries the raw tag and the harness compares like for
-- like (see bin/i18n/check-tags.py and .vscode/scripts/resolve_i18n_tags.py).
local RESTART_TITLE = "@i18n(app.msg_restarting)@"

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
_G.system = { getVersion = function() return { simulation = false, radio = { name = "stub" } } end }
_G.radio = { getActiveProfileId = function() return 1 end, getProfileId = function() return 1 end }

-- Controllable clock: page_runtime's reboot wait measures with os.clock(), and
-- the timeout case below must reach 20 s without the harness sleeping for it.
local fakeClock = 0
os.clock = function() return fakeClock end

local widgetStub, fieldStub

_G.form = {
  addButton = function() return widgetStub("button") end,
  addTextButton = function() return widgetStub("textbutton") end,
  addStaticText = function() return widgetStub("text") end,
  addNumberField = function() return fieldStub() end,
  addChoiceField = function() return fieldStub() end,
  addLine = function() return 1 end,
  clear = function() end,
  height = function() return 320 end,
  openDialog = function() return widgetStub("dialog") end,
  openProgressDialog = function() return widgetStub("progressdialog") end,
}

widgetStub = function(name)
  local w
  w = {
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
  return w
end

fieldStub = function()
  local f = {}
  f.suffix = function() return f end
  f.default = function() return f end
  f.onFocus = function() return f end
  f.enable = function() return f end
  f.value = function() return 0 end
  return f
end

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
local dialogs = {}
local reboots = 0
local reads = 0

local function resetTrace()
  fakeClock = 0
  reboots = 0
  reads = 0
  dialogs = {}
  -- Each scenario is a fresh session: an owed restart left behind by the
  -- timeout control must not make the next scenario's save restart.
  package.loaded["rfsuite.shared.owed_restarts"] = nil
end

local function currentDialog()
  for i = #dialogs, 1, -1 do
    if not dialogs[i].closed then return dialogs[i] end
  end
  return nil
end

local function publishSession(connected, apiVersion, isArmed)
  for _, handler in ipairs(sessionHandlers) do
    handler({
      pidProfile = 1,
      isArmed = isArmed,
      mcuId = "0123456789",
      connected = connected,
      handshake = { apiVersion = apiVersion, mcuId = true },
    })
  end
end

local function mspModuleStub()
  return {
    buildReadMessage = function(onData, onError)
      return { isRead = true, onData = onData, onError = onError }
    end,
    buildWriteMessage = function(_, onData, onError)
      return { onData = onData, onError = onError }
    end,
  }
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
package.loaded["rfsuite.lib.bus"] = {
  subscribe = function(topic, handler)
    if topic == "session.update" and LAST_SESSION_UPDATE and type(handler) == "function" then handler(LAST_SESSION_UPDATE) end
    if topic == "session.update" then sessionHandlers[#sessionHandlers + 1] = handler end
  end,
  unsubscribe = function() end,
  publish = function(topic, message)
    if topic == "session.update" then LAST_SESSION_UPDATE = message return end
    if topic ~= "msp.request" or type(message) ~= "table" then return end
    if message.kind == "status" then
      message.processReply(message, STATUS_BYTES)
      return
    end
    if message.isReboot then
      -- A board that is rebooting does not acknowledge the command that reboots
      -- it (lib/msp_reboot.lua's maxRetries = 0, and its own comment says the
      -- lost ack is the expected outcome). Do not answer it here either.
      reboots = reboots + 1
      return
    end
    if message.isRead then reads = reads + 1 end
    -- The read's success branch assigns the payload to runtime.data, so it has
    -- to be a table (a codec's decoded struct); the write/eeprom callbacks
    -- ignore it.
    if message.onData then message.onData({}) end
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
    return { onData = onWritten, onError = onError }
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
      setSaveEnabled = function() end,
      setReloadEnabled = function() end,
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
    local d = {
      dialogTitle = opts.title,
      dialogMessage = opts.message,
      closed = false,
    }
    function d:value() end
    function d:close() self.closed = true end
    function d:closeAllowed() end
    function d:message(m) self.dialogMessage = m end
    function d:wakeup() end
    dialogs[#dialogs + 1] = d
    return d
  end,
}

-- ── part A: the governor pages ─────────────────────────────────────────────

-- Captures the config each page hands PageRuntime.new, without building the
-- real runtime. Swapped in for page_runtime.lua only while the governor pages
-- are loaded, so the real class is untouched for part B.
local capturedConfigs = {}
local CapturePageRuntime = {}
function CapturePageRuntime.new(config)
  capturedConfigs[#capturedConfigs + 1] = config
  local rt = {}
  rt.controlRef = { runtime = rt }
  rt.buildChrome = function() end
  rt.registerField = function() end
  rt.loadInitial = function() end
  rt.markDirty = function() end
  return rt
end

local GOVERNOR_PAGES = {
  "setup_governor_general.lua",
  "setup_governor_curves.lua",
  "setup_governor_filters.lua",
  "setup_governor_time.lua",
}

-- `splice(name, source)` may return a transformed source string; used by
-- --self-test to reintroduce the defect.
local function loadGovernorPages(splice)
  local savedRuntime = package.loaded["rfsuite.app.page_runtime"]
  local savedFieldLayout = package.loaded["rfsuite.app.field_layout"]
  local savedConfig = package.loaded["rfsuite.lib.msp_governor_config"]

  package.loaded["rfsuite.app.page_runtime"] = CapturePageRuntime
  package.loaded["rfsuite.app.field_layout"] = { buildSingle = function() end, releaseRuntime = function() end }
  package.loaded["rfsuite.lib.msp_governor_config"] = {
    MODE_CHOICES = {},
    THROTTLE_TYPE_CHOICES = {},
  }

  capturedConfigs = {}
  local opened = 0
  for _, name in ipairs(GOVERNOR_PAGES) do
    local path = SUITE .. "/app/pages/" .. name
    local mod
    if splice then
      local f = assert(io.open(path, "r"))
      local source = f:read("*a")
      f:close()
      source = splice(name, source)
      mod = assert(load(source, "@" .. name))()
    else
      mod = dofile(path)
    end
    assert(type(mod) == "table" and type(mod.open) == "function", name .. " did not return an open()")
    -- A confirmed board is connected (#2869): the page saves only to an identified board.
    package.loaded["rfsuite.lib.bus"].publish("session.update", {connected = true, mcuId = "0123456789", handshake = {mcuId = true, apiVersion = true}})
    mod.open({})
    opened = opened + 1
  end

  package.loaded["rfsuite.app.page_runtime"] = savedRuntime
  package.loaded["rfsuite.app.field_layout"] = savedFieldLayout
  package.loaded["rfsuite.lib.msp_governor_config"] = savedConfig

  return { opened = opened, configs = capturedConfigs }
end

-- A page that restarts on every save, changed or not (#2361)
local function governorAlwaysReboots()
  for _, config in ipairs(capturedConfigs) do
    local reboot = config.rebootAfterSave
    if type(reboot) == "function" then reboot = reboot() end
    if reboot == true then return true end
  end
  return false
end

-- Every page restarts when its save changes governor data (#2780)
local function governorRebootsOnChange(configs)
  for _, config in ipairs(configs) do
    local r = config.rebootIfChanged
    local ok = r == true
    if type(r) == "table" then
      for _, key in ipairs(r) do if key == "governor" then ok = true end end
    end
    if not ok then return false end
  end
  return #configs == #GOVERNOR_PAGES
end

-- ── part B: the save-and-reboot pipeline ───────────────────────────────────

-- One page on the supplied PageRuntime class. Returns the runtime and a tick()
-- that runs its wakeup handler, which is where every dialog below is opened.
local function newPage(PageRuntimeClass, rebootAfterSave, rebootIfChanged)
  local opts = {}
  local function setter(name)
    return function(handler) opts[name] = handler end
  end
  opts.setEventHandler = setter("setEventHandler")
  opts.setWakeupHandler = setter("setWakeupHandler")
  opts.setPaintHandler = setter("setPaintHandler")
  opts.setCleanupHandler = setter("setCleanupHandler")
  opts.onBack = function() end

  local runtime = PageRuntimeClass.new({
    pageTitle = "RebootHarness",
    logTag = "reboot-harness",
    profileField = "pidProfile",
    mspModule = mspModuleStub(),
    opts = opts,
    rebootAfterSave = rebootAfterSave,
    rebootIfChanged = rebootIfChanged,
  })
  runtime:buildChrome()
  runtime:registerField("default", widgetStub("field"))

  local function tick()
    if opts.setWakeupHandler then opts.setWakeupHandler() end
  end
  return runtime, tick
end

-- Loads the page, clears the load dialog, and leaves it loaded but not dirty.
local function loadPage(runtime, tick)
  runtime:loadInitial()
  tick()
end

local function savePage(runtime, tick)
  runtime:markDirty()
  runtime:performSave(function() end)
  tick() -- pendingReboot is consumed here: the restart dialog opens (or not)
end

-- The state machine for the reboot scenario. Returns a trace the checks read.
local function rebootTrace(PageRuntimeClass, rebootAfterSave, opts)
  opts = opts or {}
  resetTrace()
  sessionHandlers = {}
  local runtime, tick = newPage(PageRuntimeClass, rebootAfterSave)
  loadPage(runtime, tick)

  if opts.armedBeforeSave then
    publishSession(true, true, true)
    tick()
  end

  local requestsBeforeSave = reads
  savePage(runtime, tick)

  local dialogAfterSave = currentDialog()
  local trace = {
    runtime = runtime,
    rebootsAfterSave = reboots,
    dialogTitleAfterSave = dialogAfterSave and dialogAfterSave.dialogTitle or nil,
    requestsAfterSave = reads,
    requestsBeforeSave = requestsBeforeSave,
  }

  -- The link drops and comes back. No session.update is sent before this point
  -- in the reboot case, so the wait cannot have ended by accident.
  publishSession(false, false, opts.isArmed)
  tick()
  trace.heldAfterDrop = currentDialog() and currentDialog().dialogTitle or nil
  trace.requestsWhileWaiting = reads

  -- Back, but the handshake has not answered yet: the wait must still hold.
  publishSession(true, false, opts.isArmed)
  tick()
  trace.heldAfterReturnWithoutHandshake = currentDialog() and currentDialog().dialogTitle or nil

  -- The handshake answers: now the wait ends and the page re-reads.
  publishSession(true, true, opts.isArmed)
  tick()
  trace.reloadAfterReturn = reads > trace.requestsAfterSave
  trace.waitEnded = runtime.rebootWait == nil
  tick() -- settle the reload's own async success branch

  trace.finalDialog = currentDialog() and currentDialog().dialogTitle or nil
  return trace
end

-- A rebootIfChanged page saved with (changed) or without a changed value.
-- Returns how many MSP_REBOOTs the save published.
local function changedRebootCount(PageRuntimeClass, changed)
  resetTrace()
  sessionHandlers = {}
  local runtime, tick = newPage(PageRuntimeClass, nil, true)
  loadPage(runtime, tick)
  if changed then runtime.data.gov_mode = 2 end
  savePage(runtime, tick)
  -- The board restarts and comes back: the restart is seen, so it is no longer owed to the next
  -- save of this board (page_runtime owedRestarts). Otherwise the next case inherits it.
  publishSession(false, false, nil)
  tick()
  publishSession(true, false, nil)
  tick()
  publishSession(true, true, nil)
  tick()
  return reboots
end

-- Same shape, but the board never comes back: the wait must end on its bound.
local function timeoutTrace(PageRuntimeClass)
  resetTrace()
  sessionHandlers = {}
  local runtime, tick = newPage(PageRuntimeClass, true)
  loadPage(runtime, tick)

  savePage(runtime, tick)
  local requestsAfterSave = reads
  -- No session.update at all: the link never visibly drops or returns.
  fakeClock = 21
  tick()

  return {
    waitEnded = runtime.rebootWait == nil,
    reloaded = reads > requestsAfterSave,
  }
end

-- ── run ────────────────────────────────────────────────────────────────────

local realPageRuntime = dofile(SUITE .. "/app/page_runtime.lua")

out("part A: a governor save restarts the flight controller only when it changes a value")
do
  local result = loadGovernorPages(nil)
  check("all four Setup -> Governor pages open", result.opened == 4,
    "opened " .. tostring(result.opened))
  check("every governor page restarts when a save changes a value", governorRebootsOnChange(result.configs),
    "a governor page does not declare rebootIfChanged; the firmware takes governor config only at start-up")
  check("no governor page restarts on every save", governorAlwaysReboots() == false,
    "a governor page declares rebootAfterSave = true")
  check("a changed governor value restarts the FC", changedRebootCount(realPageRuntime, true) == 1)
  check("a save that changes nothing does not", changedRebootCount(realPageRuntime, false) == 0)
end

out("")
out("part B: a save that restarts the flight controller waits for it")
do
  local trace = rebootTrace(realPageRuntime, true)
  check("the save publishes the MSP_REBOOT", trace.rebootsAfterSave == 1,
    "reboots=" .. tostring(trace.rebootsAfterSave))
  check("the restart dialog is held after the save",
    trace.dialogTitleAfterSave == RESTART_TITLE,
    "dialog after save: " .. tostring(trace.dialogTitleAfterSave))
  check("no read happens while the link is still up",
    trace.requestsWhileWaiting == trace.requestsAfterSave and trace.requestsAfterSave == trace.requestsBeforeSave,
    "requests " .. tostring(trace.requestsBeforeSave) .. " -> " .. tostring(trace.requestsWhileWaiting))
  check("the wait survives the link coming back without a handshake",
    trace.heldAfterReturnWithoutHandshake == RESTART_TITLE,
    "dialog while waiting: " .. tostring(trace.heldAfterReturnWithoutHandshake))
  check("the page reloads after the link returns", trace.reloadAfterReturn == true,
    "requests " .. tostring(trace.requestsAfterSave) .. " -> " .. tostring(trace.requestsWhileWaiting))
  check("the wait ends once the flight controller is back", trace.waitEnded == true)
  check("the restart dialog is gone once the page has reloaded", trace.finalDialog == nil,
    "dialog at rest: " .. tostring(trace.finalDialog))
end

out("")
out("control: a page whose save does not restart the board finishes at once")
do
  local trace = rebootTrace(realPageRuntime, false)
  check("no MSP_REBOOT is published", trace.rebootsAfterSave == 0,
    "reboots=" .. tostring(trace.rebootsAfterSave))
  check("no restart dialog is shown", trace.dialogTitleAfterSave == nil,
    "dialog after save: " .. tostring(trace.dialogTitleAfterSave))
end

out("")
out("control: an armed save does not restart the board")
do
  local trace = rebootTrace(realPageRuntime, true, { armedBeforeSave = true, isArmed = true })
  check("no MSP_REBOOT is published while armed", trace.rebootsAfterSave == 0,
    "reboots=" .. tostring(trace.rebootsAfterSave))
  check("and the save closes without a restart dialog", trace.dialogTitleAfterSave == nil,
    "dialog after save: " .. tostring(trace.dialogTitleAfterSave))
end

out("")
out("timeout: a board that never returns does not hold the page forever")
do
  local trace = timeoutTrace(realPageRuntime)
  check("the wait ends when the board does not come back", trace.waitEnded == true)
  check("and the page reloads so its own error path can report", trace.reloaded == true)
end

-- ── self-test ──────────────────────────────────────────────────────────────

local selfTest = false
for _, arg in ipairs(arg or {}) do
  if arg == "--self-test" then selfTest = true end
end

if selfTest then
  out("")
  out("--self-test: the gates below must be able to go red")

  local spliced = loadGovernorPages(function(name, source)
    if name == "setup_governor_curves.lua" then
      local outSource, n = source:gsub("rebootIfChanged = true,", "", 1)
      assert(n == 1, "splice did not apply to the governor page")
      return outSource
    end
    return source
  end)
  check("the governor check goes red when a page does not restart on a change",
    governorRebootsOnChange(spliced.configs) == false and spliced.opened == 4,
    "the spliced page still reads as restarting on a change")

  do
    local f = assert(io.open(SUITE .. "/app/page_runtime.lua", "r"))
    local src = f:read("*a")
    f:close()
    local noChange, n = src:gsub("shouldReboot = shouldReboot or changedReboot", "shouldReboot = shouldReboot", 1)
    assert(n == 1, "splice did not apply to page_runtime (rebootIfChanged)")
    package.loaded["rfsuite.app.page_runtime"] = nil
    local withoutChange = assert(load(noChange, "@page_runtime_no_change"))()
    check("the changed-value gate goes red without the rebootIfChanged decision",
      changedRebootCount(withoutChange, true) == 0, "the spliced page_runtime still restarted")
    package.loaded["rfsuite.app.page_runtime"] = realPageRuntime
  end

  -- The pre-fix page_runtime: one line short of arming the wait, which is what
  -- the pre-fix save path was -- it closed the dialog and reported the save
  -- done. Loading a spliced copy also proves the wait comes from this file and
  -- not from something ambient.
  local f = assert(io.open(SUITE .. "/app/page_runtime.lua", "r"))
  local source = f:read("*a")
  f:close()
  local sabotagedSource, replacementCount = source:gsub("self_%.pendingReboot = true", "self_.pendingReboot = false", 1)
  assert(replacementCount == 1, "splice did not apply to page_runtime")
  package.loaded["rfsuite.app.page_runtime"] = nil
  local sabotaged = assert(load(sabotagedSource, "@page_runtime_pre_fix"))()

  local heldTrace = rebootTrace(sabotaged, true)
  check("the hold gate goes red on the pre-fix page_runtime",
    heldTrace.dialogTitleAfterSave ~= RESTART_TITLE,
    "the spliced page_runtime still held a restart dialog")
  check("and the reload gate goes red with it",
    heldTrace.reloadAfterReturn == false,
    "the spliced page_runtime still reloaded after the reconnect")

  package.loaded["rfsuite.app.page_runtime"] = realPageRuntime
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
