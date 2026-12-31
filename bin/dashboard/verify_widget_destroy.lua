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
-- The same bus instance the widget subscribes on (lib/bus.lua).
local bus = package.loaded["rfsuite.lib.bus"]

local def
for _, w in ipairs(H.registered.widgets) do
  if w.key == "rf2sdh" then def = w end
end
check("the dashboard widget is registered", def ~= nil)
if def then
  check("the registration has destroy", type(def.destroy) == "function")
  -- Ethos may call destroy with no widget (reported for the Wingflight port). That must
  -- not fail, and must release every widget still alive.
  local ok, err = pcall(def.destroy, nil)
  check("destroy without a widget does not fail" .. (ok and "" or (": " .. tostring(err))), ok)
  local a = def.create()
  def.wakeup(a)
  local b = def.create()
  def.wakeup(b)
  check("two widgets subscribe", a.handler ~= nil and b.handler ~= nil)
  ok, err = pcall(def.destroy, nil)
  check("destroy without a widget closes every live widget" .. (ok and "" or (": " .. tostring(err))),
    ok and a.handler == nil and b.handler == nil and a.taskHandler == nil and b.taskHandler == nil)
  bus.publish("settings.update", {dashboard = {theme = "after-nil-destroy"}})
  check("settings.update no longer reaches either widget after destroy without a widget",
    (a.dashboardSettings == nil or a.dashboardSettings.theme ~= "after-nil-destroy")
    and (b.dashboardSettings == nil or b.dashboardSettings.theme ~= "after-nil-destroy"))
  ok = pcall(def.destroy, nil)
  check("destroy without a widget with none live does not fail", ok)

  local widget = def.create()
  -- The subscriptions are made by the first wakeup, as on the radio.
  def.wakeup(widget)
  check("the widget subscribes to session.update", widget.handler ~= nil)
  check("the widget subscribes to task.status", widget.taskHandler ~= nil)
  check("the widget subscribes to settings.update", widget.settingsHandler ~= nil)

  -- Before destroy, each topic must reach the widget. This proves the publish path
  -- works, so the post-destroy checks below cannot pass for lack of delivery.
  bus.publish("session.update", {connected = true})
  bus.publish("task.status", {running = true, protocol = "crsf"})
  bus.publish("settings.update", {dashboard = {theme = "before-destroy"}})
  check("session.update reaches the widget before destroy", widget.connected == true)
  check("task.status reaches the widget before destroy", widget.taskRunning == true)
  check("settings.update reaches the widget before destroy",
    widget.dashboardSettings ~= nil and widget.dashboardSettings.theme == "before-destroy")

  def.destroy(widget)
  check("destroy clears the session.update handler field", widget.handler == nil)
  check("destroy clears the task.status handler field", widget.taskHandler == nil)
  check("destroy clears the settings.update handler field", widget.settingsHandler == nil)

  -- After destroy, the bus itself must stop calling the widget. Clearing the fields
  -- above is not enough: a no-op bus.unsubscribe would leave the handlers registered.
  bus.publish("session.update", {connected = false})
  bus.publish("task.status", {running = false, protocol = "sport"})
  bus.publish("settings.update", {dashboard = {theme = "after-destroy"}})
  check("session.update no longer reaches the widget after destroy", widget.connected == true)
  check("task.status no longer reaches the widget after destroy", widget.taskRunning == true)
  check("settings.update no longer reaches the widget after destroy",
    widget.dashboardSettings ~= nil and widget.dashboardSettings.theme == "before-destroy")
end

os.exit(failures == 0 and 0 or 1)
