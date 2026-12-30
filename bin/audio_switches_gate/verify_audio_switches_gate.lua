-- The audio switch task is loaded only when a switch announcement is configured (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/audio_switches_gate/verify_audio_switches_gate.lua
--
-- A pilot without switches must not load tasks/audio_switches.lua (about 7 kB of Lua
-- heap). A pilot with a switch must have it loaded, whether the switch was configured
-- before boot or while the suite runs. Each case runs in its own process, because the
-- loaded modules are per process.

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

local function loaded()
  return package.loaded["rfsuite.tasks.audio_switches"] ~= nil
end

local failures = 0
local function check(name, ok)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then failures = failures + 1 end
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

-- Enough wakeups for the load steps and finishInit() to run.
for _ = 1, 200 do
  H.advance(0.05)
  task.wakeup()
end

if CASE == "none" then
  check("no switch configured: tasks/audio_switches.lua is not loaded", not loaded())
  -- A switch configured while the suite runs loads it.
  local bus = package.loaded["rfsuite.lib.bus"]
  bus.publish("settings.update", {switches = {current = "1,2"}})
  for _ = 1, 5 do
    H.advance(0.05)
    task.wakeup()
  end
  check("switch configured at runtime: the module is loaded", loaded())
elseif CASE == "boot" then
  check("switch configured before boot: tasks/audio_switches.lua is loaded", loaded())
end

os.exit(failures == 0 and 0 or 1)
