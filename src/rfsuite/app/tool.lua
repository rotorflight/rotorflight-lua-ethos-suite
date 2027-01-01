-- Rotorflight system tool.
--
-- Wires together the menu tree (app/menu_container.lua), the
-- return-context stack that makes Back correct at any depth
-- (app/navigation.lua), and Ethos's own physical-Back-key event, then
-- gets out of the way -- app/menu_container.lua does the actual screen
-- building, and each page (e.g. app/pages/pids.lua, app/pages/
-- pid_controller.lua) owns its own form once opened. Following
-- rotorflight-lua-ethos-suite's navigation structure, trimmed to this
-- rebuild's still-small page count; see the comments in
-- app/menu_container.lua for exactly what was cut.
--
-- Owns its own private state. It does not read or write the dashboard
-- widget's or background task's state; the only cross-subsystem talking
-- it does is via lib/bus.lua's "msp.request" topic, and only indirectly,
-- via whichever page is currently open.

-- ── Loaded with the tool, not at boot ───────────────────────────────────────
-- Everything below is only reachable from create() (or from close(), for
-- nav). None of it runs while the background task and the dashboard are up and
-- the tool is closed, which is the state the reported heap figure describes.
--
-- Measured on an X18RS: the ten files reachable from here cost ~42 kB of the
-- Lua heap, and lib/memstats.lua another 2.3 kB, entirely on the radio's
-- permanent floor. That is 3 % of the measured total -- small, but it is the
-- cheapest part of the budget to remove and it removes it from every boot
-- that never opens the tool.
--
-- lib/require.lua memoises into package.loaded, so the second and later calls
-- are a table lookup rather than a re-read and re-parse. The one-liners below
-- are therefore cheap enough to be the right form everywhere.
--
-- NOT deferred: lib/bus.lua, lib/settings_store.lua. The bus subscriptions at
-- module level and settingsStore.developerModeEnabled() both run from here at
-- boot, and the whole point of a deferred load is that it does not.
local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local ethosVersion = requireModule("lib/ethos_version.lua")
local requireCapture = package.loaded["rfsuite.lib.require_capture"]
local bus = requireModule("lib/bus.lua")
local settingsStore = requireModule("lib/settings_store.lua")
-- Loaded at its one call site in init(), not here: it is only needed when the tool
-- opens, so the module stays out of the boot closure.
local armedGating = nil

local navigation = nil
local menuContainer = nil
local escProtocolGuard = nil
local servoBusGuard = nil
local memstats = nil

local function ensureNavigation()
  if not navigation then
    navigation = requireModule("app/navigation.lua")
  end
  return navigation
end

local function ensureMenuContainer()
  if not menuContainer then
    menuContainer = requireModule("app/menu_container.lua")
  end
  return menuContainer
end

local function ensureEscProtocolGuard()
  if not escProtocolGuard then
    escProtocolGuard = requireModule("app/esc_protocol_guard.lua")
  end
  return escProtocolGuard
end

local function ensureServoBusGuard()
  if not servoBusGuard then
    servoBusGuard = requireModule("app/servo_bus_guard.lua")
  end
  return servoBusGuard
end

local function ensureMemstats()
  if not memstats then
    memstats = requireModule("lib/memstats.lua")
  end
  return memstats
end

local developerModeEnabled = false
-- The pilot's user level (issue #2898) as an index into settingsStore.USER_LEVELS,
-- read from the same settings.update as the developer mode. Advanced until the
-- settings are read, which is what app/menu_container.lua assumes too.
local userLevelRank = 3

-- Root and submenu tile definitions live in app/menu_data.lua and are loaded
-- on the first create(), not at boot: building them calls lcd.loadMask() for
-- every tile icon and allocates every entry table, ~38 kB of Lua heap a session
-- that never opens the tool should not carry (docs/memory-and-module-lifecycle.md
-- section 10 loads the UI subtree under this the same way).
local ROOT_ENTRIES = nil
local MENUS = nil
local menuData = nil

local function syncDeveloperMode()
  if menuData then
    menuData.developerModeEnabled = developerModeEnabled
  end
end

local function ensureMenus()
  if not MENUS then
    menuData = requireModule("app/menu_data.lua")
    ROOT_ENTRIES = menuData.ROOT_ENTRIES
    MENUS = menuData.MENUS
  end
  syncDeveloperMode()
end

