-- Rotorflight background task.
--
-- Registered eagerly: a background task must be running from
-- the moment the script loads, so there is nothing to gain by deferring it
-- -- deferring a required-at-boot subsystem just delays work that has to
-- happen anyway.
--
-- This subsystem owns the message bus lifecycle, the MSP transport/queue
-- lifecycle (tasks/msp/*), and connection/battery tracking (tasks/session.lua).
-- All of that is kept private: the system tool and dashboard widget may
-- only interact with MSP by publishing a message to the "msp.request"
-- topic on lib/bus.lua (see tasks/msp/queue.lua for the message shape and
-- lib/msp_pid_tuning.lua for an example of building one), and may only
-- learn about connection/battery state via the "session.update" topic (see
-- tasks/session.lua). This module never reads or writes anything
-- belonging to the system tool or the dashboard widget.
--
-- Loaded on the task's first wakeup, not when main.lua runs. Ethos calls a
-- task's init and wakeup only on a model that has it turned on in its Lua page,
-- and every Lua script on the radio shares one heap: loaded at boot, the modules
-- below held about 400 KB on every model, Wingflight and Gripora models
-- included, and with other scripts installed a radio ran out ("Lua has used too
-- much RAM, it has been Killed"). bus and settings_store stay at boot: the tool
-- and the dashboard load them anyway.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local armingDisabled = requireModule("lib/msp_arming_disabled.lua")
-- Set by loadSteps below, on the first wakeup (flight: by startTask()).
local mspCommon, mspTransportSelect, Scheduler, telemetrySensors, mspQueue, session,
      statusToasts, scheduler, flight,
      taskWatchdog, watchdog
-- The same 3 s the tool waits for a heartbeat (app/tool.lua's
-- TASK_STATUS_TIMEOUT): the pipeline is rebuilt at the moment the task would
-- otherwise start being reported as missing.
local WATCHDOG_STALL_SECONDS = 3

local TASK_STATUS_INTERVAL = 0.5
local MEMORY_LOG_INTERVAL = 5
-- Cheap: a couple of model.getModule()/:enable() field reads, no loadfile
-- -- see checkTransportChange() below for why this can be polled instead
-- of driven off a specific model/module-change event.
local TRANSPORT_RECHECK_INTERVAL = 2

local protocol -- "sport"|"crsf", set at init and kept current by
                -- checkTransportChange() below; see tasks/msp/transport_select.lua
local moduleNumber -- RF module bay (0 = internal, 1 = external) the current "sport"
                    -- transport is bound to; kept alongside protocol since two
                    -- module bays can both report "sport" (see transport_select.lua)
local transport -- kept current alongside protocol; passed through so session.lua can drive
                 -- protocol-specific sensor work (e.g. tasks/elrs_sensors.lua's
                 -- custom-telemetry frame pop) without a second loadfile of it
local simSensors -- tasks/sim_sensors.lua, loadfile'd (see taskInit below) only when
                  -- system.getVersion().simulation == true -- stays nil, and the
                  -- module itself is never parsed/loaded, on real hardware
local lastTaskStatusAt = nil
local lastMemoryLogAt = nil
local memoryLogsEnabled = false
-- Loaded at the call site, not here: see the note in lib/stack_probe.lua for
-- why it is not folded into lib/memstats.lua. One of the five places in this
-- suite that defer a module to where it is used.
local stackProbe

-- The heartbeat, every 0.5 s: one table, refreshed in place. Its subscribers
-- copy its fields or read updatedAt, and a stopped task stops refreshing it.
-- An unload publishes a table of its own, so this one only ever says running.
local taskStatus = {running = true, protocol = nil, updatedAt = 0, revivals = 0}

local function publishTaskStatus(now)
  lastTaskStatusAt = now or os.clock()
  taskStatus.protocol = protocol
  taskStatus.updatedAt = lastTaskStatusAt
  taskStatus.revivals = watchdog.revivals
  bus.publish("task.status", taskStatus)
end

local function logMemoryUsage(now)
  if not memoryLogsEnabled then return end
  if lastMemoryLogAt and (now - lastMemoryLogAt) < MEMORY_LOG_INTERVAL then return end

  lastMemoryLogAt = now

  local mem = system.getMemoryUsage and system.getMemoryUsage() or {}
  -- Fed the RAW field, deliberately, not `or 0`: the minimum has to be able to
  -- say "never reported" separately from "reported zero". See
  -- lib/stack_probe.lua.
  stackProbe = stackProbe or requireModule("lib/stack_probe.lua")
  stackProbe.note(mem.mainStackAvailable)

  print(string.format(
    "[bgtask mem] lua=%.1fKB ramAvail=%.1fKB luaRamAvail=%.1fKB bmpRamAvail=%.1fKB stackAvail=%.1fKB %s",
    collectgarbage("count"),
    (mem.ramAvailable or 0) / 1024,
    (mem.luaRamAvailable or 0) / 1024,
    (mem.luaBitmapsRamAvailable or 0) / 1024,
    (mem.mainStackAvailable or 0) / 1024,
    stackProbe.formatStackFields(bus.maxPublishDepth and bus.maxPublishDepth() or 0) ..
      " " .. stackProbe.formatPaintFields()
  ))
end

-- Optional subtasks (#2976): modules that many pilots never need, loaded only once the settings
-- (for the Tune Advisor capture a flight, for the voice announcements a connection) ask for them. The update only notes what a module needs
-- (`pending`); runWakeup() loads it with loadOptional(), one a tick, after the beat and only when
-- the tick has room, for two reasons. The update often comes from a page's Save, which is already
-- close to its instruction limit. And what the task loads while its capture is on is what
-- unloadTask() lets go of again, with the module's subscriptions. The rules, kept in one place for
-- every such subtask (the first two: for the ones that the settings ask for):
--   * a request holds only the values the module reads, never the snapshot itself, so a load
--     that has to wait keeps no settings table alive (bin/settings_retention);
--   * every settings.update replaces the request, and drops it when the settings no longer ask;
--   * a failed load keeps the request and is tried again after RETRY_SECONDS, so that it neither
--     costs every tick nor takes the room of the ones behind it;
--   * the latest request is handed over, read after the load;
--   * unloadTask() drops the requests and the modules.
-- Once loaded, a module follows its topic itself and stays loaded until the task unloads.
-- `handover(module, entry)`, when the entry has one, gives the loaded module its request; `run` is
-- its job, every `interval` seconds.
-- The hand-over of a loaded module, for the entries with `handover` (see OPTIONAL): the entry's
-- request is given to the module, and its job is added after this, in attachModule().
-- The request of the settings-only modules: the telemetry sensors, then the latest settings.
-- `idle` is what the module is given when its request was taken back while it loaded.
local function handOverRequest(module, entry)
  module.setTelemetrySensors(telemetrySensors)
  module.setSettings(entry.pending or entry.idle)
end
-- The voice announcements: the settings they read, then the first values since the connect, and
-- whether a save came while they waited.
local function handOverVoice(module, entry)
  module.setSettings(entry.settings)
  module.start(entry.pending, entry.tuneSaved)
end

-- Telemetry logging, the CSV log of each flight in LOGS:/rfsuite/telemetry: on by default.
-- `idle` is what the module is given when its request was taken back while it loaded (the pilot
-- saved the switch off): the settings that keep it off. A module given nil would take its own
-- default, which for logging is on.
local optionalLogging = {path = "tasks/logging.lua", job = "logging", interval = 0.25,
  idle = {general = {telemetry_logging = false}}, handover = handOverRequest}
-- Switch announcements: about 7 kB of Lua heap, and most pilots configure none.
local optionalSwitches = {path = "tasks/audio_switches.lua", job = "audio_switches", interval = 0.25,
  idle = {switches = {}}, handover = handOverRequest}
-- The Tune Advisor capture: about 47 kB with its codec, and nothing to do before the first disarm
-- after a flight on firmware that has the Tune Advisor. That flight is its request, see
-- noteFlight(). Its job is timed: "session.update" alone may not come again in time.
local optionalTuneHistory = {path = "tasks/tune_history.lua", job = "tune_history", interval = 0.5}
-- The voice announcements: about 65 kB, and nothing to say before the first connection. Its request
-- is the first known value that each session field had since the connect, see noteConnection(); `settings`
-- is what it reads of the settings, kept here until it is loaded; `tuneSaved` is set by
-- noteTuneSaved() when a save came while it waited.
local optionalVoice = {path = "tasks/audio_events.lua", job = "audio_events", interval = 0.25,
  handover = handOverVoice}
-- The order in which waiting modules load, one a tick.
local OPTIONAL = {optionalVoice, optionalLogging, optionalSwitches, optionalTuneHistory}

local function onSettingsUpdate(snapshot)
  memoryLogsEnabled = settingsStore.memoryLogsEnabled(snapshot)
  if not optionalLogging.module then
    optionalLogging.pending = settingsStore.loggingEnabled(snapshot) and {general = {telemetry_logging = true,
      log_sample_interval = settingsStore.loggingSampleInterval(snapshot)}} or nil
  end
  if not optionalSwitches.module then
    optionalSwitches.pending = settingsStore.audioSwitchesConfigured(snapshot)
      and {switches = settingsStore.audioSwitches(snapshot)} or nil
  end
  if not optionalVoice.module then
    optionalVoice.settings = {events = settingsStore.audioEvents(snapshot), timer = settingsStore.audioTimer(snapshot)}
  end
end

local AUDIO_SESSION_KEYS = requireModule("lib/audio_session_keys.lua")
local function noteConnection(snapshot)
  if optionalVoice.module then return end
  if snapshot.connected ~= true then
    -- A save from before goes too: on the next connection it would speak of another flight.
    optionalVoice.pending, optionalVoice.tuneSaved = nil, nil
    return
  end
  -- Only the fields the module reads: the request holds no other part of the snapshot.
  local first = optionalVoice.pending or {}
  for i = 1, #AUDIO_SESSION_KEYS do
    local key = AUDIO_SESSION_KEYS[i]
    if first[key] == nil then first[key] = snapshot[key] end
  end
  optionalVoice.pending = first
end

-- "tune_history.saved" is not retained on the bus, so a save that comes while the voice
-- announcements wait would be lost: it is noted here for their start. Once they are loaded, they
-- hear the saves themselves.
local function noteTuneSaved()
  if not optionalVoice.module then optionalVoice.tuneSaved = true end
end

-- Until the capture has taken over, this task keeps lib/tune_flight.lua up to date in its place, and a
-- flight that waits there is its request. An unknown firmware version keeps the request (a radio
-- started with the model already armed reads it after the disarm): the capture waits for it.
local function publishFlight()
  -- One failed load is no reason to tell the page: the next try is still in time.
  local failed = (optionalTuneHistory.failures or 0) > 1
  flight.publish(not flight.pending and "idle" or failed and "failed" or "reading", flight.mcuId)
end
local function noteFlight(snapshot)
  if flight.taken then return end
  flight.note(snapshot)
  if flight.support == false then flight.pending = false end
  optionalTuneHistory.pending = flight.pending or nil
  publishFlight()
end

-- The active model's receiver protocol (S.Port <-> CRSF/ELRS) can change
-- without a model switch, when the pilot enables another RF module, and Ethos
-- calls this task's `init` only at boot and on a model switch.
--
-- Detect-and-hold: only ACTS when detect()'s answer actually differs from
-- the held `protocol` -- but still polls detect() itself every tick this
-- runs (via TRANSPORT_RECHECK_INTERVAL), rather than gating that polling
-- behind a separate model.path()/module-enable comparison. That gate was
-- tried and reverted: detect() can legitimately return a *transient*
-- "sport" fallback (external module enabled but its CRSF telemetry source
-- not populated yet -- see tasks/msp/transport_select.lua) while
-- model.path()/module-enable state itself never changes again, which would
-- leave protocol wrongly stuck for the rest of the session with a gate in
-- front of the retry. detect() itself now reads stable model-config values
-- (which RF module bay is *enabled*), not a telemetry source's mere
-- presence, so polling it plainly can't cause the flapping the RSSI-
-- presence version could.
local function checkTransportChange()
  local detected, detectedModule = mspTransportSelect.detect()
  if detected == protocol and detectedModule == moduleNumber then return end

  -- Drop whatever the old transport had in flight before swapping -- a
  -- half-sent MSPv2 chunk (or its expected reply) means nothing to the new
  -- transport. Queue:clear() drains it through the *old* transport (still
  -- set on mspCommon at this point) before setTransport() below replaces it.
  -- The arming lib learns the new link first: the callbacks that run in this clear
  -- (a save's failure path) then see that a release is not for this link, and keep
  -- it owed instead of queuing it for the replacement transport (#2949).
  armingDisabled.setLink(detected, detectedModule)
  mspQueue:clear()
  protocol = detected
  moduleNumber = detectedModule
  transport = mspTransportSelect.load(protocol, moduleNumber)
  mspCommon.setTransport(transport)
  if telemetrySensors then telemetrySensors.reset() end
  print("[bgtask] transport changed: " .. tostring(protocol) .. " (module " .. tostring(moduleNumber) .. ")")
end

-- Printing an error must not be able to raise: an error object with a
-- __tostring metamethod that raises would turn a report into a second failure.
local function errorText(err)
  local ok, text = pcall(tostring, err)
  if ok and type(text) == "string" then return text end
  return "<error of type " .. type(err) .. ">"
end

-- The one registration path, shared by taskInit and by the revival below.
-- The subtasks' callbacks, made once: registerSubtasks() runs again on every
-- model switch and watchdog revival. Each reads the module as it is then.
local function runSession() session.wakeup(mspQueue, protocol, transport, simSensors, moduleNumber) end
-- An optional job can run before its module is assigned, when the load was cut off behind the job's add.
local function runLogging() if optionalLogging.module then optionalLogging.module.wakeup(protocol) end end
local function runTuneHistory() if optionalTuneHistory.module then optionalTuneHistory.module.wakeup() end end
local function runAudioEvents() if optionalVoice.module then optionalVoice.module.wakeup() end end
local function runAudioSwitches() if optionalSwitches.module then optionalSwitches.module.wakeup(protocol) end end
optionalLogging.run, optionalSwitches.run, optionalTuneHistory.run = runLogging, runAudioSwitches, runTuneHistory
optionalVoice.run = runAudioEvents
local function runStatusToasts()
  if statusToasts then statusToasts.wakeup() end
end
local function runSimSensors() simSensors.wakeup() end

-- Background bytecode pass (#2977): one source per step, and only while the model is known to be
-- disarmed. The session tells us through session.update.
local luacPass = nil
-- Facts that last until the radio restarts. They sit at the top of this chunk, which an unload does
-- not run again: unloadTask throws the task's state away, and a reloaded task must still know them
-- (CodeRabbit, #2987). There is no shared suite table (main.lua) to keep them in.
local BOOT_FACTS = {seenArmed = false, restartNeeded = false}
local function bootFacts()
  return BOOT_FACTS
end
local luacState = {isArmed = nil, connected = false, seenArmed = BOOT_FACTS.seenArmed}
local function luacIdle()
  return requireModule("lib/luac_pass.lua").idle(luacState)
end
local function onSessionUpdate(snapshot)
  if type(snapshot) ~= "table" then return end
  noteConnection(snapshot)
  noteFlight(snapshot)
  luacState.isArmed = snapshot.isArmed
  luacState.connected = snapshot.connected == true
  if snapshot.isArmed == true or snapshot.armedUnconfirmed == true then
    luacState.seenArmed = true
    bootFacts().seenArmed = true
  end
end
-- The pass reports to the dashboard over "luac.progress": after every compile, and every five
-- seconds while a restart is still needed, so a dashboard opened later gets the notice too.
local luacLastPublish = -math.huge
local function publishLuacProgress(state)
  luacLastPublish = os.clock()
  bus.publish("luac.progress", state)
end
local function luacProgress(result)
  local processed, total = luacPass.progress()
  -- A pass of this boot that compiled, or the sources loaded at boot: the notice holds until the
  -- radio restarts, also when this task was unloaded and a new pass finds the bytecode in place.
  if luacPass.restartNeeded() then bootFacts().restartNeeded = true end
  local state = {
    running = result == "compiled",
    processed = processed,
    total = total,
    restartNeeded = bootFacts().restartNeeded,
  }
  state.notice = requireModule("lib/luac_pass.lua").notice(state)
  return state
end
-- Set while the last published state was "compiling": the pass then has to say when it pauses, or
-- the dashboard keeps the progress banner through the pause (CodeRabbit, #2987).
local luacShowingProgress = false
-- The source list is walked one directory per tick, so no callback exceeds the instruction limit.
local luacListing = nil
-- The last state of a pass that has nothing left to do: it is done, or its source list could not be
-- read, and then it never starts. Only this is needed from then on, for the restart notice. The pass
-- with the paths of every source and the two modules are let go of: about 50 kB on the PC.
local luacFinal = nil
local LUAC_MODULE_KEYS = {"rfsuite.lib.luac_precompile", "rfsuite.lib.luac_pass"}
-- Lets go of the modules this task loaded. A module another owner requires too stays: requireModule
-- marks it shared, and clearing it would give that owner a second live copy later (#3073).
local function releaseModules(keys, capture)
  for i = 1, #keys do
    local key = keys[i]
    if not (capture and capture.isShared(key)) then
      package.loaded[key] = nil
      if capture then capture.forget(key) end
    end
  end
end
local function releaseLuacPass()
  releaseModules(LUAC_MODULE_KEYS, package.loaded["rfsuite.lib.require_capture"])
  luacListing = nil
  luacPass = nil -- last: where Ethos' instruction limit ends this, the next wakeup does it again
end
local function runLuacPass()
  if luacFinal then
    if luacPass then releaseLuacPass() end
    if luacFinal.restartNeeded and os.clock() - luacLastPublish >= 5 then publishLuacProgress(luacFinal) end
    return
  end
  if luacPass == nil then
    -- The listing reads the suite folder, so it waits for the same idle state as the pass.
    if not luacIdle() then return end
    local precompile = requireModule("lib/luac_precompile.lua")
    if luacListing == nil then luacListing = precompile.newListing() end
    if not luacListing.step() then return end
    luacPass = precompile.new(luacIdle, luacListing)
  end
  local result = nil
  if not luacPass.isDone() then result = luacPass.step() end
  local settled = result ~= nil and result ~= "compiled" and result ~= "done" and luacShowingProgress
  if result == "compiled" then luacShowingProgress = true end
  if settled or result == "done" then luacShowingProgress = false end
  local publishNow = result == "compiled" or result == "done" or settled
    or (bootFacts().restartNeeded and os.clock() - luacLastPublish >= 5)
  local finished = luacPass.isDone() or result == "deferred"
  -- One state per tick: the same table is published and kept for the restart notice (#3073).
  local state = nil
  if publishNow or finished then state = luacProgress(result) end
  if publishNow then publishLuacProgress(state) end
  if finished then
    luacFinal = state
    releaseLuacPass()
  end
end

local function addOptional(entry)
  if entry.module then scheduler:add(entry.job, entry.interval, entry.run) end
end

local function registerSubtasks()
  scheduler:clear()
  scheduler:add("transport_recheck", TRANSPORT_RECHECK_INTERVAL, checkTransportChange)
  scheduler:add("session", 0.05, runSession)
  addOptional(optionalLogging)
  addOptional(optionalTuneHistory)
  addOptional(optionalVoice)
  addOptional(optionalSwitches)
  if statusToasts then scheduler:add("status_toasts", 0.25, runStatusToasts) end
  scheduler:add("luac_pass", 0.25, runLuacPass)
  -- Only ever loadfile'd in taskInit, behind its own simulation check -- see
  -- tasks/sim_sensors.lua's own header for why it costs nothing otherwise.
  if simSensors then
    scheduler:add("sim_sensors", simSensors.interval, runSimSensors)
  end
end

-- The tick stopped completing while the task is still being called (issue
-- #2363): the transport is kept, queue and scheduler are rebuilt on top of it.
-- No bus.subscribe here -- those belong to the task's lifetime, not to the
-- pipeline, and re-subscribing would make every revival a duplicate handler.
local function revivePipeline(now)
  watchdog:noteRevival()
  -- The replacement goes in FIRST: a cleared message's errorHandler may publish
  -- a new MSP request synchronously, and that request belongs to the queue that
  -- is still around afterwards -- otherwise it lands in the old one and is
  -- dropped with it, unanswered and without an error.
  local oldQueue = mspQueue
  mspQueue = requireModule("tasks/msp/queue.lua").new(mspCommon)
  scheduler = Scheduler.new()
  registerSubtasks()
  -- Whoever is waiting has to be told: a page whose reply is dropped would
  -- otherwise wait for it forever.
  local cleared, clearErr = pcall(oldQueue.clear, oldQueue)
  if not cleared then
    print("[bgtask] old queue clear failed: " .. errorText(clearErr))
  end
  watchdog:beat()
  publishTaskStatus(now)
  print("[bgtask] pipeline rebuilt after a stalled tick (revival " ..
    watchdog.revivals .. ")")
end

-- Ethos calls `init` again on every model switch, in the same Lua state: the
-- modules, their bus subscriptions and the settings are all still there. Doing
-- the first-time setup again would add a second handler for each subscription
-- and spend most of a callback's instruction limit, so only what belongs to the
-- model that was left is dropped here.
local function resumeAfterModelSwitch()
  -- Through the old transport, as in checkTransportChange(). The new link is known
  -- before the clear, for the same reason (#2949).
  local newTransport, newProtocol, newModule = mspTransportSelect.select()
  armingDisabled.setLink(newProtocol, newModule)
  mspQueue:clear()
  transport, protocol, moduleNumber = newTransport, newProtocol, newModule
  mspCommon.setTransport(transport)
  telemetrySensors.reset()
  session.onModelSwitch()
  -- Makes it look its switch sources up again. Nothing is read here: settings.ini is the radio's,
  -- not the model's, settings.update keeps the module's switches current, and a read while the
  -- store holds no copy (after a Save) would parse the whole file in this callback.
  if optionalSwitches.module then optionalSwitches.module.reset() end
  lastMemoryLogAt = nil
  -- A fresh window rather than a minimum from the previous model. Guarded: if
  -- no line was ever logged, the probe was never loaded.
  if stackProbe then stackProbe.reset() end
  -- A tick cut off by the switch is not a stall.
  watchdog:beat()
  registerSubtasks()
  publishTaskStatus()
end

local started = false -- the one-time part of taskInit() has run
local ready = false   -- finishInit() has run

-- Published before the queue exists: held here, then queued by finishInit().
local pendingMspRequests = {}

local function onMspRequest(message)
  if not ready then
    if message and message.clearQueue then
      for i = #pendingMspRequests, 1, -1 do pendingMspRequests[i] = nil end
      if not message.command then return end
    end
    pendingMspRequests[#pendingMspRequests + 1] = message
    return
  end
  if message and message.clearQueue then
    mspQueue:clear()
    if not message.command then return end
  end
  if message and message.sessionBatteryProfile ~= nil and type(session.setBatteryProfile) == "function" then
    local originalProcessReply = message.processReply
    local selectedProfile = message.sessionBatteryProfile
    message.processReply = function(msg, buf)
      session.setBatteryProfile(selectedProfile)
      if originalProcessReply then originalProcessReply(msg, buf) end
    end
  end
  mspQueue:add(message)
end

-- One module a step; taskWakeup() runs as many a call as the instruction
-- limit leaves room for. mspQueue is constructed with mspCommon explicitly, and
-- handed to session.lua the same way -- see the comment atop
-- tasks/msp/queue.lua for why nothing here may loadfile() its own second copy
-- of either.
local loadSteps = {
  function() mspCommon = requireModule("tasks/msp/common.lua") end,
  function() mspTransportSelect = requireModule("tasks/msp/transport_select.lua") end,
  function()
    Scheduler = requireModule("tasks/scheduler.lua")
    scheduler = Scheduler.new()
  end,
  function()
    taskWatchdog = requireModule("lib/task_watchdog.lua")
    watchdog = taskWatchdog.new(WATCHDOG_STALL_SECONDS)
  end,
  function() telemetrySensors = requireModule("lib/telemetry_sensors.lua") end,
  function() mspQueue = requireModule("tasks/msp/queue.lua").new(mspCommon) end,
  function() session = requireModule("tasks/session.lua") end,
  -- FC alerts as system toasts, Ethos 26.2+ only: without system.toast the task has nothing
  -- to do, so its file is not loaded there (#2976). The test is lib/status_alert.lua's
  -- toastAvailable(), written out so that the check loads nothing either: that module is
  -- larger than the task, and the dashboard loads it itself when it draws the banner.
  function()
    if type(system) == "table" and type(system.toast) == "function" then
      statusToasts = requireModule("tasks/status_toasts.lua")
    end
  end,
}
local loadStepIndex = 1

-- Optional (Ethos 26.1.3+): without it every step runs in the first call.
local getInstructionsUsage = system and system.getInstructionsUsage
-- Percent of the call's instruction limit after which no further step starts.
local LOAD_INSTRUCTION_LIMIT = 50

-- After a failed load, before the next try. Under the capture's wait behind a disarm: one failure
-- seldom delays the read.
local RETRY_SECONDS = 4

-- The hand-over of a loaded module, then its job. Read here, after the load: the request is the
-- latest one, so a save made while the load ran is not lost.
local function attachModule(entry, module)
  if entry.handover then entry.handover(module, entry) end
  scheduler:add(entry.job, entry.interval, entry.run)
end

-- Loads the first optional subtask that is asked for and due, if the tick has room (see `OPTIONAL`).
local function loadOptional()
  for i = 1, #OPTIONAL do
    local entry = OPTIONAL[i]
    if entry.pending and not entry.module and os.clock() >= (entry.retryAt or 0) then
      if getInstructionsUsage and getInstructionsUsage() >= LOAD_INSTRUCTION_LIMIT then return end
      -- Noted before the load, and the module only once its job is there: at the instruction limit
      -- Ethos ends this callback wherever it is, and a later tick then starts over.
      entry.retryAt = os.clock() + RETRY_SECONDS
      local loadedOk, result = pcall(requireModule, entry.path)
      local attached, err = false, result
      if loadedOk then
        -- The hand-over and the job are one try: an error in either is a failed load, reported
        -- once and tried again after RETRY_SECONDS. It does not end the tick on every try.
        attached, err = pcall(attachModule, entry, result)
      end
      if attached then
        entry.module = result
        entry.pending, entry.retryAt, entry.failures, entry.settings, entry.tuneSaved = nil, nil, nil, nil, nil
      else
        entry.failures = (entry.failures or 0) + 1
        if entry.failures == 1 then
          print("[bgtask] loading " .. entry.path .. " failed: " .. errorText(err))
        end
        if entry == optionalTuneHistory then publishFlight() end
      end
      return
    end
  end
end

-- The part of the first init that needs the modules and the settings, run by
-- taskWakeup() once both are there.
local function finishInit()
  transport, protocol, moduleNumber = mspTransportSelect.select()
  mspCommon.setTransport(transport)
  session.setTelemetrySensors(telemetrySensors)
  local initialSettings = settingsStore.load()
  onSettingsUpdate(initialSettings)
  -- Only ever loadfile'd here, behind this one check -- see
  -- tasks/sim_sensors.lua's own header for why it costs nothing otherwise.
  if system.getVersion().simulation == true then
    simSensors = simSensors or requireModule("tasks/sim_sensors.lua")
  end
  registerSubtasks()
  ready = true
  -- Behind an unload the bus still had the last snapshot of before: not this connection.
  optionalVoice.pending = nil
  -- In the order they were published.
  for i = 1, #pendingMspRequests do
    onMspRequest(pendingMspRequests[i])
    pendingMspRequests[i] = nil
  end
  publishTaskStatus()
end

-- Every suite's background task on the radio (Rotorflight, Wingflight,
-- Gripora...) has an entry in this one table, under its own name, and none of
-- them needs to know which others are installed. All Lua scripts share one
-- heap, and Ethos stops calling a task when the pilot switches to a model that
-- has it turned off, but what the task loaded stays: one switch between a
-- Rotorflight and a Wingflight model held both suites' tasks, about 330 KB
-- (X20RS simulator, Ethos 26.2.1). So each task stamps `tick` on every wakeup,
-- and a running task calls `unload` on any other whose tick has gone stale.
-- The entry's fields are the contract between suites: keep them as they are.
local SUITE_TASKS_KEY = "ethos.suite.tasks"
local SUITE_NAME = "rfsuite"
-- Well past any gap between two wakeups of a running task (the tool already
-- reports the task missing after 3 s): unloading a task that is still running
-- would only make it load again.
local STALE_SECONDS = 10
local SWEEP_INTERVAL = 2

local suiteTasks = package.loaded[SUITE_TASKS_KEY]
if type(suiteTasks) ~= "table" then
  suiteTasks = {}
  package.loaded[SUITE_TASKS_KEY] = suiteTasks
end
local suiteEntry = {tick = nil, loaded = false, unload = nil}
suiteTasks[SUITE_NAME] = suiteEntry
local lastSweepAt = nil

-- The modules (package.loaded keys) the task's callbacks loaded, and the
-- subscriptions made there (topic, handler, owning module), recorded by
-- lib/require.lua and lib/bus.lua while the task runs. A module another
-- subsystem loaded first is not in them.
local requireCapture = package.loaded["rfsuite.lib.require_capture"]
local capturedKeys = {}
local capturedSubscriptions = {}

-- Whether this task's capture is on. captureOff() does nothing when it is not, so
-- the restore after a cut-off never pops an entry another subsystem owns (#3017).
local captureOpen = false

local function captureOn()
  captureOpen = true
  if requireCapture then requireCapture.set(capturedKeys) end
  if bus.capture then bus.capture(capturedSubscriptions) end
end

local function captureOff()
  if not captureOpen then return end
  -- Each release finds nothing more to remove when it is repeated, and the flag goes last: a stop in
  -- between is finished by the next call, not taken for done (#3017).
  if requireCapture then requireCapture.releaseCapture(capturedKeys) end
  if bus.releaseCapture then bus.releaseCapture(capturedSubscriptions) end
  captureOpen = false
end

-- The tool's "app.state": while it is open its pages may be using modules
-- the task loaded, so the task is not unloaded then.
local appOpen = false
local function onAppState(state)
  appOpen = state ~= nil and state.running == true
  -- The bytecode pass waits while the tool is open (Motor Override, the setup wizard).
  luacState.toolOpen = appOpen
end

local function startTask()
  flight = requireModule("lib/tune_flight.lua") -- onSessionUpdate() needs it
  started = true
  -- Before the modules: a request published while they load is held, not lost.
  bus.subscribe("settings.update", onSettingsUpdate)
  bus.subscribe("msp.request", onMspRequest)
  bus.subscribe("app.state", onAppState)
  bus.subscribe("session.update", onSessionUpdate)
  bus.subscribe("tune_history.saved", noteTuneSaved)
end

-- Called by another suite's task once this one's tick is stale. Lets go of
-- everything the task loaded, and the next wakeup, if one comes, starts it
-- again from nothing. Returns false, and changes nothing, while the tool is
-- open (or without lib/require.lua's capture, which says what to let go of).
local function unloadTask()
  if appOpen or not requireCapture then return false end
  if mspQueue then pcall(mspQueue.clear, mspQueue) end
  bus.unsubscribe("settings.update", onSettingsUpdate)
  bus.unsubscribe("msp.request", onMspRequest)
  bus.unsubscribe("app.state", onAppState)
  bus.unsubscribe("session.update", onSessionUpdate)
  bus.unsubscribe("tune_history.saved", noteTuneSaved)
  -- Retained: a page opened later must not wait for a capture that is gone.
  if flight then flight.reset() end
  luacPass, luacListing, luacFinal = nil, nil, nil
  for i = 1, #OPTIONAL do
    local entry = OPTIONAL[i]
    entry.module, entry.pending, entry.retryAt, entry.failures, entry.settings, entry.tuneSaved = nil, nil, nil, nil, nil, nil
  end
  luacState = {isArmed = nil, connected = false, seenArmed = BOOT_FACTS.seenArmed}
  -- A module the tool or the dashboard asked for too stays, with its
  -- subscriptions; it is not loaded again, so nothing is added twice.
  for i = 1, #capturedSubscriptions, 3 do
    local owner = capturedSubscriptions[i + 2]
    if owner == false or not requireCapture.isShared(owner) then
      bus.unsubscribe(capturedSubscriptions[i], capturedSubscriptions[i + 1])
    end
  end
  for i = #capturedSubscriptions, 1, -1 do capturedSubscriptions[i] = nil end
  releaseModules(capturedKeys, requireCapture)
  for i = #capturedKeys, 1, -1 do capturedKeys[i] = nil end
  -- A shared handler kept below must not keep pointing at these lists: the
  -- next start fills the same tables again.
  if bus.detachCapture then bus.detachCapture(capturedSubscriptions, capturedKeys) end
  for i = #pendingMspRequests, 1, -1 do pendingMspRequests[i] = nil end
  mspCommon, mspTransportSelect, Scheduler, telemetrySensors, mspQueue, session = nil, nil, nil, nil, nil, nil
  statusToasts, scheduler, flight = nil, nil, nil
  taskWatchdog, watchdog, simSensors, stackProbe = nil, nil, nil, nil
  transport, protocol, moduleNumber = nil, nil, nil
  lastTaskStatusAt, lastMemoryLogAt = nil, nil
  started, ready, appOpen = false, false, false
  loadStepIndex = 1
  suiteEntry.loaded = false
  -- Retained: what the tool and the dashboard see next must not say running.
  bus.publish("task.status", {running = false, updatedAt = os.clock()})
  print("[bgtask] unloaded: not called for " .. STALE_SECONDS .. " s, another suite's task is running")
  return true
end
suiteEntry.unload = unloadTask

-- Unloads the other suites' tasks that have stopped being called. No table is
-- built: pairs() over a handful of entries, every SWEEP_INTERVAL.
local function unloadStaleSuiteTasks(now)
  if lastSweepAt and (now - lastSweepAt) < SWEEP_INTERVAL then return end
  lastSweepAt = now
  for name, other in pairs(suiteTasks) do
    if other ~= suiteEntry and type(other) == "table" and other.loaded == true
        and type(other.tick) == "number" and (now - other.tick) > STALE_SECONDS
        and type(other.unload) == "function" then
      local ok, err = pcall(other.unload)
      if not ok then
        print("[bgtask] unloading " .. tostring(name) .. "'s task failed: " .. errorText(err))
      end
    end
  end
end

local function runInit()
  if started then
    -- Not ready: the first setup is still under way and simply carries on.
    if ready then resumeAfterModelSwitch() end
  else
    startTask()
  end
end

local function taskInit()
  captureOn()
  local ok, err = pcall(runInit)
  captureOff()
  if not ok then error(err, 0) end
end

local function runWakeup(now)
  -- Unloaded while Ethos still calls it: start again as after boot.
  if not started then startTask() end
  if not ready then
    suiteEntry.loaded = true
    while loadStepIndex <= #loadSteps do
      loadSteps[loadStepIndex]()
      loadStepIndex = loadStepIndex + 1
      if getInstructionsUsage and getInstructionsUsage() >= LOAD_INSTRUCTION_LIMIT then return end
    end
    -- A slice of settings.ini per tick: in one go it can take more than half of
    -- the instructions Ethos allows this callback.
    if settingsStore.loadStep() then finishInit() end
    return
  end

  if watchdog:due(now) then revivePipeline(now) end
  watchdog:start(now)
  -- Queue:wakeup() is processQueue() under pcall: an error from a page's reply
  -- callback or from the transport is printed and the message retired, instead
  -- of skipping scheduler:wakeup() below for this tick -- and for every tick, if
  -- it repeats (issue #2363). The scheduler guards each subtask the same way
  -- (tasks/scheduler.lua).
  mspQueue:wakeup()
  scheduler:wakeup()
  -- Only a tick that got this far ran its whole pipeline.
  watchdog:beat()
  -- An optional subtask the settings ask for loads in this tick if it has room left, after the
  -- beat, and its job runs from the next one.
  loadOptional()
  logMemoryUsage(now)
  if not lastTaskStatusAt or (now - lastTaskStatusAt) >= TASK_STATUS_INTERVAL then
    publishTaskStatus(now)
  end
  -- Reads settings.ini again after a page saved it; nothing to do otherwise.
  settingsStore.loadStep()
end

-- Set when a tick ended with an error (the instruction limit among them). The code
-- that puts the bus and the capture back may have been cut off, so the next tick
-- restores them first (#3017). The flag stays set until that restore runs without
-- a stop, and the key is the callback the cut happened in (bus.recoverAfterStop).
local stoppedAtLimit = false
local stoppedKey = nil

local function restoreAfterStop()
  local ok = pcall(bus.recoverAfterStop, stoppedKey)
  local offOk = pcall(captureOff)
  return ok and offOk
end

-- Everything the tick does, in one protected call: nothing here may raise past the
-- restore in taskWakeup, because the limit can fire in any line of it.
local function tickBody(now)
  suiteEntry.tick = now
  unloadStaleSuiteTasks(now)
  captureOn()
  runWakeup(now)
end

local function taskWakeup()
  local now = os.clock()
  if stoppedAtLimit and restoreAfterStop() then stoppedAtLimit = false end
  local key = bus.callbackKey()
  -- Flagged before the tick and cleared after it: a stop anywhere in the tick, in these
  -- lines too, leaves the next tick its restore. A restore still pending keeps its key.
  if not stoppedAtLimit then stoppedKey = key end
  stoppedAtLimit = true
  local ok, err = pcall(tickBody, now)
  -- The capture must end with the tick, also when the tick raised: left on, it
  -- would record what the tool and the dashboard load next as the task's. A stop
  -- here leaves the flag set, so the next tick restores the capture.
  local offOk, offErr = pcall(captureOff)
  if ok and offOk then stoppedAtLimit = false end
  if not ok then error(err, 0) end
  if not offOk then error(offErr, 0) end
end

local function taskEvent()
end

local function init()
  system.registerTask({
    key = "rf2bg",
    name = "Rotorflight [Background]",
    init = taskInit,
    wakeup = taskWakeup,
    event = taskEvent,
  })
end

return {init = init}
