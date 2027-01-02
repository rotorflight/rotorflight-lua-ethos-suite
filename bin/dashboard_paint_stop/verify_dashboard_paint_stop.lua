-- A dashboard frame that the instruction limit stops must be painted again on a
-- later tick (issue #3000).
--
-- Run it:
--     lua5.4 bin/dashboard_paint_stop/verify_dashboard_paint_stop.lua
--
-- The claim: on Ethos 26.2 the limit can stop a paint again after pcall() has
-- caught it, so the code after pcall() never runs. The frame then does not note
-- that it needs another paint. The fix sets a flag before the frame and clears it
-- after pcall(); a wakeup that finds the flag still set asks for the next frame.
-- The harness emulates the limit in sticky mode (every counted instruction from the
-- limit on until the callback returns). It stops a paint at a third of the
-- instructions a full paint takes, then checks that the next wakeup asks for a
-- frame, and that a later paint without the limit completes.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)/[^/]*$")) or "."
end

local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")
H.settings = {dashboard = {theme = "system/default", use_same_theme = true}}
H.useCrsf()
assert(loadfile("main.lua"))().init()

local failures = 0
local function check(name, ok, detail)
  io.stdout:write(string.format("%s  %s%s\n", ok and "ok  " or "FAIL", name, detail and ("  " .. detail) or ""))
  if not ok then failures = failures + 1 end
end

local def
for _, w in ipairs(H.registered.widgets) do
  if w.key == "rf2sdh" then def = w end
end
check("the dashboard widget is registered", def ~= nil)
if not def then os.exit(1) end

local widget = def.create()
H.start()
for _ = 1, 60 do H.measure(def.wakeup, widget) end
check("the dashboard warms up over wakeups", widget.dashboardWarm == true)

local full = H.measure(def.paint, widget)
check("a full paint runs without the limit", full > 0, string.format("%d instructions", full))

-- A paint stopped by the limit, as on Ethos 26.2.
H.LIMIT = math.max(500, math.floor(full / 3))
H.enforceLimit("sticky")
-- The earlier full paint must not count as a completed frame: reset what the stopped
-- paint would have set, so that the checks below see only the frames after it.
widget.dashboardPaintRetryPending = false
widget.dashboardEverPainted = false
H.measure(def.paint, widget)
H.LIMIT = 20000
check("the limit stopped the paint before it completed", widget.dashboardEverPainted ~= true)

H.measure(def.wakeup, widget)
check("the wakeup after a stopped paint asks for another frame",
  widget.dashboardPaintRetryPending == true,
  "dashboardPaintRetryPending = " .. tostring(widget.dashboardPaintRetryPending))

-- The frame that is asked for, without the limit, completes and clears the request.
H.measure(def.paint, widget)
check("the next frame completes without the limit", widget.dashboardEverPainted == true)
check("the request is cleared after a complete frame", widget.dashboardPaintRetryPending ~= true)

H.stop()
io.stdout:write(string.format("\n%d failed\n", failures))
os.exit(failures == 0 and 0 or 1)
