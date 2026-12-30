-- Behaviour check for FC alerts as Ethos system toasts.
--
-- Run it from the repository root:
--     lua5.4 bin/status_toasts/verify_status_toasts.lua
--
-- What it drives:
--   * lib/status_alert.lua: which alert is shown (main power lost, unsupported
--     firmware, the top FC status rule with "(+N)"), shared by the toast task
--     and the dashboard banner.
--   * tasks/status_toasts.lua: when a toast is fired from the background task
--     (hold before the first toast, a change re-toasts, critical alerts repeat,
--     warnings don't, a cleared alert re-toasts when it comes back), with
--     system.toast, lcd.RGB, the bus and os.clock stubbed.
--   * The wiring: the background task loads and schedules it only behind
--     system.toast (#2976; bin/status_toasts_gate runs that), and the
--     dashboard skips its banner when system.toast exists but keeps the
--     "background task not running" banner.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite/"

-- lib/require.lua resolves paths against the suite root, which is the working
-- directory on the radio; here it is ROOT/src/rfsuite.
package.loaded["rfsuite.lib.require"] = function(path)
  local key = "rfsuite." .. path:gsub("%.lua$", ""):gsub("/", ".")
  if package.loaded[key] == nil then
    package.loaded[key] = assert(loadfile(SUITE .. path))()
  end
  return package.loaded[key]
end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail ~= nil then print("        " .. tostring(detail)) end
  end
end

-- Ethos stubs -------------------------------------------------------------

lcd = {RGB = function(r, g, b) return r * 65536 + g * 256 + b end}
local RED, AMBER = lcd.RGB(180, 20, 20), lcd.RGB(230, 150, 0)

local toasts = {}
local function toastStub(text, color, duration)
  toasts[#toasts + 1] = {text = text, color = color, duration = duration}
end
system = {}

local clock = 0
os.clock = function() return clock end

local handlers = {}
local bus = {subscribe = function(name, fn) handlers[name] = fn end}

local statusAlert = package.loaded["rfsuite.lib.require"]("lib/status_alert.lua")

-- 1. Which alert is shown -------------------------------------------------

check("nothing without a session", statusAlert.current(nil) == nil)
check("nothing while disconnected",
  statusAlert.current({connected = false, mainPowerLost = true}) == nil)

local powerLost = statusAlert.current({connected = true, mainPowerLost = true,
  apiVersionSupported = false, apiVersionMajor = 22, apiVersionMinor = 1,
  systemStatus = {gyroOverflow = true}})
check("main power lost outranks everything", powerLost and powerLost.id == "main_power_lost" and powerLost.critical == true)

local oldFw = statusAlert.current({connected = true, apiVersionSupported = false,
  apiVersionMajor = 22, apiVersionMinor = 1, systemStatus = {gyroOverflow = true}})
check("unsupported firmware outranks the FC status alerts",
  oldFw and oldFw.id == "api_version" and oldFw.critical == true and oldFw.text:find("MSP 22.1", 1, true) ~= nil,
  oldFw and oldFw.text)

local gyro = statusAlert.current({connected = true, systemStatus = {gyroOverflow = true}, systemConfig = {}})
check("a critical FC status rule", gyro and gyro.id == "gyro_overflow" and gyro.critical == true)
local gyroText = gyro and gyro.text
check("no count with one alert", gyroText and not gyroText:find("(+", 1, true), gyroText)

local two = statusAlert.current({connected = true, systemStatus = {gyroOverflow = true}, systemConfig = {blackboxFull = true}})
check("the top rule with a count of the others", two and two.id == "gyro_overflow" and two.text:find("(+1)", 1, true) ~= nil, two and two.text)

local warn = statusAlert.current({connected = true, systemStatus = {}, systemConfig = {blackboxFull = true}})
check("a warning FC status rule", warn and warn.id == "blackbox_full" and warn.critical == false)
check("nothing when no rule is active",
  statusAlert.current({connected = true, systemStatus = {}, systemConfig = {}}) == nil)

check("no system.toast: not available", statusAlert.toastAvailable() == false)
system.toast = toastStub
check("system.toast: available", statusAlert.toastAvailable() == true)

-- 2. When the background task toasts --------------------------------------

package.loaded["rfsuite.lib.bus"] = bus
local task = assert(loadfile(SUITE .. "tasks/status_toasts.lua"))()
check("the task listens to session.update", type(handlers["session.update"]) == "function")

local function at(t, snapshot)
  clock = t
  if snapshot ~= nil then handlers["session.update"](snapshot) end
  task.wakeup()
end

local GYRO = {connected = true, systemStatus = {gyroOverflow = true}, systemConfig = {}}
local BOTH = {connected = true, systemStatus = {gyroOverflow = true}, systemConfig = {blackboxFull = true}}
local BB = {connected = true, systemStatus = {}, systemConfig = {blackboxFull = true}}
local CLEAR = {connected = true, systemStatus = {}, systemConfig = {}}

-- Without system.toast the background task does not load this task at all (#2976):
-- bin/status_toasts_gate/verify_status_toasts_gate.lua runs that, so it is not driven here.
system.toast = toastStub
at(3, CLEAR); at(3.25)

-- A critical alert: held 0.5 s, then a 10 s red toast, repeated every 30 s.
at(10, GYRO)
at(10.25)
check("not toasted before it has held 0.5 s", #toasts == 0, #toasts)
at(10.5)
check("toasted once it has held", #toasts == 1, #toasts)
check("critical toast is red for 10 s",
  toasts[1] and toasts[1].color == RED and toasts[1].duration == 10000 and toasts[1].text == gyroText,
  toasts[1] and (tostring(toasts[1].color) .. " " .. tostring(toasts[1].duration)))
at(20); at(40)
check("not repeated within 30 s", #toasts == 1, #toasts)
at(40.5)
check("critical repeated after 30 s", #toasts == 2, #toasts)

-- A second alert changes the count: toasted again after the hold.
at(41, BOTH); at(41.5)
check("a change of count is toasted", #toasts == 3 and toasts[3].text:find("(+1)", 1, true) ~= nil, toasts[3] and toasts[3].text)

-- A warning alone: amber, 6 s, shown once.
at(42, BB); at(42.5)
check("warning toast is amber for 6 s",
  #toasts == 4 and toasts[4].color == AMBER and toasts[4].duration == 6000, #toasts)
at(80); at(120)
check("a warning is not repeated", #toasts == 4, #toasts)

-- Cleared, then back: toasted again.
at(121, CLEAR); at(122)
check("nothing when it clears", #toasts == 4, #toasts)
at(123, BB); at(123.5)
check("toasted again when it comes back", #toasts == 5, #toasts)

-- A flicker shorter than the hold is not toasted.
at(124, CLEAR); at(124.5)
at(125, GYRO); at(125.25, CLEAR); at(125.5); at(126)
check("a flicker shorter than 0.5 s is not toasted", #toasts == 5, #toasts)

-- Disconnecting clears; reconnecting with the alert still there toasts it.
at(127, GYRO); at(127.5)
local before = #toasts
at(128, {connected = false}); at(129)
at(130, GYRO); at(130.5)
check("toasted again after a reconnect", #toasts == before + 1, #toasts - before)

-- 3. Wiring -----------------------------------------------------------------

local function read(path)
  local f = assert(io.open(SUITE .. path, "rb"))
  local text = f:read("a")
  f:close()
  return text
end

local background = read("tasks/background.lua")
-- Only where the load and the job sit; bin/status_toasts_gate runs the background task with
-- and without system.toast.
local loadAt = background:find('statusToasts = requireModule("tasks/status_toasts.lua")', 1, true)
local gateAt = loadAt and background:sub(1, loadAt):match('.*()type%(system%.toast%) == "function"')
check("the background task loads tasks/status_toasts.lua behind system.toast",
  loadAt ~= nil and gateAt ~= nil and loadAt - gateAt < 200)
check("and schedules it only once it is loaded",
  background:find('if statusToasts then scheduler:add("status_toasts"', 1, true) ~= nil)

local dashboard = read("widgets/dashboard.lua")
local footer = dashboard:match("local function drawFooterAlert%(widget, w, h%)(.-)\nend")
local statusAlert = dashboard:match("local function drawStatusAlert%(widget, w, h%)(.-)\nend")
check("the dashboard footer alert and its status alert are found", footer ~= nil and statusAlert ~= nil)
if footer and statusAlert then
  -- The status alert moved into drawStatusAlert (#2977): the background-task banner comes first in
  -- drawFooterAlert, then the status alert is called, and inside it the toast check comes before the draw.
  local missing = footer:find("msg_background_task_missing_title", 1, true)
  local call = footer:find("drawStatusAlert(widget, w, h)", 1, true)
  local skip = statusAlert:find("toastAvailable()", 1, true)
  local current = statusAlert:find(".current(widget)", 1, true)
  check("the background-task banner is kept", missing ~= nil)
  check("the alert banner is skipped when system.toast exists (after the background-task banner)",
    missing and call and skip and missing < call)
  check("and before the alert is drawn", skip and current and skip < current)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
