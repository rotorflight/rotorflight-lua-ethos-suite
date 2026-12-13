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
--   * the settings file is opened once, not once per switch or connect;
--   * a switch adds no bus subscription;
--   * a switch is seen as a link loss and a reconnect, although the link of the
--     new model is already up;
--   * load() hands out a private copy, and a save is read back.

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

-- An in-memory file behind the suite's settings path; everything else goes to
-- the harness's own io.
local opened = 0
local harnessOpen, realClose, realRead = io.open, io.close, io.read
io.open = function(path, mode)
  if type(path) == "string" and path:match("settings%.ini$") and (mode or "r"):sub(1, 1) == "r" then
    opened = opened + 1
    local at = 0
    return {read = function()
      at = at + 1
      return lines[at] and lines[at] .. "\n"
    end}
  end
  return harnessOpen(path, mode)
end
io.close = function(file)
  if type(file) == "table" then return true end
  return realClose(file)
end
-- Ethos also reads with io.read(file, format).
io.read = function(file, ...)
  if type(file) == "table" then return file:read(...) end
  return realRead(file, ...)
end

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
realSubscribe("session.update", function(snapshot)
  if #edges == 0 or edges[#edges] ~= snapshot.connected then edges[#edges + 1] = snapshot.connected end
end)

H.watchPrint("[scheduler]")
local peak = 0
local function run(fn)
  local cost = H.measure(fn)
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
opened = 0   -- main.lua reads one flag for itself
run(task.init)
ticks(200)
check("boot and the first connect stay under " .. budget .. " instructions",
  peak > 0 and peak < budget, "peak " .. peak)
check("the settings file is read once at boot", opened == 1, opened .. " reads")
check("the link came up", edges[#edges] == true)

local subscribedAtBoot = subscriptions
for i = 1, SWITCHES do
  peak, edges = 0, {true}
  run(task.init)
  ticks(100)
  check("switch " .. i .. " stays under " .. budget .. " instructions", peak < budget, "peak " .. peak)
  check("switch " .. i .. " is a disconnect and a reconnect",
    #edges == 3 and edges[2] == false and edges[3] == true, #edges .. " link states")
end
check("switching does not read the settings file again", opened == 1, opened .. " reads")
check("switching adds no bus subscription", subscriptions == subscribedAtBoot,
  (subscriptions - subscribedAtBoot) .. " more after " .. SWITCHES .. " switches")
check("no subtask failed", H.watched("[scheduler]") == 0)

local store = package.loaded[NS .. ".lib.settings_store"]
store.load().events.escalertvalue = 200
check("a caller's change to its copy stays its own", store.load().events.escalertvalue == 95)
lines[5] = "escalertvalue=120"
store.save(store.load())
peak = 0
ticks(20)
H.stop()
check("a save is read back in slices", opened == 2 and peak < budget, opened .. " reads, peak " .. peak)
check("load() returns what was saved", store.load().events.escalertvalue == 120)

H.print(string.format("%s: %d checks, %d failure(s)",
  failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
