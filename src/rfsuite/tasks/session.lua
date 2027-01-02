-- Minimal connection + battery-state tracking, owned by the background
-- task. Loaded by tasks/background.lua, which passes it the *same* mspQueue
-- instance it created (never a second loadfile()'d copy -- see the note in
-- tasks/msp/queue.lua about why that breaks), plus the active transport
-- protocol name ("sport"|"crsf") for lib/telemetry_sensors.lua and the
-- transport instance itself (for tasks/elrs_sensors.lua's custom-telemetry
-- frame pop on CRSF -- also never loadfile'd a second time; this file is
-- its sole owner, same as lib/frsky_sensors.lua's FrskySensors instance).
--
-- Owns a private `session` table -- nothing outside tasks/ ever gets a
-- reference to it. Other subsystems learn about connection/battery changes
-- only by subscribing to lib/bus.lua's "session.update" topic, which
-- carries a fresh snapshot copy each time, never the live table.
--
-- Deliberately slimmer than the original suite's connection handling: no
-- telemetry-sensor-discovery/link-watchdog layer, no task-manifest runner.
-- "Connected" follows Ethos's native TELEMETRY_ACTIVE flag. On the rising
-- edge, a small handshake (lib/msp_handshake.lua) fetches FC version, MCU
-- UID, craft name, syncs the FC's clock, and reads battery/smartfuel config
-- -- the MSP-calling subset of the original suite's onconnect/postconnect
-- task manifests. There is no idle MSP heartbeat.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local armingDisabled = requireModule("lib/msp_arming_disabled.lua")
local handshake = nil
local mspApiVersion = requireModule("lib/msp_api_version.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local mspBattery = nil
local batteryProfileIndex = requireModule("lib/battery_profile_index.lua")
local dataflashSummary = nil
local mainPower = requireModule("lib/main_power.lua")
-- The latch lives with the session, not in the audio task, so the dashboard and the
-- audio alert read one flag from one place (#2358).
local mainPowerLatch = mainPower.newLatch()
local governorConfig = nil
local modelPreferences = nil
local flightStats = nil
local eeprom = nil
local smartfuelReserve = nil
local SmartFuel = nil
local DiySensor = nil
local telemetryConfig = nil
local flightTimer = requireModule("tasks/flight_timer.lua")
-- Flight phase and extremes, driven here every tick so they are kept with the
-- dashboard closed (#2344). The dashboard only reads the result.
local flightRecord = requireModule("lib/flight_stats.lua").new()
-- The sensor values the dashboard shows, read here for the extremes (#2344).
local liveSensors = requireModule("lib/live_sensors.lua")
local debugLog = requireModule("lib/debug_log.lua")
-- One CSV line per finished flight (#2345, part 1).
local flightLog = requireModule("lib/flight_log.lua")
local rxMapApi = nil

-- Connect- and feature-only modules, loaded on first use instead of at boot
-- (docs/memory-and-module-lifecycle.md section 10): a session that never
-- connects does not pay their parse/runtime heap on the boot floor, and the
-- first use memoises them through lib/require.lua as before.
local function ensureHandshake()
  if not handshake then handshake = requireModule("lib/msp_handshake.lua") end
  return handshake
end

local function ensureMspBattery()
  if not mspBattery then mspBattery = requireModule("lib/msp_battery.lua") end
  return mspBattery
end

local function ensureDataflashSummary()
  if not dataflashSummary then dataflashSummary = requireModule("lib/msp_dataflash_summary.lua") end
  return dataflashSummary
end

local function ensureGovernorConfig()
  if not governorConfig then governorConfig = requireModule("lib/msp_governor_config.lua") end
  return governorConfig
end

local function ensureModelPreferences()
  if not modelPreferences then modelPreferences = requireModule("lib/model_preferences.lua") end
  return modelPreferences
end

local function ensureFlightStats()
  if not flightStats then flightStats = requireModule("lib/msp_flight_stats.lua") end
  return flightStats
end

local function ensureEeprom()
  if not eeprom then eeprom = requireModule("lib/msp_eeprom.lua") end
  return eeprom
end

local function ensureSmartfuelReserve()
  if not smartfuelReserve then smartfuelReserve = requireModule("lib/smartfuel_reserve.lua") end
  return smartfuelReserve
end

local function ensureSmartFuel()
  if not SmartFuel then SmartFuel = requireModule("lib/smartfuel_calc.lua") end
  return SmartFuel
end

local function ensureDiySensor()
  if not DiySensor then DiySensor = requireModule("lib/diy_sensor.lua") end
  return DiySensor
end

local function ensureTelemetryConfig()
  if not telemetryConfig then telemetryConfig = requireModule("lib/msp_telemetry_config.lua") end
  return telemetryConfig
end

local function ensureRxMapApi()
  if not rxMapApi then rxMapApi = requireModule("lib/msp_rx_map.lua") end
  return rxMapApi
end

local TELEMETRY_VALUE_INTERVAL = 0.5
local PROFILE_INTERVAL = 0.5
local ADJUSTMENT_INTERVAL = 0.2
local ELRS_SENSOR_INTERVAL = 0.18
local TELEMETRY_CONFIG_RETRY_INTERVAL = 5
local FRSKY_PROVISION_RETRY_INTERVAL = 2
local BLACKBOX_INTERVAL = 20
local SENSOR_CHECKS_ENABLED = true

-- Computed once at load, matching tasks/background.lua's own gate for
-- tasks/sim_sensors.lua. The Ethos simulator has no real Rx RSSI source, so
-- tasks/msp/transport_select.lua always resolves protocol == "sport" there
-- -- used below to keep runHandshake() from also provisioning real S.Port
-- sensors (lib/frsky_sensors.lua) on top of the ones tasks/sim_sensors.lua
-- already creates at their own appIds, and to pick the "sim" candidates in
-- lib/telemetry_sensors.lua's lookups instead of "sport"'s real appIds.
local isSim = system.getVersion().simulation == true

-- Ethos's own native telemetry-link-active flag (the original suite aliases
-- this same source as `tlm`). Driven by the RF
-- link's own quality tracking, so connection edges are detected from this
-- signal rather than a constant MSP heartbeat.
local tlm = system.getSource({category = CATEGORY_SYSTEM_EVENT, member = TELEMETRY_ACTIVE})

local session = {
  connected = false,
  voltage = nil,
  fcVersion = nil,
  rfVersion = nil,
  apiVersionMajor = nil,
  apiVersionMinor = nil,
  -- true/false once lib/msp_api_version.lua's read completes; nil while
  -- still unknown (never reads as "unsupported" -- see its own isSupported()).
  apiVersionSupported = nil,
  -- true while the flight pack is gone and the receiver runs on backup power (#2358).
  -- Evaluated in updateMainPower(); the audio alert and the dashboard both read it.
  mainPowerLost = false,
  -- true while the pack voltage falls the way an unplugged pack does, before that is
  -- confirmed as mainPowerLost (#2840). The audio task holds back the battery warnings.
  mainPowerFalling = false,
  -- The voltage the pack has to read above to count as back after a loss (#2855): the
  -- per-cell line once that test applies in this connection, 1.0 V otherwise.
  mainPowerBackAbove = mainPower.THRESHOLD_VOLTS,
  mcuId = nil,
  craftName = nil,
  clockSynced = false,
  batteryConfig = nil, -- {batteryCapacity, cellCount, vbatMinCell, vbatMaxCell, vbatFullCell, vbatWarningCell, consumptionWarningPercentage}
  consumption = nil,
  current = nil,
  throttlePercent = nil,
  rpm = nil,
  linkQuality = nil,
  linkQualityIsPercent = false,
  tempEsc = nil,
  -- The speed controller's status word and signature, as published by telemetry (issue #2354).
  escStatusWord = nil,
  escSignature = nil,
  tempMcu = nil,
  becVoltage = nil,
  rescueSensor = nil,
  telemetryCellCount = nil,
  smartfuelMode = nil, -- 0 = FC not computing it (run the local fallback), 1/2/3 = mirror the FC's own value
  smartfuelVoltageFallPerSecond = nil,
  smartfuelChargeDropPerSecond = nil,
  fuelPercent = nil,
  governorMode = nil,
  governorState = nil,
  flightModeFlags = nil, -- "flight_mode" telemetry sensor, the FC's flightModeFlags bitmask
  gpsSats = nil, -- "GPS Sats" telemetry sensor; nil until the FC broadcasts it
  -- Decoded "system_status" / "system_config" sensors (lib/system_status.lua),
  -- nil until the FC sends them (firmware before MSP API 12.10 never does).
  -- While they are present, isArmed and the profile numbers are read from them
  -- instead of the individual armflags/profile sensors. Each is a new table on
  -- every change and never modified afterwards, so it is published as-is.
  systemStatus = nil,
  systemConfig = nil,
  mspTransport = nil,
  telemetrySlots = nil, -- 40-entry S.Port sensor-slot array, see lib/msp_telemetry_config.lua
  pidProfile = nil,
  rateProfile = nil,
  batteryProfile = nil,
  adjFunction = nil,
  adjValue = nil,
  timerLive = 0,
  timerSession = 0,
  timerFlightCounted = false,
  flightResumable = false,
  timerTarget = 300,
  smartfuelModelType = 0,
  modelPreferences = nil,
  modelPreferencesFile = nil,
  modelPreferencesMcuId = nil,
  modelStats = nil,
  bblFlags = nil,
  bblSize = nil,
  bblUsed = nil,
  -- Arm state, read from the FC's own "armflags" telemetry sensor --
  -- matches the original suite's own app/lib/utils.lua
  -- armFlagsToIsArmed(): raw value 1 or 3 means armed, 0 or 2 disarmed
  -- (bit 0 of the arm-status flags), anything else (nil -- sensor not
  -- broadcasting yet) leaves isArmed at its last known value rather than
  -- guessing. Writes that must not happen while the aircraft could be armed
  -- (the page save gate, the reboot after a save, the flight-stats sync) are
  -- gated in app/page_runtime.lua and in syncStatsWithFc(). Reads keep the
  -- strict `== true` test. See lib/msp_reboot.lua for the firmware's own gate.
  isArmed = nil,
  -- Latch for "the model was seen armed and no fresh answer has said disarmed
  -- since" (#2548). isArmed goes nil on every disconnect, so a reconnect that
  -- has not yet read the arm flags looks like "not armed". Writes gate on
  -- armedOrUnconfirmed() instead. Set only by updateArmState(), never cleared
  -- by a disconnect; an FC that never reports arm flags never sets it.
  armedUnconfirmed = false,
  -- Why-can't-arm bitmask, read from the FC's own "armdisableflags"
  -- telemetry sensor -- see widgets/dashboard/context.lua's
  -- armingDisableFlagsToString() for how the dashboard's governor/armflags
  -- objects turn this into a human-readable reason list.
  armDisableFlags = nil,
  -- Physical RX channel index for each logical control (MSP_RX_MAP, cmd
  -- 64), read once per connect same as the rest of runHandshake(). Lets
  -- lib/flight_stats.lua resolve the radio's own throttle channel via
  -- system.getSource({category = CATEGORY_CHANNEL, member =
  -- rxMap.throttle}) -- a local, instant signal, not FC telemetry -- see
  -- lib/msp_rx_map.lua's header for why this matters.
  rxMap = nil,
  handshake = {
    apiVersion = false,
    fcVariant = false,
    mcuId = false,
    craftName = false,
    clockSynced = false,
    batteryConfig = false,
    smartfuelConfig = false,
    governorConfig = false,
    rxMap = false,
  },
}

-- The aircraft that owns a flight in progress. A reconnect may update
-- session.mcuId to a different connected controller before the held flight
-- closes, so flight-time events must not use the current link's preferences.
local flightOwnerMcuId = nil
-- The model a flight is logged under: the craft name the session knew when the flight began (#2345).
local flightOwnerCraftName = nil
-- Bind each held flight to the connection that first observed it armed. A UID
-- received by a later connection must never claim a flight whose owner was
-- unidentified when it started.
local connectionEpoch = 0
local flightOwnerConnectionEpoch = nil
local flightOwnerMcuIdByConnectionEpoch = {}
-- Flight events can precede the UID response on their owning connection. Keep
-- them until that same connection confirms its MCU ID instead of dropping or
-- attributing them to whichever controller happens to be connected later.
local pendingFlightStats = {}
-- Seconds a refused flight-stats write waits before the next attempt.
local FLIGHT_STATS_RETRY_S = 5
-- Flight log lines wait for the same confirmation, keyed by the owning connection: a line written
-- before its owner's UID is known would carry an empty or the wrong model (#2345).
local pendingFlightLog = {}
-- The craft name each connection has read, for the lines that wait for it: a flight that ended
-- before its craft name arrived would otherwise be written with an empty model (#2345).
local flightCraftNameByConnectionEpoch = {}
-- Set while a flight is held and the session has switched to another flight controller: the
-- flight record then holds that controller's values, not the flight's, so the flight is logged
-- in the five-column form (#2345).
local flightCraftSwitched = false

local localSmartFuel = nil
local function ensureLocalSmartFuel()
  if not localSmartFuel then
    localSmartFuel = ensureSmartFuel().new()
  end
  return localSmartFuel
end

-- Pushed unconditionally whenever updateFuel() runs, regardless of
-- smartfuelMode -- mirrors the original suite's smart.lua, which
-- creates/updates this sensor unconditionally too (see updateFuel()'s
-- comment for why the mode-gated version was wrong). If something else
-- already broadcasts natively at this appId, lib/diy_sensor.lua's own
-- existing-sensor check means this reuses it rather than duplicating it.
local SMARTFUEL_APP_ID = 0x5FE1
local smartfuelSensor = nil
local function ensureSmartfuelSensor()
  if not smartfuelSensor then
    smartfuelSensor = ensureDiySensor().new(SMARTFUEL_APP_ID, "Smart Fuel", UNIT_PERCENT, -1, 100)
  end
  return smartfuelSensor
end

-- Only acted on for the S.Port protocol -- see runHandshake() below. On
-- CRSF, tasks/elrs_sensors.lua's own (differently-shaped, reactive rather
-- than config-provisioned) mechanism handles custom-sensor creation
-- instead -- see wakeup() below. Both lib/frsky_sensors.lua and
-- tasks/elrs_sensors.lua are loadfile()'d lazily, on first actual need,
-- rather than unconditionally here -- only one of the two protocols is
-- ever active per session, so this is ~20KB of parsing neither Ethos nor
-- the FC needed to pay for on that session's other protocol (same
-- lazy-load-per-protocol reasoning as lib/telemetry_sensors.lua's own
-- candidate-file split). Kept around once loaded, not reloaded per
-- connection, in case tasks/background.lua's checkTransportChange() picks
-- a different protocol later in the same run.
local frskySensors = nil
local elrsSensors = nil

local function ensureFrskySensors()
  if not frskySensors then
    local FrskySensors = requireModule("lib/frsky_sensors.lua")
    frskySensors = FrskySensors.new()
  end
  return frskySensors
end

local function ensureElrsSensors()
  if not elrsSensors then
    elrsSensors = requireModule("tasks/elrs_sensors.lua")
  end
  return elrsSensors
end

local telemetrySensors = nil

-- Mirrors widgets/dashboard.lua's own "app.state" subscription (see its
-- appRunning comment there): true while app/tool.lua's full-screen
-- page/menu system owns the display, false back at the plain dashboard.
-- Used below to skip the recurring blackbox-summary poll while a page
-- (e.g. the alignment page) is actively contending for the same
-- single-in-flight mspQueue -- see updateBlackboxSummary()'s own comment.
local appRunning = false
bus.subscribe("app.state", function(state) appRunning = state and state.running == true end)

local lastBeepAt = 0
local nextScheduledAt = {}
local statsReadInFlight = false
local statsWriteInFlight = false
local blackboxReadInFlight = false
local telemetryConfigReadInFlight = false
local pendingStatsSync = false
local pendingStatsSyncAt = nil
-- The Ethos model's own name, as it was before settings.general.syncname
-- last overwrote it with the FC's craft name -- captured once per connect
-- (see the craft-name handshake below) and restored on disconnect, same
-- round-trip as master's own postconnect/craftname.lua + lib/utils.lua.
local originalModelName = nil

local function resetScheduler()
  for key in pairs(nextScheduledAt) do
    nextScheduledAt[key] = nil
  end
end

local function shouldRunScheduled(key, interval, now)
  local nextAt = nextScheduledAt[key]
  if nextAt and now < nextAt then
    return false
  end

  nextScheduledAt[key] = now + interval
  return true
end

-- The copies flush() publishes are kept and handed out again while their
-- source still holds the same values: a flush runs a few times a second, and
-- these change only at connect, on a save or on a profile switch. Subscribers
-- read them and keep none for writing, so sharing one between publishes is
-- safe; a changed source gets a new copy, never an edited one.
local BATTERY_FIELDS = {
  "batteryCapacity", "cellCount", "vbatMinCell", "vbatMaxCell", "vbatFullCell",
  "vbatWarningCell", "consumptionWarningPercentage",
}
local lastBatteryCopy = nil

local function sameBatteryConfig(copy, config)
  for i = 1, #BATTERY_FIELDS do
    local key = BATTERY_FIELDS[i]
    if copy[key] ~= config[key] then return false end
  end
  local profiles, copied = config.profiles, copy.profiles
  if type(profiles) ~= "table" then return copied == nil end
  if copied == nil then return false end
  for i = 0, 5 do
    if copied[i] ~= profiles[i] then return false end
  end
  return true
end

local function copyBatteryConfig(config)
  if type(config) ~= "table" then return nil end
  if lastBatteryCopy and sameBatteryConfig(lastBatteryCopy, config) then return lastBatteryCopy end
  local profiles = nil
  if type(config.profiles) == "table" then
    profiles = {}
    for i = 0, 5 do
      profiles[i] = config.profiles[i]
    end
  end
  lastBatteryCopy = {
    batteryCapacity = config.batteryCapacity,
    cellCount = config.cellCount,
    vbatMinCell = config.vbatMinCell,
    vbatMaxCell = config.vbatMaxCell,
    vbatFullCell = config.vbatFullCell,
    vbatWarningCell = config.vbatWarningCell,
    consumptionWarningPercentage = config.consumptionWarningPercentage,
    profiles = profiles,
  }
  return lastBatteryCopy
end

-- Firmware with per-profile cell settings (rotorflight-firmware #508)
-- reports cell count / cell voltages for all six battery profiles, while
-- the legacy fields in the BATTERY_CONFIG reply only describe whichever
-- profile was active at read time. Every consumer of
-- session.batteryConfig (SmartFuel, voltage alerts, dashboard, ActiveLook)
-- reads the legacy-named fields, so overwrite them in place with the active
-- profile's values -- on read, and again whenever the active profile
-- changes. No-op on older firmware (profileCells == nil).
local function applyActiveProfileCells(config, profile)
  if type(config) ~= "table" or type(config.profileCells) ~= "table" then return false end
  -- profile is the internal 0-based session.batteryProfile, so validate it
  -- with the shared helper (#2397 removed the old local normalizeBatteryProfile)
  -- rather than re-basing it.
  local active = batteryProfileIndex.index0(profile)
  local cells = active ~= nil and config.profileCells[active] or nil
  if not cells then return false end
  if config.cellCount == cells.cellCount
    and config.vbatMinCell == cells.vbatMinCell
    and config.vbatMaxCell == cells.vbatMaxCell
    and config.vbatFullCell == cells.vbatFullCell
    and config.vbatWarningCell == cells.vbatWarningCell then
    return false
  end
  config.cellCount = cells.cellCount
  config.vbatMinCell = cells.vbatMinCell
  config.vbatMaxCell = cells.vbatMaxCell
  config.vbatFullCell = cells.vbatFullCell
  config.vbatWarningCell = cells.vbatWarningCell
  return true
end

local lastStatsCopy = nil

local function copyStats(stats)
  if type(stats) ~= "table" then return nil end
  local copy = lastStatsCopy
  if copy and copy.flightcount == stats.flightcount
      and copy.lastflighttime == stats.lastflighttime
      and copy.totalflighttime == stats.totalflighttime then
    return copy
  end
  lastStatsCopy = {
    flightcount = stats.flightcount,
    lastflighttime = stats.lastflighttime,
    totalflighttime = stats.totalflighttime,
  }
  return lastStatsCopy
end

local function newHandshakeState()
  return {
    apiVersion = false,
    fcVariant = false,
    mcuId = false,
    craftName = false,
    clockSynced = false,
    batteryConfig = false,
    smartfuelConfig = false,
    governorConfig = false,
    rxMap = false,
  }
end

local HANDSHAKE_FIELDS = {
  "apiVersion", "fcVariant", "mcuId", "craftName", "clockSynced", "batteryConfig",
  "smartfuelConfig", "governorConfig", "rxMap",
}
local lastHandshakeCopy = nil

local function copyHandshake(h)
  if type(h) ~= "table" then return nil end
  local copy = lastHandshakeCopy
  if copy then
    local same = true
    for i = 1, #HANDSHAKE_FIELDS do
      local key = HANDSHAKE_FIELDS[i]
      if copy[key] ~= (h[key] == true) then same = false; break end
    end
    if same then return copy end
  end
  lastHandshakeCopy = {
    apiVersion = h.apiVersion == true,
    fcVariant = h.fcVariant == true,
    mcuId = h.mcuId == true,
    craftName = h.craftName == true,
    clockSynced = h.clockSynced == true,
    batteryConfig = h.batteryConfig == true,
    smartfuelConfig = h.smartfuelConfig == true,
    governorConfig = h.governorConfig == true,
    rxMap = h.rxMap == true,
  }
  return lastHandshakeCopy
end

local handshakeInFlight = newHandshakeState()

local function isHandshakeComplete()
  local h = session.handshake
  if not h then return false end
  return h.apiVersion == true
    and h.fcVariant == true
    and h.mcuId == true
    and h.craftName == true
    and h.clockSynced == true
    and h.batteryConfig == true
    and h.smartfuelConfig == true
    and h.governorConfig == true
    and h.rxMap == true
end

-- Every session-state mutator below calls publish() when its own field
-- changes, rather than hitting the bus directly. Telemetry-driven fields
-- (voltage, current, rpm, link quality, profiles, arm flags, ...) can flip
-- several times within the same wakeup() tick -- updateProfiles() alone can
-- change five fields in one call -- and each change used to trigger its own
-- full ~30-field table rebuild + bus dispatch. publish() now just marks
-- `dirty`; wakeup() flushes at most once per tick (see its own end), which
-- collapses N publishes-per-tick into 1 without changing what subscribers
-- see -- they only ever read the latest snapshot, never an intermediate
-- one. This is the source of the Lua-heap sawtooth visible in the
-- "[bgtask mem] lua=" background log.
local dirty = false

local function publish()
  dirty = true
end

local function flush()
  bus.publish("session.update", {
    connected = session.connected,
    -- Which connection the pages' values belong to: a save names it (see onCraftNameSaved).
    connectionEpoch = connectionEpoch,
    voltage = session.voltage,
    fcVersion = session.fcVersion,
    rfVersion = session.rfVersion,
    apiVersionMajor = session.apiVersionMajor,
    apiVersionMinor = session.apiVersionMinor,
    apiVersionSupported = session.apiVersionSupported,
    mainPowerLost = session.mainPowerLost,
    mainPowerFalling = session.mainPowerFalling,
    mainPowerBackAbove = session.mainPowerBackAbove,
    mcuId = session.mcuId,
    craftName = session.craftName,
    batteryConfig = copyBatteryConfig(session.batteryConfig),
    consumption = session.consumption,
    current = session.current,
    throttlePercent = session.throttlePercent,
    rpm = session.rpm,
    linkQuality = session.linkQuality,
    linkQualityIsPercent = session.linkQualityIsPercent,
    tempEsc = session.tempEsc,
    escStatusWord = session.escStatusWord,
    escSignature = session.escSignature,
    tempMcu = session.tempMcu,
    becVoltage = session.becVoltage,
    -- The rescue sensor (0 off, else a phase). The audio task reads the System Status word first.
    rescueSensor = session.rescueSensor,
    telemetryCellCount = session.telemetryCellCount,
    fuelPercent = session.fuelPercent,
    governorMode = session.governorMode,
    governorModeKnown = session.governorModeKnown,
    governorState = session.governorState,
    flightModeFlags = session.flightModeFlags,
    gpsSats = session.gpsSats,
    systemStatus = session.systemStatus,
    systemConfig = session.systemConfig,
    mspTransport = session.mspTransport,
    pidProfile = session.pidProfile,
    rateProfile = session.rateProfile,
    batteryProfile = session.batteryProfile,
    adjFunction = session.adjFunction,
    adjValue = session.adjValue,
    timerLive = session.timerLive,
    timerSession = session.timerSession,
    timerFlightCounted = session.timerFlightCounted,
    -- True while a flight that was in progress at link loss may still be
    -- resumed. tasks/logging.lua reads this to hold its file open across a
    -- short drop instead of starting a new one.
    flightResumable = session.flightResumable,
    timerTarget = session.timerTarget,
    smartfuelModelType = session.smartfuelModelType,
    -- The speed controller's current limit in amps, or nil where none is on file (#2355).
    escCurrentLimit = session.escCurrentLimit,
    -- The BEC and RX voltage alerts of this model (Setup > Power > Alerts), or nil with no model.
    powerAlerts = session.powerAlerts,
    modelStats = copyStats(session.modelStats),
    bblFlags = session.bblFlags,
    bblSize = session.bblSize,
    bblUsed = session.bblUsed,
    isArmed = session.isArmed,
    telemetryFcSilent = session.telemetryFcSilent,
    armedUnconfirmed = session.armedUnconfirmed,
    armDisableFlags = session.armDisableFlags,
    rxMap = session.rxMap,
    flight = flightRecord,
    flightState = session.flightState,
    handshake = copyHandshake(session.handshake),
  })
end

local function updateModelSnapshots()
  if session.modelPreferences then
    session.modelStats = ensureModelPreferences().stats(session.modelPreferences)
    session.timerTarget = ensureModelPreferences().timerTarget(session.modelPreferences)
    session.smartfuelModelType = ensureModelPreferences().smartfuelModelType(session.modelPreferences)
    session.escCurrentLimit = ensureModelPreferences().escCurrentLimit(session.modelPreferences)
    session.powerAlerts = ensureModelPreferences().powerAlerts(session.modelPreferences)
  else
    session.modelStats = nil
    session.timerTarget = 300
    session.smartfuelModelType = 0
    session.escCurrentLimit = nil
    session.powerAlerts = nil
  end
end

-- Writes the model preferences. False when the store refused the write.
local function writeModelPreferences()
  if session.modelPreferences and session.modelPreferencesFile then
    return ensureModelPreferences().save(session.modelPreferencesFile, session.modelPreferences) ~= false
  end
  return true
end

local function saveModelPreferences()
  writeModelPreferences()
  updateModelSnapshots()
  publish()
end

local function loadModelPreferences()
  if not session.mcuId then return false end
  if session.modelPreferences and session.modelPreferencesMcuId == session.mcuId then return true end
  session.modelPreferences, session.modelPreferencesFile = ensureModelPreferences().load(session.mcuId)
  session.modelPreferencesMcuId = session.mcuId
  updateModelSnapshots()
  publish()
  return true
end

-- Keep what the FC calls itself next to its preferences (lib/known_models.lua lists it with
-- no link up). The UID and the name arrive in separate replies, in either order, so both
-- callbacks come here and the second one finds both halves; a name that has not changed
-- writes nothing.
local function recordCraftName()
  if not (session.modelPreferences and session.modelPreferencesFile and session.craftName) then return end
  -- Only for the controller the name belongs to: its UID is read on this route, and the preferences
  -- loaded are its own. A name read before the UID on a new route waits for the UID callback, which
  -- records it then (CodeRabbit, #2967: it went into the previous controller's file).
  if session.handshake.mcuId ~= true or session.modelPreferencesMcuId ~= session.mcuId then return end
  local prefs, changed = ensureModelPreferences().setCraftName(session.modelPreferences, session.craftName)
  if changed then
    session.modelPreferences = prefs
    saveModelPreferences()
  end
end

local function scheduleStatsSync(delay)
  pendingStatsSync = true
  pendingStatsSyncAt = os.clock() + (delay or 1)
end

local function localStatsForRemote()
  local stats = session.modelStats or ensureModelPreferences().stats(session.modelPreferences)
  return {
    flightcount = tonumber(stats and stats.flightcount) or 0,
    totalflighttime = tonumber(stats and stats.totalflighttime) or 0,
  }
end

local function mergeRemoteStats(remote)
  local localStats = localStatsForRemote()
  local remoteCount = tonumber(remote and remote.flightcount) or 0
  local remoteTime = tonumber(remote and remote.totalflighttime) or 0
  local localCount = tonumber(localStats.flightcount) or 0
  local localTime = tonumber(localStats.totalflighttime) or 0

  if remoteCount > localCount or remoteTime > localTime then
    session.modelPreferences = ensureModelPreferences().setStats(session.modelPreferences, {
      flightcount = math.max(remoteCount, localCount),
      totalflighttime = math.max(remoteTime, localTime),
      lastflighttime = session.modelStats and session.modelStats.lastflighttime or 0,
    })
    saveModelPreferences()
    return "updated_local"
  end

  if localCount > remoteCount or localTime > remoteTime then
    return "write_remote"
  end

  return "same"
end

local function writeRemoteStats(mspQueue, remote)
  if statsWriteInFlight then return end
  local localStats = localStatsForRemote()
  local merged = ensureFlightStats().clone(remote)
  merged.flightcount = localStats.flightcount
  merged.totalflighttime = localStats.totalflighttime
  statsWriteInFlight = true
  mspQueue:add(ensureFlightStats().buildWriteMessage(merged, function()
    statsWriteInFlight = false
    mspQueue:add(ensureEeprom().buildWriteMessage())
  end, function(reason)
    statsWriteInFlight = false
    print("[session] FLIGHT_STATS write failed: " .. tostring(reason))
  end))
end

-- #2548: a nil isArmed means "not known yet", not "disarmed". After a disconnect
-- it is nil until the arm flags are read again, so a write gated on
-- `isArmed == true` alone would pass in that window. An armed model stays
-- unconfirmed until a fresh answer says disarmed. An FC that never reports arm
-- flags keeps armedUnconfirmed false and stays usable.
local function armedOrUnconfirmed()
  if session.isArmed == true then return true end
  return session.isArmed == nil and session.armedUnconfirmed == true
end

-- #2758: a model can already be armed when its link comes up (a late link, a
-- radio restarted with the model running). Until this connection has a reading
-- of the arm state, nothing the session queues on the MSP link may go out:
-- isArmed == nil there means "not read yet", and the reads would reach an armed
-- flight controller. A flight controller that reports neither the arming flags
-- nor the System Status word never gives a reading, so the wait ends
-- ARMED_STATE_WAIT seconds after the link came up. That is a time bound, not a
-- proof: the armflags sensor can be broadcast late on a weak link (the S.Port
-- and CRSF round-robin cycles through the sensors), so the bound has to outlast
-- one full round-robin. Only a flight controller that never reports the arm
-- state pays the full wait.
local ARMED_STATE_WAIT = 15.0
local linkUpAt = nil

local function armedStateKnown()
  if session.isArmed ~= nil then return true end
  return linkUpAt ~= nil and os.clock() - linkUpAt >= ARMED_STATE_WAIT
end

local function syncStatsWithFc(mspQueue)
  if not mspQueue or statsReadInFlight or statsWriteInFlight then return end
  if session.connected ~= true or armedOrUnconfirmed() or not armedStateKnown() then return end
  -- The retained UID may belong to the flight before a reconnect. Never use
  -- it for an MSP stats request until this connection's handshake confirms it.
  if session.handshake.mcuId ~= true then return end
  if not loadModelPreferences() then return end

  statsReadInFlight = true
  mspQueue:add(ensureFlightStats().buildReadMessage(function(remote)
    statsReadInFlight = false
    local action = mergeRemoteStats(remote)
    if action == "write_remote" then
      writeRemoteStats(mspQueue, remote)
    end
  end, function(reason)
    statsReadInFlight = false
    print("[session] FLIGHT_STATS read failed: " .. tostring(reason))
  end))
end

local function updateBlackboxSummary(mspQueue)
  if not mspQueue or blackboxReadInFlight then return end
  if session.connected ~= true or session.isArmed == true or not armedStateKnown() then return end
  -- Skip while a page/menu is open (app/tool.lua's "app.state" -- see
  -- appRunning's own comment above): this is a "nice to have, eventually"
  -- background refresh, not something any page depends on, and it was
  -- found live re-firing every BLACKBOX_INTERVAL regardless of what else
  -- was contending for the same single-in-flight mspQueue -- e.g. the
  -- alignment page's own attitude polling. The scheduler slot still ticks
  -- on its normal cadence below (nextScheduledAt isn't touched here), so
  -- this simply skips that turn rather than rescheduling -- the read
  -- resumes on its own the next time this fires with the app closed.
  if appRunning then return end

  blackboxReadInFlight = true
  mspQueue:add(ensureDataflashSummary().buildReadMessage(function(summary)
    blackboxReadInFlight = false
    session.bblFlags = summary.flags
    session.bblSize = summary.total
    session.bblUsed = summary.used
    publish()
  end, function(reason)
    blackboxReadInFlight = false
    print("[session] DATAFLASH_SUMMARY read failed: " .. tostring(reason))
  end))
end

-- Matches rfsuite.utils.playConnectBeep() in the original suite: play
-- audio/beep.wav (the same asset, copied from that project), debounced to
-- at most once every 2 seconds. There is no equivalent disconnect chime
-- at this layer in the original either, so setConnected(false) stays
-- silent.
--
-- Deliberately NOT called from setConnected() itself (raw telemetry-link
-- up, before the handshake has even started) -- see runHandshake()'s own
-- API_VERSION read below, which is where this actually gets called. A
-- link can come up against any MSP-speaking firmware, including ones this
-- suite can't talk to (wrong family, or the right family but too old --
-- see lib/msp_api_version.lua's classifyUnsupported() and
-- widgets/dashboard.lua's error overlay for that case); a "connected!"
-- chime that fires on the raw link rather than a confirmed-compatible one
-- is misleading in exactly that case, self-caught testing against a
-- Wingflight FC with an rfsuite build.
local function playConnectBeep()
  local now = os.clock()
  if (now - lastBeepAt) < 2.0 then return end
  lastBeepAt = now
  system.playFile("audio/beep.wav")
end

local function provisionFrskySensors(protocol)
  if protocol ~= "sport" or isSim or not session.telemetrySlots then return true end
  return ensureFrskySensors():provision(session.telemetrySlots)
end

local function requestTelemetryConfig(mspQueue, protocol)
  if not mspQueue or telemetryConfigReadInFlight or session.telemetrySlots or session.isArmed == true
      or not armedStateKnown() then
    return
  end

  telemetryConfigReadInFlight = true
  local queued = mspQueue:add(ensureTelemetryConfig().buildReadMessage(function(slots)
    telemetryConfigReadInFlight = false
    session.telemetrySlots = slots
    local assigned = 0
    for i = 1, #slots do
      if slots[i] and slots[i] ~= 0 then assigned = assigned + 1 end
    end
    debugLog.print("[session] TELEMETRY_CONFIG read ok: " .. assigned .. "/" .. #slots .. " slots assigned")
    -- Skipped in the simulator: tasks/sim_sensors.lua already creates its
    -- own pid_profile/rate_profile/battery_profile/etc. sensors at their
    -- own appIds, and there's no real S.Port wire here for these
    -- placeholders to ever receive a value on -- provisioning them too
    -- just left duplicate "PID Profile"/"Rate Profile"/"Battery Profile"
    -- sensors sitting alongside the sim ones.
    provisionFrskySensors(protocol)
    publish()
  end, function(reason)
    telemetryConfigReadInFlight = false
    debugLog.print("[session] TELEMETRY_CONFIG read failed: " .. tostring(reason))
  end))

  if queued == false then
    telemetryConfigReadInFlight = false
  end
end

-- Handshake queries establish FC version, MCU UID, craft name, battery config,
-- and capabilities. Each read is guarded by session.handshake status flags and
-- in-flight tracking. If arming drops pending requests from the queue (via
-- mspQueue:clear()), their error handlers receive reason == "cleared", leaving
-- the element uncompleted so it can be resumed upon disarm.
local function runHandshake(mspQueue, protocol)
  if not mspQueue or session.connected ~= true or session.isArmed == true or not armedStateKnown() then
    return
  end

  if not session.handshake.apiVersion and not handshakeInFlight.apiVersion then
    local simResponse = nil
    if isSim then
      local mode = settingsStore.read(settingsStore.simulatedApiVersionMode)
      simResponse = mspApiVersion.simResponseForVersion(mode)
    end
    handshakeInFlight.apiVersion = true
    local queued = mspQueue:add(mspApiVersion.buildReadMessage(function(data)
      handshakeInFlight.apiVersion = false
      session.handshake.apiVersion = true
      session.apiVersionMajor = data.major
      session.apiVersionMinor = data.minor
      session.apiVersionSupported = mspApiVersion.isSupported(data.major, data.minor)
      -- Link behaviour that depends on the firmware (tasks/msp/queue.lua's
      -- setFirmwareApi()). Harness doubles of the queue need not have it.
      if mspQueue.setFirmwareApi then mspQueue:setFirmwareApi(data.major, data.minor) end
      if session.apiVersionSupported == true then
        playConnectBeep()
      end
      publish()
      -- Phased handshake (issue #2362): the identity/config reads below are
      -- held back until this verdict is a verified "yes" (see the gate a few
      -- lines down). Now that API_VERSION has answered, resume the handshake
      -- in the same turn rather than waiting for wakeup()'s own 2s retry tick,
      -- so the remaining phases start as soon as the version is known. On an
      -- incompatible FC this call lands on the gate and does nothing, which is
      -- the point: no further requests are queued.
      runHandshake(mspQueue, protocol)
    end, function(reason)
      handshakeInFlight.apiVersion = false
      if reason ~= "cleared" then
        debugLog.print("[session] API_VERSION read failed: " .. tostring(reason))
      end
    end, simResponse))
    if queued == false then
      handshakeInFlight.apiVersion = false
    end
  end

  -- Phased handshake (issue #2362). Every read below is a post-connect read
  -- that only makes sense once the FC has proven it speaks this suite's own
  -- MSP dialect. `session.apiVersionSupported` is nil until MSP_API_VERSION
  -- has been answered, and false when the answer was an incompatible family,
  -- or this family with a minor below this rebuild's floor -- see
  -- lib/msp_api_version.lua's isSupported(). This function used to queue the
  -- whole identity/config burst unconditionally, in one call: on an
  -- incompatible FC that put FC_VERSION, UID, NAME, the RTC sync and the
  -- battery/smartfuel/governor/rx-map reads on the wire ahead of any verdict,
  -- and because the queue is single-in-flight, one unanswerable request at its
  -- head -- the 5 x 0.8s retry budget of MSP_UID, say -- starved every page
  -- read behind it for seconds. API_VERSION above is the one request allowed
  -- to run unverified; it is cheap, and its own success callback resumes this
  -- function the moment the verdict is in. Nothing below is queued until the
  -- verdict is a verified "yes".
  if session.apiVersionSupported ~= true then
    return
  end

  if not session.handshake.fcVariant and not handshakeInFlight.fcVariant then
    handshakeInFlight.fcVariant = true
    local queued = mspQueue:add(ensureHandshake().buildFcVersionReadMessage(function(data)
      handshakeInFlight.fcVariant = false
      session.handshake.fcVariant = true
      session.fcVersion = data.fcVersion
      session.rfVersion = data.rfVersion
      publish()
    end, function(reason)
      handshakeInFlight.fcVariant = false
      if reason ~= "cleared" then
        debugLog.print("[session] FC_VERSION read failed: " .. tostring(reason))
      end
    end))
    if queued == false then
      handshakeInFlight.fcVariant = false
    end
  end

  if not session.handshake.mcuId and not handshakeInFlight.mcuId then
    handshakeInFlight.mcuId = true
    local askedRoute = session.mspRoute
    local queued = mspQueue:add(ensureHandshake().buildUidReadMessage(function(mcuId)
      handshakeInFlight.mcuId = false
      -- An answer from a route that has been left since is another controller's: it is not taken.
      if askedRoute ~= session.mspRoute then return end
      session.handshake.mcuId = true
      session.mcuId = mcuId
      loadModelPreferences()
      recordCraftName()
      scheduleStatsSync(0)
      publish()
    end, function(reason)
      handshakeInFlight.mcuId = false
      if reason ~= "cleared" then
        debugLog.print("[session] UID read failed: " .. tostring(reason))
      end
    end))
    if queued == false then
      handshakeInFlight.mcuId = false
    end
  end

  if not session.handshake.craftName and not handshakeInFlight.craftName then
    handshakeInFlight.craftName = true
    local askedRoute = session.mspRoute
    local queued = mspQueue:add(ensureHandshake().buildNameReadMessage(function(name)
      handshakeInFlight.craftName = false
      -- A name from a route that has been left since belongs to another controller: not taken.
      if askedRoute ~= session.mspRoute then return end
      session.handshake.craftName = true
      session.craftName = name
      recordCraftName()
      if settingsStore.read(settingsStore.syncNameEnabled) and model and model.name
        and session.craftName and session.craftName ~= "" then
        if not originalModelName then
          local ok, current = pcall(model.name)
          if ok then originalModelName = current end
        end
        pcall(model.name, session.craftName)
      end
      publish()
    end, function(reason)
      handshakeInFlight.craftName = false
      if reason ~= "cleared" then
        debugLog.print("[session] NAME read failed: " .. tostring(reason))
      end
    end))
    if queued == false then
      handshakeInFlight.craftName = false
    end
  end

  if not session.handshake.clockSynced and not handshakeInFlight.clockSynced then
    handshakeInFlight.clockSynced = true
    local queued = mspQueue:add(ensureHandshake().buildRtcSyncMessage(function()
      handshakeInFlight.clockSynced = false
      session.handshake.clockSynced = true
      session.clockSynced = true
    end, function(reason)
      handshakeInFlight.clockSynced = false
      if reason == "cleared" then return end
      session.handshake.clockSynced = true
      debugLog.print("[session] RTC sync failed: " .. tostring(reason))
    end))
    if queued == false then
      handshakeInFlight.clockSynced = false
    end
  end

  if not session.handshake.batteryConfig and not handshakeInFlight.batteryConfig then
    handshakeInFlight.batteryConfig = true
    local queued = mspQueue:add(ensureMspBattery().buildBatteryConfigReadMessage(function(data)
      handshakeInFlight.batteryConfig = false
      session.handshake.batteryConfig = true
      applyActiveProfileCells(data, session.batteryProfile)
      session.batteryConfig = data
      publish()
    end, function(reason)
      handshakeInFlight.batteryConfig = false
      if reason ~= "cleared" then
        debugLog.print("[session] BATTERY_CONFIG read failed: " .. tostring(reason))
      end
    end))
    if queued == false then
      handshakeInFlight.batteryConfig = false
    end
  end

  if not session.handshake.smartfuelConfig and not handshakeInFlight.smartfuelConfig then
    handshakeInFlight.smartfuelConfig = true
    local queued = mspQueue:add(ensureMspBattery().buildSmartfuelConfigReadMessage(function(data)
      handshakeInFlight.smartfuelConfig = false
      session.handshake.smartfuelConfig = true
      session.smartfuelMode = data.mode
      session.smartfuelVoltageFallPerSecond = data.voltageFallPerSecond
      session.smartfuelChargeDropPerSecond = data.chargeDropPerSecond
      debugLog.print("[session] SMARTFUEL_CONFIG read ok: mode=" .. tostring(data.mode))
      publish()
    end, function(reason)
      handshakeInFlight.smartfuelConfig = false
      if reason == "cleared" then return end
      session.handshake.smartfuelConfig = true
      session.smartfuelMode = 0
      debugLog.print("[session] SMARTFUEL_CONFIG read failed; falling back to local smartfuel (mode=0)")
      publish()
    end))
    if queued == false then
      handshakeInFlight.smartfuelConfig = false
    end
  end

  if not session.handshake.governorConfig and not handshakeInFlight.governorConfig then
    handshakeInFlight.governorConfig = true
    local queued = mspQueue:add(ensureGovernorConfig().buildReadMessage(function(data)
      handshakeInFlight.governorConfig = false
      session.handshake.governorConfig = true
      session.governorMode = data.gov_mode
      session.governorModeKnown = true
      publish()
    end, function(reason)
      handshakeInFlight.governorConfig = false
      if reason == "cleared" then return end
      session.handshake.governorConfig = true
      -- The read failed: 0 is the audio fallback (silent), not a known mode.
      session.governorMode = 0
      session.governorModeKnown = false
      publish()
    end))
    if queued == false then
      handshakeInFlight.governorConfig = false
    end
  end

  if not session.handshake.rxMap and not handshakeInFlight.rxMap then
    handshakeInFlight.rxMap = true
    local queued = mspQueue:add(ensureRxMapApi().buildReadMessage(function(data)
      handshakeInFlight.rxMap = false
      session.handshake.rxMap = true
      session.rxMap = data
      publish()
    end, function(reason)
      handshakeInFlight.rxMap = false
      if reason ~= "cleared" then
        debugLog.print("[session] RX_MAP read failed: " .. tostring(reason))
      end
    end))
    if queued == false then
      handshakeInFlight.rxMap = false
    end
  end

  -- Fetched regardless of protocol (cheap, and tasks/elrs_sensors.lua wants
  -- the same slot data for its own SID-relevance filtering on CRSF) -- retry
  -- in wakeup() if the first read exhausts the queue's own per-message tries.
  requestTelemetryConfig(mspQueue, protocol)
end

local function clearAircraftIdentity()
  if originalModelName and model and model.name then
    pcall(model.name, originalModelName)
  end
  originalModelName = nil
  session.mcuId = nil
  session.craftName = nil
  session.modelPreferences = nil
  session.modelPreferencesFile = nil
  session.modelPreferencesMcuId = nil
  session.modelStats = nil
  session.powerAlerts = nil
end

-- The flight controller has stopped sending while the RF link is up (#2664). The
-- radio announces a lost RF link itself, so this is the case it cannot see. Only
-- CRSF carries the custom telemetry this follows: tasks/elrs_sensors.lua stamps
-- session.telemetryFrameAt when it takes a frame. The silence is counted from the
-- later of that stamp and the first wakeup of the link, so a link that has just come
-- up is not taken for a silence that began before it. session.telemetryFcSilent is
-- published only when it changes, which is the edge audio_events announces.
local TELEMETRY_QUIET_SECONDS = 6
local telemetryWatchFrom = nil

local function watchFlightControllerTelemetry(now, protocol)
  if session.connected ~= true or protocol ~= "crsf" then
    telemetryWatchFrom = nil
    if session.telemetryFcSilent ~= nil then
      session.telemetryFcSilent = nil
      publish()
    end
    return
  end
  if telemetryWatchFrom == nil then telemetryWatchFrom = now end
  local since = math.max(session.telemetryFrameAt or telemetryWatchFrom, telemetryWatchFrom)
  local silent = (now - since) >= TELEMETRY_QUIET_SECONDS
  if silent ~= (session.telemetryFcSilent == true) then
    session.telemetryFcSilent = silent or nil
    publish()
  end
end

-- Set once system_status has reported a healthy GPS this connection; see
-- updateSystemStatus().
local gpsSeenHealthy = false

local function setConnected(value, mspQueue, protocol)
  if session.connected == value then return end
  session.connected = value
  linkUpAt = value and os.clock() or nil
  if value then
    connectionEpoch = connectionEpoch + 1
    -- A disconnected connection cannot complete its old handshake later: its
    -- request queue is cleared below. Retain its events through that teardown,
    -- but discard any still-unidentified bucket now that it is unresolvable. An identified bucket
    -- is kept: its stats were refused a write and wait for the flush, which writes them to their
    -- own model's file (a refused write must not lose the flight across a reconnect).
    for ownerEpoch in pairs(pendingFlightStats) do
      if ownerEpoch < connectionEpoch and flightOwnerMcuIdByConnectionEpoch[ownerEpoch] == nil then
        debugLog.print("[session] discarding flight stats from an unidentified connection")
        pendingFlightStats[ownerEpoch] = nil
      end
    end
    -- The flight log follows the stats: a flight whose controller never identified itself is
    -- not written, since its line could only name the wrong craft or none.
    for ownerEpoch in pairs(pendingFlightLog) do
      if ownerEpoch < connectionEpoch then
        debugLog.print("[session] flight log: discarding a flight from an unidentified connection")
        pendingFlightLog[ownerEpoch] = nil
      end
    end
    for ownerEpoch in pairs(flightCraftNameByConnectionEpoch) do
      if ownerEpoch < connectionEpoch then flightCraftNameByConnectionEpoch[ownerEpoch] = nil end
    end
    -- The UID of a connection stays while its pending stats wait for their write: the drain needs it
    -- to write them, and without it the next reconnect discards them as unidentified (#2923 review).
    for ownerEpoch in pairs(flightOwnerMcuIdByConnectionEpoch) do
      if ownerEpoch < connectionEpoch and pendingFlightStats[ownerEpoch] == nil then
        flightOwnerMcuIdByConnectionEpoch[ownerEpoch] = nil
      end
    end
  end
  -- Published like every other state change: a page that waits for the link (the setup wizard's
  -- reboot wait) sees the drop and the return through session.update.
  publish()
  resetScheduler()

  if value then
    debugLog.print("[session] connected (protocol=" .. tostring(protocol) .. ")")
    if session.isArmed ~= true then
      runHandshake(mspQueue, protocol)
    end
  else
    debugLog.print("[session] disconnected")
    -- Drop the request queue before anything else. A disconnect is a transport
    -- teardown, not just a state change, and the queue outliving it was the
    -- expensive half: every message an open page had queued (alignment
    -- attitude, dataflash summary, ...) then burned its full retry budget
    -- against a flight controller that is no longer answering, and the ~10
    -- messages of the next handshake were queued FIFO *behind* that backlog,
    -- delaying the reconnect by seconds. Queue:clear() notifies every dropped
    -- message with reason "cleared", so a page waiting on a callback gets an
    -- answer instead of stalling -- and because it resets the queue before it
    -- notifies, a handler that queues its own retry lands in the already
    -- cleared queue rather than the one being discarded.
    --
    -- First, deliberately: the handlers run with the session still holding its
    -- last known values, and only then does the reset below wipe them.
    if mspQueue then
      mspQueue:clear()
      -- The next board may be older: nothing firmware-dependent until its API
      -- version has been read again.
      if mspQueue.setFirmwareApi then mspQueue:setFirmwareApi(nil, nil) end
    end
    local holdingFlight = flightTimer.inProgress and flightTimer.inProgress()
    if not holdingFlight then
      clearAircraftIdentity()
    end
    -- Forget everything the handshake fetched so it re-runs in full on the
    -- next connect (a stale FC version/UID/battery config from a previous
    -- session -- or a different aircraft entirely -- must not survive a
    -- disconnect).
    session.handshake = newHandshakeState()
    for k in pairs(handshakeInFlight) do
      handshakeInFlight[k] = false
    end
    -- A flight may resume after reconnect, but the next FC may be a different
    -- aircraft. Keep the flight state and retained identity for continuity,
    -- but do not let that old UID complete the new connection's handshake.
    -- Consumers must wait for the connected FC's UID before capture or clear.
    session.fcVersion = nil
    session.rfVersion = nil
    session.apiVersionMajor = nil
    session.apiVersionMinor = nil
    session.apiVersionSupported = nil
    session.clockSynced = false
    session.batteryConfig = nil
    session.consumption = nil
    session.current = nil
    session.throttlePercent = nil
    session.rpm = nil
    session.linkQuality = nil
    session.linkQualityIsPercent = false
    session.tempEsc = nil
    session.escStatusWord = nil
    session.escSignature = nil
    session.tempMcu = nil
    session.voltage = nil
    session.becVoltage = nil
    session.rescueSensor = nil
    session.telemetryCellCount = nil
    session.mainPowerLost = false
    session.mainPowerFalling = false
    session.mainPowerBackAbove = mainPower.THRESHOLD_VOLTS
    mainPower.resetLatch(mainPowerLatch)
    session.smartfuelMode = nil
    session.smartfuelVoltageFallPerSecond = nil
    session.smartfuelChargeDropPerSecond = nil
    session.fuelPercent = nil
    session.governorMode = nil
    session.governorModeKnown = nil
    session.governorState = nil
    session.flightModeFlags = nil
    session.gpsSats = nil
    session.systemStatus = nil
    session.systemConfig = nil
    gpsSeenHealthy = false
    session.rxMap = nil
    session.telemetrySlots = nil
    session.pidProfile = nil
    session.rateProfile = nil
    session.batteryProfile = nil
    session.adjFunction = nil
    session.adjValue = nil
    session.timerTarget = 300
    session.smartfuelModelType = 0
    session.bblFlags = nil
    session.bblSize = nil
    session.bblUsed = nil
    statsReadInFlight = false
    statsWriteInFlight = false
    blackboxReadInFlight = false
    telemetryConfigReadInFlight = false
    pendingStatsSync = false
    pendingStatsSyncAt = nil
    -- The flight timer is deliberately NOT reset here. Everything above is
    -- per-link state, because a reconnect may be a different aircraft; a flight
    -- in progress is not. Wiping it is what split one flight into two records
    -- on a brief in-flight link drop -- the duration was lost and, past the
    -- count threshold, the same flight was counted twice in stats.flightcount.
    -- flight_timer decides instead: it holds the flight open across a short gap
    -- and closes it for good once the pilot disarms or the gap outlasts its
    -- grace window.
    session.flightResumable = holdingFlight == true
    session.isArmed = nil
    session.telemetryFrameAt = nil
    session.telemetryFcSilent = nil
    telemetryWatchFrom = nil
    session.armDisableFlags = nil
    ensureLocalSmartFuel():reset()
    ensureSmartfuelSensor():reset()
    if telemetrySensors then telemetrySensors.reset() end
    if frskySensors then frskySensors:reset() end
    if elrsSensors then elrsSensors.reset() end
  end

  publish()
end

-- Main power lost (#2358): evaluated on every telemetry tick, after the voltage, current
-- and BEC readings of that tick, so the latch sees each reading (the latch itself is
-- declared with the requires, above setConnected()). Every tick and not only on a voltage
-- change since #2840: the unplug pattern is about time as well as voltage, and a reading
-- that stops changing is what ends a fall that is only a sag.
local function updateMainPower(now)
  local config = session.batteryConfig
  local armed = session.isArmed
  if armed ~= true and armed ~= false then armed = nil end
  local cellCount = tonumber(config and config.cellCount)
  local lost, falling = mainPower.evaluate(
    tonumber(session.voltage), tonumber(session.becVoltage), mainPowerLatch,
    cellCount, tonumber(session.current), now, armed)
  local backAbove = mainPower.backAboveVolts(mainPowerLatch, cellCount)
  if lost ~= session.mainPowerLost or falling ~= session.mainPowerFalling
    or backAbove ~= session.mainPowerBackAbove then
    session.mainPowerLost = lost
    session.mainPowerFalling = falling
    session.mainPowerBackAbove = backAbove
    publish()
  end
end

local function updateVoltage(protocol)
  if not telemetrySensors then return end
  -- Read only while the link is up: a sensor can still answer with the last pack's reading after
  -- the link drops, and the next connection must not judge that pack (audio_events announcePackNotFull).
  local value = nil
  if session.connected then value = telemetrySensors.getValue(protocol, "voltage") end
  if value ~= session.voltage then
    session.voltage = value
    publish()
  end
end

local function updateRfStatusTelemetry(protocol)
  if not telemetrySensors then return end

  local changed = false

  local current = telemetrySensors.getValue(protocol, "current")
  if current ~= session.current then
    session.current = current
    changed = true
  end

  local consumption = telemetrySensors.getValue(protocol, "consumption")
  if consumption ~= session.consumption then
    session.consumption = consumption
    changed = true
  end

  local throttlePercent = telemetrySensors.getValue(protocol, "throttle_percent")
  if throttlePercent ~= session.throttlePercent then
    session.throttlePercent = throttlePercent
    changed = true
  end

  local rpm = telemetrySensors.getValue(protocol, "rpm")
  if rpm ~= session.rpm then
    session.rpm = rpm
    changed = true
  end

  local linkQuality = telemetrySensors.getValue(protocol, "link")
  local linkSource = telemetrySensors.getSource and telemetrySensors.getSource(protocol, "link")
  local linkPercent = linkSource and linkSource.unit and linkSource:unit() == UNIT_PERCENT or false
  if linkPercent ~= session.linkQualityIsPercent then
    session.linkQualityIsPercent = linkPercent
    changed = true
  end
  if linkQuality ~= session.linkQuality then
    session.linkQuality = linkQuality
    changed = true
  end

  if changed then publish() end
end

-- Mirrors the original suite's app/lib/utils.lua getCurrentProfile()/
-- getCurrentRateProfile()/getCurrentBatteryType(): read straight off the
-- FC's own PID/rate/battery-profile telemetry sensor (lib/frsky_sensors.lua
-- labels the native S.Port broadcast; tasks/elrs_sensors.lua's own DIY
-- sensor serves the same appId on CRSF) -- not an MSP poll. Published so
-- app/pages/pids.lua (or any future page) can react to a profile switch
-- without touching tasks/ directly.

-- A PID/rate profile reading is the firmware's 1-based number, unchanged --
-- unlike the battery profile, whose 0-based internal index
-- lib/battery_profile_index.lua converts at this same ingress point, and
-- whose 0 is therefore impossible. Here the firmware reports
-- getCurrentPidProfileIndex() + 1 and getCurrentControlRateProfileIndex() + 1
-- (rotorflight-firmware src/main/telemetry/sensors.c:310-313), so the
-- smallest value it can ever send is 1, and the largest is
-- PID_PROFILE_COUNT / CONTROL_RATE_PROFILE_COUNT -- both 6 or less
-- (src/main/target/common_pre.h:257-261).
--
-- A 0 therefore did not come from the flight controller: it came from a
-- telemetry source that lib/telemetry_sensors.lua resolved but that carries
-- no data. S.Port lists two candidate appIds for both sensors
-- (lib/telemetry_sensors_sport.lua: pid 0x5130/0x5471, rate 0x5131/0x5472)
-- and getSource() latches the first one that resolves, so a slot Ethos
-- discovered before it ever carried a reading holds the suite on a source
-- stuck at 0 -- announceProfile() then speaks that as "Profile 0".
--
-- Rejecting it keeps the last known good value in session instead, which is
-- the same guard the battery profile has had since #2397. (A *nil* reading
-- was already harmless: rememberCurrent() copies nil into previous, so a
-- reconnect that returns the same profile still compares equal and stays
-- silent -- that part is unchanged, only the 0 is new behaviour.)
local function activeProfile1(value)
  local reading = tonumber(value)
  if reading == nil then return nil end
  reading = math.floor(reading)
  if reading >= 1 and reading <= 6 then return reading end
  return nil
end

-- lib/system_status.lua, loaded the first time the FC sends one of its packed
-- words: firmware before MSP API 12.10, or a model without either sensor
-- selected, never needs it.
local systemStatusCodec = nil

-- One packed status word as a plain integer, or nil when there is no reading.
local function readSystemWord(protocol, name)
  local value = telemetrySensors.getValue(protocol, name)
  if value == nil then return nil end
  if not systemStatusCodec then systemStatusCodec = requireModule("lib/system_status.lua") end
  return systemStatusCodec.toRaw(value)
end

-- Decodes the FC's "system_config" sensor into session.systemConfig when its
-- word changes. Returns the current decoded table, or nil when the FC is not
-- sending it (firmware before MSP API 12.10, or the sensor not selected).
local function updateSystemConfig(protocol)
  local raw = readSystemWord(protocol, "system_config")
  if raw == nil then return nil end
  if session.systemConfig == nil or raw ~= session.systemConfig.raw then
    session.systemConfig = systemStatusCodec.decodeConfig(raw)
    publish()
  end
  return session.systemConfig
end

-- The profile numbers come from system_config when the FC sends it, and from
-- the individual pid/rate/battery profile sensors otherwise. Both carry the
-- same 1-based values, so the validation below is shared.
local function updateProfiles(protocol)
  if not telemetrySensors then return end
  local config = updateSystemConfig(protocol)

  local pidProfile = activeProfile1(config and config.pidProfile or telemetrySensors.getValue(protocol, "pid_profile"))
  if pidProfile ~= nil and pidProfile ~= session.pidProfile then
    session.pidProfile = pidProfile
    publish()
  end

  local rateProfile = activeProfile1(config and config.rateProfile or telemetrySensors.getValue(protocol, "rate_profile"))
  if rateProfile ~= nil and rateProfile ~= session.rateProfile then
    session.rateProfile = rateProfile
    publish()
  end

  -- The only 1-based battery-profile value in the whole suite: the FC
  -- reports this sensor as getCurrentBatteryProfileIndex() + 1
  -- (rotorflight-firmware src/main/telemetry/sensors.c:358-359). Converted
  -- here, at its single ingress point, so session.batteryProfile is 0-based
  -- from here on -- every other reader (the SmartFuel packCapacity, the
  -- dashboard selector, the capacity announcement) consumes it as-is.
  -- A tick with no valid reading keeps the last pack, like the pid/rate
  -- profiles above: clearing it would reset SmartFuel, and the next good
  -- reading would reset it again.
  local batteryProfile = batteryProfileIndex.fromTelemetrySensor(config and config.batteryProfile or telemetrySensors.getValue(protocol, "battery_profile"))
  if batteryProfile ~= nil and batteryProfile ~= session.batteryProfile then
    session.batteryProfile = batteryProfile
    if applyActiveProfileCells(session.batteryConfig, batteryProfile) then ensureLocalSmartFuel():reset() end
    publish()
  end
end

-- Decodes the FC's "system_status" sensor (lib/system_status.lua) into
-- session.systemStatus when its word changes. Runs every wakeup tick from
-- updateArmState(), so an unchanged word costs one compare and no
-- allocation. Returns the decoded table, or nil when this tick has no
-- reading (firmware before MSP API 12.10, the sensor not selected, or a
-- missed frame). session.systemStatus keeps the last decoded state either
-- way. The nil return is deliberate: updateArmState() then reads the armflags
-- sensor if there is one, and otherwise leaves session.isArmed unchanged, so
-- a missed frame never flips the arm state.
--
-- gpsCommsLost is added here: the FC clears "GPS healthy" when the module
-- stops talking, so the loss can only be seen as "was healthy earlier this
-- connection, isn't now" (lib/system_alerts.lua).
local function updateSystemStatus(protocol)
  local raw = readSystemWord(protocol, "system_status")
  if raw == nil then return nil end
  if session.systemStatus ~= nil and raw == session.systemStatus.raw then return session.systemStatus end

  local status = systemStatusCodec.decodeStatus(raw)
  if status.gpsHealthy then gpsSeenHealthy = true end
  status.gpsCommsLost = gpsSeenHealthy and not status.gpsHealthy
  session.systemStatus = status
  publish()
  return status
end

-- Bit 0 (ARMED, firmware src/main/fc/runtime_config.h) is the only bit
-- that reflects current arm state -- bits 1 (WAS_EVER_ARMED) and 2
-- (WAS_ARMED_WITH_PREARM) are historical and accumulate over a session,
-- so a whole-byte whitelist (armFlags == 1 or 3) stops matching once
-- either has been set (e.g. PREARM users see 5, then 7 -- both still
-- armed). When the sensor hasn't reported yet (nil), session.isArmed
-- keeps its last known value rather than guessing at one, same "don't
-- overwrite a real reading with a guess" reasoning
-- lib/telemetry_sensors.lua's own miss-retry cache already uses.
--
-- Checked every wakeup tick so arming is detected instantly:
-- - On arming (isArmed -> true): clears mspQueue immediately so in-flight
--   and pending background requests are dropped to prioritize telemetry bandwidth.
-- - On disarm (wasArmed -> false): if handshake elements were cleared during
--   initial arming, automatically resumes runHandshake() so session metadata
--   (API version, FC version, MCU UID, craft name) is established cleanly.
--
-- The ARMED bit comes from system_status when the FC sends it (see
-- updateSystemStatus()), and from the armflags sensor otherwise.
local function updateArmState(protocol, mspQueue)
  if not telemetrySensors then return end

  local isArmed
  local status = updateSystemStatus(protocol)
  if status then
    isArmed = status.armed
  else
    local armFlags = telemetrySensors.getValue(protocol, "armflags")
    if armFlags ~= nil then
      isArmed = (math.floor(armFlags) & 1) == 1
    end
  end
  -- Latch (#2548): a fresh armed answer sets it, a fresh disarmed answer clears
  -- it, and nil leaves it alone -- that nil is the post-disconnect window.
  if isArmed == true then
    session.armedUnconfirmed = true
  elseif isArmed == false then
    session.armedUnconfirmed = false
  end
  if isArmed ~= nil and isArmed ~= session.isArmed then
    local wasArmed = session.isArmed
    session.isArmed = isArmed
    debugLog.print("[session] isArmed changed: " .. tostring(wasArmed) .. " -> " .. tostring(isArmed))
    if isArmed == true then
      if mspQueue then
        -- The link stays up: a request cleared here can still be answered (see Queue:clear).
        mspQueue:clear(true)
      end
    elseif wasArmed == true and session.connected == true then
      if not isHandshakeComplete() then
        debugLog.print("[session] disarmed with pending handshake elements; resuming handshake")
        runHandshake(mspQueue, protocol)
      end
    elseif wasArmed == nil and session.connected == true and not isHandshakeComplete() then
      -- The first reading of this link says disarmed: the wait for it is over
      -- (#2758), so the handshake starts now instead of at the next retry tick.
      runHandshake(mspQueue, protocol)
    end
    publish()
  end

  local armDisableFlags = telemetrySensors.getValue(protocol, "armdisableflags")
  if armDisableFlags ~= nil and armDisableFlags ~= session.armDisableFlags then
    session.armDisableFlags = armDisableFlags
    publish()
  end
end

local function setBatteryProfile(value)
  -- Callers pass the 0-based index they are about to (or just did) write via
  -- MSP 176 -- widgets/dashboard.lua's writeBatteryProfile() sets it from the
  -- selector's own profile.idx, which buildBatteryProfileList() fills from
  -- profiles[0]..profiles[5]. So this validates the base it is given; it
  -- does not guess one. Re-normalizing an already-0-based value here used to
  -- walk session.batteryProfile one pack backwards on every widget write.
  local batteryProfile = batteryProfileIndex.index0(value)
  if batteryProfile == nil then return end
  if batteryProfile == session.batteryProfile then return end
  session.batteryProfile = batteryProfile
  if applyActiveProfileCells(session.batteryConfig, batteryProfile) then ensureLocalSmartFuel():reset() end
  publish()
end

local function updateAdjustment(protocol)
  if not telemetrySensors then return end
  local adjFunction = telemetrySensors.getValue(protocol, "adj_f")
  if adjFunction ~= session.adjFunction then
    session.adjFunction = adjFunction
    publish()
  end

  local adjValue = telemetrySensors.getValue(protocol, "adj_v")
  if adjValue ~= session.adjValue then
    session.adjValue = adjValue
    publish()
  end
end

local function updateEscStatus(protocol)
  if not telemetrySensors then return end
  local word = telemetrySensors.getValue(protocol, "esc_status")
  local signature = telemetrySensors.getValue(protocol, "esc_model")
  if word ~= session.escStatusWord or signature ~= session.escSignature then
    session.escStatusWord = word
    session.escSignature = signature
    publish()
  end
end

local function updateEscTemp(protocol)
  if not telemetrySensors then return end
  local value = telemetrySensors.getValue(protocol, "temp_esc")
  if value ~= session.tempEsc then
    session.tempEsc = value
    publish()
  end
end

local function updateMcuTemp(protocol)
  if not telemetrySensors then return end
  if protocol == "crsf" then return end

  local value = telemetrySensors.getValue(protocol, "temp_mcu")
  if value ~= session.tempMcu then
    session.tempMcu = value
    publish()
  end
end

local function updateBecVoltage(protocol)
  if not telemetrySensors then return end
  local value = telemetrySensors.getValue(protocol, "bec_voltage")
  if value ~= session.becVoltage then
    session.becVoltage = value
    publish()
  end
end

-- The rescue sensor, for a flight controller that sends no System Status word (#2880).
local function updateRescueSensor(protocol)
  if not telemetrySensors then return end
  local value = telemetrySensors.getValue(protocol, "rescue")
  if value ~= session.rescueSensor then
    session.rescueSensor = value
    publish()
  end
end

-- The pack's cell count from telemetry, used by the On Connect pack check when the battery
-- configuration says auto-detect (#2880).
local function updateCellCount(protocol)
  if not telemetrySensors then return end
  local value = telemetrySensors.getValue(protocol, "cell_count")
  if value ~= session.telemetryCellCount then
    session.telemetryCellCount = value
    publish()
  end
end

-- The governor sensor when it is selected, otherwise the governor state field
-- of system_status.
local function updateGovernor(protocol)
  if not telemetrySensors then return end
  local governorState = telemetrySensors.getValue(protocol, "governor")
  if governorState == nil and session.systemStatus then
    governorState = session.systemStatus.governorState
  end
  if governorState ~= session.governorState then
    session.governorState = governorState
    publish()
  end
end

-- Flight-mode flags and satellite count for the dashboard's info panel.
-- Read on the profile cadence: both change slowly, and a model without GPS
-- only costs the miss backoff in lib/telemetry_sensors.lua.
local function updateInfoPanelTelemetry(protocol)
  if not telemetrySensors then return end
  local flags = telemetrySensors.getValue(protocol, "flight_mode")
  if flags ~= nil then flags = math.floor(flags) end
  if flags ~= session.flightModeFlags then
    session.flightModeFlags = flags
    publish()
  end

  local sats = telemetrySensors.getValue(protocol, "gps_sats")
  if sats ~= nil then sats = math.floor(sats) end
  if sats ~= session.gpsSats then
    session.gpsSats = sats
    publish()
  end
end

local function updateFlightTimer(now)
  -- Whether the timer held a flight across the link loss on the previous tick.
  local heldBefore = session.flightResumable == true
  local changed, snapshot, event = flightTimer.update(session.connected, session.isArmed, now)
  local inProgress = flightTimer.inProgress and flightTimer.inProgress(now)
  local finishedFlight = event and (event.finishedSegment or 0) > 0
  local eventOwnerMcuId = flightOwnerMcuId
  local eventOwnerConnectionEpoch = flightOwnerConnectionEpoch
  local eventOwnerCraftName = flightOwnerCraftName

  -- A held flight that meets another flight controller: flight_stats resets its record to that
  -- controller's values, so the record stops being this flight's (#2345).
  if flightOwnerConnectionEpoch and flightOwnerMcuId and session.mcuId
      and session.mcuId ~= flightOwnerMcuId then
    flightCraftSwitched = true
  end
  -- The owner was on an earlier connection, and this connection has not read the same UID yet: the
  -- link may be another flight controller. Its samples are not the owner's until the UID matches.
  local ownerLinkUnconfirmed = flightOwnerMcuId ~= nil and flightOwnerConnectionEpoch ~= nil
      and flightOwnerConnectionEpoch ~= connectionEpoch
      and not (session.handshake.mcuId == true and session.mcuId == flightOwnerMcuId)
  -- flight_stats leaves these samples out of the flight's extremes (lib/flight_stats.lua).
  session.flightLinkUnconfirmed = ownerLinkUnconfirmed
  -- The record as the previous tick left it: this tick's flight_stats update has not run yet.
  -- A flight that closes while its link is unconfirmed is written without statistics (#2345).
  local eventStatsOwned = flightRecord:holdsFlight() and not flightCraftSwitched
      and not ownerLinkUnconfirmed

  -- A close/start tick belongs to the old flight for its event, then to a new
  -- flight for subsequent events. Capture the old owner above before latching
  -- the new flight below.
  if finishedFlight then
    flightOwnerMcuId = nil
    flightOwnerConnectionEpoch = nil
    flightOwnerCraftName = nil
    flightCraftSwitched = false
  end
  if inProgress and not flightOwnerConnectionEpoch then
    flightOwnerConnectionEpoch = connectionEpoch
  end
  -- Only the owning connection can identify a previously unidentified flight.
  if flightOwnerConnectionEpoch == connectionEpoch
      and session.handshake.mcuId == true and session.mcuId then
    flightOwnerMcuId = flightOwnerMcuId or session.mcuId
    flightOwnerMcuIdByConnectionEpoch[connectionEpoch] = flightOwnerMcuId
  end
  -- The name counts only once this connection has read it: session.craftName can still hold the
  -- name of a previous controller until then (#2345).
  if flightOwnerConnectionEpoch == connectionEpoch and session.handshake.craftName == true
      and type(session.craftName) == "string" and session.craftName ~= "" then
    flightOwnerCraftName = flightOwnerCraftName or session.craftName
  end
  if session.handshake.craftName == true and type(session.craftName) == "string" then
    flightCraftNameByConnectionEpoch[connectionEpoch] = session.craftName
  end
  if not finishedFlight then
    eventOwnerMcuId = flightOwnerMcuId
    eventOwnerConnectionEpoch = flightOwnerConnectionEpoch
  end
  -- Recomputed every tick, not only on change: the grace window can expire
  -- while the link stays down, and the log writer has to learn that the flight
  -- can no longer be resumed.
  local resumable = flightTimer.resumable(now)
  if changed or resumable ~= session.flightResumable then
    session.flightResumable = resumable
    session.timerLive = snapshot.timerLive
    session.timerSession = snapshot.timerSession
    session.timerFlightCounted = snapshot.timerFlightCounted
    publish()
  end
  -- Still the same flight after a link loss, not one that closed or began on this tick: flight_stats
  -- keeps its record across the reconnect (#2345).
  session.flightHeld = heldBefore and inProgress == true and not finishedFlight

  if event and eventOwnerConnectionEpoch
      and (event.flightCounted or (event.finishedSegment or 0) > 0) then
    if eventOwnerMcuId then
      flightOwnerMcuIdByConnectionEpoch[eventOwnerConnectionEpoch] = eventOwnerMcuId
    end
    -- A held flight keeps its owner's name across a reconnect, as it keeps the UID above.
    if eventOwnerCraftName then
      flightCraftNameByConnectionEpoch[eventOwnerConnectionEpoch] = eventOwnerCraftName
    end
    local pending = pendingFlightStats[eventOwnerConnectionEpoch]
    if not pending then
      pending = { flightcount = 0, totalflighttime = 0 }
      pendingFlightStats[eventOwnerConnectionEpoch] = pending
    end
    if event.flightCounted then pending.flightcount = pending.flightcount + 1 end
    if event.finishedSegment and event.finishedSegment > 0 then
      pending.lastflighttime = event.session or event.finishedSegment
      pending.totalflighttime = pending.totalflighttime + event.finishedSegment
    end
  end

  -- The flight log (#2345): one line per finished flight, under the model the flight was flown as.
  -- The line is copied now, while the record still holds this flight, and written once its owning
  -- connection has confirmed its UID (below), like the stats. Statistics that do not belong to the
  -- flight are left out, so the line is written in the five-column form. The flight log settings
  -- decide at the flight's end whether it is logged at all: the log switched off, or an arm shorter
  -- than the minimum flight length, writes no line.
  local logThisFlight, notLoggedReason = false, nil
  if finishedFlight then
    local logEnabled, logMinSeconds = settingsStore.read(settingsStore.flightLogPolicy)
    logThisFlight, notLoggedReason = flightLog.shouldLog(event.finishedSegment, logEnabled, logMinSeconds)
  end
  if finishedFlight and not logThisFlight then
    debugLog.print("[session] flight log: flight not logged (" .. tostring(notLoggedReason) .. ")")
  elseif finishedFlight then
    if eventOwnerConnectionEpoch then
      local lines = pendingFlightLog[eventOwnerConnectionEpoch] or {}
      pendingFlightLog[eventOwnerConnectionEpoch] = lines
      lines[#lines + 1] = flightLog.entry(event, eventOwnerCraftName, eventStatsOwned and flightRecord or nil)
    else
      debugLog.print("[session] flight log: finished flight has no owning connection, not written")
    end
  end

  -- Drain only events for a connection whose UID has been confirmed. Entries
  -- from an earlier unidentified connection deliberately remain unresolved;
  -- a later FC's handshake is not evidence of their owner.
  if session.handshake.mcuId == true and session.mcuId then
    if flightOwnerConnectionEpoch == connectionEpoch then
      flightOwnerMcuIdByConnectionEpoch[connectionEpoch] =
        flightOwnerMcuIdByConnectionEpoch[connectionEpoch] or flightOwnerMcuId or session.mcuId
    elseif finishedFlight and eventOwnerConnectionEpoch == connectionEpoch then
      flightOwnerMcuIdByConnectionEpoch[connectionEpoch] =
        flightOwnerMcuIdByConnectionEpoch[connectionEpoch] or eventOwnerMcuId or session.mcuId
    elseif pendingFlightStats[connectionEpoch] then
      -- The flight may already have ended before this connection's UID reply.
      -- Its epoch still proves the pending events belong to this connection.
      flightOwnerMcuIdByConnectionEpoch[connectionEpoch] =
        flightOwnerMcuIdByConnectionEpoch[connectionEpoch] or session.mcuId
    end
  end
  -- Before the stats drain below: that drain clears the UID of the connections it settles.
  for ownerEpoch, lines in pairs(pendingFlightLog) do
    local ownerName = flightCraftNameByConnectionEpoch[ownerEpoch]
    if flightOwnerMcuIdByConnectionEpoch[ownerEpoch] and ownerName ~= nil then
      pendingFlightLog[ownerEpoch] = nil
      for _, entry in ipairs(lines) do
        if entry.craftName == nil then entry.craftName = ownerName end
        local logged, reason = flightLog.writeEntry(entry)
        if not logged then
          debugLog.print("[session] flight log: line not written (" .. tostring(reason) .. ")")
        end
      end
    end
  end
  for ownerEpoch, pending in pairs(pendingFlightStats) do
    local ownerMcuId = flightOwnerMcuIdByConnectionEpoch[ownerEpoch]
    -- A refused write waits for its deadline: otherwise every tick loads, copies and writes again,
    -- for as long as the card refuses (#2923 review).
    if ownerMcuId and (pending.retryAt == nil or os.clock() >= pending.retryAt) then
      local ownerPreferences, ownerPreferencesFile
      local ownerIsConnectedModel = session.modelPreferencesMcuId == ownerMcuId
      if ownerIsConnectedModel then
        ownerPreferences, ownerPreferencesFile = session.modelPreferences, session.modelPreferencesFile
      else
        ownerPreferences, ownerPreferencesFile = ensureModelPreferences().load(ownerMcuId)
      end
      -- The stats go into a copy, and the copy is written. Nothing is applied in memory and nothing
      -- is cleared until the write has gone through: a refused write keeps the pending stats, and
      -- the next flush adds them once to the preferences that were left unchanged (no double count).
      local stats = ensureModelPreferences().stats(ownerPreferences)
      stats.flightcount = (tonumber(stats.flightcount) or 0) + pending.flightcount
      if pending.lastflighttime then
        stats.lastflighttime = pending.lastflighttime
        stats.totalflighttime = (tonumber(stats.totalflighttime) or 0) + pending.totalflighttime
      end
      local updated = ensureModelPreferences().setStats(ensureModelPreferences().clone(ownerPreferences), stats)
      local written = ownerPreferencesFile ~= nil
        and ensureModelPreferences().save(ownerPreferencesFile, updated) ~= false
      if not written then
        pending.retryAt = os.clock() + FLIGHT_STATS_RETRY_S
        if not pending.reported then
          pending.reported = true
          print("[session] flight stats not saved: the model preferences write was refused, kept for the next flush")
        end
      else
        if ownerIsConnectedModel then
          session.modelPreferences = updated
          updateModelSnapshots()
          publish()
        end
        pendingFlightStats[ownerEpoch] = nil
        -- The UID also keys the flight-log rows still waiting for this connection's craft name
        -- (see the drain above). Release it only when no such row is left.
        if flightOwnerConnectionEpoch ~= ownerEpoch and pendingFlightLog[ownerEpoch] == nil then
          flightOwnerMcuIdByConnectionEpoch[ownerEpoch] = nil
        end
        if pending.lastflighttime and session.connected == true and session.mcuId == ownerMcuId then
          scheduleStatsSync(1)
        end
      end
    end
  end

  if not inProgress then
    flightOwnerMcuId = nil
    flightOwnerConnectionEpoch = nil
    flightOwnerCraftName = nil
  end

  if not session.connected and not inProgress then
    clearAircraftIdentity()
  end
end

local function onModelStatsUpdate(payload)
  if type(payload) ~= "table" or type(payload.stats) ~= "table" then return end
  if not session.mcuId or payload.mcuId ~= session.mcuId then return end
  loadModelPreferences()
  session.modelPreferences = ensureModelPreferences().setStats(session.modelPreferences, payload.stats)
  saveModelPreferences()
  scheduleStatsSync(0)
end

bus.subscribe("model.stats.update", onModelStatsUpdate)

local function onModelTimerUpdate(payload)
  if type(payload) ~= "table" then return end
  if not session.mcuId or payload.mcuId ~= session.mcuId then return end
  loadModelPreferences()
  session.modelPreferences = ensureModelPreferences().setTimerTarget(session.modelPreferences, payload.flighttime)
  saveModelPreferences()
end

bus.subscribe("model.timer.update", onModelTimerUpdate)

local function onModelSmartfuelTypeUpdate(payload)
  if type(payload) ~= "table" then return end
  if not session.mcuId or payload.mcuId ~= session.mcuId then return end
  loadModelPreferences()
  session.modelPreferences = ensureModelPreferences().setSmartfuelModelType(session.modelPreferences, payload.smartfuelModelType)
  saveModelPreferences()
  updateModelSnapshots()
  publish()
end

bus.subscribe("model.smartfuel_type.update", onModelSmartfuelTypeUpdate)

-- A manufacturer page that has read its ESC's limit, or the Preferences row, hands the figure
-- here. Only a changed figure is written: a page reads the limit on every visit (#2355).
local function onModelEscCurrentLimitUpdate(payload)
  if type(payload) ~= "table" then return end
  if not session.mcuId or payload.mcuId ~= session.mcuId then return end
  loadModelPreferences()
  local before = session.modelPreferences
  local updated
  if payload.forget then
    -- A page clears only a figure that a page stored. The figure the pilot typed in on
    -- Setup > Power > Preferences stays when the ESC page reports no limit (#2744). A different
    -- limit that a page reads replaces it, as a page's figure (see the write below).
    if ensureModelPreferences().escCurrentLimitOrigin(before) ~= "page" then return end
    updated = ensureModelPreferences().setEscCurrentLimit(before, nil)
  else
    updated = ensureModelPreferences().setEscCurrentLimit(before, payload.amps, payload.origin)
  end
  -- The same figure with another origin is still a change: the pilot typing in the figure a page
  -- stored makes it the pilot's (#2744).
  if ensureModelPreferences().escCurrentLimit(updated) == session.escCurrentLimit
    and ensureModelPreferences().escCurrentLimitOrigin(updated) == ensureModelPreferences().escCurrentLimitOrigin(before) then
    return
  end
  session.modelPreferences = updated
  -- A refused write leaves the figure not on file: the figure before it stays, and the next page
  -- visit hands the new one over again, so the write is tried again (#2658).
  if not writeModelPreferences() then
    session.modelPreferences = before
    print("[session] ESC current limit not saved: the model preferences write was refused")
  end
  updateModelSnapshots()
  publish()
end

bus.subscribe("model.esc_current_limit.update", onModelEscCurrentLimitUpdate)

-- Setup > Power > Alerts writes the model file itself. The cache here must take the same values,
-- or the next save from this task would write the old BEC/RX alerts back.
local function onModelPowerAlertsUpdate(payload)
  if type(payload) ~= "table" or type(payload.alerts) ~= "table" then return end
  if not session.mcuId or payload.mcuId ~= session.mcuId then return end
  loadModelPreferences()
  session.modelPreferences = modelPreferences.setPowerAlerts(session.modelPreferences, payload.alerts)
  updateModelSnapshots()
  publish()
end

bus.subscribe("model.power_alerts.update", onModelPowerAlertsUpdate)

-- Setup > Power > Battery / SmartFuel each write straight to the FC (see
-- app/pages/power_battery.lua and app/pages/power_smartfuel.lua's own
-- onSaved hooks), but session.batteryConfig/smartfuelMode were only ever
-- fetched once, at connect (see runHandshake() above) and never re-polled
-- -- without this, SmartFuel (and anything else reading session.batteryConfig,
-- e.g. the dashboard) kept computing off the pre-edit values for the rest
-- of the connection.
local function onBatteryConfigSaved()
  if not session.connected then return end
  bus.publish("msp.request", ensureMspBattery().buildBatteryConfigReadMessage(function(data)
    applyActiveProfileCells(data, session.batteryProfile)
    session.batteryConfig = data
    session.handshake.batteryConfig = true
    -- The local estimator's chargeLevel/initialChargeLevel were seeded
    -- against the *old* min/full cell voltage, and update()'s own clamp
    -- only ever lets fuel fall, never rise -- without a reset, a saved
    -- change here could never be reflected upward for the rest of this
    -- connection.
    ensureLocalSmartFuel():reset()
    publish()
  end, function(reason)
    -- The saved change stays unconfirmed and session.batteryConfig keeps the
    -- pre-edit values, so say so rather than leaving the page looking as if
    -- the re-read had succeeded. ("cleared" is a transport swap, already
    -- logged by the queue itself.)
    if reason ~= "cleared" then
      debugLog.print("[session] BATTERY_CONFIG re-read failed: " .. tostring(reason))
    end
  end))
end
bus.subscribe("battery.config.saved", onBatteryConfigSaved)

local function onSmartfuelConfigSaved()
  if not session.connected then return end
  bus.publish("msp.request", ensureMspBattery().buildSmartfuelConfigReadMessage(function(data)
    session.smartfuelMode = data.mode
    session.smartfuelVoltageFallPerSecond = data.voltageFallPerSecond
    session.smartfuelChargeDropPerSecond = data.chargeDropPerSecond
    session.handshake.smartfuelConfig = true
    ensureLocalSmartFuel():reset()
    publish()
  end, function()
    session.smartfuelMode = 0
    session.handshake.smartfuelConfig = true
    ensureLocalSmartFuel():reset()
    publish()
  end))
end
bus.subscribe("smartfuel.config.saved", onSmartfuelConfigSaved)

-- The payload names the connection the save was sent on (configuration page: the epoch taken
-- before its writes). A save acknowledged after a reconnect was written to the previous controller:
-- its name must not become this connection's name. A payload without an epoch is refused too.
local function onCraftNameSaved(payload)
  if not session.connected then return end
  local name, saveEpoch = payload, nil
  if type(payload) == "table" then name, saveEpoch = payload.name, payload.connectionEpoch end
  if saveEpoch ~= connectionEpoch then return end
  if type(name) ~= "string" or name == "" then return end
  session.craftName = name
  -- Saved to this connection's controller, so the name is known here now (see updateFlightTimer).
  session.handshake.craftName = true
  recordCraftName()
  if settingsStore.read(settingsStore.syncNameEnabled) and model and model.name
    and session.craftName and session.craftName ~= "" then
    if not originalModelName then
      local ok, current = pcall(model.name)
      if ok then originalModelName = current end
    end
    pcall(model.name, session.craftName)
  end
  publish()
end
bus.subscribe("craft.name.saved", onCraftNameSaved)

-- The Setup Wizard's Receiver step changed the RX map (in the FC's RAM; the
-- wizard saves or reverts it). The FC uses the new map straight away, so the
-- local copy behind the throttle and switch signals follows it now rather
-- than at the next connect.
local function onRxMapSaved(map)
  if not session.connected or type(map) ~= "table" then return end
  local copy = {}
  for k, v in pairs(map) do copy[k] = v end
  session.rxMap = copy
  publish()
end
bus.subscribe("rx.map.saved", onRxMapSaved)

-- If the FC computes smartfuel itself (smartfuelMode > 0), just mirror its
-- broadcast sensor. Otherwise run the local sigmoid/slew estimator
-- (lib/smartfuel_calc.lua) against live voltage/consumption telemetry.
-- Either way the result gets the same "reserve" remap
-- (lib/smartfuel_reserve.lua) so 0% means "at the FC's configured warning
-- threshold", not "at absolute-empty".
--
-- Self-caught bug: the "Smart Fuel" DIY sensor used to only get pushed to
-- in the mode == 0 (local-calc) branch, on the assumption that mode > 0
-- meant a native sensor already existed for anyone else to read. That's
-- not how the original suite's own tasks/scheduler/sensors/smart.lua
-- works: it calls createOrUpdateSensor() for its "Smart Fuel" sensor
-- unconditionally every wakeup, regardless of mode -- mode only selects
-- which *input* feeds the value (mirror the FC's raw broadcast, or run
-- the local estimator), never whether the app's own labelled sensor gets
-- created. Matched that here: smartfuelSensor:set() now always runs, so
-- "Smart Fuel" shows up as a real sensor either way (mirroring
-- lib/diy_sensor.lua's own existing-sensor check means this is a no-op
-- write rather than a duplicate if something else also broadcasts at the
-- same appId).
-- The local estimator's inputs, refilled every 0.5 s: SmartFuel:update() reads
-- them and keeps none.
local fuelInputs = {}

local function updateFuel(protocol)
  if not telemetrySensors then return end
  if session.smartfuelMode == nil or not session.batteryConfig then
    return
  end

  local bc = session.batteryConfig
  local percent
  -- Set by the local estimator when a nil answer is only a re-settling, not missing data.
  local settling

  if session.smartfuelMode > 0 then
    local raw = telemetrySensors.getValue(protocol, "smartfuel")
    if raw then
      percent = ensureSmartfuelReserve().applyPercent(raw, bc.consumptionWarningPercentage)
    end
  else
    local inputs = fuelInputs
    inputs.voltage = telemetrySensors.getValue(protocol, "voltage")
    inputs.consumption = telemetrySensors.getValue(protocol, "consumption")
    inputs.cellCount = bc.cellCount
    inputs.minV = bc.vbatMinCell
    inputs.fullV = bc.vbatFullCell
    -- session.batteryProfile is the internal 0-based index. Shared with the dashboard theme
    -- contract, so a theme's suite.state.batteryCapacity is the capacity SmartFuel uses.
    inputs.packCapacity = batteryProfileIndex.capacity(bc, session.batteryProfile)
    inputs.voltageFallPerSecond = session.smartfuelVoltageFallPerSecond
    inputs.chargeDropPerSecond = session.smartfuelChargeDropPerSecond
    inputs.warningPercent = bc.consumptionWarningPercentage
    inputs.isArmed = session.isArmed
    percent, settling = ensureLocalSmartFuel():update(inputs)
  end

  -- A nil while the estimator re-settles (after disarm the pack voltage rises as the
  -- load goes away, and the estimate starts again) is not "no data". Writing it would
  -- reset the Ethos sensor, which then shows as lost.
  --   * settling == true  → re-push the last known value so Ethos never goes quiet
  --     for more than STALE_REFRESH_SECONDS (2.0 s), which is well under the 4.0 s
  --     lost-sensor threshold. Also keep session.fuelPercent so widgets keep their
  --     last reading during the re-settle window.
  --   * settling == nil (real missing input) → clear the sensor as before.
  if percent == nil and settling then
    ensureSmartfuelSensor():refresh()
  else
    ensureSmartfuelSensor():set(percent, session.connected)
    if percent ~= session.fuelPercent then
      if session.fuelPercent == nil and percent ~= nil then
        debugLog.print("[session] fuelPercent now available: " .. tostring(percent) .. "% (mode=" .. tostring(session.smartfuelMode) .. ")")
      end
      session.fuelPercent = percent
      publish()
    end
  end
end

-- Set by onModelSwitch(), cleared by the wakeup that acts on it.
local modelSwitched = false

-- Ethos switched to another model while this module stayed loaded. The next
-- wakeup takes the link as down for one tick, so everything known about the old
-- aircraft goes through the normal disconnect even when the new model's link is
-- already up by then.
local function onModelSwitch()
  modelSwitched = true
  -- The name belongs to the model that was left: restoring it on that
  -- disconnect would rename the model that is active now.
  originalModelName = nil
  tlm = system.getSource({category = CATEGORY_SYSTEM_EVENT, member = TELEMETRY_ACTIVE})
end

-- Queues an MSP request for the owed arming release. Module level, so the wakeup does
-- not allocate a closure every tick.
local function publishMspRequest(message)
  bus.publish("msp.request", message)
end

local function wakeup(mspQueue, protocol, transport, simSensors, moduleNumber)
  local now = os.clock()
  local telemetryActive = tlm and tlm:state()

  -- Ethos's own TELEMETRY_ACTIVE flag can flap in the simulator -- override
  -- it with the sensor editor's "Telemetry State" switch instead whenever
  -- one is available (tasks/background.lua only ever passes simSensors
  -- when isSim), matching that original suite's own tasks/tasks.lua
  -- comment calling out exactly this flapping.
  if isSim and simSensors then
    telemetryActive = simSensors.telemetryState()
  end

  if modelSwitched then
    modelSwitched = false
    telemetryActive = false
    -- A flight still open belongs to the aircraft that was left. End it as a
    -- disarm would, while that aircraft's identity is known: the disconnect
    -- below would otherwise hold both for the next link to resume, and that
    -- link is another aircraft.
    if flightTimer.inProgress(now) then
      session.connected = true
      session.isArmed = false
      updateFlightTimer(now)
    end
    session.armedUnconfirmed = false
    publish()
  end

  if protocol ~= session.mspTransport then
    session.mspTransport = protocol
    publish()
  end

  -- A route (protocol and RF module bay) that changes while telemetry stays up is a new route to a
  -- possibly new controller. The MCU id read on the old route is not this route's: the id is read
  -- again here, so the arming lib never pairs the old id with the new route (#2967 review).
  local route = tostring(protocol) .. "/" .. tostring(moduleNumber)
  if route ~= session.mspRoute then
    session.mspRoute = route
    if session.handshake then
      session.handshake.mcuId = nil
      -- The name belongs to the controller the id was read from, so it is read again too.
      session.handshake.craftName = false
    end
    session.craftName = nil
    -- The arm state read on the old route is not this route's (CodeRabbit, #2967): the disconnect
    -- resets it the same way, and Save stays off until the new controller reports its own.
    session.isArmed = nil
    -- A read still out on the old route is not waited for: its answer is not taken (see below).
    handshakeInFlight.mcuId = false
    handshakeInFlight.craftName = false
  end

  if telemetryActive ~= session.connected then
    -- Before the disconnect clears the queue: a save's failure callback runs during that clear
    -- and must find no identified controller, so its release is owed on the link, not queued.
    if telemetryActive ~= true then armingDisabled.setLink(protocol, moduleNumber, nil) end
    setConnected(telemetryActive == true, mspQueue, protocol)
  end

  -- A release the link refused (#2949) is resent from here, not from the page that sent
  -- it: that page may be closed by now, and the flight controller would stay blocked. The
  -- release goes only out on the link and to the flight controller that took the block
  -- (lib/msp_arming_disabled.lua). It is set after the disconnect above: that resets the
  -- handshake, so after a model switch no identity is set until the new board has answered
  -- its own handshake, and no release goes to the new model. The retained session.mcuId
  -- (kept while a flight is open) is not used here.
  armingDisabled.setLink(protocol, moduleNumber,
    session.handshake.mcuId == true and session.mcuId or nil)
  if session.connected == true then armingDisabled.retryOwed(publishMspRequest) end

  -- Only affects which lib/telemetry_sensors.lua candidate table these
  -- lookups resolve against -- real transport-format gates below (the
  -- protocol == "crsf" check around ELRS custom-telemetry frame popping)
  -- keep using the real `protocol`, since that describes actual wire
  -- behaviour, not sensor-value lookup.
  local sensorProtocol = isSim and "sim" or protocol

  if session.connected then
    updateArmState(sensorProtocol, mspQueue)
  end

  -- If any handshake queries were cleared by an early arming transition,
  -- or if packets were lost during initial connect, retry pending items
  -- periodically while connected and disarmed. Skipped once API_VERSION has
  -- been answered as incompatible (issue #2362): the handshake can then never
  -- complete, so the 2s tick would only re-enter runHandshake() to hit its own
  -- version gate and return -- a no-op every 2s for the lifetime of the link.
  if session.connected and session.isArmed ~= true and not isHandshakeComplete()
      and session.apiVersionSupported ~= false then
    if shouldRunScheduled("handshake_retry", 2.0, now) then
      runHandshake(mspQueue, protocol)
    end
  end

  -- apiVersionSupported ~= false (not runHandshake()'s one-time reads,
  -- which must still run in order to determine this in the first place --
  -- only this block, everything below that re-issues MSP requests on
  -- every interval for as long as connected) -- so nil (still unread,
  -- give it a chance) and true (confirmed compatible) both proceed as
  -- before, but a confirmed-incompatible FC (wrong family, or the right
  -- family but too old -- see lib/msp_api_version.lua's
  -- classifyUnsupported()) stops here. Self-caught live: talking to a
  -- Wingflight FC with an rfsuite build left the radio visibly sluggish --
  -- every one of these MSP reads/re-reads (telemetry/profiles/governor/
  -- adjustment/blackbox, telemetry_config retried every
  -- TELEMETRY_CONFIG_RETRY_INTERVAL for as long as session.telemetrySlots
  -- stays nil, frsky provision retried similarly) was failing or timing
  -- out against firmware that can never answer them, and mspQueue retries
  -- each one internally before giving up -- constant, pointless churn.
  -- session.connected itself stays true throughout (still a real
  -- telemetry link -- see setConnected()), and apiVersionSupported resets
  -- to nil on disconnect (setConnected(false) below), so this
  -- automatically "starts over" and gives the next connection a fresh
  -- chance the moment there's a genuine link-loss/reconnect, not just a
  -- one-way latch.
  if SENSOR_CHECKS_ENABLED and session.apiVersionSupported ~= false then
    if shouldRunScheduled("telemetry", TELEMETRY_VALUE_INTERVAL, now) then
      updateVoltage(sensorProtocol)
      updateRfStatusTelemetry(sensorProtocol)
      updateEscTemp(sensorProtocol)
      updateEscStatus(sensorProtocol)
      updateMcuTemp(sensorProtocol)
      updateBecVoltage(sensorProtocol)
      updateMainPower(now)
      updateRescueSensor(sensorProtocol)
      updateCellCount(sensorProtocol)
      updateFuel(sensorProtocol)
    end

    if shouldRunScheduled("profiles", PROFILE_INTERVAL, now) then
      updateProfiles(sensorProtocol)
      updateGovernor(sensorProtocol)
      updateInfoPanelTelemetry(sensorProtocol)
    end

    if shouldRunScheduled("adjustment", ADJUSTMENT_INTERVAL, now) then
      updateAdjustment(sensorProtocol)
    end

    if shouldRunScheduled("blackbox", BLACKBOX_INTERVAL, now) then
      updateBlackboxSummary(mspQueue)
    end

    if session.connected and session.isArmed ~= true and not session.telemetrySlots
        and shouldRunScheduled("telemetry_config", TELEMETRY_CONFIG_RETRY_INTERVAL, now) then
      requestTelemetryConfig(mspQueue, protocol)
    end

    if session.connected and session.telemetrySlots and protocol == "sport" and not isSim
        and shouldRunScheduled("frsky_provision", FRSKY_PROVISION_RETRY_INTERVAL, now) then
      provisionFrskySensors(protocol)
    end

    if protocol == "crsf" and session.connected and shouldRunScheduled("elrs", ELRS_SENSOR_INTERVAL, now) then
      -- A capped drain (see tasks/elrs_sensors.lua's MAX_FRAMES_PER_WAKEUP)
      -- left frames queued: run again next tick rather than in 0.18s.
      local retry, frameAt = ensureElrsSensors().wakeup(transport, session.telemetrySlots,
        session.apiVersionMajor, session.apiVersionMinor)
      if frameAt then session.telemetryFrameAt = frameAt end
      if retry then
        nextScheduledAt.elrs = nil
      end
    end
  end

  watchFlightControllerTelemetry(now, protocol)
  updateFlightTimer(now)
  local flightPhase = flightRecord:update(session, liveSensors.read, now)
  if flightPhase ~= session.flightState then
    session.flightState = flightPhase
    publish()
  end

  if pendingStatsSync and pendingStatsSyncAt and now >= pendingStatsSyncAt then
    pendingStatsSync = false
    pendingStatsSyncAt = nil
    syncStatsWithFc(mspQueue)
  end

  -- Single flush point for every publish() this tick coalesced (including
  -- ones queued by mspQueue callbacks that fired during this same
  -- background-task tick, before scheduler:wakeup() reached this task --
  -- see tasks/background.lua's taskWakeup(): processQueue() always runs
  -- first). Session runs at a 0.05s scheduler interval, so anything marked
  -- dirty outside this tick (e.g. from a "battery.config.saved" handler
  -- firing off the app's own event, not this task's) is still picked up
  -- within ~50ms on the next tick.
  if dirty then
    dirty = false
    flush()
  end
end

local function setTelemetrySensors(instance)
  telemetrySensors = instance
end

return {
  wakeup = wakeup,
  onModelSwitch = onModelSwitch,
  setTelemetrySensors = setTelemetrySensors,
  setBatteryProfile = setBatteryProfile,
  isHandshakeComplete = isHandshakeComplete,
}
