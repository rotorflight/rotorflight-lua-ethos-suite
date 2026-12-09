-- Setup Wizard: the helicopter rules every step shares. A copy of
-- rotorflight-configurator's src/tabs/setup_wizard/heli.js (and the EdgeTX
-- suite's helicopter_setup/math.lua, which ports the same file): which
-- servos a swashplate uses, the override units, pitch calibration and the
-- receiver channel detection. No form or MSP code: bin/setup_wizard_heli
-- runs it under plain Lua.

if package.loaded["rfsuite.lib.setup_wizard_heli"] then
  return package.loaded["rfsuite.lib.setup_wizard_heli"]
end

local floor = math.floor

local M = {}

local function round(v) return floor(v + 0.5) end
M.round = round

function M.clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

-- A U16 read back as signed (the mixer inputs are int16 on the wire, but
-- lib/msp_mixer_input.lua reads them unsigned).
function M.signed16(v)
  v = tonumber(v) or 0
  if v >= 32768 then return v - 65536 end
  return v
end

-- Mixer inputs (MSP_MIXER_OVERRIDE index, lib/msp_mixer_input.lua index).
M.INPUT = {roll = 1, pitch = 2, yaw = 3, collective = 4}

-- Override values (rotorflight-firmware flight/mixer.h, flight/servos.h).
M.MIXER_OFF = 2501
M.MIXER_PASSTHROUGH = 2502
M.SERVO_OFF = 2001

-- Tail modes (mixer_config.tail_rotor_mode).
M.TAIL_VARIABLE = 0
M.TAIL_MOTORIZED = 1
M.TAIL_BIDIRECTIONAL = 2

-- A variable-pitch tail is always servo 4 (index 3).
M.TAIL_SERVO = 3

-- Swash types (mixer_config.swash_type) and the servos each one drives, in
-- servo order. `angle` is where the servo sits around the swash, degrees
-- clockwise from the front, seen from above (src/js/swash.js).
M.SWASH_NONE = 0
M.SWASH = {
  [1] = {name = "THRU", servos = {
    {role = "pitch", angle = 0}, {role = "roll", angle = -90}, {role = "collective", angle = 90}}},
  [2] = {name = "120", servos = {
    {role = "centre", angle = 0}, {role = "left", angle = -120}, {role = "right", angle = 120}}},
  [3] = {name = "135", servos = {
    {role = "centre", angle = 0}, {role = "left", angle = -135}, {role = "right", angle = 135}}},
  [4] = {name = "140", servos = {
    {role = "centre", angle = 0}, {role = "left", angle = -140}, {role = "right", angle = 140}}},
  [5] = {name = "90L", servos = {
    {role = "front", angle = 0}, {role = "left", angle = -90}}},
  [6] = {name = "90V", servos = {
    {role = "front_left", angle = -45}, {role = "front_right", angle = 45}}},
}
-- Offered by the Swashplate step, in this order; NONE stays in the Mixer pages.
M.SWASH_CHOICES = {2, 3, 4, 5, 6, 1}

function M.motorised(tailMode)
  return tailMode ~= nil and tailMode ~= M.TAIL_VARIABLE
end

