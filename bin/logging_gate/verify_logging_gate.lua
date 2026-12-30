-- The telemetry logging task is loaded only while telemetry logging is switched on (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/logging_gate/verify_logging_gate.lua
--
-- Telemetry logging writes a CSV log of each flight to LOGS:/rfsuite/telemetry; it is on by
-- default, and a pilot who switches it off in Settings > General must not load tasks/logging.lua.
-- Each case runs in its own process, because the loaded modules are per process:
--   off      switched off at boot: not loaded, no logging job;
--   on       on at boot (the default): loaded, its job scheduled and running;
--   runtime  switched on with a real Save (settings_store.commit(), then settings.update): not
--            loaded inside that publish, but by the next wakeup, handed the saved values, its job
--            runs, and a later Save that switches it off reaches the loaded module;
--   race     switched on while no tick has room to load it: the waiting request keeps no settings
--            table alive, and switching it off again before the load drops the request;
--   unload   switched on while no tick has room, then the task is unloaded and starts again with
--            logging off in the file: the old request does not survive the unload;
--   retry    the first load fails: it is reported once and a later tick loads the module;
--   paused   logging is on, and a Save switches it off while the module is being loaded, as a
--            callback pause can do on the radio: the loaded module must be off, and not on.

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
  local IS_WINDOWS = package.config:sub(1, 1) == "\\"
  local function shellQuote(s)
    if IS_WINDOWS then return '"' .. s .. '"' end
    return "'" .. s:gsub("'", "'\\''") .. "'"
  end
  -- The interpreter is the lowest negative index of arg: options given to it
  -- (lua5.4 -W script) stand between it and the script.
  local first = -1
  while arg[first - 1] ~= nil do first = first - 1 end
  local interpreter = arg[first] or "lua5.4"
  local script = debug.getinfo(1, "S").source:sub(2)
  local cases = {"off", "on", "runtime", "race", "unload", "retry", "paused"}
  local failures = 0
  for _, case in ipairs(cases) do
    local command = table.concat({shellQuote(interpreter), shellQuote(script), case}, " ")
    -- cmd.exe drops the first and the last quote of a line that has more than two:
    -- one more pair around the whole line keeps the quotes of each word.
    if IS_WINDOWS then command = '"' .. command .. '"' end
    local ok = os.execute(command)
    local good = ok == true or ok == 0
    say(string.format("%s  %s", good and "ok  " or "FAIL", case))
    if not good then failures = failures + 1 end
  end
  say(string.format("%d case(s), %d failed", #cases, failures))
  os.exit(failures == 0 and 0 or 1)
end

local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")

local MODULE = "rfsuite.tasks.logging"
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

-- The first upvalue called `name` reachable from fn that accept(value) takes. A value of false
-- counts as found: the walk reports whether it found one apart from the value itself.
local function upvalueFrom(fn, name, accept)
  local seen = {}
  local function walk(f, depth)
    if depth > 6 or seen[f] then return false end
    seen[f] = true
    for i = 1, 255 do
      local n, v = debug.getupvalue(f, i)
      if not n then break end
      if n == name and (not accept or accept(v)) then return true, v end
      if type(v) == "function" then
        local found, value = walk(v, depth + 1)
        if found then return true, value end
      end
    end
    return false
  end
  local _, value = walk(fn, 0)
  return value
end

-- Saves telemetry logging the way Settings > General does: the file holds it afterwards, then the
-- page's commit() and publish. Returns nothing, so the caller keeps no reference to the snapshot.
-- Declared here because the "paused" wrapper below calls it while the module loads.
local save

-- The first load of tasks/logging.lua fails in "retry".
local plantedFailures = 0
if CASE == "retry" then
  table.insert(H.chunkWrappers, function(path, chunk)
    if type(path) == "string" and path:match("tasks/logging%.lua$") and plantedFailures == 0 then
      return function()
        plantedFailures = plantedFailures + 1
        error("planted load failure", 0)
      end
    end
    return chunk
  end)
  H.watchPrint("loading tasks/logging.lua failed")
end

-- While tasks/logging.lua loads, the pilot saves "off": the chunk runs a Save before its own body.
if CASE == "paused" then
  table.insert(H.chunkWrappers, function(path, chunk)
    if type(path) == "string" and path:match("tasks/logging%.lua$") then
      return function(...)
        save(false)
        return chunk(...)
      end
    end
    return chunk
  end)
end

-- "on", "retry" and "paused" start with the default (on); the others with telemetry logging off.
local startsOn = CASE == "on" or CASE == "retry" or CASE == "paused"
H.settings = {
  dashboard = {theme = "system/default", use_same_theme = true},
  general = startsOn and {} or {telemetry_logging = false},
}
H.useCrsf()
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
H.linkUp = false
task.init()

-- Each wakeup is one Ethos callback, so the instruction count it is given starts at 0.
H.start()
local function wakeups(n)
  for _ = 1, n do
    H.advance(0.05)
    H.measure(task.wakeup)
  end
end
-- With a limit of one instruction every tick is out of room, and nothing optional loads.
local function noRoom() H.LIMIT = 1 end
local function room() H.LIMIT = 20000 end

-- Enough wakeups for the load steps and finishInit() to run.
local bus = assert(package.loaded["rfsuite.lib.bus"], "bus not loaded")
local settingsStore = assert(package.loaded["rfsuite.lib.settings_store"], "settings store not loaded")

save = function(on, interval)
  H.settings.general = {telemetry_logging = on, log_sample_interval = interval}
  local edited = settingsStore.load()
  edited.general.telemetry_logging = on
  if interval then edited.general.log_sample_interval = interval end
  bus.publish("settings.update", assert(settingsStore.commit(edited), "commit failed"))
end

wakeups(200)

local function scheduled(name)
  local scheduler = upvalueFrom(task.wakeup, "scheduler",
    function(v) return type(v) == "table" and type(v.tasks) == "table" end)
  for _, job in ipairs(scheduler and scheduler.tasks or {}) do
    if job.name == name then return true end
  end
  return false
end

-- Counts the module's job runs: the scheduler calls its wakeup field.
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

local function moduleValue(name)
  local module = package.loaded[MODULE]
  return module and upvalueFrom(module.setSettings, name)
end

if CASE == "off" then
  check("switched off at boot: tasks/logging.lua is not loaded", not loaded())
  check("switched off at boot: no logging job is scheduled", not scheduled("logging"))
elseif CASE == "on" then
  check("on at boot (the default): tasks/logging.lua is loaded", loaded())
  check("on at boot: the logging job is scheduled", scheduled("logging"))
  countJobRuns()
  wakeups(10)
  check("on at boot: the logging job runs", jobRuns > 0, "runs: " .. jobRuns)
elseif CASE == "runtime" then
  check("switched off at boot: not loaded", not loaded())
  save(true, 3)
  check("switched on with a Save: not loaded inside the Save's publish", not loaded())
  wakeups(1)
  check("switched on with a Save: the next wakeup loads it", loaded())
  check("switched on with a Save: the logging job is scheduled", scheduled("logging"))
  check("it is handed the saved values: logging on", moduleValue("loggingOn") == true,
    "loggingOn = " .. tostring(moduleValue("loggingOn")))
  check("it is handed the saved values: a sample every 3 s", moduleValue("sampleSeconds") == 3,
    "sampleSeconds = " .. tostring(moduleValue("sampleSeconds")))
  countJobRuns()
  wakeups(10)
  check("switched on with a Save: the logging job runs", jobRuns > 0, "runs: " .. jobRuns)
  save(false)
  wakeups(2)
  check("switched off again with a Save: the loaded module follows it", moduleValue("loggingOn") == false,
    "loggingOn = " .. tostring(moduleValue("loggingOn")))
elseif CASE == "race" then
  noRoom()
  -- The Save's snapshot, watched through a weak table only.
  H.settings.general = {telemetry_logging = true}
  local edited = settingsStore.load()
  edited.general.telemetry_logging = true
  local probe = setmetatable({assert(settingsStore.commit(edited), "commit failed")}, {__mode = "v"})
  edited = nil
  bus.publish("settings.update", probe[1])
  wakeups(5)
  check("switched on while no tick has room: not loaded yet", not loaded())
  collectgarbage("collect")
  collectgarbage("collect")
  check("the waiting request keeps no settings table alive: the Save's snapshot is collected", probe[1] == nil)
  save(false)
  room()
  wakeups(10)
  check("switched off again before the load: the request is dropped, nothing is loaded", not loaded())
  check("and no logging job is scheduled", not scheduled("logging"))
elseif CASE == "unload" then
  noRoom()
  save(true)
  wakeups(5)
  check("switched on while no tick has room: not loaded yet", not loaded())
  local entry = package.loaded["ethos.suite.tasks"] and package.loaded["ethos.suite.tasks"].rfsuite
  check("the task can be unloaded", entry ~= nil and entry.unload() == true)
  -- Switched off while the task was not running: no settings.update reaches it.
  H.settings.general = {telemetry_logging = false}
  local edited = settingsStore.load()
  edited.general.telemetry_logging = false
  assert(settingsStore.commit(edited), "commit failed")
  edited = nil
  room()
  wakeups(200)
  check("the task has started again", scheduled("session"))
  check("started again with logging off: the request from before the unload is gone", not loaded())
elseif CASE == "paused" then
  check("on at boot, and a Save switched it off while the module loaded: the module is loaded", loaded())
  check("and it is handed the off setting: logging is off, not on by default",
    moduleValue("loggingOn") == false, "loggingOn = " .. tostring(moduleValue("loggingOn")))
  check("and no logging job writes while it is off", scheduled("logging") and moduleValue("loggingOn") == false)
elseif CASE == "retry" then
  check("the planted failure was hit", plantedFailures == 1, "failures: " .. plantedFailures)
  check("the failed load is reported once", H.watched("loading tasks/logging.lua failed") == 1,
    "reported " .. H.watched("loading tasks/logging.lua failed") .. " times")
  check("a later tick loads the module", loaded())
  check("and schedules its job", scheduled("logging"))
end

os.exit(failures == 0 and 0 or 1)
