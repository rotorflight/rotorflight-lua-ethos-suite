-- Behaviour check for #2961: the PID loop speed offers each divisor the firmware takes that
-- still gives a loop of 1 kHz or more, and a servo scale can go down to 50.
--
-- Run it (from the repository root):
--     lua5.4 bin/pid_loop_servo_scale/verify_pid_loop_servo_scale.lua
--     lua5.4 bin/pid_loop_servo_scale/verify_pid_loop_servo_scale.lua --self-test
--
-- What it drives: the real configuration page's pidLoopChoices() and the real servo scale
-- fields (lib/msp_servo_config.lua, and the BUS page's copy). The functions are local to
-- their files, so copies are loaded with one line added that exports them; the modules each
-- file requires are stubs that accept any call, as nothing they do is under test.
--
-- It pins:
--   1. at an 8 kHz gyro the page offers the divisor that gives 1 kHz (the default), not only
--      the four it offered before;
--   2. no divisor is offered below 800 Hz, the firmware's floor (MIN_PID_PROCESS_SPEED);
--   3. a stored divisor that gives a loop below 1 kHz stays in the list, so the page can show it;
--   4. at a 4 kHz gyro the default divisor (8, 0.5 kHz) is not offered unless it is stored;
--   5. the servo scale fields (PWM and BUS) start at 50, the firmware's lowest scale;
--   6. the default scale of every scale field (PWM and BUS, rneg and rpos) is inside its range;
--   7. a board with no sample rate and a gyro task interval of 2.5 ms (400 Hz) is offered its own
--      rate (0.4 kHz), not 0 kHz.
--
-- --self-test puts back the old rules (every divisor offered; the scale from 100) and requires
-- the matching gates to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local CONFIGURATION = ROOT .. "/src/rfsuite/app/pages/configuration.lua"
local SERVOS_BUS = ROOT .. "/src/rfsuite/app/pages/servos_bus.lua"
local SERVO_CONFIG = ROOT .. "/src/rfsuite/lib/msp_servo_config.lua"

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
  if ok then
    print("  ok    " .. label)
  else
    failures = failures + 1
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

-- ── stubs: any module a file requires accepts any call ────────────────

local function anything()
  return setmetatable({}, {
    __index = function() return function() return anything() end end,
    __call = function() return anything() end,
  })
end
package.loaded["rfsuite.lib.require"] = function() return anything() end

--- Load a copy of `source` with `exportLine` inserted before `marker`, and return the module.
local function loadWith(source, marker, exportLine)
  local at = source:find(marker, 1, true)
  assert(at, "marker not found: " .. marker)
  local copy = source:sub(1, at) .. exportLine .. "\n" .. source:sub(at + 1)
  return assert(load(copy, "@copy.lua", "t"))()
end

-- ── the PID loop speed ────────────────────────────────────────────────

--- The divisors offered, and whether each is a loop of 1 kHz or more at this gyro.
local function offered(options)
  local denoms = {}
  for _, opt in ipairs(options) do denoms[opt[2]] = opt[1] end
  return denoms
end

local configSource = readFile(CONFIGURATION)
local function loadPid(source)
  RFX_PID_CHOICES = nil
  loadWith(source, "\nlocal function open(opts)", "RFX_PID_CHOICES = pidLoopChoices")
  return RFX_PID_CHOICES
end

local function runPid(source)
  local pidLoopChoices = loadPid(source)
  -- pidLoopChoices(gyroDeltaUs, currentValue, sampleRateHz)
  local at8 = offered(pidLoopChoices(nil, nil, 8000))
  check("at an 8 kHz gyro the default divisor 8 (1 kHz) is offered", at8[8] == "1 kHz",
    "offered: " .. tostring(at8[8]))

  local below = {}
  for denom, label in pairs(at8) do
    if 8000 / denom < 800 then below[#below + 1] = denom .. " (" .. label .. ")" end
  end
  check("no divisor is offered below 800 Hz, the firmware's floor, at an 8 kHz gyro", #below == 0,
    "offered below 800 Hz: " .. table.concat(below, ", "))

  local stored = offered(pidLoopChoices(nil, 12, 8000))
  check("a stored divisor that gives a slower loop stays in the list", stored[12] ~= nil,
    "divisor 12 not offered")

  local at4 = offered(pidLoopChoices(nil, nil, 4000))
  check("at a 4 kHz gyro the default divisor 8 (0.5 kHz) is not offered", at4[8] == nil,
    "divisor 8 was offered as " .. tostring(at4[8]))

  -- No sample rate, and a gyro task interval of 2.5 ms: the rounding would give 0 kHz.
  local slow = pidLoopChoices(2500, nil, nil)
  check("a 400 Hz gyro without a sample rate is offered its own rate (0.4 kHz), not 0 kHz",
    #slow == 1 and slow[1][2] == 1 and slow[1][1] == "0.4 kHz",
    "offered: " .. tostring(#slow))
end

-- ── the servo scale ───────────────────────────────────────────────────

local function runScale(serialSource, busSource)
  -- msp_servo_config.lua returns the class cached in package.loaded: clear it for this load,
  -- so a spliced copy is not replaced by the real one (as the page runtime harness does).
  local cached = package.loaded["rfsuite.lib.msp_servo_config"]
  package.loaded["rfsuite.lib.msp_servo_config"] = nil
  local servoConfig = assert(load(serialSource, "@msp_servo_config.lua", "t"))()
  package.loaded["rfsuite.lib.msp_servo_config"] = cached
  local rneg, rpos = servoConfig.FIELD_META.rneg, servoConfig.FIELD_META.rpos
  check("the PWM scale fields start at 50", rneg.min == 50 and rpos.min == 50,
    "rneg " .. tostring(rneg.min) .. ", rpos " .. tostring(rpos.min))

  -- The BUS page takes its scale fields from the serial config: it is given the real module.
  package.loaded["rfsuite.lib.require"] = function(name)
    if name == "lib/msp_servo_config.lua" then return servoConfig end
    return anything()
  end
  RFX_BUS_META = nil
  loadWith(busSource, "\nlocal function open(", "RFX_BUS_META = BUS_FIELD_META")
  package.loaded["rfsuite.lib.require"] = function() return anything() end
  local bus = RFX_BUS_META
  check("the BUS scale fields start at 50", bus.rneg.min == 50 and bus.rpos.min == 50,
    "rneg " .. tostring(bus.rneg.min) .. ", rpos " .. tostring(bus.rpos.min))
  local function inRange(field, label)
    check(label, field.default >= field.min and field.default <= field.max,
      "default " .. tostring(field.default) .. " outside " .. tostring(field.min) .. ".." .. tostring(field.max))
  end
  inRange(rneg, "the PWM default rneg is inside its range")
  inRange(rpos, "the PWM default rpos is inside its range")
  inRange(bus.rneg, "the BUS default rneg is inside its range")
  inRange(bus.rpos, "the BUS default rpos is inside its range")
end

-- ── run ───────────────────────────────────────────────────────────────

runPid(configSource)
local serialSource = readFile(SERVO_CONFIG)
local busSource = readFile(SERVOS_BUS)
runScale(serialSource, busSource)

if SELF_TEST then
  -- The old rules, in copies: every divisor offered, and a scale from 100.
  local function gate(label, source, pattern, replacement, runFn)
    local at = string.find(source, pattern, 1, true)
    assert(at, "self-test: splice did not apply: " .. pattern)
    local spliced = source:sub(1, at - 1) .. replacement .. source:sub(at + #pattern)
    local saved = failures
    local savedOut = print
    print = function() end
    local ok = pcall(runFn, spliced)
    print = savedOut
    local reds = failures - saved
    failures = saved
    check(label, reds > 0 or not ok, "the spliced copy passed every check")
  end

  gate("the PID gate goes red when every divisor is offered",
    configSource, "    if denom == 1 or gyroHz / denom >= PID_LOOP_MIN_HZ then", "    if true then",
    function(src) runPid(src) end)
  gate("the scale gate goes red with the scale from 100",
    serialSource, "rneg = {min = 50,", "rneg = {min = 100,",
    function(src) runScale(src, busSource) end)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