-- The navigation stack itself. Created alongside the first tool open, because
-- that is the first moment anything can push onto it -- create() threads it
-- into menu_container.openRoot(), and close() clears it. Both of those are
-- inside the tool's own lifecycle, so holding a nil here costs one table plus
-- three closures and saves navigation.lua's module code on every boot that
-- never opens the tool.
local nav = nil

local function ensureNav()
  if not nav then
    nav = ensureNavigation().new()
  end
  return nav
end

-- What this open session loaded, so that close() can release it the same way
-- the background task's unload does (lib/require.lua, lib/bus.lua): its own
-- modules in package.loaded, and any lib module or bus subscription nobody
-- else uses. Running this from boot would also capture the task's and the
-- dashboard's own loads, so the capture is only on while the tool is open.
local appKeys = {}
local appSubscriptions = {}

local APP_MODULE_PREFIX = "rfsuite.app."
-- The tool itself belongs to the boot registration. lib/esc_current_limit.lua is
-- kept because its pendingLimit holds a page's read until the session's next
-- session.update carries the MCU ID; unloading it and its subscription on close
-- would lose that figure (#2355).
local KEEP_APP_MODULES = {
  ["rfsuite.app.tool"] = true,
  ["rfsuite.lib.esc_current_limit"] = true,
}

-- field_layout's pool is shared across page visits. It is released on close only
-- from Ethos 26.2.2 on (lib/ethos_version.lua). Released per visit it would
-- create a fresh closure set each time (docs/memory-and-module-lifecycle.md
-- section 8a).
local FIELD_LAYOUT_KEY = "rfsuite.app.field_layout"
local function keepAppModule(key)
  if key == FIELD_LAYOUT_KEY then return not ethosVersion.fieldCacheReleasable() end
  return KEEP_APP_MODULES[key] == true
end

local function captureAppOn()
  -- Both helpers are idempotent for the session's lists, so a retry after an
  -- interrupted activation or close cannot stack a second capture.
  if requireCapture then requireCapture.set(appKeys, true) end
  if bus.capture then bus.capture(appSubscriptions, true) end
end

local function captureAppOff()
  -- Always perform every step, even if activation was interrupted before it
  -- finished: an instruction-limit abort part way through captureAppOn() or
  -- an earlier captureAppOff() must not leave a capture or handler binding
  -- behind for the next close to skip.
  if requireCapture then requireCapture.set(nil, true) end
  if bus.capture then bus.capture(nil, true) end
  -- A handler kept because its module is shared or kept must not keep
  -- pointing at the session's lists: they are reused by the next open. The
  -- same detach clears the context of a handler paused inside it.
  if bus.detachCapture then bus.detachCapture(appSubscriptions, appKeys) end
end

local function releaseAppSubscriptions()
  for i = 1, #appSubscriptions, 3 do
    local owner = appSubscriptions[i + 2]
    if owner == false
        or (not keepAppModule(owner)
          and (not requireCapture or not requireCapture.isShared(owner))) then
      bus.unsubscribe(appSubscriptions[i], appSubscriptions[i + 1])
    end
  end
  for i = #appSubscriptions, 1, -1 do appSubscriptions[i] = nil end
end

local function releaseAppModules()
  -- Every app module, including the pages loaded through loadfile() (which
  -- cache themselves in package.loaded without going through requireModule).
  -- A key the background task or the dashboard asked for too is theirs (lib/require.lua marks it shared),
  -- as in the lib loop below.
  for key in pairs(package.loaded) do
    if type(key) == "string" and key:sub(1, #APP_MODULE_PREFIX) == APP_MODULE_PREFIX
        and not keepAppModule(key) and not (requireCapture and requireCapture.isShared(key)) then
      package.loaded[key] = nil
      if requireCapture then requireCapture.forget(key) end
    end
  end
  -- lib modules this session loaded, unless the task or dashboard asked for
  -- one too (lib/require.lua marks it shared, and everything it loaded). A
  -- shared key keeps its bookkeeping: forgetting it would clear `shared` and
  -- let a later task unload take it away from its other owner.
  for i = 1, #appKeys do
    local key = appKeys[i]
    if not keepAppModule(key) and not (requireCapture and requireCapture.isShared(key)) then
      if package.loaded[key] ~= nil then package.loaded[key] = nil end
      if requireCapture then requireCapture.forget(key) end
    end
  end
  for i = #appKeys, 1, -1 do appKeys[i] = nil end
end

local currentEventHandler = nil
local currentCleanupHandler = nil
local currentPaintHandler = nil
-- Forwards this tool's own registered `wakeup` (called by Ethos on every
-- tick while THIS tool owns the screen) to whichever page is currently
-- open -- see app/pages/pids.lua's use of this for why a page needs it:
-- form.openProgressDialog() only works reliably when called from here, not
-- from a callback nested inside the background task's own wakeup (even
-- though lib/bus.lua's pub/sub technically runs in the same Lua state,
-- Ethos still distinguishes "the active tool's own tick" from "some other
-- subsystem's callback chain" for spawning new UI like a modal dialog).
local currentWakeupHandler = nil

-- Background task publishes "task.status" every 0.5s (tasks/background.lua's
-- TASK_STATUS_INTERVAL) whenever its own wakeup fires -- but Ethos only calls
-- that wakeup on its own schedule, and under heavy CPU load (big pcall'd
-- work elsewhere, LCD paint spikes, etc.) a cycle or two can be skipped. A
-- tight timeout here turned a transient scheduling delay into a false
-- "background task missing" alert while the task was in fact still alive
-- and about to catch up. Give it enough slack (~6 missed heartbeats) to
-- ride out ordinary load spikes without masking a genuinely dead task for
-- long.
local TASK_STATUS_TIMEOUT = 3.0
-- A deliberately generous margin (10s) so a normal, if slightly slow,
-- device boot never trips this alert as a false positive before the
-- background task has had a real chance to publish its first
-- "task.status" -- widened well past its original 0.75s after that
-- exact false positive was caught live.
local TASK_ALERT_GRACE = 10.0
local TASK_ALERT_TITLE = "@i18n(app.msg_background_task_missing_title)@"
local TASK_ALERT_BODY = "@i18n(app.msg_background_task_missing_body)@"
local BTN_OK = "@i18n(app.btn_ok)@"

local appOpenedAt = nil
local taskStatusAt = nil
local sessionConnected = false
-- Armed state, fed by the "session.update" subscription below and read by
-- app/menu_container.lua's tile badging (#2302) through the closure passed
-- to openRoot -- menu_container gets a function, not this value, because
-- it polls the current state on its own wakeup rather than being rebuilt
-- on every session publish.
local sessionArmed = false
local taskAlertPending = false
local taskAlertOpen = false
local taskAlertShown = false

local function isBackgroundTaskRunning()
  return taskStatusAt ~= nil and (os.clock() - taskStatusAt) <= TASK_STATUS_TIMEOUT
end

local function backgroundTaskGraceExpired()
  return appOpenedAt ~= nil and (os.clock() - appOpenedAt) >= TASK_ALERT_GRACE
end

local function requestBackgroundTaskAlert()
  if taskAlertOpen or taskAlertShown then return end
  taskAlertPending = true
end

local function showBackgroundTaskAlert()
  if not taskAlertPending or taskAlertOpen or taskAlertShown then return end
  taskAlertPending = false
  taskAlertOpen = true
  taskAlertShown = true
  form.openDialog({
    title = TASK_ALERT_TITLE,
    message = TASK_ALERT_BODY,
    buttons = {
      {label = BTN_OK, action = function()
        taskAlertOpen = false
        return true
      end},
    },
    wakeup = function() end,
    paint = function() end,
    options = TEXT_LEFT,
  })
end

local taskGuard = {
  isRunning = isBackgroundTaskRunning,
  isConnected = function() return sessionConnected == true end,
  graceExpired = backgroundTaskGraceExpired,
  requestAlert = requestBackgroundTaskAlert,
}

-- The two menu guards are attached to their menus on first tool open, not at
-- module level. escProtocolGuard.new() and servoBusGuard.new() are the only
-- call sites, and the guard objects are only consulted by menu_container while
-- it decides whether an entry is enterable -- which cannot happen before
-- create(). Assigning them here rather than at parse time is what keeps
-- lib/msp_esc_sensor_config.lua and lib/msp_serial_config.lua off the boot
-- floor; see the file header for the measured figure.
local function installMenuGuards()
  ensureMenus()
  MENUS.esc_forward_menu.guard = ensureEscProtocolGuard().new({
    canRequest = function()
      return isBackgroundTaskRunning() and sessionConnected == true
    end,
  })

  -- Gates only the SRXL2 ESC entry; the others carry no escProtocolId.
  MENUS.esc_motors_menu.guard = ensureEscProtocolGuard().new({
    canRequest = function()
      return isBackgroundTaskRunning() and sessionConnected == true
    end,
  })

  MENUS.servos_menu.guard = ensureServoBusGuard().new({
    canRequest = function()
      return isBackgroundTaskRunning() and sessionConnected == true
    end,
  })
end

bus.subscribe("task.status", function(status)
  if status and status.running then
    taskStatusAt = tonumber(status.updatedAt) or os.clock()
    taskAlertPending = false
    taskAlertShown = false
  end
end)

bus.subscribe("session.update", function(session)
  -- An unsupported FC (wrong firmware family, or below this suite's own
  -- MSP API floor -- see lib/msp_api_version.lua) must gate every
  -- connection-only menu/tool the exact same way a dead link does: the
  -- link being up doesn't mean any of the MSP traffic those pages depend
  -- on can be trusted. apiVersionSupported ~= false (not a strict ==
  -- true) so a not-yet-completed handshake doesn't wrongly lock out menus
  -- before the version read has had a chance to answer.
  sessionConnected = session and session.connected == true and session.apiVersionSupported ~= false
  -- Armed state for #2302's menu tile badging. Deliberately a strict
  -- `== true`: tasks/session.lua publishes isArmed as nil until the FC's
  -- armflags sensor has reported at least once, and "not known yet" has to
  -- read as disarmed or every connection-gated menu would badge itself
  -- during the seconds before the first telemetry frame lands.
  sessionArmed = session ~= nil and session.isArmed == true
end)

-- The two settings the menu reads. A level saved while the tool is open
-- reaches app/menu_container.lua here, and the next screen it builds -- the one
-- Back returns to -- shows it. menu_container is only told once it is loaded:
-- loading it here would put it on the boot floor (see the file header).
local function updateMenuSettings(settings)
  settings = settings or settingsStore.load()
  developerModeEnabled = settingsStore.developerModeEnabled(settings)
  syncDeveloperMode()
  local previousRank = userLevelRank
  userLevelRank = settingsStore.userLevelRank(settings)
  if menuContainer then menuContainer.setUserLevel(userLevelRank) end
  -- A submenu's arm lock follows the tiles the level shows (app/armed_gating.lua),
  -- so a level saved while the tool is open resolves the locks again. Before the
  -- first open nothing is resolved yet; create() does it with the level read here.
  if armedGating and ROOT_ENTRIES and userLevelRank ~= previousRank then
    armedGating.resolve(ROOT_ENTRIES, MENUS, userLevelRank)
  end
  return settings
end

bus.subscribe("settings.update", updateMenuSettings)

local function setEventHandler(handler)
  currentEventHandler = handler
end

local function setWakeupHandler(handler)
  currentWakeupHandler = handler
end

local function setPaintHandler(handler)
  currentPaintHandler = handler
end

-- Returns the handler it replaces. A page that opens a sub-page on the same options takes the
-- slot over, and the sub-page's runtime keeps the handler it replaces, to give it back on
-- dispose (#3030).
local function setCleanupHandler(handler)
  local previous = currentCleanupHandler
  currentCleanupHandler = handler
  return previous
end

-- A toolbar jump that create() has set up but not yet opened (see openPendingJump).
local pendingJump = nil

local function createSession()
  ensureMenus()
  appOpenedAt = os.clock()
  taskAlertPending = false
  taskAlertOpen = false
  taskAlertShown = false
  local settings = updateMenuSettings()
  -- Reuse this read: a second full load during the cold menu build can exceed
  -- Ethos's create() instruction budget before any tiles have been created.
  ensureMemstats().setSettings(settings)
  -- Guards first: menu_container consults them while building the first
  -- screen, so they have to be in place before openRoot() runs.
  installMenuGuards()
  -- Then the armed gating, and the order is not interchangeable: resolve()
  -- reads the guard assignments out of MENUS, so it has to run after
  -- installMenuGuards() has put them there, and before openRoot() builds the
  -- tiles from what it resolved.
  armedGating = armedGating or requireModule("app/armed_gating.lua")
  armedGating.resolve(ROOT_ENTRIES, MENUS, userLevelRank)
  -- ensureNav() rather than the `nav` local, because master made the
  -- navigation module lazy in #2421. The ninth argument is this pull
  -- request's armedState getter; menu_container.openRoot takes it
  -- (menu_container.lua:521).
  -- A jump from the dashboard toolbar opens its target directly, with no root
  -- frame: Back from it leaves the tool and returns to the dashboard. Opening
  -- the root first would build it inside create()'s instruction budget.
  local jumpTarget = requireModule("lib/tool_target.lua").take()
  -- The level before the first screen is built; updateMenuSettings() above ran
  -- before menu_container was loaded on a first open.
  ensureMenuContainer().setUserLevel(userLevelRank)
  if jumpTarget then
    -- The page is built in the first wakeup, not here: create() has its own
    -- instruction budget, and the cold menu setup above already takes most of
    -- it (#2999). A wakeup is a callback of its own.
    pendingJump = jumpTarget
  else
    ensureMenuContainer().openRoot(ensureNav(), ROOT_ENTRIES, setEventHandler, setWakeupHandler, setPaintHandler, setCleanupHandler, MENUS, taskGuard, function() return sessionArmed end)
  end
  return {}
end

-- Opens the pending toolbar jump (see createSession). If the jump fails part way,
-- the root opens instead, so the tool never stays on an empty screen.
local function openPendingJump()
  local jump = pendingJump
  pendingJump = nil
  local menuContainerModule = ensureMenuContainer()
  local opened = pcall(menuContainerModule.openTarget, ensureNav(), MENUS, ROOT_ENTRIES, jump, setEventHandler, setWakeupHandler, setPaintHandler, setCleanupHandler, taskGuard, function() return sessionArmed end)
  if not opened then
    -- The page the failed jump opened may have installed a cleanup (its session
    -- subscriptions). The root would drop it without running it, so run it first.
    -- Its own error is reported and does not stop the root from opening.
    local cleanup = currentCleanupHandler
    currentCleanupHandler = nil
    if cleanup then
      local cleanupOk, cleanupErr = pcall(cleanup)
      if not cleanupOk then print("tool: cleanup of a failed jump: " .. tostring(cleanupErr)) end
    end
    -- The failed jump may have pushed its frame: the root starts a clean stack.
    ensureNav().clear()
    menuContainerModule.openRoot(ensureNav(), ROOT_ENTRIES, setEventHandler, setWakeupHandler, setPaintHandler, setCleanupHandler, MENUS, taskGuard, function() return sessionArmed end)
  end
end

local function wakeup(state)
  if pendingJump then
    -- The first wakeup after create() opens the page and does nothing else, so
    -- this callback spends its budget on the page alone.
    openPendingJump()
    showBackgroundTaskAlert()
    return
  end
  if currentWakeupHandler then
    currentWakeupHandler()
  end
  showBackgroundTaskAlert()
end

local function paint(state)
  if currentPaintHandler then
    currentPaintHandler()
  end
end

-- Forwards the physical Back/Close key to whatever screen is currently
-- open (see app/menu_container.lua's setEventHandler calls). Every screen
-- installs one, the root menu included, so this normally has a handler to
-- forward to; with none installed it still returns false rather than
-- guessing, which hands the key to Ethos.
local function event(state, category, value, x, y)
  if currentEventHandler then
    return currentEventHandler(category, value) == true
  end
  return false
end

-- Prints before/after cleanup so the "after" figure reflects a real
-- collectgarbage("collect") -- matching rotorflight-lua-ethos-suite's own
-- app.close() (which also forces a full collect right before exiting) --
-- rather than whatever incremental garbage happened to still be pending.
-- The same full collect also reclaims the app's own modules and the lib
-- modules this session loaded (releaseAppModules above): the next create()
-- loads them again, instead of the whole UI subtree staying on the radio's
-- floor until the script is reloaded.
-- Do not call form.clear() here: on real Ethos the tool close callback can
-- run after form mutation has already been forbidden, and Ethos owns final
-- form teardown during app exit.
local function close(state)
  -- Both of these can legitimately be absent. Ethos calls close() on the tool
  -- handle it was given, and a pilot who never opened the tool has no nav
  -- stack and no memory log to print -- calling them unconditionally here
  -- would either raise on nil or, worse, load the very modules this change
  -- exists to keep off the boot floor.
  local memstatsPrint = memstats and memstats.print
  if memstatsPrint then
    -- Diagnostic output must not abort teardown if it raises.
    pcall(memstatsPrint, "app.close (start)")
  end
  local cleanupError = nil
  local cleanupErrorFromPublish = false
  if currentCleanupHandler then
    local cleanup = currentCleanupHandler
    currentCleanupHandler = nil
    local cleanupOk, cleanupErr = pcall(cleanup)
    if not cleanupOk then cleanupError = cleanupErr end
  end
  pendingJump = nil
  if nav then
    nav.clear()
  end
  setEventHandler(nil)
  setWakeupHandler(nil)
  setPaintHandler(nil)
  -- Off before telling the dashboard, so anything its handlers load belongs to
  -- the dashboard, not this closing session.
  captureAppOff()
  -- Keep going even if the stopped-state publish raises: the release below
  -- must still run, and the first error is re-raised after teardown.
  local publishOk, publishErr = pcall(bus.publish, "app.state", {running = false})
  if not publishOk and cleanupError == nil then
    cleanupError = publishErr
    cleanupErrorFromPublish = true
  end
  -- Subscriptions made while open (a page's, the guards', memstats') end with
  -- the open tool; a shared module's own subscription stays, as in the task.
  releaseAppSubscriptions()
  -- Drop the tool's own references first: package.loaded alone would leave the
  -- modules reachable from these locals.
  navigation = nil
  menuContainer = nil
  escProtocolGuard = nil
  servoBusGuard = nil
  memstats = nil
  armedGating = nil
  nav = nil
  ROOT_ENTRIES = nil
  MENUS = nil
  menuData = nil
  releaseAppModules()
  if not publishOk then
    -- One retry after teardown: a publish aborted before dispatch would
    -- otherwise leave the dashboard and session task with appRunning true.
    -- Keep the first publish error if this also fails.
    if pcall(bus.publish, "app.state", {running = false}) and cleanupErrorFromPublish then
      cleanupError = nil
    end
  end
  collectgarbage("collect")
  if memstatsPrint then
    pcall(memstatsPrint, "app.close (end)")
  end
  if cleanupError ~= nil then error(cleanupError, 0) end
end

-- Protected as one step: an instruction-limit abort during captureAppOn()
-- (or between it and createSession()) must enter the recovery branch rather
-- than leave the capture active with no close() callback.
local function runCreate()
  -- Before the tool loads: background-screen widgets (widgets/dashboard.lua) free
  -- what they hold, so the tool does not load on top of it (#2973). Published before
  -- the capture is on, so nothing a widget does here is attributed to the tool
  -- (docs/memory-and-module-lifecycle.md, 13.2). A failed publish is ignored: the
  -- release is a saving, not a condition for opening the tool.
  -- A toolbar jump has freed the dashboard already, on the tap (widgets/dashboard.lua
  -- launchSystemTool): that work does not fit this create()'s instruction budget (#2999).
  -- The module is loaded by the widget that set the flag, so the lookup is enough.
  local jumpTargets = package.loaded["rfsuite.lib.tool_target"]
  local alreadyFreed = jumpTargets ~= nil and jumpTargets.takeFreed() == true
  if not alreadyFreed then
    pcall(bus.publish, "tool.opening", {})
  end
  captureAppOn()
  local ok, result = pcall(createSession)
  if not ok then return false, result end
  -- Lets background-screen widgets (widgets/dashboard.lua) skip their own
  -- wakeup work while this full-screen tool owns the display -- matches
  -- master's rfsuite.tasks.appRunning gate (dashboard.lua's wakeup()).
  -- A failed publish (e.g. instruction budget) must take the same cleanup path
  -- as a failed createSession, including publishing running=false in close().
  local publishOk, publishErr = pcall(bus.publish, "app.state", {running = true})
  if not publishOk then return false, publishErr end
  return true, result
end

local function create()
  local runOk, created, result = pcall(runCreate)
  if runOk and created then return result end
  local failure = runOk and result or created
  -- A create() that raises (Ethos's instruction budget on a cold open) does
  -- not reliably get a close() callback. Turn the capture off before anything
  -- else so the dead session cannot claim later task/dashboard work, then
  -- clean up whatever the partial session built.
  pcall(captureAppOff)
  pcall(close)
  error(failure, 0)
end

local tool = {
  name = "Rotorflight",
  icon = lcd.loadMask("app/gfx/icon.png"),
  create = create,
  wakeup = wakeup,
  paint = paint,
  event = event,
  close = close,
}

local function init()
  return system.registerSystemTool(tool)
end

return {init = init}
