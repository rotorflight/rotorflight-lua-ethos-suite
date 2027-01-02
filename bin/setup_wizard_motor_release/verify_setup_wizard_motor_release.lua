-- Behaviour check for #3016: the Setup Wizard's ESC step must not leave the motor running
-- after the pilot has left the screen, and the spin ring follows the motor.
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_motor_release/verify_setup_wizard_motor_release.lua
--     lua5.4 bin/setup_wizard_motor_release/verify_setup_wizard_motor_release.lua --self-test
--
-- What it drives: the real src/rfsuite/app/pages/setup_wizard_esc.lua with the UI, art and
-- config modules replaced by recording stubs. The wizard object keeps the motor hold the step
-- asks for, and records every hold and release.
--
-- It pins:
--   1. the spin test: Back at the foot of the spin screen releases the spin's motor hold at once;
--   2. the calibration: Back at the foot of the calibrate screen releases the full-throttle hold;
--   3. the spin ring follows the motor: once the motor is released from outside the step (the
--      shell's tool button does that before the step list opens), the ring stops on the next build;
--   4. the step list: the shell's tool button releases the motor before the list opens, and does
--      not call the step's own release hook. That hook ends the step's state (the ESC telemetry
--      step drops its transport there), and the list returns to the same step instance. The shell
--      (app/pages/setup_wizard.lua) is not run here; this check reads its source, which is the
--      only place the list is opened.
--   5. the questions for unsaved changes (#3074): Back, a step switch and a jump to another page
--      release the motor before the question is noted. Read from the shell's source, like 4.
--
-- --self-test takes the release out of the spin's Back, out of the tool button, out of Back's
-- question, and the motor check out of the ring, and requires the matching check to go red for
-- each. It exits 0 when every mutant is caught.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local ESC_STEP = ROOT .. "/src/rfsuite/app/pages/setup_wizard_esc.lua"
local SHELL = ROOT .. "/src/rfsuite/app/pages/setup_wizard.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    print("FAIL  " .. label .. (detail and ("  -- " .. detail) or ""))
  end
end

-- Counts the checks that go red while `run` executes.
local function failedIn(run)
  local before = failures
  run()
  return failures - before
end

-- ── stubs ─────────────────────────────────────────────────────────────

local scr
local function newScreen()
  local s = {rows = nil, back = nil, forward = nil, start = nil, lastPicture = nil}
  function s.begin() s.rows, s.back, s.forward, s.start = nil, nil, nil, nil end
  function s.text() end
  function s.step() end
  function s.picture(_, picture) s.lastPicture = picture end
  function s.paint() end
  function s.refresh() end
  function s.checks(_, rows) s.rows = rows; return {} end
  function s.row(_, back, _, forward) s.back, s.forward = back, forward; return {} end
  function s.safety(_, _, _, _, startPress) s.start = startPress; return {} end
  return setmetatable(s, {__index = function() return function() end end})
end

local events = {}      -- what the step asked the shell for, in order
local protocol = 0     -- motor_pwm_protocol read by the step
local wiz

-- The shell's side of the motor: a hold sets it running, a release stops it.
local function newWiz()
  local w = {running = false}
  function w.fetch(_, done)
    done({motor = {motor_pwm_protocol = protocol}, rc = {}, escSensor = nil}, false)
  end
  function w.send() end
  function w.rebuild() end
  function w.invalidate() end
  function w.holdMotor(index, value, seconds)
    events[#events + 1] = {kind = "hold", index = index, value = value, seconds = seconds}
    w.running = true
    return true
  end
  function w.releaseMotor()
    events[#events + 1] = {kind = "release"}
    w.running = false
  end
  function w.motorRunning() return w.running end
  return w
end

local anyObject = function() return setmetatable({}, {__index = function() return function() end end}) end
local stubs = {}
stubs["app/setup_wizard_ui.lua"] = {new = function() scr = newScreen(); return scr end}
stubs["app/setup_wizard_art.lua"] = setmetatable({}, {__index = function() return function() return anyObject() end end})
stubs["lib/msp_motor_config.lua"] = {buildReadMessage = function() return nil end}
stubs["lib/msp_rc_config.lua"] = {buildReadMessage = function() return nil end}
stubs["lib/msp_esc_sensor_config.lua"] = {buildReadMessage = function() return nil end}
stubs["lib/esc_params.lua"] = {familyFor = function() return nil end}

package.loaded["rfsuite.lib.require"] = function(path)
  local s = stubs[path]
  if not s then error("unexpected require: " .. tostring(path)) end
  return s
end

-- ── drive the step ────────────────────────────────────────────────────

local function lastEvent() return events[#events] end

-- A step on the spin screen of a non-PWM ESC, with the spin started.
local function spinning(source)
  events = {}
  protocol = 1                       -- not PWM: the spin is the second screen, no calibration
  wiz = newWiz()
  local step = assert(load(source, "@setup_wizard_esc.lua", "t"))().new(wiz)
  step.build()
  scr.start()                        -- the safety card: Start goes to the spin screen
  step.build()
  scr.rows[2].press()                -- Spin: holds the motor for SPIN_SECONDS
  local held = lastEvent() and lastEvent().kind == "hold"
  step.build()
  return step, held
end

local function runSpinBack(source)
  local _, spun = spinning(source)
  scr.back()                         -- Back at the foot of the spin screen
  return spun, lastEvent()
end

local function runCalibrateBack(source)
  events = {}
  protocol = 0                       -- PWM: calibrate comes before the spin
  wiz = newWiz()
  local step = assert(load(source, "@setup_wizard_esc.lua", "t"))().new(wiz)
  step.build()
  scr.start()
  step.build()
  scr.rows[1].press()                -- Full throttle: holds the motor
  local held = lastEvent() and lastEvent().kind == "hold"
  step.build()
  scr.back()
  return held, lastEvent()
end

-- Whether the ring is drawn turning: the spin picture's own flag, as the step sets it on build.
local function ringTurns()
  local picture = scr.lastPicture
  return picture ~= nil and picture.spin ~= nil and picture.spin.visible == true
end

local function checkSpin(source)
  local spun, last = runSpinBack(source)
  check("a spin starts a motor hold", spun)
  check("Back on the spin screen releases the motor at once",
    last ~= nil and last.kind == "release",
    last and ("last request: " .. last.kind) or "no request")
end

local function checkCalibrate(source)
  local held, last = runCalibrateBack(source)
  check("Full throttle starts a motor hold", held)
  check("Back on the calibrate screen releases the motor", last ~= nil and last.kind == "release",
    last and ("last request: " .. last.kind) or "no request")
end

-- The ring turns while the motor is held, and stops once the motor is released from outside the
-- step, as the shell's tool button does; the step is built again, as it is when the pilot returns.
local function checkRing(source)
  local step = spinning(source)
  local turning = ringTurns()
  wiz.releaseMotor()
  step.build()
  check("the spin ring turns while the motor is held", turning)
  check("the spin ring stops once the motor is released from outside the step", not ringTurns(),
    "ring still turning after the release")
end

-- The shell's tool button: the motor is released before the list opens, in the same callback,
-- and the step's release hook is not called. Read from the source (see the header).
local function checkToolButton(source)
  local start = source:find('onTool = loaded and not rebootWait and ui.action("tool", function()', 1, true)
  local ok = false
  if start then
    local stop = source:find("picking = true", start, true)
    local body = stop and source:sub(start, stop) or ""
    ok = body:find("releaseMotor()", 1, true) ~= nil and body:find("released", 1, true) == nil
  end
  check("the tool button releases the motor and does not call the step's release hook", ok)
end

-- The questions about unsaved changes (Back, a step switch, a jump to another page) are opened from
-- wakeup. A motor the step holds is released before the question is noted, so a run does not go on
-- behind the question to its timer (#3074). Read from the source: each place that notes a question
-- must release the motor between its guard and the note.
local function checkQuestions(source)
  local ok, sites = true, 0
  for _, marker in ipairs({"pendingLeave = true", "pendingSwitch = index"}) do
    local from = 1
    while true do
      local at = source:find(marker, from, true)
      if not at then break end
      sites = sites + 1
      local guard = source:sub(1, at):match(".*()if pending and loaded then")
      local body = guard and source:sub(guard, at) or ""
      if not body:find("releaseMotor()", 1, true) then ok = false end
      from = at + #marker
    end
  end
  check("each question for unsaved changes releases the motor before it is noted", ok and sites == 3,
    "questions found: " .. sites)
end

-- ── run ───────────────────────────────────────────────────────────────

local escSource = readFile(ESC_STEP)
local shellSource = readFile(SHELL)

if SELF_TEST then
  -- Each mutant takes one piece out; it must turn at least one check red.
  local mutants = {
    {"the spin's Back without its release", function()
      local mutated = escSource:gsub("      endSpin%(%)\n      go%(pwm and", "      spinUntil = 0\n      go(pwm and", 1)
      assert(mutated ~= escSource, "self-test: spin release not found")
      return failedIn(function() checkSpin(mutated) end)
    end},
    {"the tool button without its release", function()
      local mutated = shellSource:gsub("        releaseMotor%(%)\n        picking = true", "        picking = true", 1)
      assert(mutated ~= shellSource, "self-test: tool release not found")
      return failedIn(function() checkToolButton(mutated) end)
    end},
    {"the question for unsaved changes without the motor's release", function()
      local mutated = shellSource:gsub("      releaseMotor%(%)\n      pendingLeave = true\n      return\n    end\n    leave%(%)",
        "      pendingLeave = true\n      return\n    end\n    leave()", 1)
      assert(mutated ~= shellSource, "self-test: Back's release not found")
      return failedIn(function() checkQuestions(mutated) end)
    end},
    {"the ring without the motor's state", function()
      local mutated = escSource:gsub("os%.clock%(%) < spinUntil and wiz%.motorRunning%(%)", "os.clock() < spinUntil", 1)
      assert(mutated ~= escSource, "self-test: ring check not found")
      return failedIn(function() checkRing(mutated) end)
    end},
  }
  local allCaught = true
  for _, mutant in ipairs(mutants) do
    local red = mutant[2]()
    if red > 0 then
      print(string.format("ok    mutant red: %s (%d failed checks)", mutant[1], red))
    else
      print("FAIL  mutant passed: " .. mutant[1])
      allCaught = false
    end
  end
  if allCaught then
    print("OK  self-test: every mutant goes red")
    os.exit(0)
  end
  os.exit(1)
end

checkSpin(escSource)
checkCalibrate(escSource)
checkRing(escSource)
checkToolButton(shellSource)
checkQuestions(shellSource)

if failures == 0 then
  print(string.format("OK  setup wizard motor release: %d checks", checks))
  os.exit(0)
end
print(string.format("%d of %d checks fail", failures, checks))
os.exit(1)
