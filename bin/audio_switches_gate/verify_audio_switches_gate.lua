-- The audio switch task is loaded only when a switch announcement is configured (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/audio_switches_gate/verify_audio_switches_gate.lua
--
-- A pilot without switches must not load tasks/audio_switches.lua (about 7 kB of Lua
-- heap). A pilot with a switch must have it loaded and its job running, whether the switch
-- was configured before boot or saved while the suite runs. Each case runs in its own
-- process, because the loaded modules are per process.
--
-- What it pins, besides loaded or not:
--   * a switch saved on a page goes the real way (settings_store.commit(), which drops the
--     store's copy, then settings.update): the module is not loaded inside that publish, which
--     is the page's Save callback, but by the background task's next wakeup;
--   * neither that publish, nor the wakeups after it, nor a model switch parse settings.ini in
--     one go (ini.load_ini_file): the store has no copy then, and a full parse costs about 40% of
--     a callback's instruction limit;
--   * the audio_switches job runs once the module is loaded, and again after a model switch,
--     which also makes the module look its switch sources up again.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local function say(line)
  io.stdout:write(line, "\n")
end

local CASE = arg and arg[1]

if not CASE then
  -- The parent run: each case in a child process, then the verdict.
  local interpreter = (arg and arg[-1]) or "lua5.4"
  local script = debug.getinfo(1, "S").source:sub(2)
  local cases = {"none", "boot"}
  local failures = 0
  for _, case in ipairs(cases) do
    -- No quotes: cmd.exe reads a quoted first word as a file name only when it is
    -- the sole quoted word, and our paths have no spaces.
    local ok = os.execute(string.format("%s %s %s", interpreter, script, case))
    local good = ok == true or ok == 0
    say(string.format("%s  %s", good and "ok  " or "FAIL", case))
    if not good then failures = failures + 1 end
  end
  say(string.format("%d case(s), %d failed", #cases, failures))
  os.exit(failures == 0 and 0 or 1)
end

local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")

local MODULE = "rfsuite.tasks.audio_switches"
local function loaded()
  return package.loaded[MODULE] ~= nil
end

local failures = 0
local function check(name, ok, detail)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then
    failures = failures + 1
    if detail then say("        " .. tostring(detail)) end
  end
end

-- "boot" has a switch configured before the suite starts; "none" has none.
H.settings = {
  dashboard = {theme = "system/default", use_same_theme = true},
  switches = CASE == "boot" and {current = "1,2"} or {},
}
H.useCrsf()
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
H.linkUp = false
task.init()

local bus = assert(package.loaded["rfsuite.lib.bus"], "bus not loaded")
local settingsStore = assert(package.loaded["rfsuite.lib.settings_store"], "settings store not loaded")
local ini = assert(package.loaded["rfsuite.lib.ini"], "ini not loaded")

-- Full parses of settings.ini: ini.load_ini_file is what settings_store.load() calls when the
-- store holds no copy. loadStep() reads the file in slices through open_reader instead.
local parses = 0
local loadIni = ini.load_ini_file
ini.load_ini_file = function(...)
  parses = parses + 1
  return loadIni(...)
end

-- Look-ups of the switch's own source ("1,2"): the module makes one per switch whenever it sets
-- its switches up. Other callers of system.getSource (the telemetry sensors) do not count.
local lookups = 0
local getSource = system.getSource
system.getSource = function(query, ...)
  if type(query) == "table" and query.category == 1 and query.member == 2 then lookups = lookups + 1 end
  return getSource(query, ...)
end

local function wakeups(n)
  for _ = 1, n do
    H.advance(0.05)
    task.wakeup()
  end
end

-- Counts the module's job runs from here on: the scheduler calls the module's wakeup field.
local jobRuns = 0
local function countJobRuns()
  local module = package.loaded[MODULE]
  if not module or module.countedWakeup then return end
  local wakeup = module.wakeup
  module.wakeup = function(...)
    jobRuns = jobRuns + 1
    return wakeup(...)
  end
  module.countedWakeup = true
end

-- A model switch while the store holds no copy, as after any Save: Ethos calls init again.
local function modelSwitch(label)
  settingsStore.commit(settingsStore.load())
  local parsesBefore = parses
  task.init()
  check(label .. ": the model switch parses no settings.ini in its callback", parses == parsesBefore,
    string.format("%d full parse(s)", parses - parsesBefore))
end

-- Enough wakeups for the load steps, finishInit() and the deferred load to run.
wakeups(200)

if CASE == "none" then
  check("no switch configured: tasks/audio_switches.lua is not loaded", not loaded())

  modelSwitch("no switch configured")
  wakeups(10)
  check("no switch configured: after a model switch the module is still not loaded", not loaded())

  -- A switch saved on the audio switches page: what the file holds afterwards, then the page's
  -- commit() and publish (app/pages/settings_audio_switches.lua).
  H.settings.switches = {current = "1,2"}
  local edited = settingsStore.load()
  edited.switches = {current = "1,2"}
  local published = assert(settingsStore.commit(edited), "commit failed")
  local parsesBefore = parses
  bus.publish("settings.update", published)
  check("a saved switch: the module is not loaded inside the Save's publish", not loaded())
  check("a saved switch: the Save's publish parses no settings.ini", parses == parsesBefore,
    string.format("%d full parse(s)", parses - parsesBefore))

  local lookupsBefore = lookups
  wakeups(1)
  check("a saved switch: the background task's next wakeup loads the module", loaded())
  countJobRuns()
  wakeups(10)
  check("a saved switch: the audio_switches job runs", jobRuns > 0, "runs: " .. jobRuns)
  check("a saved switch: the module sets the saved switch up", lookups > lookupsBefore,
    "look-ups: " .. (lookups - lookupsBefore))
  check("a saved switch: neither the load nor the job parses settings.ini", parses == parsesBefore,
    string.format("%d full parse(s)", parses - parsesBefore))

  modelSwitch("a saved switch")
  local runsBefore, lookupsAfterSwitch = jobRuns, lookups
  wakeups(10)
  check("a saved switch: after a model switch the job runs again", jobRuns > runsBefore,
    "runs: " .. (jobRuns - runsBefore))
  check("a saved switch: after a model switch the sources are looked up again", lookups > lookupsAfterSwitch,
    "look-ups: " .. (lookups - lookupsAfterSwitch))
elseif CASE == "boot" then
  check("switch configured before boot: tasks/audio_switches.lua is loaded", loaded())
  countJobRuns()
  wakeups(10)
  check("switch configured before boot: the audio_switches job runs", jobRuns > 0, "runs: " .. jobRuns)

  modelSwitch("switch configured before boot")
  local runsBefore, lookupsBefore = jobRuns, lookups
  wakeups(10)
  check("switch configured before boot: after a model switch the job runs again", jobRuns > runsBefore,
    "runs: " .. (jobRuns - runsBefore))
  check("switch configured before boot: after a model switch the sources are looked up again",
    lookups > lookupsBefore, "look-ups: " .. (lookups - lookupsBefore))
end

os.exit(failures == 0 and 0 or 1)
