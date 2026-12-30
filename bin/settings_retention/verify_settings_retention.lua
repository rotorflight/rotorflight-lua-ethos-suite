-- No background-task module keeps the settings, or a whole session snapshot.
--
-- Run it:
--     lua5.4 bin/settings_retention/verify_settings_retention.lua
--
-- The settings are a tree of a dozen sections (events alone has ~55 keys, and
-- every saved dashboard theme adds one). tasks/logging.lua, tasks/audio_events.lua,
-- tasks/audio_switches.lua and lib/debug_log.lua each kept the last one they
-- were handed, from boot or from settings.update, although each reads only a
-- few values from it: so the boot copy and every published copy stayed in the
-- heap for the session. tasks/logging.lua also copied every key of every
-- session.update (~60) to read five.
--
-- This runs the real main.lua and background task, with a switch announcement
-- configured so that tasks/audio_switches.lua is loaded at all (since #2976 the
-- background task loads it only then), and pins:
--   * tasks/audio_switches.lua is loaded, so the next check covers it;
--   * a settings table published on settings.update is collected once the
--     publisher lets it go: no module keeps it;
--   * the values those modules read still follow it (debug and MSP logging);
--   * lib/settings_store.lua's read() hands a getter the shared settings and
--     returns only the getter's answer;
--   * tasks/logging.lua keeps the five session fields it reads, no others,
--     and clears them for a nil snapshot.

local NS = "rfsuite"

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    H.print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    H.print(string.format("  FAIL  %s", label))
    if detail then H.print("        " .. tostring(detail)) end
  end
end

-- The first upvalue called `name` reachable from the functions in `roots`.
local function upvalueFrom(roots, name, accept)
  local seen = {}
  local function walk(fn, depth)
    if depth > 6 or seen[fn] then return nil end
    seen[fn] = true
    for i = 1, 255 do
      local n, v = debug.getupvalue(fn, i)
      if not n then break end
      if n == name and (not accept or accept(v)) then return v end
      if type(v) == "function" then
        local found = walk(v, depth + 1)
        if found then return found end
      end
    end
  end
  for _, fn in pairs(roots) do
    if type(fn) == "function" then
      local found = walk(fn, 0)
      if found then return found end
    end
  end
end

-- A module that is not loaded keeps nothing: without a switch, tasks/audio_switches.lua
-- would pass the collection check below without being tested.
H.settings = {switches = {current = "1,2"}}
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
local bus = assert(package.loaded[NS .. ".bus"], "bus not loaded")
local requireModule = package.loaded[NS .. ".lib.require"]
local settingsStore = requireModule("lib/settings_store.lua")
local debugLog = requireModule("lib/debug_log.lua")
H.linkUp = true
task.init()
for i = 1, 400 do H.advance(0.05); H.sensorValue = 12 + (i % 7) * 0.1; task.wakeup() end
check("tasks/audio_switches.lua is loaded: a switch is configured",
  package.loaded[NS .. ".tasks.audio_switches"] ~= nil)

-- ---------------------------------------------------------------------------
-- settings.update: nothing keeps the published table
-- ---------------------------------------------------------------------------
local function publishSettings(debugLogs, logMsp)
  local settings = settingsStore.load()
  settings.developer = settings.developer or {}
  settings.developer.debug_logs = debugLogs
  settings.developer.log_msp = logMsp
  local probe = setmetatable({settings}, {__mode = "v"})
  bus.publish("settings.update", settings)
  settings = nil
  for _ = 1, 40 do H.advance(0.05); task.wakeup() end
  collectgarbage("collect")
  collectgarbage("collect")
  return probe[1] == nil
end

check("a published settings table is collected: no module keeps it", publishSettings(true, false))
check("the debug log follows it on", debugLog.enabled() == true and debugLog.mspEnabled() == false)
check("and a second one, turning MSP logging on, is collected too", publishSettings(false, true))
check("the debug log follows it off, and MSP logging on",
  debugLog.enabled() == false and debugLog.mspEnabled() == true)
publishSettings(false, false)

-- ---------------------------------------------------------------------------
-- settings_store.read()
-- ---------------------------------------------------------------------------
local handed
local answer = settingsStore.read(function(settings) handed = settings; return "answer" end)
check("read() returns the getter's answer", answer == "answer")
check("read() hands the getter the settings", type(handed) == "table" and type(handed.general) == "table")
check("read() hands the same table twice: it copies nothing",
  settingsStore.read(function(settings) return settings end) == handed)
check("read() with an accessor gives what the accessor gives on load()",
  settingsStore.read(settingsStore.syncNameEnabled) == settingsStore.syncNameEnabled(settingsStore.load()))
handed = nil

-- ---------------------------------------------------------------------------
-- tasks/logging.lua's session copy
-- ---------------------------------------------------------------------------
local logging = package.loaded[NS .. ".tasks.logging"] or upvalueFrom(task, "logging",
  function(v) return type(v) == "table" and type(v.wakeup) == "function" end)
check("tasks/logging.lua is loaded", type(logging) == "table")
local loggingSession = logging and upvalueFrom(logging, "session",
  function(v) return type(v) == "table" and type(v.wakeup) ~= "function" end)
check("its session copy is found", type(loggingSession) == "table")

local snapshot = H.sessionSnapshot(false)
local extra = 0
for _ in pairs(snapshot) do extra = extra + 1 end
bus.publish("session.update", snapshot)
local keys = {}
for key in pairs(loggingSession or {}) do keys[#keys + 1] = key end
table.sort(keys)
check(string.format("it keeps at most the five fields it reads (the snapshot has %d)", extra), #keys <= 5,
  table.concat(keys, ", "))
check("with their values", loggingSession and loggingSession.craftName == snapshot.craftName
  and loggingSession.mcuId == snapshot.mcuId and loggingSession.connected == true
  and loggingSession.isArmed == false)
bus.publish("session.update", nil)
check("a nil snapshot clears them", loggingSession and next(loggingSession) == nil)

H.print(string.format("%s: %d checks, %d failure(s)", failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
