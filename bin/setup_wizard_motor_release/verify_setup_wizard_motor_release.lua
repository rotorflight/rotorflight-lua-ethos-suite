-- Behaviour check for #3016: the Setup Wizard's ESC step must not leave the motor running
-- after the pilot has left the screen.
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_motor_release/verify_setup_wizard_motor_release.lua
--     lua5.4 bin/setup_wizard_motor_release/verify_setup_wizard_motor_release.lua --self-test
--
-- What it drives: the real src/rfsuite/app/pages/setup_wizard_esc.lua with the UI, art and
-- config modules replaced by recording stubs. The wizard object records every motor hold and
-- release, so the check reads what the step asks the shell to send.
--
-- It pins:
--   1. the spin test: Back at the foot of the spin screen releases the spin's motor hold at once,
--      after the spin was started (before this fix the hold ran on until its 3 s ended);
--   2. the calibration: Back at the foot of the calibrate screen releases the full-throttle hold
--      (already the case; pinned so it stays);
--   3. the step list: the shell's tool button releases the motor before the list opens. The shell
--      (app/pages/setup_wizard.lua) is not run here; this check reads its source, since the list
--      is opened there and the wizard object is not reachable from this step.
--
-- --self-test takes the release out of the spin's Back and out of the tool button, and requires
-- the matching checks to go red.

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

-- ── stubs ─────────────────────────────────────────────────────────────

local scr
local function newScreen()
  local s = {rows = nil, back = nil, forward = nil, start = nil}
  function s.begin() s.rows, s.back, s.forward, s.start = nil, nil, nil, nil end
  function s.text() end
  function s.step() end
  function s.picture() end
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

local function newWiz()
  return {
    fetch = function(_, done)
      done({motor = {motor_pwm_protocol = protocol}, rc = {}, escSensor = nil}, false)
    end,
    send = function() end,
    rebuild = function() end,
    invalidate = function() end,
    holdMotor = function(index, value, seconds)
      events[#events + 1] = {kind = "hold", index = index, value = value, seconds = seconds}
      return true
    end,
    releaseMotor = function() events[#events + 1] = {kind = "release"} end,
  }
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

local function runSpinBack(source)
  events = {}
  protocol = 1                       -- not PWM: the spin is the second screen, no calibration
  wiz = newWiz()
  local step = assert(load(source, "@setup_wizard_esc.lua", "t"))().new(wiz)
  step.build()
  scr.start()                        -- the safety card: Start goes to the spin screen
  step.build()
  scr.rows[2].press()                -- Spin: holds the motor for SPIN_SECONDS
  local spun = lastEvent() and lastEvent().kind == "hold"
  step.build()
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

-- The shell's tool button: the release must come before the step list opens, in the same
-- callback. Read from the source (see the header).
local function checkToolButton(source)
  local start = source:find('onTool = loaded and not rebootWait and ui.action("tool", function()', 1, true)
  local ok = false
  if start then
    local body = source:sub(start, start + 700)
    local rel = body:find("releaseMotor()", 1, true)
    local open = body:find("picking = true", 1, true)
    ok = rel ~= nil and open ~= nil and rel < open
  end
  check("the tool button releases the motor before the step list opens", ok)
end

-- ── run ───────────────────────────────────────────────────────────────

local escSource = readFile(ESC_STEP)
local shellSource = readFile(SHELL)

if SELF_TEST then
  -- The spin's Back without its release, and the tool button without its release.
  local noSpinRelease = escSource:gsub("      wiz%.releaseMotor%(%)\n      spinUntil = 0\n      go%(pwm and", "      spinUntil = 0\n      go(pwm and", 1)
  assert(noSpinRelease ~= escSource, "self-test: spin release not found")
  checkSpin(noSpinRelease)

  local noToolRelease = shellSource:gsub("        releaseMotor%(%)\n        if step and step%.released then step%.released%(%) end\n        picking = true", "        picking = true", 1)
  assert(noToolRelease ~= shellSource, "self-test: tool release not found")
  checkToolButton(noToolRelease)
else
  checkSpin(escSource)
  checkCalibrate(escSource)
  checkToolButton(shellSource)
end

if failures == 0 then
  print(string.format("%d of %d checks pass", checks - failures, checks))
  os.exit(0)
end
print(string.format("%d of %d checks fail", failures, checks))
os.exit(1)