-- The servos the wizard works on: {{servo = 0-based index, role =, tail =,
-- angle =, missing =}}. `missing` marks a servo past servoCount.
function M.wizardServos(swashType, tailMode, servoCount)
  local out = {}
  local swash = M.SWASH[swashType]
  if swash then
    for i, s in ipairs(swash.servos) do
      out[#out + 1] = {servo = i - 1, role = s.role, angle = s.angle, tail = false, missing = (i - 1) >= servoCount}
    end
  end
  if not M.motorised(tailMode) then
    out[#out + 1] = {servo = M.TAIL_SERVO, role = "tail", tail = true, missing = M.TAIL_SERVO >= servoCount}
  end
  return out
end

-- PWM servo count from MSP_STATUS: with bus servos it reports the PWM count
-- plus 18 (see lib/msp_servo_config.lua). The wizard drives at most 8.
function M.pwmServoCount(statusCount)
  local n = tonumber(statusCount) or 0
  if n > 8 then n = math.max(0, n - 18) end
  if n > 8 then n = 8 end
  return n
end

-- Bus servos (SBUS/FBUS out). The raw servo index of bus channel 0 (pg/bus_servo.h,
-- BUS_SERVO_OFFSET), and the source of a channel that follows the mixer (MSP_BUS_SERVO_CONFIG).
M.BUS_SERVO_OFFSET = 8
M.BUS_SOURCE_MIXER = 0

-- The servos the Servo centre step works on, with the index each one is held and
-- centred at. A bus channel with source Mixer carries the mixer output of the same
-- number (rotorflight-firmware sbus_output.c: mixerGetServoOutput(channel)), and
-- its override, centre and reverse flag live at raw index BUS_SERVO_OFFSET + channel.
-- A PWM override does not reach it, so such a servo is worked on at that index.
-- `sources` is the channel -> source table, or nil when no bus output is set.
-- Each entry keeps the servo's number (servo + 1) in `number`; `servo` is the index
-- to hold, centre and reverse. Returns new tables; `servos` is not changed.
function M.hardwareServos(servos, sources)
  local out = {}
  for _, s in ipairs(servos or {}) do
    local e = {servo = s.servo, role = s.role, angle = s.angle, tail = s.tail,
      missing = s.missing, number = s.servo + 1}
    if sources and sources[s.servo] == M.BUS_SOURCE_MIXER then
      e.servo = M.BUS_SERVO_OFFSET + s.servo
      e.missing = false
    end
    out[#out + 1] = e
  end
  return out
end

---------------------------------------------------------------------------
-- Units
---------------------------------------------------------------------------

-- Mixer override, main rotor: 1000 = 12 degrees of blade pitch.
function M.swashRaw(deg) return round(deg * 1000 / 12) end
-- Mixer override, variable-pitch tail: 1000 = 24 degrees.
function M.tailRaw(deg) return round(deg * 1000 / 24) end
-- Servo override: 1000 = 50 degrees of servo arm.
function M.servoRaw(deg) return round(deg * 1000 / 50) end

-- Mixer input min/max (and blade_pitch_limit) <-> degrees.
function M.limitDegrees(raw, tail)
  return round(math.abs(raw) * (tail and 24 or 12)) / 1000
end
function M.limitRaw(deg, tail)
  return round(deg * 1000 / (tail and 24 or 12))
end

-- tail_center_trim (0.1 % of the tail range) <-> degrees, one decimal.
function M.tailTrimDegrees(trim) return round(trim * 24 / 100) / 10 end
function M.tailTrimRaw(deg) return round(deg * 1000 / 24) end

-- The mixer rate that makes `commanded` degrees come out as `commanded`
-- degrees, when it measured `measured` at the current rate. Keeps the sign
-- (the direction), and the firmware's 200..2000 range.
function M.calibratedRate(rate, commanded, measured)
  if not (measured and measured > 0) or not (commanded and commanded > 0) then return rate end
  local sign = rate < 0 and -1 or 1
  return sign * round(M.clamp(math.abs(rate) * commanded / measured, 200, 2000))
end

---------------------------------------------------------------------------
-- Servo types (StepServoType.svelte)
---------------------------------------------------------------------------

M.BANDS = {
  wide = {mid = 1520, travel = 700, scale = 500},
  narrow = {mid = 760, travel = 250, scale = 250},
}
-- The servo presets: a centre band and a frame rate together, as the servo makers
-- list them (1520 us for cyclic and most tail servos; 760 us for the fast tail
-- servos). A servo's frame rate is set within its band's range, BAND_HZ.
M.SERVO_TYPES = {
  {key = "wide50", rate = 50, band = "wide"},
  {key = "wide165", rate = 165, band = "wide"},
  {key = "wide200", rate = 200, band = "wide"},
  {key = "wide333", rate = 333, band = "wide"},
  {key = "narrow333", rate = 333, band = "narrow"},
  {key = "narrow560", rate = 560, band = "narrow"},
}

-- The frame rates a band accepts (Hz).
M.BAND_HZ = {
  wide = {min = 50, max = 333},
  narrow = {min = 200, max = 560},
}

function M.bandOf(config)
  return (config and config.mid or 1520) > 860 and "wide" or "narrow"
end

function M.bandCentre(config)
  return M.BANDS[M.bandOf(config)].mid
end

-- The type a servo config matches, or nil (custom).
function M.servoTypeOf(config)
  if not config then return nil end
  local band = M.bandOf(config)
  for _, t in ipairs(M.SERVO_TYPES) do
    if t.rate == config.rate and t.band == band then return t.key end
  end
  return nil
end

-- Applies a type to a servo config in place. Returns true when the update
-- rate changed (which only applies after a restart).
function M.applyServoType(config, key)
  local t
  for _, v in ipairs(M.SERVO_TYPES) do
    if v.key == key then t = v end
  end
  if not t then return false end
  local rateChanged = config.rate ~= t.rate
  config.rate = t.rate
  if M.bandOf(config) ~= t.band then
    local b = M.BANDS[t.band]
    config.mid = b.mid
    config.min = -b.travel
    config.max = b.travel
    config.rneg = b.scale
    config.rpos = b.scale
  end
  return rateChanged
end

M.SERVO_FLAG_REVERSE = 1
-- Geometry correction (flags bit 1): the servo's linkage is straight; the firmware
-- reads it on every servo update, so it needs no restart.
M.SERVO_FLAG_GEOMETRY = 2

---------------------------------------------------------------------------
-- Receiver (StepReceiver.svelte)
---------------------------------------------------------------------------

-- RX map presets, by function: roll, pitch, yaw, collective, throttle,
-- AUX1..3 -> receiver channel (0-based).
M.CHANNEL_PRESETS = {
  {key = "elrs", map = {0, 1, 3, 2, 5, 4, 6, 7}},
  {key = "frsky", map = {0, 1, 3, 4, 2, 5, 6, 7}},
  {key = "futaba", map = {0, 1, 3, 5, 2, 4, 6, 7}},
  {key = "spektrum", map = {1, 2, 3, 5, 0, 4, 6, 7}},
}

-- Function order the sticks are detected in (RX map slot, 1-based):
-- collective, roll, pitch, yaw, throttle.
M.DETECT_ORDER = {4, 1, 2, 3, 5}

-- The channel that moved: its peak deviation is at least `minimum` us and
-- at least twice any other channel's. peaks[i] for channel i (1-based);
-- excluded[i] true skips a channel already taken. Returns i or nil.
function M.moved(peaks, excluded, minimum)
  local best, high, second = nil, 0, 0
  for i = 1, #peaks do
    if not (excluded and excluded[i]) then
      local v = peaks[i] or 0
      if v > high then
        second, high, best = high, v, i
      elseif v > second then
        second = v
      end
    end
  end
  if high < (minimum or 300) or high < second * 2 then return nil end
  return best
end

-- Stick center (rc_center), heli.js centreFromSamples(). Radios don't all
-- send 1500 us with the sticks centered (some ELRS setups send 1520), and
-- an offset reads as every stick held slightly off center. Measured on
-- roll, pitch and yaw, which spring back to center; collective does not.
M.CENTRE_MIN = 1400
M.CENTRE_MAX = 1600
-- A channel whose readings spread more than this (us) is still moving.
local CENTRE_STILL_US = 10
-- Roll, pitch and yaw must agree to within this (us); one further out has
-- its trim (or subtrim) off center.
local CENTRE_AGREE_US = 5
-- Center is worth changing when it is off by more than this (us).
local CENTRE_OFF_US = 3
-- Sticks resting this close (us) to rc_center are taken to be centered.
local CENTRE_NEAR_US = 60

-- From samples[1..n] of the centered sticks, each {roll, pitch, yaw} in us:
-- status, centre, axis. Values, not a table, so nothing is allocated.
--   "ok", centre
--   "noSignal"            no samples, or a channel reads 0
--   "moving"              a stick moved while sampling
--   "trim", centre, axis  axis (1 roll, 2 pitch, 3 yaw) is further than
--                         CENTRE_AGREE_US from the others
--   "range", centre       centre outside CENTRE_MIN..CENTRE_MAX
function M.centreFromSamples(samples, n)
  n = n or #samples
  if n < 1 then return "noSignal" end
  local m1, m2, m3
  for axis = 1, 3 do
    local lo, hi, sum = math.huge, -math.huge, 0
    for i = 1, n do
      local v = samples[i][axis] or 0
      if v < lo then lo = v end
      if v > hi then hi = v end
      sum = sum + v
    end
    if lo <= 0 then return "noSignal" end
    if hi - lo > CENTRE_STILL_US then return "moving" end
    if axis == 1 then m1 = sum / n elseif axis == 2 then m2 = sum / n else m3 = sum / n end
  end
  local centre = round((m1 + m2 + m3) / 3)
  -- The odd one out is the axis furthest from the middle value.
  local middle = math.max(math.min(m1, m2), math.min(math.max(m1, m2), m3))
  local worst, worstOff = 1, math.abs(m1 - middle)
  if math.abs(m2 - middle) > worstOff then worst, worstOff = 2, math.abs(m2 - middle) end
  if math.abs(m3 - middle) > worstOff then worst, worstOff = 3, math.abs(m3 - middle) end
  if worstOff > CENTRE_AGREE_US then return "trim", centre, worst end
  if centre < M.CENTRE_MIN or centre > M.CENTRE_MAX then return "range", centre end
  return "ok", centre
end

-- Whether a measured centre differs enough from rc_center to change it.
function M.centreIsOff(centre, rcCenter)
  return math.abs(centre - rcCenter) > CENTRE_OFF_US
end

-- The centre the sticks show while they rest near rc_center, when it
-- differs from rc_center, otherwise nil.
function M.suggestedCentre(samples, n, rcCenter)
  local status, centre = M.centreFromSamples(samples, n)
  if status ~= "ok" or math.abs(centre - rcCenter) > CENTRE_NEAR_US then return nil end
  return M.centreIsOff(centre, rcCenter) and centre or nil
end

-- An RX map from detected channels: detected[slot] = channel (0-based) for
-- the slots found; every other slot gets the channels left over, in order.
function M.mapFromDetected(detected, slots)
  slots = slots or 8
  local map, used = {}, {}
  for slot = 1, slots do
    local ch = detected[slot]
    if ch ~= nil then
      map[slot] = ch
      used[ch] = true
    end
  end
  local nextCh = 0
  for slot = 1, slots do
    if map[slot] == nil then
      while used[nextCh] do nextCh = nextCh + 1 end
      map[slot] = nextCh
      used[nextCh] = true
    end
  end
  return map
end

-- The preset key a map matches, or nil.
function M.presetOf(map)
  for _, p in ipairs(M.CHANNEL_PRESETS) do
    local same = true
    for i = 1, #p.map do
      if map[i] ~= p.map[i] then same = false; break end
    end
    if same then return p.key end
  end
  return nil
end

-- Throttle range: the FC's own end points when rc_min/max_throttle are 0.
function M.throttleEnds(rc)
  local zero = (rc.rc_min_throttle or 0) ~= 0 and rc.rc_min_throttle
    or round(rc.rc_center - rc.rc_deflection * 0.9)
  local full = (rc.rc_max_throttle or 0) ~= 0 and rc.rc_max_throttle
    or round(rc.rc_center + rc.rc_deflection * 0.9)
  return zero, full
end

-- Measured low/high (us) -> rc_min_throttle, rc_max_throttle, or nil when
-- the travel is under 300 us.
-- The range the wizard writes is the measured travel, 20 us in from each end. The FC arms only
-- while the throttle reads below rc_min minus a 5 us deadband.
M.RANGE_MARGIN_US = 20
M.ARM_DEADBAND_US = 5

function M.throttleFromMeasured(low, high)
  if not low or not high or high - low < 300 then return nil end
  return low + M.RANGE_MARGIN_US, high - M.RANGE_MARGIN_US
end

-- The most the FC's throttle reading may differ from the radio's at the stick's low end and
-- still arm: the arm margin less one. A larger gap blocks the throttle range.
M.THROTTLE_TOLERANCE_US = M.RANGE_MARGIN_US - M.ARM_DEADBAND_US - 1

function M.throttleOffsetOk(fc, now)
  return math.abs(fc - now) <= M.THROTTLE_TOLERANCE_US
end

package.loaded["rfsuite.lib.setup_wizard_heli"] = M
return M
