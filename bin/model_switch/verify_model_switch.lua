-- Gate: a model switch must not cost the background task its instruction limit.
--
-- Run it from the repository root:
--     lua5.4 bin/model_switch/verify_model_switch.lua
--
-- Ethos calls the background task's init() again on every model switch, in the
-- same Lua state. Doing the first-time setup again there, and parsing the whole
-- settings file again at every step of the reconnect that follows, ended in
-- "Max instructions count reached" once the pilot's settings file had grown.
--
-- This runs the real main.lua and background task (bin/perf's harness counts
-- the instructions) on a settings file with saved preferences for many themes,
-- read through the real INI parser, and switches models with the link up.
--
-- Pinned:
--   * boot, every switch and the reconnect after it stay under MAX_SHARE of the
--     limit (the simulator's own meter reads higher than this count, so this is
--     not set close to 100%);
--   * the settings file is read once, not once per switch or connect;
--   * a switch adds no bus subscription; behind a flight the first disarmed reading loads the
--     Tune Advisor capture (#2976), which subscribes once;
--   * a switch is seen as a link loss and a reconnect, although the link of the
--     new model is already up;
--   * a flight still open at the switch ends with the old model;
--   * no callback raises;
--   * load() hands out a private copy, a save is read back, and a read that
--     failed half way is not kept.

local NS = "rfsuite"
local MAX_SHARE = 0.6
local SWITCHES = 5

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

-- A settings file as a pilot who tried many themes has it.
local lines = {"[general]", "syncname=true", "[events]", "voltage=true", "escalertvalue=95"}
for theme = 1, 8 do
  lines[#lines + 1] = "[dashboard.theme" .. theme .. "]"
  for key = 1, 25 do lines[#lines + 1] = "pref_value_" .. key .. "=" .. key * 1.5 end
end

-- An in-memory disk behind the suite's settings path; everything else goes to
-- the harness's own io.
local disk = {}
local reads = 0          -- files read to their end
local failAfter = nil    -- lines after which reading raises an I/O error
local harnessOpen, realClose, realRead = io.open, io.close, io.read
local realRename, realRemove = os.rename, os.remove
local function onDisk(path) return type(path) == "string" and path:find("settings.ini", 1, true) ~= nil end
io.open = function(path, mode)
  if not onDisk(path) then return harnessOpen(path, mode) end
  if (mode or "r"):sub(1, 1) == "w" then
    disk[path] = ""
    return {
      write = function(self, ...)
        disk[path] = disk[path] .. table.concat({...})
        return self
      end,
      flush = function() end,
      close = function() return true end,
    }
  end
  if not disk[path] then return nil, "No such file", 2 end
  local nextLine, count = disk[path]:gmatch("[^\n]*\n"), 0
  return {
    read = function()
      if failAfter and count >= failAfter then return nil, "I/O error" end
      count = count + 1
      local line = nextLine()
      if not line then reads = reads + 1 end
      return line
    end,
    close = function() return true end,
  }
end
io.close = function(file)
  if type(file) == "table" then return file:close() end
  return realClose(file)
end
-- Ethos also reads with io.read(file, format).
io.read = function(file, ...)
  if type(file) == "table" then return file:read(...) end
  return realRead(file, ...)
end
os.rename = function(from, to)
  if not onDisk(from) then return realRename(from, to) end
  disk[to], disk[from] = disk[from], nil
  return true
end
os.remove = function(path)
  if not onDisk(path) then return realRemove(path) end
  disk[path] = nil
  return true
end
disk["SCRIPTS:/" .. NS .. ".user/settings.ini"] = table.concat(lines, "\n") .. "\n"

-- The harness replaces the INI reader; this check needs the real one.
package.loaded[NS .. ".lib.ini"] = nil
assert(loadfile("lib/ini.lua"))()

assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
local bus = assert(package.loaded[NS .. ".bus"], "bus not loaded")

-- Counted from here on, so what main.lua subscribed is left out.
local subscriptions = 0
local realSubscribe = bus.subscribe
bus.subscribe = function(topic, handler)
  subscriptions = subscriptions + 1
  return realSubscribe(topic, handler)
end

local edges = {}
local lastDown = nil -- the last snapshot with the link down
realSubscribe("session.update", function(snapshot)
  if not snapshot.connected then lastDown = snapshot end
  if #edges == 0 or edges[#edges] ~= snapshot.connected then edges[#edges + 1] = snapshot.connected end
end)

H.watchPrint("[scheduler]")
local peak = 0
local raised = nil
-- H.measure() swallows an error, so it is caught here first.
local function run(fn)
  local cost = H.measure(function()
    local ok, err = pcall(fn)
    if not ok then raised = raised or tostring(err) end
  end)
  if cost > peak then peak = cost end
end
local function ticks(n)
  for _ = 1, n do
    H.advance(0.05)
    run(task.wakeup)
  end
end

local budget = math.floor(H.LIMIT * MAX_SHARE)
H.start()
H.linkUp = true
reads = 0   -- main.lua reads one flag for itself
run(task.init)
ticks(200)
check("boot and the first connect stay under " .. budget .. " instructions",
  peak > 0 and peak < budget, "peak " .. peak)
check("the settings file is read once at boot", reads == 1, reads .. " reads")
check("the link came up", edges[#edges] == true)

local subscribedAtBoot = subscriptions
local CAPTURE = NS .. ".tasks.tune_history"
for i = 1, SWITCHES do
  peak, edges = 0, {true}
  run(task.init)
  ticks(100)
  check("switch " .. i .. " stays under " .. budget .. " instructions", peak < budget, "peak " .. peak)
  check("switch " .. i .. " is a disconnect and a reconnect",
    #edges == 3 and edges[2] == false and edges[3] == true, #edges .. " link states")
end

check("switching adds no bus subscription", subscriptions == subscribedAtBoot,
  (subscriptions - subscribedAtBoot) .. " more after " .. SWITCHES .. " switches")
check("without a flight the Tune Advisor capture is not loaded", package.loaded[CAPTURE] == nil)

-- An odd value reads as armed. The new model is disarmed.
H.sensorValue = 13
ticks(40)
local flightTimer = package.loaded[NS .. ".lib.require"]("tasks/flight_timer.lua")
check("a flight is open before the switch", flightTimer.inProgress() == true)
lastDown = nil
H.sensorValue = 12
run(task.init)
ticks(1)
check("the switch ends the open flight", lastDown ~= nil and lastDown.flightResumable == false
  and flightTimer.inProgress() == false)
check("the armed state of the old model is not carried over",
  lastDown ~= nil and lastDown.armedUnconfirmed == false)
ticks(20)

check("switching does not read the settings file again", reads == 1, reads .. " reads")
check("behind the flight the capture is loaded, and subscribes once",
  package.loaded[CAPTURE] ~= nil and subscriptions == subscribedAtBoot + 1,
  (subscriptions - subscribedAtBoot) .. " more")
check("no subtask failed", H.watched("[scheduler]") == 0)

local store = package.loaded[NS .. ".lib.settings_store"]
store.load().events.escalertvalue = 200
check("a caller's change to its copy stays its own", store.load().events.escalertvalue == 95)
local changed = store.load()
changed.events.escalertvalue = 120
check("the save succeeds", store.save(changed) == true)
peak = 0
ticks(20)
H.stop()
check("a save is read back in slices", reads == 2 and peak < budget, reads .. " reads, peak " .. peak)
check("load() returns what was saved", store.load().events.escalertvalue == 120)

store.save(store.load())
failAfter = 1
check("a read that fails gives a usable result", type(store.load().events) == "table")
check("a slice that fails does not hold up the caller", (function()
  for _ = 1, 10 do if store.loadStep() then return true end end
end)())
failAfter = nil
check("a failed read is tried again", store.load().events.escalertvalue == 120)
check("no callback raised", raised == nil, raised)

H.print(string.format("%s: %d checks, %d failure(s)",
  failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
