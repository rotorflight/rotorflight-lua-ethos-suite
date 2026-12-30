-- The dashboard widget releases its subscriptions when Ethos destroys it (#3002).
--
-- Run from the repository root:
--     lua5.4 bin/dashboard/verify_widget_destroy.lua
--
-- Ethos calls the widget's `destroy` when it is deleted or replaced by another widget; it
-- does not call `close`. The dashboard registers `destroy` as its cleanup, and the cleanup
-- clears the subscriptions the widget made on the bus.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")

local failures = 0
local function check(name, ok)
  io.stdout:write(string.format("%s  %s\n", ok and "ok  " or "FAIL", name))
  if not ok then failures = failures + 1 end
end

H.settings = {dashboard = {theme = "system/default", use_same_theme = true}}
H.useCrsf()
assert(loadfile("main.lua"))().init()

local def
for _, w in ipairs(H.registered.widgets) do
  if w.key == "rf2sdh" then def = w end
end
check("the dashboard widget is registered", def ~= nil)
if def then
  check("the registration has destroy", type(def.destroy) == "function")
  check("destroy releases what close releases", def.destroy == def.close)

  local widget = def.create()
  -- The subscriptions are made by the first wakeup, as on the radio.
  def.wakeup(widget)
  check("the widget subscribes to session.update", widget.handler ~= nil)
  check("the widget subscribes to task.status", widget.taskHandler ~= nil)
  check("the widget subscribes to settings.update", widget.settingsHandler ~= nil)

  def.destroy(widget)
  check("destroy removes the session.update subscription", widget.handler == nil)
  check("destroy removes the task.status subscription", widget.taskHandler == nil)
  check("destroy removes the settings.update subscription", widget.settingsHandler == nil)
end

os.exit(failures == 0 and 0 or 1)
