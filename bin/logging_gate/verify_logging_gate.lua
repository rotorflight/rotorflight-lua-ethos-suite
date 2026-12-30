-- The telemetry logging task is loaded only while telemetry logging is switched on (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/logging_gate/verify_logging_gate.lua
--
-- A pilot who has switched the flight log off must not load tasks/logging.lua. A pilot
-- with it on (the default) has it loaded at boot. A pilot who switches it on while the
-- suite runs gets it loaded then. Each case runs in its own process, because the loaded
-- modules are per process.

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
  local cases = {"off", "on", "runtime"}
  local failures = 0
  for _, case in ipairs(cases) do
    -- No quotes: cmd.exe does not take a quoted first word when another quoted word
    -- follows it, and our paths have no spaces.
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
  return package.loaded["rfsuite.tasks.logging"] ~= nil
end

local failures = 0
local function check(name, ok)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then failures = failures + 1 end
end

-- "off" and "runtime" start with the flight log switched off; "on" with the default.
H.settings = {
  dashboard = {theme = "system/default", use_same_theme = true},
  general = (CASE == "off" or CASE == "runtime") and {telemetry_logging = false} or {},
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

if CASE == "off" then
  check("flight log switched off: tasks/logging.lua is not loaded", not loaded())
elseif CASE == "on" then
  check("flight log on (default): tasks/logging.lua is loaded", loaded())
elseif CASE == "runtime" then
  check("flight log off at boot: not loaded", not loaded())
  -- Switched on while the suite runs: loaded on the next ticks with room.
  local bus = package.loaded["rfsuite.lib.bus"]
  bus.publish("settings.update", {general = {telemetry_logging = true}})
  for _ = 1, 20 do
    H.advance(0.05)
    task.wakeup()
  end
  check("flight log switched on at runtime: tasks/logging.lua is loaded", loaded())
end

os.exit(failures == 0 and 0 or 1)
