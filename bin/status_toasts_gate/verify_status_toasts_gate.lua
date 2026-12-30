-- The status toast task is loaded only where system.toast exists, Ethos 26.2+ (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/status_toasts_gate/verify_status_toasts_gate.lua
--
-- On a radio without system.toast the task does nothing (lib/status_alert.lua), so its
-- file (about 9 kB of Lua heap) must not be loaded there. On a radio with it, the task is
-- loaded and scheduled. Each case runs in its own process, because the loaded modules are
-- per process.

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
  local cases = {"no_toast", "toast"}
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
  return package.loaded["rfsuite.tasks.status_toasts"] ~= nil
end

local failures = 0
local function check(name, ok)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then failures = failures + 1 end
end

-- "no_toast" is a radio before Ethos 26.2: system.toast is not there.
if CASE == "no_toast" then
  system.toast = false
end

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

if CASE == "no_toast" then
  check("no system.toast: tasks/status_toasts.lua is not loaded", not loaded())
elseif CASE == "toast" then
  check("system.toast present: tasks/status_toasts.lua is loaded", loaded())
end

os.exit(failures == 0 and 0 or 1)
