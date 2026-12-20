-- Measurement-only investigation for issue #2610.
--
-- Run from the repository root:
--   lua5.4 bin/perf/measure_audio_events_wakeup.lua
--   lua5.4 bin/perf/measure_audio_events_wakeup.lua --self-test
--
-- The baseline is loaded from src/rfsuite/tasks/audio_events.lua with loadfile().
-- The prototype is written to a temporary file and loaded the same way. Only
-- the eight redundant connection guards are removed from the prototype; the
-- production source is never changed.
--
-- Instruction counts include only instructions in the loaded audio_events.lua
-- chunk and its functions. The Ethos stubs and the measurement harness are not
-- charged, matching bin/perf/instruction_harness.lua's counting convention.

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

local function replaceInFunction(source, functionName, oldText, newText)
  local marker = "local function " .. functionName .. "("
  local startAt = assert(source:find(marker, 1, true), "missing function " .. functionName)
  local nextLocal = source:find("\nlocal function ", startAt + #marker, true)
  local nextPublic = source:find("\nfunction audio_events.", startAt + #marker, true)
  local finishAt = #source + 1
  if nextLocal and nextLocal < finishAt then finishAt = nextLocal end
  if nextPublic and nextPublic < finishAt then finishAt = nextPublic end

  local body = source:sub(startAt, finishAt - 1)
  local first, last = body:find(oldText, 1, true)
  assert(first, "missing expected guard in " .. functionName)
  body = body:sub(1, first - 1) .. newText .. body:sub(last + 1)
  return source:sub(1, startAt - 1) .. body .. source:sub(finishAt)
end

local function makePrototype(source)
  local prototype = source
  local removed = 0
  local function remove(functionName, oldText, replacement)
    prototype = replaceInFunction(prototype, functionName, oldText, replacement)
    removed = removed + 1
  end

  remove("announceGovernor",
    "if session.connected ~= true or session.isArmed ~= true then return end",
    "if session.isArmed ~= true then return end")
  remove("announceVoltage",
    "  if session.connected ~= true then\n    lowVoltageHoldStart = nil\n    return\n  end\n",
    "")
  remove("announceMainPowerLost",
    "  if session.connected ~= true then return end\n",
    "")
  remove("announceEscTemp",
    "  if not events.temp_esc or session.connected ~= true then\n",
    "  if not events.temp_esc then\n")
  remove("announceBecRxVoltage",
    "  if session.connected ~= true then return end\n",
    "")
  remove("announceSmartfuel",
    "  if session.connected ~= true then return end\n",
    "")
  remove("announceAdjustment",
    "  if session.connected ~= true then return end\n",
    "")
  remove("announceTimer",
    "  if session.connected ~= true then\n    resetTimerAudio()\n    return\n  end\n",
    "")

  for _, name in ipairs({
    "announceGovernor", "announceVoltage", "announceMainPowerLost",
    "announceEscTemp", "announceBecRxVoltage", "announceSmartfuel",
    "announceAdjustment", "announceTimer",
  }) do
    local marker = "local function " .. name .. "("
    local startAt = assert(prototype:find(marker, 1, true))
    local nextLocal = prototype:find("\nlocal function ", startAt + #marker, true)
    local nextPublic = prototype:find("\nfunction audio_events.", startAt + #marker, true)
    local finishAt = #prototype + 1
    if nextLocal and nextLocal < finishAt then finishAt = nextLocal end
    if nextPublic and nextPublic < finishAt then finishAt = nextPublic end
    local body = prototype:sub(startAt, finishAt - 1)
    assert(not body:find("session.connected ~= true", 1, true),
      "connection check remains in prototype function " .. name)
  end
  return prototype, removed
end

local function assertFallingEdgeResets(source)
  local edgeStart = assert(source:find("    disconnectApplied = true\n", 1, true),
    "disconnect falling-edge marker not found")
  local edgeEnd = assert(source:find("    rememberCurrent()\n    return", edgeStart, true),
    "disconnect falling-edge end not found")
  local edge = source:sub(edgeStart, edgeEnd)
  assert(edge:find("resetTimerAudio()", 1, true),
    "resetTimerAudio() is not preserved on the disconnect falling edge")
  assert(edge:find("lowVoltageHoldStart = nil", 1, true),
    "lowVoltageHoldStart reset is not preserved on the disconnect falling edge")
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

local function sampleHeapPair(baselineSource, prototypeSource)
  local samples = {
    baselineParse = {},
    prototypeParse = {},
    baselineRuntime = {},
    prototypeRuntime = {},
    parseDelta = {},
    runtimeDelta = {},
  }
  for index = 1, SAMPLE_COUNT do
    local baselineParse, baselineRuntime = measureHeap(baselineSource)
    local prototypeParse, prototypeRuntime = measureHeap(prototypeSource)
    samples.baselineParse[index] = baselineParse
    samples.prototypeParse[index] = prototypeParse
    samples.baselineRuntime[index] = baselineRuntime
    samples.prototypeRuntime[index] = prototypeRuntime
    samples.parseDelta[index] = prototypeParse - baselineParse
    samples.runtimeDelta[index] = prototypeRuntime - baselineRuntime
  end
  return samples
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
local prototype, removed = makePrototype(source)

if hasArgument("--self-test") then
  local ok = pcall(makePrototype, prototype)
  assert(not ok, "prototype self-test failed: a second removal pass unexpectedly succeeded")
  assertFallingEdgeResets(prototype)
  print("self-test passed: 8 guards isolated; falling-edge resets retained")
end

local heapSamples = sampleHeapPair(source, prototype)
local baselineParse = summarize(heapSamples.baselineParse)
local prototypeParse = summarize(heapSamples.prototypeParse)
local parseDelta = summarize(heapSamples.parseDelta)
local baselineRuntime = summarize(heapSamples.baselineRuntime)
local prototypeRuntime = summarize(heapSamples.prototypeRuntime)
local runtimeDelta = summarize(heapSamples.runtimeDelta)
local baseline = measureVariant(source)
local after = measureVariant(prototype)

local function signed(value)
  return string.format("%+.3f", value)
end

local connectedSaving = baseline.connected.maximum - after.connected.maximum
local connectedPercent = baseline.connected.maximum > 0
  and (connectedSaving * 100 / baseline.connected.maximum) or 0
local disconnectedSaving = baseline.disconnected.maximum - after.disconnected.maximum
assert(disconnectedSaving == 0,
  "disconnected wakeup changed even though the path returns before announce* calls")

print("")
print("Audio events wakeup measurement (issue #2610)")
print("Lua VM: " .. _VERSION .. " (patch release is not pinned by this invocation)")
print("Source: " .. (os.getenv("GITHUB_SHA") or "local working tree"))
print("Prototype: " .. removed .. " in-memory guard removals; production source unchanged")
print("Samples per state: " .. SAMPLE_COUNT)
print("Clock: os.clock is fixed at 100; time-gated hold, repeat and speakingUntil paths are not sampled.")
print("")
print("Heap (KiB; paired samples, full collection; runtime is retained from the pre-load baseline)")
print(string.format(
  "  parse:   baseline avg %.3f | prototype avg %.3f | paired delta median %s (range %.3f..%.3f)",
  baselineParse.average, prototypeParse.average, signed(parseDelta.median),
  parseDelta.minimum, parseDelta.maximum))
print(string.format(
  "  runtime: baseline avg %.3f | prototype avg %.3f | paired delta median %s (range %.3f..%.3f)",
  baselineRuntime.average, prototypeRuntime.average, signed(runtimeDelta.median),
  runtimeDelta.minimum, runtimeDelta.maximum))
print("  Parse delta is the compiled-chunk size change from removing eight guard branches.")
print("  Runtime heap varies with allocator state; use the paired median and range, not one run.")
print("")
print("Instructions per wakeup (baseline -> prototype; min / max / average)")
print(string.format("  connected:    %d / %d / %.1f -> %d / %d / %.1f",
  baseline.connected.minimum, baseline.connected.maximum, baseline.connected.average,
  after.connected.minimum, after.connected.maximum, after.connected.average))
print(string.format("  disconnected: %d / %d / %.1f -> %d / %d / %.1f",
  baseline.disconnected.minimum, baseline.disconnected.maximum, baseline.disconnected.average,
  after.disconnected.minimum, after.disconnected.maximum, after.disconnected.average))
print("")
print("Disconnected steady-state function cost (instructions per call)")
print(string.format("  ensureSettings():  baseline %d | prototype %d",
  baseline.ensureSettings, after.ensureSettings))
print(string.format("  rememberCurrent(): baseline %d | prototype %d",
  baseline.rememberCurrent, after.rememberCurrent))
print("")
print(string.format("Connected saving: %d instructions/tick (%.2f%% of baseline maximum)",
  connectedSaving, connectedPercent))
print(string.format(
  "Disconnected saving: %d instructions/tick (expected zero: wakeup returns before announce* calls)",
  disconnectedSaving))
print("Falling-edge reset verified: resetTimerAudio() and lowVoltageHoldStart = nil")
print("Telemetry-lost/recovered code and production audio_events.lua were not modified.")
