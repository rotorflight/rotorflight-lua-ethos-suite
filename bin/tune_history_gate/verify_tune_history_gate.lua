-- The Tune Advisor capture is loaded only at the first disarm after a flight (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/tune_history_gate/verify_tune_history_gate.lua
--
-- tasks/tune_history.lua reads a flight's Tune Advisor numbers after the disarm. Before that it has
-- nothing to do, and on firmware without the Tune Advisor never. The real tasks/background.lua and
-- capture are driven with session snapshots, and the script answers the requests as the flight
-- controller would. Each case runs in its own process, because the loaded modules are per process:
--   ground    boot, connected on 4.7.0 and never armed: neither the capture nor its codec is loaded;
--   flight    armed: still not loaded; disarmed: "reading" inside the publish, loaded by the next
--             wakeup, asked 5 s behind the disarm and not before, saved, cleared, "idle";
--   old       a flight on 4.6.0: not loaded;
--   late      the radio started with the model armed, the version known only after the disarm:
--             the flight is saved;
--   linkloss  the flight ends while the link is down: saved after the reconnect;
--   other     the flight's aircraft is gone before the capture is loaded and another one connects:
--             nothing is asked of that one, its page does not wait, neither before the load nor
--             behind it, and the flight is saved when the first is back;
--   wait      no tick has room for 4 s: the first request still goes out 5 s behind the disarm;
--   rearm     no tick has room, and the model is armed again: the request is dropped and taken
--             back ("idle"), and the next disarm loads the capture;
--   retry     the first load fails: reported once, a later tick loads it, the flight is saved;
--   ahead     telemetry logging, which loads before the capture, fails at every try: reported once,
--             and the flight is saved all the same;
--   unload    a disarm waits for room when the task is unloaded: the request does not survive, and
--             no page is left waiting ("idle");
--   switch    a model switch after the load: its job is there once.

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
  local cases = {"ground", "flight", "old", "late", "linkloss", "other", "wait", "rearm", "retry", "ahead",
    "unload", "switch"}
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

local failures = 0
local function check(name, ok, detail)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then
    failures = failures + 1
    if detail then say("        " .. tostring(detail)) end
  end
end

local function loaded(name) return package.loaded["rfsuite." .. name] ~= nil end
local function captureLoaded() return loaded("tasks.tune_history") end

-- The session is this script: the real one would publish its own snapshots in between. So is the
-- flight controller: it answers every request 0.1 s later with the codec's own simulator reply.
local REQUEST_SECONDS = 0.1
local open, asked, cleared, saved = {}, 0, 0, nil
local lastAskedAt = nil
local READ_COMMAND, CLEAR_COMMAND = 0x5F10, 0x5F11
local plantedFailures = 0
table.insert(H.chunkWrappers, function(path, chunk)
  if type(path) ~= "string" then return chunk end
  if path:match("tasks/session%.lua$") then
    return function()
      return {wakeup = H.noop, setTelemetrySensors = H.noop, onModelSwitch = H.noop}
    end
  end
  if path:match("tasks/msp/queue%.lua$") then
    return function()
      return {new = function()
        return {wakeup = H.noop, clear = H.noop, add = function(_, message)
          if message.command == READ_COMMAND then asked, lastAskedAt = asked + 1, lastAskedAt or H.now end
          if message.command == CLEAR_COMMAND then cleared = cleared + 1 end
          open[#open + 1] = {at = H.now + REQUEST_SECONDS, message = message}
          return true
        end}
      end}
    end
  end
  -- There is no card: the flight is taken as written.
  if path:match("lib/tune_history%.lua$") then
    return function(...)
      local history = chunk(...)
      history.save = function(mcuId) saved = mcuId return true, "date", false end
      return history
    end
  end
  local planted = CASE == "retry" and "tasks/tune_history%.lua$"
    or CASE == "ahead" and "tasks/logging%.lua$"
  if planted and path:match(planted) and (plantedFailures == 0 or CASE == "ahead") then
    return function()
      plantedFailures = plantedFailures + 1
      error("planted load failure", 0)
    end
  end
  return chunk
end)
local FAILED_LINE = "loading tasks/" .. (CASE == "ahead" and "logging" or "tune_history") .. ".lua failed"
H.watchPrint(FAILED_LINE)
H.watchPrint("[scheduler]")
H.watchPrint("[bus]")

H.settings = {general = {telemetry_logging = CASE == "ahead"}}
H.useCrsf()
H.linkUp = false
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
task.init()
H.start()

local raised = nil
local function wakeups(n)
  for _ = 1, n do
    H.advance(0.05)
    for i = #open, 1, -1 do
      if H.now >= open[i].at then
        local message = table.remove(open, i).message
        message.processReply(message, {table.unpack(message.simulatorResponse)})
      end
    end
    H.measure(function()
      local ok, err = pcall(task.wakeup)
      if not ok then raised = raised or tostring(err) end
    end)
  end
end
-- With a limit of one instruction every tick is out of room, and nothing optional loads.
local function noRoom() H.LIMIT = 1 end
local function room() H.LIMIT = 20000 end

local bus = assert(package.loaded["rfsuite.lib.bus"], "bus not loaded")
wakeups(200)

-- idleEarly: a page was told "idle" between the disarm and the save, and could ask or clear the FC.
local state, idleEarly = nil, false
bus.subscribe("tune_history.state", function(s)
  if s == "idle" and state == "reading" and not saved then idleEarly = true end
  state = s
end)

local function upvalueFrom(fn, name)
  local seen = {}
  local function walk(f, depth)
    if depth > 6 or seen[f] then return nil end
    seen[f] = true
    for i = 1, 255 do
      local n, v = debug.getupvalue(f, i)
      if not n then break end
      if n == name and v ~= nil then return v end
      if type(v) == "function" then
        local found = walk(v, depth + 1)
        if found ~= nil then return found end
      end
    end
    return nil
  end
  return walk(fn, 0)
end
local function scheduled(name)
  local count = 0
  for _, job in ipairs(upvalueFrom(task.wakeup, "scheduler").tasks) do
    if job.name == name then count = count + 1 end
  end
  return count
end

-- One snapshot of the session. fc and mcu nil: this link's handshake has not answered yet.
local function session(armed, fc, mcu, connected)
  bus.publish("session.update", {
    connected = connected ~= false, isArmed = armed, fcVersion = fc, mcuId = mcu, craftName = "Bench",
    handshake = {mcuId = mcu ~= nil}, apiVersionSupported = fc and true or nil, pidProfile = 1, rateProfile = 1,
  })
end
local NEW, OLD = "4.7.0", "4.6.0"
local START_SECONDS = 5 -- tasks/tune_history.lua's wait behind a disarm
local function seconds(n) wakeups(math.floor(n / 0.05 + 0.5)) end
local function checkSaved(mcuId)
  seconds(30)
  check("the flight is read, saved for its aircraft and cleared", asked >= 4 and saved == mcuId and cleared == 1,
    string.format("%d reads, saved %s, %d clears", asked, tostring(saved), cleared))
  check("and the state is idle again", state == "idle", tostring(state))
end

if CASE == "late" then
  -- The first thing this radio hears is a model already armed.
  session(true, nil, nil)
  seconds(1)
  session(false, nil, nil)
  check("disarmed, the version not known: the flight is announced as being read", state == "reading", tostring(state))
  seconds(7)
  check("nothing is asked before the version is known", asked == 0, asked .. " reads")
  session(false, NEW, "A")
  checkSaved("A")
else
  session(false, CASE == "old" and OLD or NEW, "A")
  seconds(1)
  check("connected and disarmed since boot: the capture is not loaded", not captureLoaded())
  check("nor is its codec", not loaded("lib.msp_tune_advisor"))
  check("and no job is scheduled for it", scheduled("tune_history") == 0)
end

if CASE == "flight" or CASE == "switch" then
  session(true, NEW, "A")
  seconds(1)
  check("armed: the capture is not loaded in flight", not captureLoaded())
  session(false, NEW, "A")
  local disarmedAt = H.now
  check("disarmed: not loaded inside the session's publish", not captureLoaded())
  check("but announced there: a page must not ask or clear the FC now", state == "reading", tostring(state))
  wakeups(1)
  check("the next wakeup loads it", captureLoaded())
  check("and schedules its job", scheduled("tune_history") == 1)
  check("the state stays", state == "reading", tostring(state))
  if CASE == "switch" then
    task.init()
    wakeups(5)
    check("after a model switch the job is there once", scheduled("tune_history") == 1,
      scheduled("tune_history") .. " jobs")
  end
  checkSaved("A")
  local wait = (lastAskedAt or H.now) - disarmedAt
  check("no page was told idle before the flight was saved", not idleEarly)
  check("the first request goes out after the usual wait", wait >= START_SECONDS and wait < START_SECONDS + 1,
    string.format("%.2f s", wait))
elseif CASE == "old" then
  session(true, OLD, "A")
  seconds(1)
  session(false, OLD, "A")
  seconds(10)
  check("a flight on 4.6.0: the capture is not loaded", not captureLoaded())
  check("nor its codec, and nothing is asked", not loaded("lib.msp_tune_advisor") and asked == 0)
  check("no page is told to wait", state ~= "reading", tostring(state))
elseif CASE == "linkloss" then
  session(true, NEW, "A")
  seconds(1)
  session(nil, nil, "A", false)
  seconds(1)
  check("link lost in flight: not loaded", not captureLoaded())
  session(false, nil, "A")
  seconds(0.5)
  session(false, NEW, "A")
  checkSaved("A")
elseif CASE == "other" then
  session(true, NEW, "A")
  noRoom()
  session(false, NEW, "A")
  seconds(1)
  check("no tick has room: not loaded yet", not captureLoaded())
  session(nil, nil, nil, false)
  session(false, NEW, "B")
  check("the other aircraft's page does not wait, before the load too", state == "idle", tostring(state))
  session(nil, nil, nil, false)
  session(false, NEW, "A")
  check("the first one's does", state == "reading" and not captureLoaded(), tostring(state))
  session(nil, nil, nil, false)
  session(false, NEW, "B")
  room()
  seconds(10)
  check("loaded, and the other aircraft is not asked for the flight", captureLoaded() and asked == 0, asked .. " reads")
  check("its page does not wait", state == "idle", tostring(state))
  session(nil, nil, nil, false)
  session(false, NEW, "A")
  checkSaved("A")
elseif CASE == "wait" then
  session(true, NEW, "A")
  noRoom()
  session(false, NEW, "A")
  local disarmedAt = H.now
  seconds(4)
  check("no tick has room: not loaded yet", not captureLoaded())
  check("a page is told to wait meanwhile", state == "reading", tostring(state))
  room()
  checkSaved("A")
  local wait = (lastAskedAt or H.now) - disarmedAt
  check("the wait counts from the disarm, not from the load", wait >= START_SECONDS and wait < START_SECONDS + 1,
    string.format("%.2f s", wait))
elseif CASE == "rearm" then
  session(true, NEW, "A")
  noRoom()
  session(false, NEW, "A")
  seconds(0.5)
  check("no tick has room: not loaded yet", not captureLoaded())
  session(true, NEW, "A")
  check("armed again: the announcement is taken back", state == "idle", tostring(state))
  room()
  seconds(1)
  check("and the request is dropped", not captureLoaded())
  session(false, NEW, "A")
  checkSaved("A")
elseif CASE == "retry" then
  session(true, NEW, "A")
  session(false, NEW, "A")
  seconds(0.5)
  check("the planted failure was hit once", plantedFailures == 1, plantedFailures .. " failures")
  check("it is reported once", H.watched(FAILED_LINE) == 1, H.watched(FAILED_LINE) .. " lines")
  check("the capture is loaded", captureLoaded())
  checkSaved("A")
elseif CASE == "ahead" then
  session(true, NEW, "A")
  session(false, NEW, "A")
  seconds(0.5)
  check("the capture is loaded behind the one that fails", captureLoaded())
  checkSaved("A")
  check("telemetry logging never loaded", plantedFailures > 1 and not loaded("tasks.logging"),
    plantedFailures .. " failures")
  check("and that is reported once", H.watched(FAILED_LINE) == 1, H.watched(FAILED_LINE) .. " lines")
elseif CASE == "unload" then
  session(true, NEW, "A")
  noRoom()
  session(false, NEW, "A")
  seconds(0.5)
  check("the disarm waits for room", state == "reading" and not captureLoaded(), tostring(state))
  local entry = package.loaded["ethos.suite.tasks"] and package.loaded["ethos.suite.tasks"].rfsuite
  check("the task can be unloaded", entry ~= nil and entry.unload() == true)
  check("a page opened now does not wait", state == "idle", tostring(state))
  room()
  seconds(10)
  check("the task has started again", scheduled("session") == 1)
  check("the request from before the unload is gone", not captureLoaded() and asked == 0)
end
check("no error in the task, one of its jobs or a bus handler",
  raised == nil and H.watched("[scheduler]") == 0 and H.watched("[bus]") == 0, raised)

os.exit(failures == 0 and 0 or 1)
