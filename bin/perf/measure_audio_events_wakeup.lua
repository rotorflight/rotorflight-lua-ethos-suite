-- Measurement and invariant check for the audio events wakeup (issue #2610).
--
-- Run from the repository root:
--   lua5.4 bin/perf/measure_audio_events_wakeup.lua
--   lua5.4 bin/perf/measure_audio_events_wakeup.lua --self-test
--
-- The production source is loaded from src/rfsuite/tasks/audio_events.lua with loadfile() and
-- never changed. The eight connection guards that #2610 removed are gone from production, so the
-- measurement is of the current code only. The earlier baseline (with the guards) is recorded in
-- PR #2896 and is not rebuilt here.
--
-- Two things are checked on every run:
--   * the disconnect falling edge still resets what a reconnect must start over: the timer
--     audio, the low-voltage hold, the repeat counts of every episode group and the ESC
--     temperature level;
--   * a disconnected wakeup costs less than a connected one, since it returns before the
--     announce* calls.
--
-- --self-test also strips each falling-edge reset from a copy of the source and requires the
-- check to fail on it, so the check itself cannot go blind.
--
-- Instruction counts include only instructions in the loaded audio_events.lua chunk and its
-- functions. The Ethos stubs and the measurement harness are not charged, matching
-- bin/perf/instruction_harness.lua's counting convention.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local AUDIO_PATH = ROOT .. "/src/rfsuite/tasks/audio_events.lua"
local CHUNK_NAME = "@audio_events_measurement.lua"
local SAMPLE_COUNT = 20

local function readFile(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return (content:gsub("\r\n", "\n"))
end

-- The falling edge: from the first disconnected tick's reset block to its rememberCurrent().
local EDGE_START = "    disconnectApplied = true\n"
local EDGE_END = "    rememberCurrent()\n    return"

-- What a reconnect must find reset. Each entry is the text that must appear in the edge.
local FALLING_EDGE_RESETS = {
  {"resetTimerAudio()", "the timer audio"},
  {"lowVoltageHoldStart = nil", "the low-voltage hold"},
  {"for key in pairs(episodeCount) do episodeCount[key] = nil end", "the repeat counts of every episode"},
  {"escTempLevel = ESC_TEMP_NONE", "the ESC temperature level"},
}

local function edgeRange(source)
  local startAt = assert(source:find(EDGE_START, 1, true), "disconnect falling-edge marker not found")
  local endAt = assert(source:find(EDGE_END, startAt, true), "disconnect falling-edge end not found")
  return startAt, endAt + #EDGE_END - 1
end

local function assertFallingEdgeResets(source)
  local startAt, endAt = edgeRange(source)
  local edge = source:sub(startAt, endAt)
  for _, reset in ipairs(FALLING_EDGE_RESETS) do
    assert(edge:find(reset[1], 1, true), reset[2] .. " is not reset on the disconnect falling edge")
  end
end

-- A copy of the source with one reset removed from the falling edge only.
local function withoutEdgeReset(source, needle)
  local startAt, endAt = edgeRange(source)
  local edge = source:sub(startAt, endAt)
  local first, last = edge:find(needle, 1, true)
  assert(first, "reset not in the falling edge: " .. needle)
  return source:sub(1, startAt - 1) .. edge:sub(1, first - 1) .. edge:sub(last + 1) .. source:sub(endAt + 1)
end

local EVENTS = {
  governor = true,
  voltage = true,
  main_power_lost = true,
  temp_esc = true,
  bec_voltage = true,
  rx_voltage = true,
  smartfuel = true,
  adj_v = true,
}

local TIMER = {
  timeraudioenable = true,
  prealerton = false,
  postalerton = false,
}

local CONNECTED = {
  connected = true,
  isArmed = true,
  governorMode = 1,
  governorState = 0,
  voltage = 24,
  batteryConfig = {cellCount = 6, vbatWarningCell = 3.3},
  tempEsc = 35,
  becVoltage = 8,
  mainPowerLost = false,
  mainPowerFalling = false,
  mainPowerBackAbove = 1,
  fuelPercent = 100,
  adjFunction = 0,
  adjValue = 0,
  timerLive = 10,
  timerTarget = 300,
}

local DISCONNECTED = {}
for key, value in pairs(CONNECTED) do DISCONNECTED[key] = value end
DISCONNECTED.connected = false

local function createEnvironment()
  local savedRequire = package.loaded["rfsuite.lib.require"]
  local savedSystem = rawget(_G, "system")
  local savedClock = os.clock
  local handlers = {}
  local events = {}
  for key, value in pairs(EVENTS) do events[key] = value end
  local timer = {}
  for key, value in pairs(TIMER) do timer[key] = value end
  local settingsSnapshot = {events = events, timer = timer}

  local bus = {
    subscribe = function(topic, callback) handlers[topic] = callback end,
    publish = function() end,
  }
  local settingsStore = {
    load = function() return settingsSnapshot end,
    audioEvents = function(snapshot) return snapshot.events or {} end,
    audioTimer = function(snapshot) return snapshot.timer or {} end,
  }
  local dependencies = {
    ["lib/bus.lua"] = bus,
    ["lib/battery_profile_index.lua"] = {
      index0 = function(value) return value end,
    },
    ["lib/engine_type.lua"] = {
      isElectric = function() return false end,
    },
    ["lib/settings_store.lua"] = settingsStore,
    ["lib/main_power.lua"] = {THRESHOLD_VOLTS = 1},
    -- The production list of session fields (the same one tasks/background.lua keeps).
    ["lib/audio_session_keys.lua"] = dofile(ROOT .. "/src/rfsuite/lib/audio_session_keys.lua"),
  }

  package.loaded["rfsuite.lib.require"] = function(name)
    local dependency = dependencies[name]
    assert(dependency, "unexpected audio_events dependency: " .. tostring(name))
    return dependency
  end

  _G.system = {
    getAudioVoice = function() return "en/default" end,
    playFile = function() end,
    playNumber = function() end,
    playHaptic = function() end,
  }
  os.clock = function() return 100 end

  local environment = {
    handlers = handlers,
    settingsSnapshot = settingsSnapshot,
  }

  function environment.update(snapshot)
    assert(handlers["session.update"], "audio_events did not subscribe to session.update")
    handlers["session.update"](snapshot)
  end

  function environment.updateSettings()
    assert(handlers["settings.update"], "audio_events did not subscribe to settings.update")
    handlers["settings.update"](settingsSnapshot)
  end

  function environment.cleanup()
    for key in pairs(handlers) do handlers[key] = nil end
    package.loaded["rfsuite.lib.require"] = savedRequire
    _G.system = savedSystem
    os.clock = savedClock
  end

  return environment
end

local function measureHeap(source)
  local environment = createEnvironment()
  local wasRunning = collectgarbage("isrunning")
  collectgarbage("stop")

  local ok, parseKiB, runtimeKiB = xpcall(function()
    collectgarbage("collect")
    local beforeParse = collectgarbage("count")
    local chunk, loadError = load(source, CHUNK_NAME)
    assert(chunk, loadError)
    collectgarbage("collect")
    local parsedKiB = collectgarbage("count") - beforeParse

    local audio = chunk()
    chunk = nil
    environment.updateSettings()
    collectgarbage("collect")
    local retainedRuntimeKiB = collectgarbage("count") - beforeParse
    audio = nil
    return parsedKiB, retainedRuntimeKiB
  end, debug.traceback)

  environment.cleanup()
  environment = nil
  collectgarbage("collect")
  if wasRunning then collectgarbage("restart") end
  if not ok then error(parseKiB, 0) end

  return parseKiB, runtimeKiB
end

local function findUpvalue(fn, wanted)
  for index = 1, 100 do
    local name, value = debug.getupvalue(fn, index)
    if not name then break end
    if name == wanted then return value end
  end
  error("could not find audio_events.wakeup upvalue " .. wanted)
end

local function countInstructions(fn, sourceName)
  local count = 0
  local function hook()
    local info = debug.getinfo(2, "S")
    if info and info.source == sourceName then count = count + 1 end
  end

  debug.sethook(hook, "", 1)
  local ok, err = pcall(fn)
  debug.sethook()
  if not ok then error(err, 0) end
  return count
end

local function summarize(samples)
  local minimum, maximum, total = math.huge, -math.huge, 0
  local ordered = {}
  for index = 1, #samples do
    local value = samples[index]
    if value < minimum then minimum = value end
    if value > maximum then maximum = value end
    total = total + value
    ordered[index] = value
  end
  table.sort(ordered)
  local middle = math.floor((#ordered + 1) / 2)
  local median = ordered[middle]
  if #ordered % 2 == 0 then
    median = (median + ordered[middle + 1]) / 2
  end
  return {
    minimum = minimum,
    maximum = maximum,
    average = total / #samples,
    median = median,
  }
end

local function sampleWakeup(rig, snapshot)
  local samples = {}
  for index = 1, SAMPLE_COUNT do
    rig.environment.update(snapshot)
    samples[index] = countInstructions(rig.audio.wakeup, rig.sourceName)
  end
  return summarize(samples)
end

local function measureVariant(source)
  local environment = createEnvironment()
  local sourceName = CHUNK_NAME
  local chunk, loadError = load(source, sourceName)
  assert(chunk, loadError)
  local audio = chunk()
  chunk = nil
  environment.updateSettings()

  local rig = {
    environment = environment,
    audio = audio,
    sourceName = sourceName,
  }

  local ensureSettings = findUpvalue(audio.wakeup, "ensureSettings")
  local rememberCurrent = findUpvalue(audio.wakeup, "rememberCurrent")

  environment.update(CONNECTED)
  audio.wakeup()
  for _ = 1, 5 do
    audio.wakeup()
  end

  local connected = sampleWakeup(rig, CONNECTED)

  environment.update(DISCONNECTED)
  audio.wakeup()
  local disconnected = sampleWakeup(rig, DISCONNECTED)

  local ensureSettingsInstructions = countInstructions(ensureSettings, sourceName)
  local rememberCurrentInstructions = countInstructions(rememberCurrent, sourceName)

  audio = nil
  rig.audio = nil
  environment.cleanup()
  environment = nil
  rig = nil

  return {
    connected = connected,
    disconnected = disconnected,
    ensureSettings = ensureSettingsInstructions,
    rememberCurrent = rememberCurrentInstructions,
  }
end

local function hasArgument(wanted)
  for _, value in ipairs(arg or {}) do
    if value == wanted then return true end
  end
  return false
end

assert(_VERSION == "Lua 5.4", "this measurement requires Lua 5.4, got " .. tostring(_VERSION))

local source = readFile(AUDIO_PATH)
assertFallingEdgeResets(source)

if hasArgument("--self-test") then
  for _, reset in ipairs(FALLING_EDGE_RESETS) do
    local stripped = withoutEdgeReset(source, reset[1])
    local ok = pcall(assertFallingEdgeResets, stripped)
    assert(not ok, "self-test failed: the check still passes without " .. reset[2])
  end
  print("self-test passed: each falling-edge reset is required by the check")
end

local heapSamples = {parse = {}, runtime = {}}
for index = 1, SAMPLE_COUNT do
  heapSamples.parse[index], heapSamples.runtime[index] = measureHeap(source)
end
local parse = summarize(heapSamples.parse)
local runtime = summarize(heapSamples.runtime)
local production = measureVariant(source)

assert(production.disconnected.maximum < production.connected.minimum,
  "a disconnected wakeup costs as much as a connected one: the early return is gone")

local function row(label, stats)
  return string.format("  %s min %d | max %d | avg %.1f", label, stats.minimum, stats.maximum, stats.average)
end

print("")
print("Audio events wakeup measurement (issue #2610)")
print("Lua VM: " .. _VERSION .. " (patch release is not pinned by this invocation)")
print("Source: " .. (os.getenv("GITHUB_SHA") or "local working tree"))
print("Samples per state: " .. SAMPLE_COUNT)
print("Clock: os.clock is fixed at 100; time-gated hold, repeat and speakingUntil paths are not sampled.")
print("")
print(string.format("Heap (KiB, %d samples): parse avg %.3f | runtime avg %.3f (retained from the pre-load baseline)",
  SAMPLE_COUNT, parse.average, runtime.average))
print("")
print("Instructions per wakeup")
print(row("connected:   ", production.connected))
print(row("disconnected:", production.disconnected))
print("")
print("Disconnected steady-state function cost (instructions per call)")
print(string.format("  ensureSettings():  %d", production.ensureSettings))
print(string.format("  rememberCurrent(): %d", production.rememberCurrent))
print("")
print("Falling-edge resets verified: " .. (function()
  local names = {}
  for _, reset in ipairs(FALLING_EDGE_RESETS) do names[#names + 1] = reset[1] end
  return table.concat(names, ", ")
end)())
print("This harness does not modify production audio_events.lua.")
