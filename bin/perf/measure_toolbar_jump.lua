-- Instruction counts of a dashboard toolbar jump, as the radio runs it: the
-- widget's touch (widgets/dashboard.lua launchSystemTool) and the system tool's
-- create() that system.openPage() starts. See instruction_harness.lua for what is
-- counted and why.
--
-- Usage (run from anywhere; needs Lua 5.3+):
--     lua5.4 bin/perf/measure_toolbar_jump.lua <target> [enforce]
--   target  : a toolbar target id from lib/toolbar_targets.lua, e.g. tune_advisor, pids
--   enforce : "once" | "sticky" -- make the harness abort a callback at the limit
--             (see instruction_harness.lua), to see whether the jump still opens
--
-- Per cycle it reports the touch cost, the create() cost, whether create() returned
-- without an error, and whether the page built its form. Two cycles: the first open
-- after boot, then the next open after the tool closed and the dashboard warmed up.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/instruction_harness.lua")

local TARGET = arg and arg[1] or "tune_advisor"
local ENFORCE = arg and arg[2]
H.window.w, H.window.h = 800, 480

-- Advanced, so every toolbar target is offered; the target sits in slot 1.
H.settings = {
  developer = {developer_mode = true},
  general = {user_level = "advanced"},
  dashboard = {toolbar_slot_1 = TARGET},
}
if ENFORCE then H.enforceLimit(ENFORCE) end

-- Simulator mode, as in measure_app_instructions.lua: the MSP queue answers
-- with the codec's simulated replies, so a page's reads complete.
-- Ethos 26.2.1: the jump needs 26.1 or later (dashboard.lua canOpenSystemTool).
local realGetVersion = system.getVersion
system.getVersion = function()
  local v = realGetVersion()
  v.simulation = true
  v.major, v.minor, v.revision, v.version = 26, 2, 1, "26.2.1"
  return v
end

-- form: the part of Ethos's form API the pages need to build. A clear() counts
-- as a built screen.
local clears = 0
-- Number fields added so far: a page that stops part way has fewer than it should.
local numberFields = 0
local function newWidget()
  return H.permissive({
    value = function() return 0 end,
    enable = function() end,
    focus = function() end,
  })
end
local function slots(n)
  local list = {}
  local w = H.window.w / math.max(n, 1)
  for i = 1, n do list[i] = {x = (i - 1) * w, y = 0, w = w, h = 38} end
  return list
end
form = setmetatable({
  clear = function() clears = clears + 1 end,
  height = function() return 0 end,
  addLine = function() return newWidget() end,
  addExpansionPanel = function() return H.permissive({addLine = function() return newWidget() end}) end,
  getFieldSlots = function(_, hints) return slots(type(hints) == "table" and #hints or 1) end,
  addNumberField = function()
    numberFields = numberFields + 1
    return newWidget()
  end,
  addButton = function() return newWidget() end,
  addTextButton = function() return newWidget() end,
  openDialog = function() return newWidget() end,
  openProgressDialog = function() return newWidget() end,
  openWaitDialog = function() return newWidget() end,
}, {__index = function(self, k)
  local fn = H.noop
  if type(k) == "string" and (k:match("^add") or k:match("^open")) then fn = newWidget end
  rawset(self, k, fn)
  return fn
end})

-- The jump's system.openPage() does not run create() inside the touch: Ethos
-- calls the tool's create() in its own callback. The stub records the call, and
-- the driver below runs create() as a separate callback.
local openRequested = false
system.openPage = function() openRequested = true end

-- ---------------------------------------------------------------------------
-- Boot: the real main.lua registers the background task, the system tool and
-- the dashboard widget.
-- ---------------------------------------------------------------------------
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
local tool = assert(H.registered.tools[1], "system tool did not register")
local def = assert(H.registered.widgets[1], "dashboard did not register a widget")

local bus = package.loaded["rfsuite.lib.bus"]
local connected = false
bus.subscribe("session.update", function(s) connected = s and s.connected == true end)

H.linkUp = true
task.init()
H.start()
for _ = 1, 200 do
  H.advance(0.05)
  H.measure(task.wakeup)
  if connected and _ > 60 then break end
end
if not connected then H.print("ERROR: session never connected") end

local widget = def.create()
-- The radio shows the dashboard before the pilot taps the toolbar.
local ticks = 0
local function dashboardTick()
  H.advance(0.05)
  ticks = ticks + 1
  -- The widget learns the connection from session.update (measure_dashboard_instructions.lua).
  if ticks % 10 == 1 then bus.publish("session.update", H.sessionSnapshot(false)) end
  H.measure(def.wakeup, widget)
  H.measure(def.paint, widget)
end
for _ = 1, 20 do dashboardTick() end

-- The toolbar is opened by a long press in the real widget; here it is set the
-- same way (the touch path itself is what is measured).
local function showToolbarAndLayout()
  widget.toolbarVisible = true
  widget.toolbarOpenedAt = H.now
  widget.toolbarLastActive = H.now
  H.measure(def.paint, widget)
  local rect = widget.toolbarRects and widget.toolbarRects[1]
  return rect
end

local EVT = {touch = EVT_TOUCH, touchEnd = TOUCH_END}

local function cycle(label)
  local rect = showToolbarAndLayout()
  if not rect then
    H.print(string.format("RESULT target=%s cycle=%s NO-TOOLBAR-RECT", TARGET, label))
    return
  end
  local clearsBefore, fieldsBefore = clears, numberFields
  openRequested = false
  local touchCost = H.measure(def.event, widget, EVT.touch, EVT.touchEnd, rect.x + 2, rect.y + 2)
  local createCost, createOk, wakeCost = 0, nil, 0
  if openRequested then
    createCost = H.measure(function() createOk = pcall(tool.create) end)
    -- The page is opened by the tool's first wakeup (app/tool.lua), its own callback.
    wakeCost = H.measure(tool.wakeup, {})
  end
  local built = clears > clearsBefore
  H.print(string.format(
    "RESULT target=%s cycle=%s enforce=%s touch=%d openPage=%s create=%d wake=%d createOk=%s formBuilt=%s numberFields=%d",
    TARGET, label, ENFORCE or "off", touchCost, tostring(openRequested), createCost, wakeCost,
    tostring(createOk), tostring(built), numberFields - fieldsBefore))
  return createOk
end

cycle("first")

-- Close the tool the way Ethos does, then let the dashboard warm up again.
H.measure(tool.close, {})
for _ = 1, 20 do dashboardTick() end

cycle("second")

H.stop()
