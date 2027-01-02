-- Behaviour check for #2839: the Setup Wizard's Servo centre step chooses its output when bus servo
-- output is on (an SBUS or FBUS output port is set), as rotorflight-lua-edgetx-suite's Servos step
-- does (#1294).
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_servo_output/verify_setup_wizard_servo_output.lua
--     lua5.4 bin/setup_wizard_servo_output/verify_setup_wizard_servo_output.lua --self-test
--
-- What it drives: the real src/rfsuite/app/pages/setup_wizard_servos.lua, with the UI and art
-- modules replaced by recording stubs, and a wizard stub that records holds. It pins:
--   1. with bus servo output on, the Start card leads to an output page that shows Bus by default;
--      Next holds the swash and tail servos at their bus slots (8 + servo), and no PWM index;
--   2. Back from the first servo returns to the output page;
--   3. PWM on that page releases the holds on the bus slots and refuses Next when a servo the
--      helicopter needs has no PWM output, and Bus again lets it through;
--   4. with PWM chosen and every PWM output present, the holds go to the PWM indices;
--   5. without bus servo output there is no output page: Start leads straight to the first servo,
--      at PWM indices, and Back from it returns to the arms page.
--
-- --self-test runs the same checks on a copy of the step whose default output is PWM, and requires
-- check 1 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local STEP = ROOT .. "/src/rfsuite/app/pages/setup_wizard_servos.lua"
local HELI = ROOT .. "/src/rfsuite/lib/setup_wizard_heli.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    print("FAIL  " .. label .. (detail and ("  -- " .. detail) or ""))
  end
end

local function tag(key) return "@i18n(app.modules.setup_wizard." .. key .. ")@" end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return s
end

local heli = assert(loadfile(HELI))()

-- ── recording stubs ───────────────────────────────────────────────────

local WIZARD_DEFAULT = "wiz.forward()"
local scr
local function newScreen()
  local s = {}
  function s.begin() s.rows = nil end
  function s.text() end
  function s.step() end
  function s.picture() end
  function s.paint() end
  function s.refresh() end
  function s.setCheckValue() return false end
  -- checks() returns nothing, so the step's build() returns the row below.
  function s.checks(_, rows) s.rows = rows end
  -- Screen:row() (app/setup_wizard_ui.lua:540): a nil forward is the wizard's default, Next or Save
  -- and continue. A step passes false to show no forward button at all.
  function s.row(_, back, buttons, forward)
    if forward == nil then forward = WIZARD_DEFAULT end
    local r = {back = back, buttons = buttons, forward = forward}
    s.last = r
    return r
  end
  return s
end

local stubs = {}
stubs["app/setup_wizard_ui.lua"] = {new = function() scr = newScreen(); return scr end}
stubs["app/setup_wizard_art.lua"] = {
  image = function() return {} end,
  pair = function() return {} end,
  swashImage = function() return {} end,
  swash = function() return {} end,
}
stubs["lib/setup_wizard_heli.lua"] = heli
-- The real lib/i18n_format.lua: the pages format their Hebrew texts with it (#3010).
local REAL_I18N_FORMAT = assert(loadfile(ROOT .. "/src/rfsuite/lib/i18n_format.lua"))()
package.loaded["rfsuite.lib.require"] = function(path)
  if path == "lib/i18n_format.lua" then return REAL_I18N_FORMAT end
  local s = stubs[path]
  if not s then error("unexpected require: " .. tostring(path)) end
  return s
end

-- ── wizard stub ───────────────────────────────────────────────────────

-- A wizard for a swash of 120 with a variable tail, `pwmCount` PWM outputs, and bus servo output
-- on or off. The servo list is built the way setup_wizard.lua's recompute() builds it.
local function makeWiz(o)
  local w = {holds = {}, releases = 0, rebuilds = 0}
  local raw = heli.wizardServos(2, heli.TAIL_VARIABLE, o.pwmCount)
  local pwmMissing = false
  for _, s in ipairs(raw) do if s.missing then pwmMissing = true end end
  if o.busOutput then
    for _, s in ipairs(raw) do s.missing = false end
  end
  local function config()
    return {mid = 1520, min = -700, max = 700, rneg = 500, rpos = 500, rate = 50, speed = 0, flags = 0}
  end
  w.configs = {}
  for i = 0, o.pwmCount - 1 do w.configs[i] = config() end
  if o.busOutput then
    for i = 8, 11 do w.configs[i] = config() end
  end
  function w.busOutput() return o.busOutput == true end
  function w.pwmMissing() return pwmMissing end
  function w.servos() return raw end
  function w.servoCount() return o.pwmCount end
  function w.canMove() return true end
  function w.holdServo(servo, value)
    w.holds[#w.holds + 1] = {servo = servo, raw = value}
    return true
  end
  function w.releaseServos() w.releases = w.releases + 1 end
  function w.editServo(servo, fn) fn(w.configs[servo]) end
  function w.rebuild() w.rebuilds = w.rebuilds + 1 end
  function w.invalidate() end
  function w.servoName(s) return "Servo " .. (s.number or (s.servo + 1)) end
  return w
end

local function heldAt(w, servo)
  for _, h in ipairs(w.holds) do
    if h.servo == servo then return true end
  end
  return false
end

local function anyHeldBelow(w, limit)
  for _, h in ipairs(w.holds) do
    if h.servo < limit then return true end
  end
  return false
end

-- The output page's row that shows the choice: the row whose label is the output row.
local function outputRow()
  for _, r in ipairs(scr.rows or {}) do
    if r.label == tag("srv_out_row") then return r end
  end
  return nil
end

local function hasNote(key)
  for _, r in ipairs(scr.rows or {}) do
    if r.note == tag(key) then return true end
  end
  return false
end

-- Presses the output row's choice, or records that the page has none.
local function toggleOutput(label)
  local row = outputRow()
  if row then
    row.press()
  else
    check(label, false, "no output row on this page")
  end
end

-- Presses the row's Next, or records that there is none (a refused Next is a failure, not a crash).
local function pressNext(r, label)
  if type(r.forward) == "table" then
    r.forward.press()
  else
    check(label, false, "no Next on this page")
  end
end

local function loadStep(src)
  local chunk = assert(load(src, "@setup_wizard_servos.lua"))
  return chunk()
end

-- ── the scenarios ─────────────────────────────────────────────────────

local function run(stepModule)
  local servosMod = stepModule

  -- 1 to 3: bus servo output on, two PWM outputs (so the PWM choice is short of servos).
  do
    local w = makeWiz({busOutput = true, pwmCount = 2})
    local step = servosMod.new(w)
    local r = step.build()                      -- arms
    check("arms: Start is offered", r.buttons ~= nil and r.buttons[1] ~= nil)
    r.buttons[1].press()                        -- Start
    r = step.build()                            -- output page
    local row = outputRow()
    check("outputs: the choice row is shown", row ~= nil)
    check("outputs: Bus is the default", row and row.answer == tag("srv_out_bus"),
      "answer " .. tostring(row and row.answer))
    check("outputs: Next allowed on Bus", type(r.forward) == "table")

    pressNext(r, "Next reaches the first servo on Bus")  -- first servo on Bus
    r = step.build()
    check("bus: swash servo 1 held at bus slot 8", heldAt(w, 8))
    check("bus: tail held at bus slot 11", heldAt(w, 11))
    check("bus: no PWM index held", not anyHeldBelow(w, 8))

    r.back()                                    -- Back from the first servo
    r = step.build()
    check("back from the first servo returns to outputs", outputRow() ~= nil)

    local before = w.releases
    toggleOutput("PWM: the output row is shown")
    r = step.build()
    check("PWM: the holds on the bus slots are released", w.releases > before)
    check("PWM: short of servos shows the note", hasNote("srv_out_missing"))
    check("PWM: short of servos shows no Next", r.forward == false,
      "forward " .. tostring(r.forward))

    toggleOutput("Bus again: the output row is shown")
    r = step.build()
    check("Bus again: Next allowed", type(r.forward) == "table")
  end

  -- 4: bus servo output on, four PWM outputs, PWM chosen: the PWM indices are used.
  do
    local w = makeWiz({busOutput = true, pwmCount = 4})
    local step = servosMod.new(w)
    local r = step.build()
    r.buttons[1].press()
    step.build()
    toggleOutput("PWM: the output row is shown")
    r = step.build()
    check("PWM with all outputs: Next allowed", type(r.forward) == "table")
    pressNext(r, "PWM with all outputs: Next reaches the first servo")
    r = step.build()
    check("PWM: servo 1 held at index 0", heldAt(w, 0))
    check("PWM: tail held at index 3", heldAt(w, 3))
    check("PWM: no bus slot held", not heldAt(w, 8) and not heldAt(w, 11))
  end

  -- 5: no bus servo output: no output page, PWM indices, Back returns to the arms page.
  do
    local w = makeWiz({busOutput = false, pwmCount = 4})
    local step = servosMod.new(w)
    local r = step.build()
    r.buttons[1].press()                        -- Start goes straight to the first servo
    r = step.build()
    check("no bus: servo 1 held at index 0", heldAt(w, 0))
    check("no bus: no bus slot held", not heldAt(w, 8))
    r.back()
    r = step.build()
    check("no bus: Back from the first servo returns to the arms page",
      r.buttons ~= nil and r.buttons[1] ~= nil and r.buttons[1].text == tag("btn_start"))
  end
end

if SELF_TEST then
  -- The copy defaults to PWM, so check 1 (Bus is the default) must go red.
  local src = readFile(STEP):gsub("local onBus = wiz%.busOutput%(%) == true", "local onBus = false")
  if src == readFile(STEP) then
    print("self-test: could not find the default to break")
    os.exit(1)
  end
  local before = failures
  run(loadStep(src))
  if failures > before then
    print(string.format("self-test: %d check(s) failed against the broken step, as they must", failures - before))
    os.exit(0)
  end
  print("self-test: the broken step passed every check; the harness is too weak")
  os.exit(1)
end

run(loadStep(readFile(STEP)))

if failures > 0 then
  print(string.format("FAIL  %d of %d checks failed", failures, checks))
  os.exit(1)
end
print(string.format("OK  Servo centre output choice: Bus by default, holds at bus slots or PWM indices, PWM refused when short (%d checks)", checks))
