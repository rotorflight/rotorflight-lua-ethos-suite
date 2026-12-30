-- The status toast task is loaded only where system.toast exists, Ethos 26.2+ (#2976).
--
-- Run from the repository root:
--     lua5.4 bin/status_toasts_gate/verify_status_toasts_gate.lua
--
-- On a radio without system.toast the task has nothing to do, so its file must not be
-- loaded there, and neither must lib/status_alert.lua, which is larger: the background
-- task's check loads nothing. On a radio with system.toast the task is loaded, its
-- scheduler job is registered and runs. Each case runs in its own process, because the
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
  local cases = {"no_toast", "toast"}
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

local function loaded(name)
  return package.loaded[name] ~= nil
end

local failures = 0
local function check(name, ok, detail)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then
    failures = failures + 1
    if detail then say("        " .. tostring(detail)) end
  end
end

-- The first upvalue called `name` reachable from fn that accept(value) takes.
local function upvalueFrom(fn, name, accept)
  local seen = {}
  local function walk(f, depth)
    if depth > 6 or seen[f] then return nil end
    seen[f] = true
    for i = 1, 255 do
      local n, v = debug.getupvalue(f, i)
      if not n then break end
      if n == name and accept(v) then return v end
      if type(v) == "function" then
        local found = walk(v, depth + 1)
        if found then return found end
      end
    end
  end
  return walk(fn, 0)
end

-- Set by the case itself, not left to the harness's permissive stubs: "no_toast" is a
-- radio before Ethos 26.2, "toast" one with system.toast.
local toastCalls = 0
if CASE == "no_toast" then
  -- false, not nil: the harness's permissive system table hands out a no-op function for
  -- any field that is nil, so a nil would quietly make this the "toast" case.
  system.toast = false
  check("no_toast: system.toast is not a function", type(system.toast) ~= "function",
    "type: " .. type(system.toast))
else
  system.toast = function() toastCalls = toastCalls + 1 end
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

local scheduler = upvalueFrom(task.wakeup, "scheduler",
  function(v) return type(v) == "table" and type(v.tasks) == "table" end)
check("the background task's scheduler is found", scheduler ~= nil)
local function scheduled(name)
  for _, job in ipairs(scheduler and scheduler.tasks or {}) do
    if job.name == name then return true end
  end
  return false
end
check("the background task has finished loading", scheduled("session"))

if CASE == "no_toast" then
  check("no system.toast: tasks/status_toasts.lua is not loaded", not loaded("rfsuite.tasks.status_toasts"))
  check("no system.toast: lib/status_alert.lua is not loaded either", not loaded("rfsuite.lib.status_alert"))
  check("no system.toast: no status_toasts job is scheduled", not scheduled("status_toasts"))
elseif CASE == "toast" then
  check("system.toast present: tasks/status_toasts.lua is loaded", loaded("rfsuite.tasks.status_toasts"))
  check("system.toast present: the status_toasts job is scheduled", scheduled("status_toasts"))
  -- The scheduler calls the module's wakeup field, so counting it counts the job's runs.
  local module = package.loaded["rfsuite.tasks.status_toasts"]
  local runs = 0
  if module then
    local wakeup = module.wakeup
    module.wakeup = function(...)
      runs = runs + 1
      return wakeup(...)
    end
  end
  for _ = 1, 10 do
    H.advance(0.05)
    task.wakeup()
  end
  check("system.toast present: the status_toasts job runs", runs > 0, "runs: " .. runs)
end

os.exit(failures == 0 and 0 or 1)
