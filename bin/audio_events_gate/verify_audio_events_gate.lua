-- The voice announcements are loaded with the first connection (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/audio_events_gate/verify_audio_events_gate.lua
--
-- tasks/audio_events.lua has nothing to say before the first connection, so tasks/background.lua
-- loads it then. The real background task and the real
-- announcements are driven with session snapshots, and the sound files are noted. Each case runs in its
-- own process, because the loaded modules are per process:
--   ground    boot and a minute without a connection: not loaded;
--   connect   loaded by the next wakeup, which says nothing; armed right behind it: announced;
--   settings  a switch saved before the connection is the one that counts, without reading the file;
--   late      no tick has room for 3 s, and the model is armed and a profile changed meanwhile: both
--             are announced once it is loaded;
--   alert     an FC status alert that comes up while no tick has room is announced as well;
--   drop      the link goes before a tick has room: not loaded, and the next connection loads it
--             without announcing what differs from the one before, nor a tune save from then;
--   retry     the first load fails: reported once, a try some seconds later loads it, armed is said;
--   startfail the module loads, but its start fails: reported once, a try some seconds later starts it;
--   tunesaved a tune save made while no tick has room is announced once the module is there;
--   cut       Ethos' instruction limit ends the load behind the hand-over: a failed try, and a later try
--             starts it with the same settings, its job is there once, and the change is announced once;
--   cutadd    the limit ends the callback right behind the job being added: the same;
--   stays     loaded through a link loss and a model switch, its job is there once, in its old place;
--   unload    the task is unloaded and started again, and the next connection has another profile:
--             loaded, and not compared with the one of before;
--   return    the real session, with the link up all the time: behind an unload and a new start it
--             publishes the connection again, and that loads the announcements.

local function say(line) io.stdout:write(line, "\n") end
local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local CASE = arg and arg[1]
if not CASE then
  -- The parent run: each case in a child process, then the verdict.
  local IS_WINDOWS = package.config:sub(1, 1) == "\\"
  local function shellQuote(s)
    if IS_WINDOWS then return '"' .. s .. '"' end
    return "'" .. s:gsub("'", "'\\''") .. "'"
  end
  local first = -1
  while arg[first - 1] ~= nil do first = first - 1 end
  local script = debug.getinfo(1, "S").source:sub(2)
  local cases = {"ground", "connect", "settings", "late", "alert", "drop", "retry", "startfail", "tunesaved", "cut", "cutadd", "stays", "unload", "return"}
  local failures = 0
  for _, case in ipairs(cases) do
    local command = table.concat({shellQuote(arg[first] or "lua5.4"), shellQuote(script), case}, " ")
    -- cmd.exe drops the first and the last quote of a line that has more than two.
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
-- The "SCRIPTS:" sound files that exist for this case; the sound is resolved by io.open().
local scriptFiles = {}
local harnessOpen = io.open
io.open = function(path, mode)
  if type(path) == "string" and scriptFiles[path] then return {close = function() end} end
  return harnessOpen(path, mode)
end
if CASE == "tunesaved" or CASE == "drop" then
  scriptFiles["SCRIPTS:/rfsuite/audio/en/default/events/alerts/tunesaved.wav"] = true
end
local failures = 0
local function check(name, ok, detail)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then
    failures = failures + 1
    if detail then say("        " .. tostring(detail)) end
  end
end

local function loaded() return package.loaded["rfsuite.tasks.audio_events"] ~= nil end
local planted, fileReads = 0, 0
-- The request that the module was started with.
local requestSeen = nil
-- Instructions that count as the suite's own: the harness counts by the chunk's name.
local burn = assert(load("for _ = 1, ... do end", "@./src/rfsuite/planted.lua"))
table.insert(H.chunkWrappers, function(path, chunk)
  if type(path) ~= "string" then return chunk end
  -- The session is this script: the real one would publish its own snapshots in between.
  if path:match("tasks/session%.lua$") and CASE ~= "return" then
    return function() return {wakeup = H.noop, setTelemetrySensors = H.noop, onModelSwitch = H.noop} end
  end
  if path:match("tasks/audio_events%.lua$") and CASE == "retry" then
    return function(...)
      planted = planted + 1
      if planted == 1 then error("planted load failure", 0) end
      return chunk(...)
    end
  end
  if path:match("tasks/audio_events%.lua$") and (CASE == "connect" or CASE == "startfail") then
    return function(...)
      local module = chunk(...)
      local start = module.start
      module.start = function(first, tuneSaved, ...)
        requestSeen = first
        if CASE == "startfail" then
          planted = planted + 1
          if planted == 1 then error("planted start failure", 0) end
        end
        return start(first, tuneSaved, ...)
      end
      return module
    end
  end
  if path:match("tasks/audio_events%.lua$") and CASE == "cut" then
    return function(...)
      local module = chunk(...)
      local setSettings = module.setSettings
      module.setSettings = function(...)
        setSettings(...)
        planted = planted + 1
        if planted == 1 then H.enforceLimit("sticky") burn(30000) end
      end
      return module
    end
  end
  if path:match("tasks/scheduler%.lua$") and CASE == "cutadd" then
    return function(...)
      local scheduler = chunk(...)
      local Scheduler = getmetatable(scheduler.new())
      local add = Scheduler.add
      Scheduler.add = function(self, name, ...)
        add(self, name, ...)
        if name == "audio_events" then
          planted = planted + 1
          if planted == 1 then H.enforceLimit("sticky") burn(30000) end
        end
      end
      return scheduler
    end
  end
  return chunk
end)
local FAILED_LINE = "loading tasks/audio_events.lua failed"
H.watchPrint(FAILED_LINE)
H.watchPrint("[scheduler]")
H.watchPrint("[bus]")

local sounds = {}
system.playFile = function(file) sounds[#sounds + 1] = tostring(file):match("([^/]+)%.wav$") or tostring(file) end
system.playNumber = function() end
system.playHaptic = function() end
local function heard(name)
  local n = 0
  for _, s in ipairs(sounds) do if s == name then n = n + 1 end end
  return n
end

H.settings = {general = {telemetry_logging = false}, events = {pid_profile = true, status_gyro = true}}
H.useCrsf()
H.linkUp = CASE == "return"
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
task.init()
H.start()

local raised = nil
local function wakeups(n)
  for _ = 1, n do
    H.advance(0.05)
    H.measure(function()
      local ok, err = pcall(task.wakeup)
      if not ok then raised = raised or tostring(err) end
    end)
  end
end
local function seconds(n) wakeups(math.floor(n / 0.05 + 0.5)) end
-- With a limit of one instruction every tick is out of room, and nothing optional loads.
local function noRoom() H.LIMIT = 1 end
local function room() H.LIMIT = 20000 end

local bus = assert(package.loaded["rfsuite.lib.bus"], "bus not loaded")
local function upvalueFrom(fn, name, depth, seen)
  depth, seen = depth or 0, seen or {}
  if depth > 6 or seen[fn] then return nil end
  seen[fn] = true
  for i = 1, 255 do
    local n, v = debug.getupvalue(fn, i)
    if not n then break end
    if n == name and v ~= nil then return v end
    if type(v) == "function" then
      local found = upvalueFrom(v, name, depth + 1, seen)
      if found ~= nil then return found end
    end
  end
  return nil
end
local function jobs()
  local list, count = {}, 0
  for i, job in ipairs(upvalueFrom(task.wakeup, "scheduler").tasks) do
    list[job.name] = i
    if job.name == "audio_events" then count = count + 1 end
  end
  return count, list
end
local function session(fields)
  local snapshot = {connected = true, isArmed = false, pidProfile = 1, rateProfile = 1, handshake = {}}
  for k, v in pairs(fields or {}) do snapshot[k] = v end
  bus.publish("session.update", snapshot)
end
local function offline() bus.publish("session.update", {connected = false, handshake = {}}) end

seconds(10)
if CASE ~= "return" then
  offline()
  seconds(CASE == "ground" and 60 or 1)
  check("without a connection: not loaded, no job, nothing said", not loaded() and jobs() == 0 and #sounds == 0)
end

if CASE == "connect" then
  session()
  check("not loaded inside the session's publish", not loaded())
  wakeups(1)
  check("the next wakeup loads it", loaded() and jobs() == 1)
  session({isArmed = true})
  seconds(1)
  check("armed one tick behind the connect is announced, and nothing else", heard("armed") == 1 and #sounds == 1, table.concat(sounds, " "))
  check("the request holds the fields the module reads, not the whole snapshot",
    requestSeen ~= nil and requestSeen.connected == true and requestSeen.handshake == nil, tostring(requestSeen and requestSeen.handshake))
elseif CASE == "settings" then
  local store = package.loaded["rfsuite.lib.settings_store"]
  local load = store.load
  bus.publish("settings.update", {general = {telemetry_logging = false}, events = {armflags = false, pid_profile = true}})
  store.load = function(...) fileReads = fileReads + 1 return load(...) end
  session()
  seconds(1)
  session({isArmed = true, pidProfile = 2})
  seconds(2)
  check("arming was switched off before the connection: silent", heard("armed") == 0, table.concat(sounds, " "))
  check("the profile is announced", heard("profile") == 1, table.concat(sounds, " "))
  check("the settings file is not read again", fileReads == 0, fileReads .. " reads")
elseif CASE == "late" then
  noRoom()
  session({isArmed = false})
  seconds(1)
  session({isArmed = true})
  seconds(1)
  session({isArmed = true, pidProfile = 3})
  seconds(1)
  check("no tick has room: not loaded yet", not loaded())
  room()
  seconds(3)
  check("armed is announced, once", heard("armed") == 1, table.concat(sounds, " "))
  check("and so is the profile", heard("profile") == 1, table.concat(sounds, " "))
elseif CASE == "alert" then
  local alerts = package.loaded["rfsuite.lib.require"]("lib/system_alerts.lua")
  local rule
  for _, r in ipairs(alerts.RULES) do if r.setting == "status_gyro" and r.enterSound then rule = rule or r end end
  check("there is a rule to try", rule ~= nil)
  local on = false
  alerts.hasWords = function(r, status) return r == rule and status ~= nil end
  alerts.isActive = function(_, status) return status.bad end
  noRoom()
  session({systemStatus = {bad = on}})
  seconds(1)
  session({systemStatus = {bad = true}})
  seconds(1)
  room()
  seconds(10)
  check("an alert from the time of the wait is announced", heard(rule.enterSound:match("([^/]+)%.wav$")) == 1, table.concat(sounds, " "))
elseif CASE == "drop" then
  noRoom()
  session({isArmed = false})
  seconds(1)
  bus.publish("tune_history.saved", {})
  offline()
  room()
  seconds(5)
  check("the link went first: not loaded", not loaded())
  session({isArmed = true, pidProfile = 2})
  seconds(2)
  check("the next connection loads it", loaded())
  check("and is not compared with the one before", #sounds == 0, table.concat(sounds, " "))
elseif CASE == "retry" then
  session()
  seconds(1)
  check("the planted failure was hit once and reported once", planted == 1 and H.watched(FAILED_LINE) == 1, planted .. " tries")
  session({isArmed = true})
  seconds(5)
  check("a later try loads it, and armed is announced", planted == 2 and heard("armed") == 1, table.concat(sounds, " "))
elseif CASE == "startfail" then
  session()
  seconds(1)
  check("the planted start failure was hit once and reported once", planted == 1 and H.watched(FAILED_LINE) == 1, planted .. " tries")
  session({isArmed = true})
  seconds(5)
  check("a later try starts it, and armed is announced", planted == 2 and loaded() and heard("armed") == 1, table.concat(sounds, " "))
elseif CASE == "tunesaved" then
  noRoom()
  session()
  seconds(1)
  check("no tick has room: not loaded yet", not loaded())
  bus.publish("tune_history.saved", {})
  room()
  seconds(3)
  check("the save made while it waited is announced, once", loaded() and heard("tunesaved") == 1, table.concat(sounds, " "))
  seconds(3)
  check("and not again", heard("tunesaved") == 1, table.concat(sounds, " "))
elseif CASE == "cut" or CASE == "cutadd" then
  bus.publish("settings.update", {general = {telemetry_logging = false}, events = {armflags = false, pid_profile = true}})
  session()
  wakeups(1)
  H.enforceLimit(nil)
  check("the callback was ended there", planted == 1 and tostring(raised):find("Max instructions", 1, true) ~= nil, tostring(raised))
  raised = nil
  session({isArmed = true, pidProfile = 2})
  seconds(6)
  check("its job is there once, and the profile is announced once", jobs() == 1 and heard("profile") == 1, table.concat(sounds, " "))
  check("arming was switched off before the connection: still silent", heard("armed") == 0, table.concat(sounds, " "))
elseif CASE == "stays" then
  session()
  seconds(1)
  offline()
  seconds(1)
  check("a link loss does not unload it", loaded() and jobs() == 1)
  task.init()
  seconds(1)
  local count, at = jobs()
  check("after a model switch its job is there once, before the status toasts and the bytecode pass",
    count == 1 and at.audio_events < at.luac_pass and at.audio_events < (at.status_toasts or math.huge), count .. " jobs")
  session()
  seconds(1)
  session({isArmed = true})
  seconds(1)
  check("armed is announced", heard("armed") == 1, table.concat(sounds, " "))
elseif CASE == "unload" then
  session()
  seconds(1)
  local entry = package.loaded["ethos.suite.tasks"] and package.loaded["ethos.suite.tasks"].rfsuite
  check("the task can be unloaded", entry ~= nil and entry.unload() == true)
  check("and the module goes with it", not loaded())
  seconds(5)
  session({pidProfile = 2})
  seconds(2)
  check("started again, the next connection loads it", loaded() and jobs() == 1)
  check("the other profile is no change", #sounds == 0, table.concat(sounds, " "))
  session({isArmed = true, pidProfile = 2})
  seconds(1)
  check("armed is announced, once", heard("armed") == 1, table.concat(sounds, " "))
end
if CASE == "return" then
  check("the link is up: loaded", loaded() and jobs() == 1)
  check("the task can be unloaded", package.loaded["ethos.suite.tasks"].rfsuite.unload() == true)
  check("and the module goes with it", not loaded())
  seconds(10)
  check("started again on the same link, it is loaded again", loaded() and jobs() == 1)
end
check("no error in the task, one of its jobs or a bus handler",
  raised == nil and H.watched("[scheduler]") == 0 and H.watched("[bus]") == 0, raised)
os.exit(failures == 0 and 0 or 1)
