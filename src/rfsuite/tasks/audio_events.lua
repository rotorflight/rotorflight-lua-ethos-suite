-- Lightweight session-driven audio events.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local batteryProfileIndex = requireModule("lib/battery_profile_index.lua")
local engineType = requireModule("lib/engine_type.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local mainPower = requireModule("lib/main_power.lua")

local audio_events = {}

local events = nil
local timer = nil
local session = {}
local previous = {}
local initialized = false
-- True from the first disconnected tick of an outage until the next connected
-- tick. The state reset of the falling edge runs once under it, not on every
-- tick while the link is down.
local disconnectApplied = false
local adjWavs = nil

local lastAlertAt = {}
-- Whether the pack has read a real voltage at any point in the current run.
-- The main-power test below needs it: a model whose pack is not measured at
-- all would otherwise look exactly like one whose pack has gone.
-- True between a main-power alert actually playing and the pack coming back,
-- so the recovery is only announced for an episode that was announced lost.
local mainPowerLostActive = false
-- When the pack first read below the warning cell voltage in the current
-- run, for the hold filter in announceVoltage(). nil while the reading is
-- at or above the threshold (or before a first below-threshold reading).
local lowVoltageHoldStart = nil
-- The moment a telemetry loss that was announced happened, or nil while nothing
-- is outstanding. This is what gates the recovery on the *initial* loss rather
-- than on the flight controller answering again: a model that answers is told it recovered
-- only if it was told it was lost, and only while that loss still belongs to
-- this flight (issue #2311).
local connectionLostAt = nil
-- lib/system_alerts.lua, loaded once the FC's system_status or system_config
-- first arrives (firmware before MSP API 12.10 sends neither).
local systemAlerts = nil
-- lib/system_alerts.lua rule id -> {reported, pending, since}: the state last
-- announced, and a change waiting out the rule's debounce.
local alertState = {}
-- Minimum gap between "control limit" callouts while the controls keep
-- hitting their limit.
local CONTROL_LIMIT_REPEAT_SECONDS = 3
-- What separates "the pack is gone" from "the pack is low" is decided in
-- lib/main_power.lua (the 1.0 V test the EdgeTX suite's lib/audio.lua uses,
-- plus a per-cell threshold and the unplug pattern since #2840); this task
-- only reads the published flags.
-- How often a main-power alert repeats while the pack stays gone.
local MAIN_POWER_REPEAT_SECONDS = 10
-- The sound each main-power announcement would like the sound packs to gain,
-- with the files every shipped pack already carries as the fallback. The
-- EdgeTX suite does the same, for the same reason: every shipped file names a
-- different event, so a pack without the dedicated word says the nearest one
-- rather than nothing. (pkg, file) in play order; resolved once per
-- announcement by firstResolvedSound().
local MAIN_POWER_LOST_SOUNDS = {
  {"status", "alerts/mainpower.wav"},
  {"status", "alerts/lowbat.wav"},
  {"status", "alerts/lowvoltage.wav"},
}
local MAIN_POWER_OK_SOUNDS = {
  {"status", "alerts/mainpowerok.wav"},
  {"events", "alerts/battery.wav"},
}
-- How long a telemetry loss stays eligible for a recovery announcement. Past
-- it the pending flag is dropped without a word: a model that answers again a
-- quarter of an hour later is a new flight, and "telemetry recovered" belongs
-- to the one that was interrupted. The same window and the same reasoning as
-- the EdgeTX suite's lib/audio.lua (CONNECTION_RECOVERY_WINDOW). It is
-- deliberately not tasks/flight_timer.lua's RECONNECT_GRACE_SECONDS, which
-- decides whether two records are one flight and answers a different question.
local CONNECTION_RECOVERY_WINDOW = 120
-- The word each half of the announcement would like the sound packs to gain.
-- No pack carries either one yet, and neither has a neighbour worth borrowing:
-- every shipped alert names a different event, and saying a lost link in the
-- words of an empty battery is worse than saying nothing -- the same reasoning
-- the EdgeTX suite's lib/audio.lua gives for its own two connection sounds
-- (CONNECTION_LOST_SOUND, CONNECTION_OK_SOUND). So the haptic in
-- announceTelemetryLost()/announceTelemetryRecovered() is what the pilot gets
-- today and the file is what he gets once a pack carries it.
local TELEMETRY_LOST_SOUNDS = {
  {"events", "alerts/telemetrylost.wav"},
}
local TELEMETRY_OK_SOUNDS = {
  {"events", "alerts/telemetryok.wav"},
}
-- A flight's Tune Advisor data written to the radio (tasks/tune_history.lua
-- publishes "tune_history.saved"). Until then it is only in the flight
-- controller's RAM, so this is the pilot's cue that the pack can come out.
local TUNE_SAVED_SOUNDS = {
  {"events", "alerts/tunesaved.wav"},
}
-- How long "Tune data saved" holds the speaking gate
local TUNE_SAVED_SPEAK_SECONDS = 1.5
-- Set by the save, cleared once spoken (or dropped with the setting off)
local tuneSavedPending = false
local craftNameAnnounced = false
-- On Connect (#2880, as the EdgeTX suite). Each is latched per connection and cleared on a
-- disconnect: the connected pack's profile is spoken once, the pack is judged once, and the
-- SmartFuel level is spoken once.
local batteryProfileAnnounced = false
local packJudged = false
local packVerdict = nil
local packPerCell = nil
local packVoltage = nil
local packSpoken = false
local initialFuelAnnounced = false
local initialFuelWaitUntil = nil
local lastSmartfuelAnnounced = nil
-- Whether a numeric fuel reading has been evaluated yet, as opposed to merely
-- being present. See announceSmartfuel() for why the two are not the same thing.
local fuelEvaluated = false
local lastLowFuelAnnounced = false
local lastLowFuelRepeatAt = 0
local lastLowFuelRepeatCount = 0
local pendingAdjFunction = false
-- When the adjustment last moved without having been spoken yet, or nil while
-- nothing is waiting. See announceAdjustment().
local adjChangedAt = nil
-- How long an in-flight adjustment has to stand still before it is spoken
-- (issue #2315). The flight controller steps a held trim switch every 200 ms
-- (rotorflight-firmware src/main/fc/rc_adjustments.c, REPEAT_DELAY), so a
-- window above that is what turns a burst of clicks into one announcement.
local ADJ_SETTLE_SECONDS = 0.35
local speakingUntil = 0
-- The same deadline, but kept through a disconnect, which resets speakingUntil:
-- a callout queued before the link went is still playing. announceTuneSaved()
-- waits for it too. Reset by audio_events.reset().
local spokenUntil = 0
-- State changes that had to wait for the speaking gate in the current tick.
-- Their key is left out of `previous` by rememberCurrent(), so the same change
-- is compared again on the next tick and spoken then (issue #2503). Cleared by
-- rememberCurrent().
local holdPrevious = {}
-- The armed state as the task last saw it, not held back by holdPrevious. The
-- telemetry-lost alert reads this, so a waiting arming announcement cannot hide an
-- armed model from it.
local lastSeenArmed = nil
local rollingSamples = {}
local timerTriggered = false
local timerLastBeep = nil
local timerPreLastBeep = nil

local SPEAK_WAV_SECONDS = 0.45
local SPEAK_NUM_SECONDS = 0.6

local GOVERNOR_FILES = {
  [0] = "off.wav",
  [1] = "idle.wav",
  [2] = "spoolup.wav",
  [3] = "recovery.wav",
  [4] = "active.wav",
  [5] = "thr-off.wav",
  [6] = "lost-hs.wav",
  [7] = "autorot.wav",
  [8] = "bailout.wav",
  [9] = "bypass.wav",
  [100] = "disabled.wav",
  [101] = "disarmed.wav",
}

-- The setting that switches each governor state on or off (#2880). Only the states with a sound.
local GOVERNOR_STATE_KEYS = {
  [0] = "governor_state_off",
  [1] = "governor_state_idle",
  [2] = "governor_state_spoolup",
  [3] = "governor_state_recovery",
  [4] = "governor_state_active",
  [5] = "governor_state_thr_off",
  [6] = "governor_state_lost_hs",
  [7] = "governor_state_autorot",
  [8] = "governor_state_bailout",
  [9] = "governor_state_bypass",
}

local SMARTFUEL_THRESHOLDS = {
  [0] = {100, 10},
  [5] = {95, 90, 85, 80, 75, 70, 65, 60, 55, 50, 45, 40, 35, 30, 25, 20, 15, 10, 5},
  [10] = {100, 90, 80, 70, 60, 50, 40, 30, 20, 10},
  [20] = {100, 80, 60, 40, 20, 10},
  [25] = {100, 75, 50, 25, 10},
  [50] = {100, 50, 10},
}

-- The fields copied from each session.update; tasks/background.lua keeps the same ones in its request.
local AUDIO_SESSION_KEYS = requireModule("lib/audio_session_keys.lua")

local function fileExists(path)
  local file = io.open(path, "r")
  if not file then return false end
  file:close()
  return true
end

local function audioVoice()
  local voice = nil
  if system.getAudioVoice then voice = system.getAudioVoice() end
  voice = tostring(voice or "en/default")
  voice = voice:gsub("SD:", ""):gsub("RADIO:", ""):gsub("AUDIO:", ""):gsub("VOICE[1-4]:", ""):gsub("audio/", "")
  if voice:sub(1, 1) == "/" then voice = voice:sub(2) end
  if voice == "" then voice = "en/default" end
  return voice
end

local function playFile(pkg, file)
  local user = "SCRIPTS:/rfsuite.user/audio/user/" .. pkg .. "/" .. file
  local locale = "SCRIPTS:/rfsuite/audio/" .. audioVoice() .. "/" .. pkg .. "/" .. file
  local fallback = "SCRIPTS:/rfsuite/audio/en/default/" .. pkg .. "/" .. file
  if fileExists(user) then
    system.playFile(user)
  elseif fileExists(locale) then
    system.playFile(locale)
  else
    system.playFile(fallback)
  end
end

local function playCommon(file)
  system.playFile("audio/" .. file)
end

local function playAlert(file)
  playFile("events", "alerts/" .. file)
end

local function playStatus(file)
  playFile("status", "alerts/" .. file)
end

local function playGovernor(file)
  playFile("events", "gov/" .. file)
end

local function playAdjFunctionToken(file)
  playFile("adjfunctions", file)
end

local function playNumber(value, unit, decimals)
  if system.playNumber then system.playNumber(value, unit, decimals) end
end

-- The path a packaged sound would play from, in the same user -> locale ->
-- en/default order playFile() uses, but returning nil when none of them is
-- there. playFile() itself is left alone: it plays the en/default path for
-- any built-in file, and every one of those ships. This is only for the
-- main-power sounds above, which a pack may not carry yet.
local function resolveSound(pkg, file)
  local user = "SCRIPTS:/rfsuite.user/audio/user/" .. pkg .. "/" .. file
  if fileExists(user) then return user end
  local locale = "SCRIPTS:/rfsuite/audio/" .. audioVoice() .. "/" .. pkg .. "/" .. file
  if fileExists(locale) then return locale end
  local fallback = "SCRIPTS:/rfsuite/audio/en/default/" .. pkg .. "/" .. file
  if fileExists(fallback) then return fallback end
  return nil
end

local function firstResolvedSound(candidates)
  for i = 1, #candidates do
    local path = resolveSound(candidates[i][1], candidates[i][2])
    if path then return path end
  end
  return nil
end

local function haptic()
  if system.playHaptic then system.playHaptic(". . . .") end
end

local function canSpeak(now)
  return now >= speakingUntil
end

local function markSpoken(now, duration)
  local untilAt = now + duration
  if untilAt > speakingUntil then speakingUntil = untilAt end
  if untilAt > spokenUntil then spokenUntil = untilAt end
end

local function updateRollingAverage(key, value, window)
  local state = rollingSamples[key]
  if not state or state.window ~= window then
    state = {values = {}, next = 1, count = 0, sum = 0, window = window}
    rollingSamples[key] = state
  end

  local index = state.next
  if state.count == window then
    state.sum = state.sum - (state.values[index] or 0)
  else
    state.count = state.count + 1
  end
  state.values[index] = value
  state.sum = state.sum + value

  index = index + 1
  if index > window then index = 1 end
  state.next = index

  return state.sum / state.count
end

local function copySnapshot(snapshot)
  for key in pairs(session) do session[key] = nil end
  snapshot = snapshot or {}
  for i = 1, #AUDIO_SESSION_KEYS do
    local key = AUDIO_SESSION_KEYS[i]
    session[key] = snapshot[key]
  end
end

local function onSessionUpdate(snapshot)
  copySnapshot(snapshot)
end

-- Which word the fuel/battery percentage and low-fuel callouts use depends on
-- the powerplant. The flight controller reports no model type at all
-- (MSP_SMARTFUEL_CONFIG is four bytes -- mode, voltage fall, charge drop, sag
-- gain) and has no tank/fuel concept, so the only sources are the
-- transmitter-side model preference (app/pages/power_smartfuel.lua's
-- MODEL_TYPE_CHOICES, published in session.smartfuelModelType) and the configured
-- battery config. Auto is *resolved* from the config, not guessed: a cell count
-- or a configured pack capacity means a battery. Same rule as
-- widgets/dashboard/context.lua's isElectricEngine(), both now reading lib/engine_type.lua.
local function isElectricModel()
  return engineType.isElectric(session.batteryConfig, session.smartfuelModelType)
end

-- The percentage callout's word, and whether it lives in the events package.
-- There is no status/alerts/battery.wav in any locale, but
-- events/alerts/battery.wav is the same word ("Battery" / "Akku") in every
-- sound pack, and playFile() only treats the package as a path segment, so it
-- is read from there.
local function percentCalloutAlert()
  if isElectricModel() then return "battery.wav", true end
  return "fuel.wav", false
end

-- status/alerts/lowbat.wav ("Battery empty" / "Akku leer") ships in every
-- sound pack but was wired to nothing before this change.
local function lowCalloutAlert()
  if isElectricModel() then return "lowbat.wav" end
  return "lowfuel.wav"
end

-- One dispatch point for a callout word, so the selectors above only decide
-- which file and package. At module scope, not inside the announcement: that
-- runs on the announcement timer and a per-call closure would be churn on
-- every tick.
local function playCalloutAlert(file, fromEvents)
  if fromEvents then
    playAlert(file)
  else
    playStatus(file)
  end
end

local function keepSettings(nextEvents, nextTimer)
  events = nextEvents
  timer = nextTimer
  if events.adj_f ~= true then adjWavs = nil end
end

-- Only what the two accessors make of the settings is kept, not the settings.
local function onSettingsUpdate(snapshot)
  snapshot = snapshot or {}
  keepSettings(settingsStore.audioEvents(snapshot), settingsStore.audioTimer(snapshot))
end

local function onTuneSaved()
  tuneSavedPending = true
end

bus.subscribe("session.update", onSessionUpdate)
bus.subscribe("settings.update", onSettingsUpdate)
bus.subscribe("tune_history.saved", onTuneSaved)

local function ensureSettings()
  if not events then
    events = settingsStore.read(settingsStore.audioEvents)
  end
  if not timer then
    timer = settingsStore.read(settingsStore.audioTimer)
  end
end

-- Plays a pilot-recorded "/audio/<craft name>.wav" once per connect, if
-- one exists -- matches the original suite's own postconnect
-- announceCraftname.lua. Checked every wakeup (not just the first tick
-- after connecting) since session.craftName arrives asynchronously from
-- its own MSP read and may not be known yet on that first tick;
-- craftNameAnnounced latches true the first time both the setting is on
-- and the name is known, so this only ever plays (or gives up trying)
-- once per connection.
local function announceCraftName()
  if craftNameAnnounced then return end
  if not events.craft_name then return end
  local craftName = session.craftName
  if not craftName or craftName == "" then return end

  craftNameAnnounced = true
  local candidates = {
    "/audio/" .. craftName .. ".wav",
    "/audio/" .. craftName:gsub(" ", "_") .. ".wav",
  }
  for i = 1, #candidates do
    if fileExists(candidates[i]) then
      system.playFile(candidates[i])
      return
    end
  end
end

local function announceArmed(now)
  if not events.armflags then return end
  if previous.isArmed == nil or session.isArmed == nil then return end
  if previous.isArmed == session.isArmed then return end
  if not canSpeak(now) then holdPrevious.isArmed = true; return end
  markSpoken(now, SPEAK_WAV_SECONDS)
  playAlert(session.isArmed and "armed.wav" or "disarmed.wav")
end

local function announceProfile(now, key, enabled, file)
  if not enabled then return end
  local value = tonumber(session[key])
  local last = tonumber(previous[key])
  if value == nil or last == nil or value == last then return end
  if not canSpeak(now) then holdPrevious[key] = true; return end
  -- Marked before anything is queued: the number must not cut into its own file.
  markSpoken(now, SPEAK_WAV_SECONDS + SPEAK_NUM_SECONDS)
  playAlert(file)
  playNumber(math.floor(value))
end

local function extractCapacityValue(value)
  if type(value) == "number" then return value end
  if type(value) == "string" then return tonumber(value:match("(%d+)")) end
  if type(value) == "table" then
    if type(value.capacity) == "number" then return value.capacity end
    if type(value.capacity) == "string" then return tonumber(value.capacity:match("(%d+)")) end
    if type(value.name) == "string" then return tonumber(value.name:match("(%d+)")) end
  end
  return nil
end

local function batteryProfileCapacity(profile)
  local profiles = session.batteryConfig and session.batteryConfig.profiles
  if type(profiles) ~= "table" then return nil end
  -- No `profiles[profile + 1]` retry: session.batteryConfig.profiles is
  -- indexed 0..5, straight from the MSP_BATTERY_CONFIG reply
  -- (lib/msp_battery.lua decodes batteryCapacity[0..5]; the firmware writes
  -- them in that order, rotorflight-firmware src/main/msp/msp.c:906-908).
  -- The old retry existed only to paper over an off-by-one one layer up, and
  -- stood ready to answer with a neighbouring pack's capacity.
  local value = profiles[profile]
  value = extractCapacityValue(value)
  if value and value > 0 then return value end
  return nil
end

local function batteryProfileCellCount(profile)
  local config = session.batteryConfig
  if type(config) ~= "table" then return nil end

  local profileCells = config.profileCells
  if type(profileCells) == "table" and profile ~= nil then
    local cells = profileCells[profile]
    if type(cells) == "table" then
      cells = cells.cellCount
    end
    cells = tonumber(cells)
    if cells and cells > 0 then return cells end
  end

  local cells = tonumber(config.cellCount)
  if cells and cells > 0 then return cells end
  return nil
end

local function announceBatteryProfile(now)
  if not events.battery_profile then return end
  -- session.batteryProfile and the previous.batteryProfile snapshot are both
  -- already the internal 0-based index (tasks/session.lua converts the FC's
  -- 1-based `battery_profile` telemetry sensor once, at its ingress point).
  -- Validating is right; re-basing is not -- it made the announcement name
  -- the pack one below the one actually selected, and made a real 1 -> 2
  -- change look like "no change" and go unspoken.
  local value = batteryProfileIndex.index0(session.batteryProfile)
  local last = batteryProfileIndex.index0(previous.batteryProfile)
  if value == nil then return end
  -- On connect the pack's profile is spoken once, as the EdgeTX suite does (#2880); after that
  -- only a change is.
  if batteryProfileAnnounced and (last == nil or value == last) then return end

  local capacity = batteryProfileCapacity(value)
  if not capacity then return end
  local cells = batteryProfileCellCount(value)

  if not canSpeak(now) then holdPrevious.batteryProfile = true; return end
  batteryProfileAnnounced = true
  local spokenFor = SPEAK_WAV_SECONDS + SPEAK_NUM_SECONDS
  if cells then spokenFor = spokenFor + SPEAK_NUM_SECONDS + SPEAK_WAV_SECONDS end
  markSpoken(now, spokenFor)
  playAlert("battery.wav")
  playNumber(math.floor(capacity + 0.5), UNIT_MILLIAMPERE_HOUR)
  -- Ethos has no spoken unit for cells (UNIT_CELLS is not a playNumber
  -- unit), so say the number bare and follow it with our own word.
  if cells then
    playNumber(math.floor(cells + 0.5))
    playAlert("cells.wav")
  end
end

local function announceGovernor(now)
  if not events.governor then return end
  if session.isArmed ~= true then return end
  local mode = tonumber(session.governorMode)
  if mode == nil or mode == 0 then return end

  local value = tonumber(session.governorState)
  local last = tonumber(previous.governorState)
  if value == nil or last == nil or value == last then return end
  local file = GOVERNOR_FILES[math.floor(value)]
  if not file then return end
  -- Each state has its own switch on Settings > Audio > Events > Governor (#2880).
  local stateKey = GOVERNOR_STATE_KEYS[math.floor(value)]
  if stateKey and events[stateKey] == false then return end
  if not canSpeak(now) then holdPrevious.governorState = true; return end
  markSpoken(now, SPEAK_WAV_SECONDS)
  playGovernor(file)
end

local function ensureAdjWavs()
  if not adjWavs then adjWavs = requireModule("tasks/adjfunctions/wavs.lua") end
  return adjWavs
end

local function speakAdjFunction(adjFunction, now)
  local spec = ensureAdjWavs()[adjFunction]
  if type(spec) ~= "string" then return nil end

  local count = 0
  for token in spec:gmatch("[^%s]+") do
    playAdjFunctionToken(token .. ".wav")
    count = count + 1
  end
  if count == 0 then return false end
  markSpoken(now, SPEAK_WAV_SECONDS * count)
  return true
end

local function speakAdjValue(value, now)
  if value == nil then return end
  playNumber(math.floor(value))
  markSpoken(now, SPEAK_NUM_SECONDS)
end

-- Repeats per alert episode (issue #2312). A group's `<group>_repeats` setting is how many
-- announcements one episode may make; 0 keeps the behaviour before the setting: repeat for as long
-- as the condition holds. An episode ends when its condition clears.
local episodeCount = {}
local function mayAnnounce(group)
  local limit = tonumber(events[group .. "_repeats"]) or 0
  if limit <= 0 then return true end
  return (episodeCount[group] or 0) < limit
end
local function countAnnouncement(group)
  episodeCount[group] = (episodeCount[group] or 0) + 1
end
local function endEpisode(group)
  episodeCount[group] = nil
end
-- The radio's vibration for a group, when its `<group>_haptic` setting is on.
local function hapticFor(group)
  if events[group .. "_haptic"] then haptic() end
end

-- An unplugged pack does not read 0 V at once: the ESC's capacitors discharge slowly and
-- the reading passes every battery threshold on the way down (#2840). While the session
-- sees that happening (mainPowerFalling) or has already called it (mainPowerLost), Low
-- voltage and the SmartFuel callouts stay quiet, so the pilot hears Main power lost first
-- instead of a run of battery warnings. Only while the main power alert is switched on:
-- with it off, holding them back would leave the pilot with nothing at all.
local function batteryWarningsHeld()
  if not events.main_power_lost then return false end
  return session.mainPowerLost == true or session.mainPowerFalling == true
end

local function announceVoltage(now)
  if not events.voltage then
    lastAlertAt.voltage = nil
    endEpisode("voltage")
    lowVoltageHoldStart = nil
    return
  end
  -- Restart the hold too: a fall that turns out to be a sag after all gets the full
  -- voltage_hold before Low voltage, as any other dip does.
  if batteryWarningsHeld() then
    lowVoltageHoldStart = nil
    return
  end

  local voltage = tonumber(session.voltage)
  local config = session.batteryConfig
  local cellCount = tonumber(config and config.cellCount)
  local warnCell = tonumber(config and config.vbatWarningCell)
  if voltage == nil or cellCount == nil or cellCount <= 0 or warnCell == nil or warnCell <= 0 then
    lowVoltageHoldStart = nil
    return
  end

  -- Below 1V total is implausible for a connected battery (e.g. running on
  -- USB power alone with no pack attached) -- don't let a near-zero noise
  -- reading trigger the low-voltage alarm.
  if voltage < 1 then
    lastAlertAt.voltage = nil
    endEpisode("voltage")
    lowVoltageHoldStart = nil
    return
  end

  local cellVoltage = voltage / cellCount
  if cellVoltage >= warnCell then
    -- A sounding alert clears only once the pack is voltage_reset millivolts per cell above the
    -- warning line (#2880, as the EdgeTX suite). Between the line and that margin it stays silent
    -- and keeps its place, so a pack hovering on the line does not call out every few seconds.
    local reset = (tonumber(events.voltage_reset) or 100) / 1000
    if lastAlertAt.voltage and cellVoltage < warnCell + reset then
      lowVoltageHoldStart = nil
      return
    end
    lastAlertAt.voltage = nil
    endEpisode("voltage")
    lowVoltageHoldStart = nil
    return
  end

  -- Voltage sag: an aggressive 3D maneuver pulls the pack below the warning
  -- cell voltage for a fraction of a second and it recovers immediately.
  -- The alarm only fires once the reading has stayed below the threshold for
  -- events.voltage_hold seconds, so a transient dip is not called out
  -- (issue #2309). 0 disables the filter and fires on the first low reading.
  local hold = tonumber(events.voltage_hold)
  if hold == nil then hold = 2.0 end
  if not lowVoltageHoldStart then lowVoltageHoldStart = now end
  if (now - lowVoltageHoldStart) < hold then return end

  local repeatInterval = tonumber(events.voltage_repeat_interval) or 10
  if lastAlertAt.voltage and (now - lastAlertAt.voltage) < repeatInterval then return end
  if not mayAnnounce("voltage") then return end
  lastAlertAt.voltage = now
  countAnnouncement("voltage")
  playAlert("lowvoltage.wav")
  hapticFor("voltage")

  -- Speak the reading itself if configured (issue #2309): the pack total at
  -- one decimal (e.g. "22.4 volts") or the average cell at two (e.g. "3.65
  -- volts"). playNumber() takes the real value and the decimals to speak it with
  -- (system.playNumber(4.6, UNIT_VOLT, 1)); the scaled whole number it was sent before
  -- came out as "46 volts" on the radio. The value is rounded to the decimals first.
  -- 0 (default) keeps the old alert-only callout.
  local callout = tonumber(events.voltage_callout) or 0
  if callout == 1 then
    playNumber(math.floor((voltage * 10) + 0.5) / 10, UNIT_VOLT, 1)
  elseif callout == 2 then
    playNumber(math.floor((cellVoltage * 100) + 0.5) / 100, UNIT_VOLT, 2)
  end
end

-- The main pack is gone while the flight controller stays alive on a BEC or a
-- backup battery. Telemetry can report this at all only because everything
-- else keeps arriving: the receiver and the FC are on the reserve, and the
-- pack voltage is the one sensor with nothing behind it. Nothing else in this
-- file would notice the machine is flying on its backup.
--
-- Three things have to be true together, and the second is what keeps a model
-- whose pack is not measured at all quiet: the pack reads as gone rather than
-- merely low, it has read a real voltage at some point this connection, and a
-- BEC voltage is there beside it -- without one there is no evidence anything
-- is still powered. It started as the same test as the EdgeTX suite's
-- lib/audio.lua (Audio.mainPowerLost); #2840 added a per-cell threshold and
-- the unplug pattern, see lib/main_power.lua. Not armed-gated, for the same
-- reason it is not there: the pack-seen latch already keeps a bench setup with
-- no pack attached quiet, and a pack that goes while the model sits on the
-- ground is still a fault. The test itself is lib/main_power.lua, evaluated by
-- tasks/session.lua on every telemetry tick (#2358, #2840), so the audio alert
-- and the dashboard banner cannot disagree.
local function mainPowerLost()
  return session.mainPowerLost == true
end

-- Announced again every MAIN_POWER_REPEAT_SECONDS while the pack stays gone,
-- and once more when it comes back. The BEC voltage and not the pack's is
-- spoken on the way in: it is the reading that still means something, and it
-- says how much is left of whatever is keeping the receiver alive.
local function announceMainPowerLost(now)
  if not events.main_power_lost then
    -- Forget an episode the pilot switched the alert off in, so switching it
    -- back on does not announce a recovery for a loss that was never spoken.
    mainPowerLostActive = false
    return
  end
  local voltage = tonumber(session.voltage)
  if voltage == nil then return end

  if not mainPowerLost() then
    -- Above the line the pack was lost under (#2840, #2855): the per-cell line once that test
    -- applies in this connection, 1.0 V otherwise. The session holds the latch and publishes it.
    local backAbove = tonumber(session.mainPowerBackAbove) or mainPower.THRESHOLD_VOLTS
    if voltage > backAbove and mainPowerLostActive then
      mainPowerLostActive = false
      lastAlertAt.main_power = nil
      -- The voice goes out whether or not a sound file resolves, the same as
      -- on the way in below.
      local path = firstResolvedSound(MAIN_POWER_OK_SOUNDS)
      if path then system.playFile(path) end
      playNumber(math.floor((voltage * 10) + 0.5) / 10, UNIT_VOLT, 1)
    end
    return
  end

  if lastAlertAt.main_power and (now - lastAlertAt.main_power) < MAIN_POWER_REPEAT_SECONDS then return end
  -- The voice and the haptic go out whether or not a sound file resolves: a
  -- pack that carries none of the loss sounds would otherwise get no alert at
  -- all, and the spoken BEC voltage is the part that says how long is left.
  local path = firstResolvedSound(MAIN_POWER_LOST_SOUNDS)
  lastAlertAt.main_power = now
  mainPowerLostActive = true
  if path then system.playFile(path) end
  local bec = tonumber(session.becVoltage)
  if bec then playNumber(math.floor((bec * 10) + 0.5) / 10, UNIT_VOLT, 1) end
  haptic()
end

-- The flight controller stopped sending while the RF link is up (#2664). Announced
-- once per loss, and only when the model is armed: a silent flight controller on
-- the bench, or after landing, is the normal end of a session and says nothing,
-- while the same silence with the rotors turning is the event a pilot must not
-- have to notice for himself (issue #2311). The armed state is `lastSeenArmed`,
-- the one the task saw on its previous tick.
local function announceTelemetryLost(now)
  if not events.telemetry_lost then return end
  if lastSeenArmed ~= true then return end

  connectionLostAt = now
  local path = firstResolvedSound(TELEMETRY_LOST_SOUNDS)
  if path then system.playFile(path) end
  -- Out whether or not a file resolves, for the same reason as the main-power
  -- alert above: a pack that carries none of the words would otherwise get no
  -- alert at all, and a silent flight controller while armed is not something to
  -- leave to a file the pack happens to ship.
  hapticFor("telemetry_lost")
end

-- The model answering again, once, and only for a loss that was announced.
--
-- The setting is not re-read here on purpose: the flag is only ever set by a
-- loss that was announced, so a pilot who never switched the alert on hears
-- neither half, and one who switches it off mid-episode still hears the end of
-- the episode he was told about.
local function announceTelemetryRecovered(now)
  if not connectionLostAt then return end
  local since = now - connectionLostAt
  connectionLostAt = nil
  if since > CONNECTION_RECOVERY_WINDOW then return end

  local path = firstResolvedSound(TELEMETRY_OK_SOUNDS)
  if path then system.playFile(path) end
  haptic()
end

-- Spoken once per save, after whatever the disarm itself set off (the flight
-- stats, a voltage callout) has finished. Not gated on the link: a pilot who
-- unplugs the pack the moment the save lands still gets told it is safe.
local function announceTuneSaved(now)
  if not tuneSavedPending then return end
  if not events.tune_saved then
    tuneSavedPending = false
    return
  end
  -- After any callout still playing, also one queued before a disconnect
  if not canSpeak(now) or now < spokenUntil then return end
  tuneSavedPending = false
  local path = firstResolvedSound(TUNE_SAVED_SOUNDS)
  if not path then return end
  system.playFile(path)
  markSpoken(now, TUNE_SAVED_SPEAK_SECONDS)
end

-- The flight controller has gone quiet while the RF link is up (#2664). session.lua
-- decides that and publishes each edge; this announces it. A lost RF link is the
-- radio's own announcement, so it is not spoken here.
local fcSilent = false

local function watchFlightControllerTelemetry(now)
  local silent = session.telemetryFcSilent == true
  if silent == fcSilent then return end
  fcSilent = silent
  if silent then announceTelemetryLost(now) else announceTelemetryRecovered(now) end
end

-- The ESC temperature (#2880, as the EdgeTX suite): two levels per model, Warning and Critical,
-- set on Setup > Power > Alerts. Both speak the same file; only Critical vibrates. Recovering is
-- silent. A level reached from below speaks at once and starts its own count of repeats, so a
-- rise from Warning to Critical is not held back by the repeat spacing.
local ESC_TEMP_NONE, ESC_TEMP_WARN, ESC_TEMP_CRITICAL = 0, 1, 2
local ESC_TEMP_DEFAULT_WARN, ESC_TEMP_DEFAULT_CRITICAL = 90, 110
local escTempLevel = ESC_TEMP_NONE

local function escTempLevels()
  local alerts = session.powerAlerts
  local warn = tonumber(alerts and alerts.escTempWarn) or ESC_TEMP_DEFAULT_WARN
  local critical = tonumber(alerts and alerts.escTempCritical) or ESC_TEMP_DEFAULT_CRITICAL
  if critical < warn then critical = warn end
  return warn, critical
end

local function announceEscTemp(now)
  if not events.temp_esc then
    lastAlertAt.temp_esc = nil
    endEpisode("temp_esc")
    escTempLevel = ESC_TEMP_NONE
    return
  end

  local temp = tonumber(session.tempEsc)
  if temp == nil then return end
  local avgTemp = updateRollingAverage("temp_esc", temp, 5)
  local warn, critical = escTempLevels()
  local level = ESC_TEMP_NONE
  if avgTemp >= critical then
    level = ESC_TEMP_CRITICAL
  elseif avgTemp >= warn then
    level = ESC_TEMP_WARN
  end
  if level == ESC_TEMP_NONE then
    lastAlertAt.temp_esc = nil
    endEpisode("temp_esc")
    escTempLevel = ESC_TEMP_NONE
    return
  end

  if level > escTempLevel then
    lastAlertAt.temp_esc = nil
    endEpisode("temp_esc")
  end
  escTempLevel = level

  if lastAlertAt.temp_esc and (now - lastAlertAt.temp_esc) < 10 then return end
  if not mayAnnounce("temp_esc") then return end
  lastAlertAt.temp_esc = now
  countAnnouncement("temp_esc")
  playAlert("esctemp.wav")
  if level == ESC_TEMP_CRITICAL then hapticFor("temp_esc") end
end

-- Rescue (#2880, as the EdgeTX suite). Spoken on its two edges only: a rescue starting and a
-- rescue ending. The phases in between are not spoken, and there is no repeat and no vibration.
-- A first reading -- after a connect, or after both switches were off -- is only recorded, so a
-- rescue already under way is not announced as if it had just begun. The reading is the System
-- Status word when the flight controller sends it, otherwise the rescue sensor.
local rescueLast = nil
local RESCUE_SPEAK_SECONDS = 1.0

local function rescueReading()
  local status = session.systemStatus
  if status and status.rescueState ~= nil then return tonumber(status.rescueState) end
  return tonumber(session.rescueSensor)
end

local function announceRescue(now)
  if not (events.rescue_active or events.rescue_off) or session.connected ~= true then
    rescueLast = nil
    return
  end
  local value = rescueReading()
  if value == nil then return end
  local active = value ~= 0
  if rescueLast == nil then
    rescueLast = active
    return
  end
  if rescueLast == active then return end
  -- Left unrecorded while an earlier callout plays, so the next wakeup speaks it.
  if not canSpeak(now) then return end
  rescueLast = active
  if active and events.rescue_active then
    markSpoken(now, RESCUE_SPEAK_SECONDS)
    playAlert("rescue_on.wav")
  elseif not active and events.rescue_off then
    markSpoken(now, RESCUE_SPEAK_SECONDS)
    playAlert("rescue_off.wav")
  end
end

-- The flight controller's MCU temperature (#2880). The warning level speaks; the critical level
-- speaks as well and vibrates. Both repeat every 10 s while the temperature holds.
local function announceMcuTemp(now)
  if not events.mcu_temperature then
    lastAlertAt.mcu_temperature = nil
    endEpisode("mcu_temperature")
    return
  end
  if session.connected ~= true then return end

  local temp = tonumber(session.tempMcu)
  if temp == nil then return end
  local avgTemp = updateRollingAverage("mcu_temperature", temp, 5)
  local warn = tonumber(events.mcu_threshold) or 80
  if avgTemp < warn then
    lastAlertAt.mcu_temperature = nil
    endEpisode("mcu_temperature")
    return
  end

  if lastAlertAt.mcu_temperature and (now - lastAlertAt.mcu_temperature) < 10 then return end
  if not mayAnnounce("mcu_temperature") then return end
  -- Same speech gate as the other announcements: it waits for a running one to finish.
  if not canSpeak(now) then return end
  lastAlertAt.mcu_temperature = now
  countAnnouncement("mcu_temperature")
  markSpoken(now, SPEAK_WAV_SECONDS)
  playStatus("mcu.wav")
  -- A critical line below the warning line is no critical level: it does not vibrate.
  local critical = tonumber(events.mcu_critical) or 95
  if critical >= warn and avgTemp >= critical then haptic() end
end

-- The ESC load (#2880): the current as a share of the model's speed controller limit
-- (Setup > Power > Preferences). Armed only, as the EdgeTX suite does: on the ground the load says
-- nothing about the flight. Two levels, each spoken once when it has held for esc_load_hold
-- seconds; a level clears only ESC_LOAD_CLEAR_MARGIN percent below its line, so a load wobbling
-- on a line does not speak again and again.
local ESC_LOAD_CLEAR_MARGIN = 5
local ESC_LOAD_NONE, ESC_LOAD_WARN, ESC_LOAD_CRITICAL = 0, 1, 2
local escLoadLevel = ESC_LOAD_NONE
-- The level a rise is waiting to reach, and when that wait began. A rise to another level starts
-- its own hold: time spent above the warning line does not count toward the critical one.
local escLoadPending = nil
local escLoadRiseAt = nil

local function resetEscLoadRise()
  escLoadPending = nil
  escLoadRiseAt = nil
end

local function announceEscLoad(now)
  if not events.esc_load or session.connected ~= true or session.isArmed ~= true then
    escLoadLevel = ESC_LOAD_NONE
    resetEscLoadRise()
    return
  end

  local current = tonumber(session.current)
  local limit = tonumber(session.escCurrentLimit)
  if current == nil or limit == nil or limit <= 0 then
    resetEscLoadRise()
    return
  end
  local load = current / limit * 100
  local warn = tonumber(events.esc_load_warn) or 80
  local critical = tonumber(events.esc_load_critical) or 100
  -- A critical line below the warning line is no level: the load stays at the warning level.
  if critical < warn then critical = math.huge end

  local target
  if load >= critical then
    target = ESC_LOAD_CRITICAL
  elseif escLoadLevel == ESC_LOAD_CRITICAL and load >= critical - ESC_LOAD_CLEAR_MARGIN then
    -- Critical clears only ESC_LOAD_CLEAR_MARGIN below its own line, not at the warning line.
    target = ESC_LOAD_CRITICAL
  elseif load >= warn then
    target = ESC_LOAD_WARN
  elseif load < warn - ESC_LOAD_CLEAR_MARGIN then
    target = ESC_LOAD_NONE
  else
    target = escLoadLevel
  end

  if target <= escLoadLevel then
    escLoadLevel = target
    resetEscLoadRise()
    return
  end

  if escLoadPending ~= target or not escLoadRiseAt then
    escLoadPending = target
    escLoadRiseAt = now
  end
  local hold = tonumber(events.esc_load_hold) or 5
  if (now - escLoadRiseAt) < hold then return end
  if not canSpeak(now) then return end

  escLoadLevel = target
  resetEscLoadRise()
  markSpoken(now, SPEAK_WAV_SECONDS + SPEAK_NUM_SECONDS)
  playStatus("esc_load.wav")
  playNumber(math.floor(load + 0.5), UNIT_PERCENT)
  if target == ESC_LOAD_CRITICAL then haptic() end
end

-- The BEC and RX alerts are per model (Setup > Power > Alerts), so their switches and thresholds
-- come from session.powerAlerts. Repeat and vibration of the RX alert stay in Audio > Events.
local function announceBecRxVoltage(now)
  local alerts = session.powerAlerts
  if not alerts or not (alerts.becAlert or alerts.rxAlert) then return end
  local voltage = tonumber(session.becVoltage)
  if voltage == nil then return end
  local avgVoltage = updateRollingAverage("bec_voltage", voltage, 5)

  if alerts.becAlert then
    local threshold = tonumber(alerts.becalertvalue) or 6.5
    if avgVoltage < threshold then
      if not lastAlertAt.bec_voltage or (now - lastAlertAt.bec_voltage) >= 10 then
        lastAlertAt.bec_voltage = now
        playAlert("becvolt.wav")
        haptic()
      end
    else
      lastAlertAt.bec_voltage = nil
    end
  else
    lastAlertAt.bec_voltage = nil
  end

  if alerts.rxAlert then
    -- Fallback only: a model always has its value (lib/model_preferences.lua, default 7.5, as EdgeTX).
    local threshold = tonumber(alerts.rxalertvalue) or 7.5
    if avgVoltage < threshold then
      if (not lastAlertAt.rx_voltage or (now - lastAlertAt.rx_voltage) >= 10) and mayAnnounce("rx_voltage") then
        lastAlertAt.rx_voltage = now
        countAnnouncement("rx_voltage")
        playAlert("rxvolt.wav")
        hapticFor("rx_voltage")
      end
    else
      lastAlertAt.rx_voltage = nil
      endEpisode("rx_voltage")
    end
  else
    lastAlertAt.rx_voltage = nil
    endEpisode("rx_voltage")
  end
end

-- The callout levels in force. Below events.fuel_finer_below the step narrows to
-- events.fuel_finer_step (#2880, as the EdgeTX suite): the coarse levels above the finer level,
-- the finer level itself, then every finer step below it. Cached, so a wakeup allocates nothing
-- while the settings stand still.
local finerCache = {}
local function smartfuelThresholds()
  local step = tonumber(events.smartfuelcallout) or 10
  local coarse = SMARTFUEL_THRESHOLDS[step] or SMARTFUEL_THRESHOLDS[10]
  local below = tonumber(events.fuel_finer_below) or 0
  if below <= 0 then return coarse end
  local finer = tonumber(events.fuel_finer_step) or 5
  if finerCache.coarse == coarse and finerCache.below == below and finerCache.finer == finer then
    return finerCache.list
  end
  local list = {}
  for i = 1, #coarse do
    if coarse[i] > below then list[#list + 1] = coarse[i] end
  end
  list[#list + 1] = below
  local level = below - (below % finer)
  if level == below then level = level - finer end
  while level >= finer do
    list[#list + 1] = level
    level = level - finer
  end
  finerCache.coarse, finerCache.below, finerCache.finer, finerCache.list = coarse, below, finer, list
  return list
end

local function resetLowFuel()
  lastLowFuelAnnounced = false
  lastLowFuelRepeatAt = 0
  lastLowFuelRepeatCount = 0
end

local function resetFuelAnnouncements()
  lastSmartfuelAnnounced = nil
  fuelEvaluated = false
  resetLowFuel()
end

-- Seed on the first reading, whatever it says.
--
-- The threshold loop below already did this for every value above zero: it took
-- `lastSmartfuelAnnounced == nil` as "nothing to compare against yet", recorded
-- the value and returned without a sound. The zero branch had no such gate, so
-- a fuel reading of 0 on the first evaluation after connecting went straight
-- into lowfuel.wav and latched lastLowFuelAnnounced -- and 0 is exactly what a
-- sensor that has not received a frame yet can report, so powering the radio
-- with a freshly charged pack announced "low fuel".
--
-- A 0 is not distinguishable from a real reading by value alone: an empty pack
-- reads 0 too. So this seeds the first 0 instead of announcing it, and lets
-- every later one through -- an empty pack is then announced from the second
-- evaluation on, one wakeup later. The alternative of requiring a value above
-- 0 before trusting any reading at all (which is what #2313 suggested) would
-- silence the low-fuel warning for a genuinely empty pack forever, since such a
-- pack never reads above 0.
--
-- resetFuelAnnouncements() clears this alongside lastSmartfuelAnnounced, so a
-- reconnect or a pack change starts the seeding over.
local function announceSmartfuel(now)
  if not events.smartfuel then return end
  -- A voltage-based SmartFuel runs down to 0 % while an unplugged pack's capacitors
  -- discharge (#2840). Nothing is recorded while held, so a pack that comes back is
  -- compared against what was last announced, as before.
  if batteryWarningsHeld() then return end

  local value = tonumber(session.fuelPercent)
  if value == nil then return end
  value = math.floor(value + 0.5)

  if not fuelEvaluated then
    fuelEvaluated = true
    lastSmartfuelAnnounced = value
    resetLowFuel()
    return
  end

  if value <= 0 then
    local repeats = tonumber(events.smartfuelrepeats) or 1
    local lowAlert = lowCalloutAlert()
    if not lastLowFuelAnnounced then
      playCalloutAlert(lowAlert)
      if events.smartfuelhaptic then haptic() end
      lastLowFuelAnnounced = true
      lastLowFuelRepeatAt = now
      lastLowFuelRepeatCount = 1
    elseif lastLowFuelRepeatCount < repeats and (now - lastLowFuelRepeatAt) >= 10 then
      playCalloutAlert(lowAlert)
      if events.smartfuelhaptic then haptic() end
      lastLowFuelRepeatAt = now
      lastLowFuelRepeatCount = lastLowFuelRepeatCount + 1
    end
    return
  end
  resetLowFuel()

  local thresholds = smartfuelThresholds()
  if not thresholds then
    lastSmartfuelAnnounced = value
    return
  end

  for i = 1, #thresholds do
    local threshold = thresholds[i]
    if value <= threshold and lastSmartfuelAnnounced > threshold then
      local percentAlert, fromEvents = percentCalloutAlert()
      playCalloutAlert(percentAlert, fromEvents)
      playNumber(threshold, UNIT_PERCENT)
      lastSmartfuelAnnounced = threshold
      return
    end
  end
  lastSmartfuelAnnounced = value
end

-- An in-flight adjustment: the function's name when it changes, and the value.
--
-- Nothing is spoken on the step itself. Every step restarts a settle window,
-- and the announcement goes out once the value has stood still for
-- ADJ_SETTLE_SECONDS -- so a burst of clicks on a trim switch says one number,
-- and it is the one the model ended up with (issue #2315). Speaking each step
-- as it arrived did the opposite of what the pilot needs: the first step was
-- spoken, the ones that landed while that number was still playing were
-- dropped by canSpeak(), and the last of them was the value in the model.
--
-- A change that has settled while an earlier announcement is still playing
-- stays pending rather than being dropped, for the same reason.
local function announceAdjustment(now)
  if not (events.adj_f or events.adj_v) then
    pendingAdjFunction = false
    adjChangedAt = nil
    return
  end
  local adjFunction = tonumber(session.adjFunction)
  local adjValue = tonumber(session.adjValue)
  local previousFunction = tonumber(previous.adjFunction)
  local previousValue = tonumber(previous.adjValue)
  if adjFunction == nil or adjValue == nil then return end
  adjFunction = math.floor(adjFunction)
  adjValue = math.floor(adjValue)

  local functionChanged = previousFunction ~= nil and adjFunction ~= previousFunction
  local valueChanged = previousValue ~= nil and adjValue ~= previousValue
  if functionChanged then pendingAdjFunction = true end
  if pendingAdjFunction and (adjFunction == 0 or not events.adj_f) then pendingAdjFunction = false end

  if (events.adj_f and functionChanged) or ((events.adj_v or pendingAdjFunction) and valueChanged) then adjChangedAt = now end
  -- The flight controller reports function 0 while nothing is being adjusted.
  if adjFunction == 0 then adjChangedAt = nil end

  if not adjChangedAt then return end
  if (now - adjChangedAt) < ADJ_SETTLE_SECONDS then return end
  if not canSpeak(now) then return end
  adjChangedAt = nil

  if pendingAdjFunction then
    pendingAdjFunction = false
    if speakAdjFunction(adjFunction, now) then
      speakAdjValue(adjValue, speakingUntil)
    end
    return
  end

  if events.adj_v then speakAdjValue(adjValue, now) end
end

local function resetTimerAudio()
  timerTriggered = false
  timerLastBeep = nil
  timerPreLastBeep = nil
end

local function announceTimer()
  if not timer then
    resetTimerAudio()
    return
  end
  if not timer.timeraudioenable then
    resetTimerAudio()
    return
  end
  if session.isArmed ~= true then
    resetTimerAudio()
    return
  end

  local targetSeconds = tonumber(session.timerTarget) or 0
  if targetSeconds <= 0 then
    resetTimerAudio()
    return
  end

  local elapsed = tonumber(session.timerLive) or 0
  local elapsedMode = tonumber(timer.elapsedalertmode) or 0

  if timer.prealerton then
    local prePeriod = tonumber(timer.prealertperiod) or 30
    local preAlertStart = targetSeconds - prePeriod
    if elapsed >= preAlertStart and elapsed < targetSeconds then
      local preInterval = tonumber(timer.prealertinterval) or 10
      if not timerPreLastBeep or (elapsed - timerPreLastBeep) >= preInterval then
        playCommon("beep.wav")
        timerPreLastBeep = elapsed
      end
      timerTriggered = false
      timerLastBeep = nil
      return
    end
  else
    timerPreLastBeep = nil
  end

  if elapsed >= targetSeconds then
    if not timerTriggered then
      if elapsedMode == 0 then
        playCommon("beep.wav")
      elseif elapsedMode == 1 then
        playCommon("multibeep.wav")
      elseif elapsedMode == 2 then
        playAlert("elapsed.wav")
      elseif elapsedMode == 3 then
        playStatus("timer.wav")
        playNumber(targetSeconds, UNIT_SECOND)
      end
      timerTriggered = true
      timerLastBeep = elapsed
    end

    if timer.postalerton then
      local postPeriod = tonumber(timer.postalertperiod) or 60
      if elapsed < (targetSeconds + postPeriod) then
        local postInterval = tonumber(timer.postalertinterval) or 10
        if not timerLastBeep or (elapsed - timerLastBeep) >= postInterval then
          playCommon("beep.wav")
          timerLastBeep = elapsed
        end
      end
    end
  else
    timerTriggered = false
    timerLastBeep = nil
  end
end

-- FC status callouts from lib/system_alerts.lua's rules. A condition already
-- present when the word its rule reads first arrives becomes the baseline
-- silently (the dashboard banner shows it), and a rule is left alone until
-- that word arrives; after that each change is announced once it has held for
-- the rule's debounce. Not armed-gated: a full Blackbox or a silent
-- GPS matters on the bench too.
local function announceSystemAlerts(now)
  local status = session.systemStatus
  local config = session.systemConfig
  if status == nil and config == nil then return end
  if not systemAlerts then systemAlerts = requireModule("lib/system_alerts.lua") end
  local rules = systemAlerts.RULES

  for i = 1, #rules do
    local rule = rules[i]
    if rule.enterSound and systemAlerts.hasWords(rule, status, config) then
      local active = systemAlerts.isActive(rule, status, config)
      local state = alertState[rule.id]
      if state == nil then
        alertState[rule.id] = {reported = active, pending = nil, since = now}
      elseif active == state.reported then
        state.pending = nil
      else
        if state.pending ~= active then
          state.pending = active
          state.since = now
        end
        if now - state.since >= (rule.debounce or 0) then
          state.reported = active
          state.pending = nil
          if active and events[rule.setting] then playAlert(rule.enterSound) end
        end
      end
    end
  end
end

-- Stabilized cyclic, yaw or collective hit its mixer limit (the FC holds the
-- flag for 500 ms). Rate-limited, and off by default: it can be chatty in 3D
-- flight.
local function announceControlLimit(now)
  if not events.status_saturation then return end
  local status = session.systemStatus
  if not (status and status.controlSaturated) then return end
  if lastAlertAt.control_limit and (now - lastAlertAt.control_limit) < CONTROL_LIMIT_REPEAT_SECONDS then return end
  lastAlertAt.control_limit = now
  playAlert("controllimit.wav")
end

local function clearAlertState()
  for key in pairs(alertState) do alertState[key] = nil end
end

local function rememberCurrent()
  previous.connected = session.connected
  lastSeenArmed = session.isArmed
  if not holdPrevious.isArmed then previous.isArmed = session.isArmed end
  if not holdPrevious.pidProfile then previous.pidProfile = session.pidProfile end
  if not holdPrevious.rateProfile then previous.rateProfile = session.rateProfile end
  if not holdPrevious.batteryProfile then previous.batteryProfile = session.batteryProfile end
  if not holdPrevious.governorState then previous.governorState = session.governorState end
  previous.adjFunction = session.adjFunction
  previous.adjValue = session.adjValue
  for key in pairs(holdPrevious) do holdPrevious[key] = nil end
end

-- Pack Not Full (#2880, as the EdgeTX suite). The pack is judged once per connection, and only
-- after the connect has finished: the battery configuration must have arrived and a voltage must
-- be read on this connection, so a voltage left over from an unplugged pack is never judged. Not
-- full means the voltage per cell is below the full cell voltage less the margin in millivolts per
-- cell. The verdict is kept whether or not it is spoken; it is spoken only when the pilot has the
-- check on, and only when the pack is not full.
local PACK_FULL_SOUND = "notfull.wav"
local PACK_FULL_FALLBACK_SOUND = "voltage.wav"

local function packCellCount()
  local cells = tonumber(session.batteryConfig and session.batteryConfig.cellCount) or 0
  -- 0 is the flight controller's auto-detect: the cell count then comes from telemetry.
  if cells <= 0 then cells = tonumber(session.telemetryCellCount) or 0 end
  cells = math.floor(cells + 0.5)
  if cells <= 0 then return nil end
  return cells
end

local function announcePackNotFull(now)
  if not initialized then return end
  if not packJudged then
    local config = session.batteryConfig
    if type(config) ~= "table" then return end
    local voltage = tonumber(session.voltage)
    if voltage == nil or voltage <= 0 then return end
    local cells = packCellCount()
    if cells == nil then return end
    local fullCell = tonumber(config.vbatFullCell)
    if fullCell == nil or fullCell <= 0 then return end
    local margin = tonumber(events.pack_not_full_margin) or 0
    if margin < 0 then margin = 0 end

    packJudged = true
    packVerdict = voltage / cells < fullCell - (margin / 1000)
    packPerCell = voltage / cells
    packVoltage = voltage
  end

  if packSpoken or packVerdict ~= true or not events.pack_not_full then return end
  if not canSpeak(now) then return end
  packSpoken = true
  local path = resolveSound("status", "alerts/" .. PACK_FULL_SOUND)
    or resolveSound("status", "alerts/" .. PACK_FULL_FALLBACK_SOUND)
  if path then system.playFile(path) end
  markSpoken(now, SPEAK_WAV_SECONDS + SPEAK_NUM_SECONDS)
  -- The voltage the pilot chose for the voltage callout: the cell voltage on 2, else the pack.
  if tonumber(events.voltage_callout) == 2 then
    playNumber(math.floor((packPerCell * 100) + 0.5) / 100, UNIT_VOLT, 2)
  else
    playNumber(math.floor((packVoltage * 10) + 0.5) / 10, UNIT_VOLT, 1)
  end
end

-- SmartFuel once after connecting (#2880, as the EdgeTX suite). Spoken on the first reading above
-- zero, or after INITIAL_FUEL_WAIT_SECONDS with the reading there is then. Held while the flight
-- controller is silent. Independent of the SmartFuel switch, which governs the callouts after it.
local INITIAL_FUEL_WAIT_SECONDS = 8.0

local function announceInitialFuel(now)
  if initialFuelAnnounced or not events.initial_fuel then return end
  if session.connected ~= true or session.telemetryFcSilent == true then return end
  local fuel = tonumber(session.fuelPercent)
  if fuel == nil then return end
  if initialFuelWaitUntil == nil then initialFuelWaitUntil = now + INITIAL_FUEL_WAIT_SECONDS end
  if fuel <= 0 and now < initialFuelWaitUntil then return end
  if not canSpeak(now) then return end
  initialFuelAnnounced = true
  playNumber(math.floor(fuel + 0.5), UNIT_PERCENT)
  markSpoken(now, SPEAK_NUM_SECONDS)
end

-- Clears the On Connect latches, on a disconnect and on reset.
local function resetConnectAnnouncements()
  batteryProfileAnnounced = false
  packJudged = false
  packVerdict = nil
  packPerCell = nil
  packVoltage = nil
  packSpoken = false
  initialFuelAnnounced = false
  initialFuelWaitUntil = nil
end

function audio_events.wakeup()
  ensureSettings()
  local now = os.clock()
  announceTuneSaved(now)
  -- The single source of truth for connection-dependent announcements: the announce* calls
  -- below run only on the connected branch. The eight checks #2610 removed were redundant with it.
  if session.connected ~= true then
    -- Nothing writes the state reset below while the link is down, so only the
    -- first tick of an outage has anything to reset. Later ticks only keep
    -- `previous` current, as they always did.
    if disconnectApplied then
      rememberCurrent()
      return
    end
    disconnectApplied = true
    -- A link that drops is announced by the radio itself (#2664), so nothing is
    -- announced here. The flight controller's silence is watched while the link is up.
    initialized = false
    craftNameAnnounced = false
    resetConnectAnnouncements()
    resetFuelAnnouncements()
    adjWavs = nil
    pendingAdjFunction = false
    adjChangedAt = nil
    resetTimerAudio()
    speakingUntil = 0
    mainPowerLostActive = false
    lowVoltageHoldStart = nil
    -- The repeat counts and the ESC temperature level start over with the connection. The
    -- disconnected path closes no episode of its own, so a condition still present after a
    -- reconnect is a new episode, as the ESC load one already is.
    for key in pairs(episodeCount) do episodeCount[key] = nil end
    escTempLevel = ESC_TEMP_NONE
    -- connectionLostAt is deliberately NOT cleared here: it has to outlive the
    -- very disconnect that set it, or the recovery has nothing left to be
    -- gated on. announceTelemetryRecovered() drops it, by window or by the
    -- model answering.
    for key in pairs(rollingSamples) do rollingSamples[key] = nil end
    for key in pairs(lastAlertAt) do lastAlertAt[key] = nil end
    -- announceEscLoad() does not run while the link is down, so its state is reset here: a
    -- connection that comes back at critical load starts its own load episode.
    escLoadLevel = ESC_LOAD_NONE
    resetEscLoadRise()
    clearAlertState()
    rememberCurrent()
    return
  end

  disconnectApplied = false -- re-arm the falling edge

  if not initialized then
    initialized = true
    rememberCurrent()
    -- The first connected tick of a reconnect (behind the first connect, start() has done this).
    -- Nothing else runs on it -- this is the branch
    -- that keeps the first evaluation after a connect from carrying a sound. A
    -- flight controller that is still silent is not a recovery, so none is
    -- announced here (#2664).
    -- No fuel seed here: announceSmartfuel() seeds the first reading it
    -- evaluates, whatever that reading is, and gating it in two places is how
    -- the zero case came to be announced at all. Skipping this branch is what
    -- keeps the first evaluation after a connect from carrying a sound.
    return
  end

  -- Everything from here to rememberCurrent() runs on connected ticks only: the disconnected
  -- path above returns before any of it. The announce* functions carry no session.connected
  -- check of their own, so a new caller on another path must check the connection first.
  watchFlightControllerTelemetry(now)
  announceCraftName()
  announcePackNotFull(now)
  announceArmed(now)
  announceProfile(now, "pidProfile", events.pid_profile, "profile.wav")
  announceProfile(now, "rateProfile", events.rate_profile, "rates.wav")
  announceBatteryProfile(now)
  announceGovernor(now)
  announceSystemAlerts(now)
  announceControlLimit(now)
  announceVoltage(now)
  announceEscTemp(now)
  announceMcuTemp(now)
  announceEscLoad(now)
  announceRescue(now)
  announceBecRxVoltage(now)
  announceMainPowerLost(now)
  announceSmartfuel(now)
  announceInitialFuel(now)
  announceTimer()
  announceAdjustment(now)
  rememberCurrent()
end

function audio_events.reset()
  lastSeenArmed = nil
  resetConnectAnnouncements()
  rescueLast = nil
  escTempLevel = ESC_TEMP_NONE
  escLoadLevel = ESC_LOAD_NONE
  resetEscLoadRise()
  fcSilent = false
  initialized = false
  disconnectApplied = false
  craftNameAnnounced = false
  adjWavs = nil
  for key in pairs(previous) do previous[key] = nil end
  for key in pairs(holdPrevious) do holdPrevious[key] = nil end
  for key in pairs(lastAlertAt) do lastAlertAt[key] = nil end
  clearAlertState()
  resetFuelAnnouncements()
  pendingAdjFunction = false
  adjChangedAt = nil
  resetTimerAudio()
  speakingUntil = 0
  mainPowerLostActive = false
  connectionLostAt = nil
  tuneSavedPending = false
  spokenUntil = 0
  lowVoltageHoldStart = nil
  for key in pairs(rollingSamples) do rollingSamples[key] = nil end
end

-- tasks/background.lua loads this task behind the first connect and hands over the first value that
-- each session field had since. That is the state which the next wakeup compares with, not the one at
-- the moment of the load. Nothing is spoken here. `tuneSaved` is true when a "tune_history.saved"
-- came while this task waited: it is announced like one that came after the load. Called once more
-- when Ethos' instruction limit ended the first call.
function audio_events.start(first, tuneSaved)
  ensureSettings()
  copySnapshot(first)
  clearAlertState()
  announceSystemAlerts(os.clock()) -- its first look at a word is silent
  rememberCurrent()
  initialized = true
  if tuneSaved == true then tuneSavedPending = true end
  -- Subscribed anew: that replays the latest snapshot.
  bus.unsubscribe("session.update", onSessionUpdate)
  bus.subscribe("session.update", onSessionUpdate)
end

-- The two sections as tasks/background.lua has them from the settings accessors, kept there while
-- this task waits: `{events = ..., timer = ...}`. Nothing is normalized a second time here.
function audio_events.setSettings(settings)
  settings = settings or {}
  keepSettings(settings.events or settingsStore.audioEvents(nil), settings.timer or settingsStore.audioTimer(nil))
end

return audio_events
