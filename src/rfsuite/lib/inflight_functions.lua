-- In-flight tuning: the flight controller's adjustment functions, and the channel geometry that
-- reaches them (#2939, part of #2356).
--
-- Rotorflight drives its stepped adjustments from two RC channels: one enables a slot (the bank
-- channel) and one carries the step (the value channel). fc/rc_adjustments.c accepts a step only
-- after the value channel has stood still inside one window for TRIGGER_DELAY, so every control
-- on the tuning screen is a PULSE to a fixed magnitude and never a movement.
--
-- Nothing in this file talks to the radio or the flight controller. It is a table and
-- arithmetic, so the tuning surface, the settings page and the desktop harness
-- (bin/inflight_functions/verify_inflight_functions.lua) all read the same thing.
--
-- Ported from the EdgeTX suite's widgets/dashboard/inflight/functions.lua. One difference: the
-- radio side is an Ethos Var instead of an EdgeTX global variable. Both put 5.12 us per percent
-- on the channel (measured on the Ethos 26.2.2 simulator, #2938), so the arithmetic is the same;
-- only the names say "value" where EdgeTX says "gvar".
--
-- Not loaded at boot. Only the in-flight tuning code requires it.

if package.loaded["rfsuite.lib.inflight_functions"] then
  return package.loaded["rfsuite.lib.inflight_functions"]
end

local M = {}

-- Every adjustment function the firmware exposes, with the value range the Configurator's
-- adjustments page uses. Where the firmware's own table (fc/rc_adjustments.c, ADJ_ENTRY) allows
-- a wider range, fwMin/fwMax carry it: a value read from the board is only refused outside the
-- firmware's range, while min/max stay the bounds a standard slot is written with.
--
-- `cmd` is the MSP command that answers the current value. It also decides which profile the
-- parameter belongs to (M.scopeOf).
--
-- Ids 30 and 31 are absent on purpose: YAW_COLLECTIVE_DYN and YAW_COLLECTIVE_DECAY have no
-- ADJ_ENTRY in 4.6 firmware, so a slot naming them never fires.
M.FUNCTIONS = {
  {id = 1, name = "@i18n(widgets.inflight.fn_rate_profile)@", min = 1, max = 6, cmd = 101},
  {id = 2, name = "@i18n(widgets.inflight.fn_pid_profile)@", min = 1, max = 6, cmd = 101},
  {id = 3, name = "@i18n(widgets.inflight.fn_led_profile)@", min = 1, max = 4, cmd = 150},
  {id = 4, name = "@i18n(widgets.inflight.fn_osd_profile)@", min = 1, max = 3, cmd = 84},
  {id = 5, name = "@i18n(widgets.inflight.fn_pitch_rate)@", min = 0, max = 255, cmd = 111},
  {id = 6, name = "@i18n(widgets.inflight.fn_roll_rate)@", min = 0, max = 255, cmd = 111},
  {id = 7, name = "@i18n(widgets.inflight.fn_yaw_rate)@", min = 0, max = 255, cmd = 111},
  {id = 8, name = "@i18n(widgets.inflight.fn_pitch_rc_rate)@", min = 0, max = 255, cmd = 111},
  {id = 9, name = "@i18n(widgets.inflight.fn_roll_rc_rate)@", min = 0, max = 255, cmd = 111},
  {id = 10, name = "@i18n(widgets.inflight.fn_yaw_rc_rate)@", min = 0, max = 255, cmd = 111},
  {id = 11, name = "@i18n(widgets.inflight.fn_pitch_rc_expo)@", min = 0, max = 100, cmd = 111},
  {id = 12, name = "@i18n(widgets.inflight.fn_roll_rc_expo)@", min = 0, max = 100, cmd = 111},
  {id = 13, name = "@i18n(widgets.inflight.fn_yaw_rc_expo)@", min = 0, max = 100, cmd = 111},
  {id = 14, name = "@i18n(widgets.inflight.fn_pitch_p)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 15, name = "@i18n(widgets.inflight.fn_pitch_i)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 16, name = "@i18n(widgets.inflight.fn_pitch_d)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 17, name = "@i18n(widgets.inflight.fn_pitch_f)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 18, name = "@i18n(widgets.inflight.fn_roll_p)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 19, name = "@i18n(widgets.inflight.fn_roll_i)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 20, name = "@i18n(widgets.inflight.fn_roll_d)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 21, name = "@i18n(widgets.inflight.fn_roll_f)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 22, name = "@i18n(widgets.inflight.fn_yaw_p)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 23, name = "@i18n(widgets.inflight.fn_yaw_i)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 24, name = "@i18n(widgets.inflight.fn_yaw_d)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 25, name = "@i18n(widgets.inflight.fn_yaw_f)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 26, name = "@i18n(widgets.inflight.fn_yaw_cw_stop_gain)@", min = 25, max = 250, cmd = 94},
  {id = 27, name = "@i18n(widgets.inflight.fn_yaw_ccw_stop_gain)@", min = 25, max = 250, cmd = 94},
  {id = 28, name = "@i18n(widgets.inflight.fn_yaw_cyclic_ff)@", min = 0, max = 250, cmd = 94},
  {id = 29, name = "@i18n(widgets.inflight.fn_yaw_collective_ff)@", min = 0, max = 250, cmd = 94},
  {id = 32, name = "@i18n(widgets.inflight.fn_pitch_collective_ff)@", min = 0, max = 250, cmd = 94},
  {id = 33, name = "@i18n(widgets.inflight.fn_pitch_gyro_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 34, name = "@i18n(widgets.inflight.fn_roll_gyro_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 35, name = "@i18n(widgets.inflight.fn_yaw_gyro_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 36, name = "@i18n(widgets.inflight.fn_pitch_dterm_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 37, name = "@i18n(widgets.inflight.fn_roll_dterm_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 38, name = "@i18n(widgets.inflight.fn_yaw_dterm_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 39, name = "@i18n(widgets.inflight.fn_rescue_climb_collective)@", min = 0, max = 1000, cmd = 146},
  {id = 40, name = "@i18n(widgets.inflight.fn_rescue_hover_collective)@", min = 0, max = 1000, cmd = 146},
  {id = 41, name = "@i18n(widgets.inflight.fn_rescue_hover_altitude)@", min = 0, max = 2500, cmd = 146},
  {id = 42, name = "@i18n(widgets.inflight.fn_rescue_alt_p)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 146},
  {id = 43, name = "@i18n(widgets.inflight.fn_rescue_alt_i)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 146},
  {id = 44, name = "@i18n(widgets.inflight.fn_rescue_alt_d)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 146},
  {id = 45, name = "@i18n(widgets.inflight.fn_angle_level_gain)@", min = 0, max = 200, cmd = 94},
  {id = 46, name = "@i18n(widgets.inflight.fn_horizon_level_gain)@", min = 0, max = 200, cmd = 94},
  {id = 47, name = "@i18n(widgets.inflight.fn_acro_trainer_gain)@", min = 25, max = 255, cmd = 94},
  {id = 48, name = "@i18n(widgets.inflight.fn_governor_gain)@", min = 0, max = 250, cmd = 148},
  {id = 49, name = "@i18n(widgets.inflight.fn_governor_p)@", min = 0, max = 250, cmd = 148},
  {id = 50, name = "@i18n(widgets.inflight.fn_governor_i)@", min = 0, max = 250, cmd = 148},
  {id = 51, name = "@i18n(widgets.inflight.fn_governor_d)@", min = 0, max = 250, cmd = 148},
  {id = 52, name = "@i18n(widgets.inflight.fn_governor_f)@", min = 0, max = 250, cmd = 148},
  {id = 53, name = "@i18n(widgets.inflight.fn_governor_tta)@", min = 0, max = 250, cmd = 148},
  {id = 54, name = "@i18n(widgets.inflight.fn_governor_cyclic_ff)@", min = 0, max = 250, cmd = 148},
  {id = 55, name = "@i18n(widgets.inflight.fn_governor_collective_ff)@", min = 0, max = 250, cmd = 148},
  {id = 56, name = "@i18n(widgets.inflight.fn_pitch_b)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 57, name = "@i18n(widgets.inflight.fn_roll_b)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 58, name = "@i18n(widgets.inflight.fn_yaw_b)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 59, name = "@i18n(widgets.inflight.fn_pitch_o)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 60, name = "@i18n(widgets.inflight.fn_roll_o)@", min = 0, max = 250, fwMin = 0, fwMax = 1000, cmd = 112},
  {id = 61, name = "@i18n(widgets.inflight.fn_cross_coupling_gain)@", min = 0, max = 250, cmd = 94},
  {id = 62, name = "@i18n(widgets.inflight.fn_cross_coupling_ratio)@", min = 0, max = 200, cmd = 94},
  {id = 63, name = "@i18n(widgets.inflight.fn_cross_coupling_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 64, name = "@i18n(widgets.inflight.fn_acc_trim_pitch)@", min = -300, max = 300, cmd = 240},
  {id = 65, name = "@i18n(widgets.inflight.fn_acc_trim_roll)@", min = -300, max = 300, cmd = 240},
  {id = 66, name = "@i18n(widgets.inflight.fn_yaw_inertia_precomp_gain)@", min = 0, max = 250, cmd = 94},
  {id = 67, name = "@i18n(widgets.inflight.fn_yaw_inertia_precomp_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 68, name = "@i18n(widgets.inflight.fn_pitch_setpoint_boost_gain)@", min = 0, max = 255, cmd = 111},
  {id = 69, name = "@i18n(widgets.inflight.fn_roll_setpoint_boost_gain)@", min = 0, max = 255, cmd = 111},
  {id = 70, name = "@i18n(widgets.inflight.fn_yaw_setpoint_boost_gain)@", min = 0, max = 255, cmd = 111},
  {id = 71, name = "@i18n(widgets.inflight.fn_col_setpoint_boost_gain)@", min = 0, max = 255, cmd = 111},
  {id = 72, name = "@i18n(widgets.inflight.fn_yaw_dyn_ceiling_gain)@", min = 0, max = 250, cmd = 111},
  {id = 73, name = "@i18n(widgets.inflight.fn_yaw_dyn_deadband_gain)@", min = 0, max = 250, cmd = 111},
  {id = 74, name = "@i18n(widgets.inflight.fn_yaw_dyn_deadband_filter)@", min = 0, max = 250, cmd = 111},
  {id = 75, name = "@i18n(widgets.inflight.fn_yaw_precomp_cutoff)@", min = 0, max = 250, cmd = 94},
  {id = 76, name = "@i18n(widgets.inflight.fn_gov_idle_throttle)@", min = 0, max = 250, cmd = 142},
  {id = 77, name = "@i18n(widgets.inflight.fn_gov_auto_throttle)@", min = 0, max = 250, cmd = 142},
  {id = 78, name = "@i18n(widgets.inflight.fn_gov_max_throttle)@", min = 0, max = 100, cmd = 148},
  {id = 79, name = "@i18n(widgets.inflight.fn_gov_min_throttle)@", min = 0, max = 100, cmd = 148},
  {id = 80, name = "@i18n(widgets.inflight.fn_gov_headspeed)@", min = 0, max = 10000, fwMin = 0, fwMax = 50000, cmd = 148},
  {id = 81, name = "@i18n(widgets.inflight.fn_gov_yaw_ff)@", min = 0, max = 250, cmd = 148},
  {id = 82, name = "@i18n(widgets.inflight.fn_battery_profile)@", min = 1, max = 6, cmd = 175},
  {id = 83, name = "@i18n(widgets.inflight.fn_cyclic_master_gain)@", min = 25, max = 200, cmd = 94},
  {id = 84, name = "@i18n(widgets.inflight.fn_yaw_master_gain)@", min = 25, max = 200, cmd = 94},
}

local byId = {}
for i = 1, #M.FUNCTIONS do
  byId[M.FUNCTIONS[i].id] = M.FUNCTIONS[i]
end

M.BANK_COUNT = 6
M.ROW_COUNT = 6

--- The function with this id, or nil when the firmware has none.
function M.byId(id)
  return byId[tonumber(id) or -1]
end

--- What a parameter is called on screen. An id with no entry is named by its number rather than
-- left blank: an unnamed row the pilot is about to step is worse than an ugly one.
function M.nameOf(id)
  local fn = byId[tonumber(id) or -1]
  if fn then return fn.name end
  return "@i18n(widgets.inflight.fn_unknown)@ " .. tostring(math.floor(tonumber(id) or 0))
end

--- Whether a value read from the board lies inside the firmware's range for its function. A
-- value outside it means a wrong read, not a tuned value. Unknown functions are not judged.
function M.inFirmwareRange(id, value)
  local fn = byId[tonumber(id) or -1]
  value = tonumber(value)
  if fn == nil or value == nil then return true end
  return value >= (fn.fwMin or fn.min) and value <= (fn.fwMax or fn.max)
end

--- Whether a step on a slot would land as one step. The firmware constrains every stepped result
-- into the slot's adjMin..adjMax (fc/rc_adjustments.c), so a value standing outside them jumps to
-- the bound on the first press. Unknown value or unknown bounds: no verdict, no refusal.
function M.outOfSlotBounds(record, value)
  value = tonumber(value)
  if type(record) ~= "table" or value == nil then return false end
  local low, high = tonumber(record.adjMin), tonumber(record.adjMax)
  if low == nil or high == nil then return false end
  return value < low or value > high
end

-- Which profile a parameter lives in. The adjustment functions act on the ACTIVE profile: PID,
-- rescue and governor-profile terms follow the PID profile, the rates follow the rate profile,
-- and a few settings follow neither. The MSP command each value is read with says exactly that:
-- 112 pid_tuning, 94 pid_profile, 146 rescue_profile and 148 governor_profile follow the PID
-- profile, 111 rc_tuning follows the rate profile, and 142 governor_config, 240 acc_trim,
-- 175 battery_profile and 101 status follow neither.
M.SCOPE_PID = "pid"
M.SCOPE_RATE = "rate"
local SCOPE_BY_COMMAND = {
  [112] = M.SCOPE_PID, [94] = M.SCOPE_PID, [146] = M.SCOPE_PID, [148] = M.SCOPE_PID,
  [111] = M.SCOPE_RATE,
}

--- Which profile the parameter `id` belongs to, or nil when it belongs to neither.
function M.scopeOf(id)
  local fn = byId[tonumber(id) or -1]
  if fn == nil then return nil end
  return SCOPE_BY_COMMAND[fn.cmd]
end

-- The groups of the tuning list, in the order they are shown. The mapping below is data,
-- independent of the slot layout and of translated names.
M.GROUPS = {
  {id = "cyclic", name = "@i18n(widgets.inflight.group_cyclic)@"},
  {id = "roll", name = "@i18n(widgets.inflight.group_roll)@"},
  {id = "pitch", name = "@i18n(widgets.inflight.group_pitch)@"},
  {id = "yaw", name = "@i18n(widgets.inflight.group_yaw)@"},
  {id = "governor", name = "@i18n(widgets.inflight.group_governor)@"},
  {id = "rates", name = "@i18n(widgets.inflight.group_rates)@"},
  {id = "filter", name = "@i18n(widgets.inflight.group_filter)@"},
  {id = "cross", name = "@i18n(widgets.inflight.group_cross)@"},
  {id = "rescue", name = "@i18n(widgets.inflight.group_rescue)@"},
  {id = "acc", name = "@i18n(widgets.inflight.group_acc)@"},
  {id = "other", name = "@i18n(widgets.inflight.group_other)@"},
}
M.GROUP_BY_ID = {
  [5] = 6, [6] = 6, [7] = 6, [8] = 6, [9] = 6, [10] = 6, [11] = 6, [12] = 6, [13] = 6,
  [14] = 3, [15] = 3, [16] = 3, [17] = 3, [18] = 2, [19] = 2, [20] = 2, [21] = 2,
  [22] = 4, [23] = 4, [24] = 4, [25] = 4, [26] = 4, [27] = 4, [28] = 4, [29] = 4,
  [32] = 3, [33] = 7, [34] = 7, [35] = 7, [36] = 7, [37] = 7, [38] = 7,
  [39] = 9, [40] = 9, [41] = 9, [42] = 9, [43] = 9, [44] = 9, [45] = 9, [46] = 9, [47] = 9,
  [48] = 5, [49] = 5, [50] = 5, [51] = 5, [52] = 5, [53] = 5, [54] = 5, [55] = 5,
  [56] = 3, [57] = 2, [58] = 4, [59] = 3, [60] = 2, [61] = 8, [62] = 8, [63] = 8,
  [64] = 10, [65] = 10, [66] = 4, [67] = 4, [68] = 6, [69] = 6, [70] = 6, [71] = 6,
  [72] = 6, [73] = 6, [74] = 6, [75] = 4, [76] = 5, [77] = 5, [78] = 5, [79] = 5,
  [80] = 5, [81] = 5, [83] = 1, [84] = 4,
}
-- Profile selectors (rate, PID, LED, OSD, battery) are never offered for tuning.
M.SELECTORS = {[1] = true, [2] = true, [3] = true, [4] = true, [82] = true}
-- Within an axis, P, I, D, F, B, O come first; the governor's P, I, D, F likewise.
local termOrder = {
  [14] = 1, [15] = 2, [16] = 3, [17] = 4, [56] = 5, [59] = 6,
  [18] = 1, [19] = 2, [20] = 3, [21] = 4, [57] = 5, [60] = 6,
  [22] = 1, [23] = 2, [24] = 3, [25] = 4, [58] = 5,
  [49] = 1, [50] = 2, [51] = 3, [52] = 4,
}
local functionOrder = {}
for index = 1, #M.FUNCTIONS do functionOrder[M.FUNCTIONS[index].id] = index end

--- The group index of a function; unknown functions go to Other.
function M.groupOf(id)
  return M.GROUP_BY_ID[id] or #M.GROUPS
end

--- The sort key inside a group: the axis terms first, then the function table's order, then
-- unknown ids by number.
function M.parameterOrder(id)
  return termOrder[id] or (10 + (functionOrder[id] or (1000 + id)))
end

--- A stored flight list as a set of function ids. An empty string means all parameters. The list
-- holds function ids, never addresses, so a slot can move on the board without changing it.
function M.flightList(stored)
  local wanted = {}
  for token in string.gmatch(stored or "", "[^,%s]+") do
    local id = tonumber(token)
    if id ~= nil and id > 0 and id == math.floor(id) then wanted[id] = true end
  end
  return wanted
end

--- The name shown under its group's title. The Configurator's names begin with the axis or the
-- subsystem ("Governor P-gain"), which the title above the list already says, so a name that
-- starts with its group's title is shown without it. Speech keeps the whole name.
function M.shortName(id)
  local name = M.nameOf(id)
  local group = M.GROUPS[M.groupOf(id)]
  local title = group and group.name
  if type(title) == "string" and #name > #title + 1 and string.sub(name, 1, #title + 1) == title .. " " then
    return string.sub(name, #title + 2)
  end
  return name
end

-- ---------------------------------------------------------------------------
-- Channel geometry
-- ---------------------------------------------------------------------------

-- An Ethos Var at full weight puts 1500 + 5.12 x value microseconds on the channel (0 -> 1500,
-- 50 -> 1756, -29 -> 1352, 100 -> 2012 us, measured on the 26.2.2 simulator, #2938).
local US_PER_VALUE_UNIT = 5.12
local CENTRE_US = 1500
-- At 100 % the channel reaches 1500 +/- 512 us; a value past +/-100 moves nothing further.
local VALUE_TRAVEL_LIMIT = 100

M.CENTRE_US = CENTRE_US

local function roundToInt(value)
  return math.floor(value + 0.5)
end

-- The six enable windows of the documented radio setup, in slot order, on the bank channel.
M.REFERENCE_BANDS = {
  {min = 900, max = 1100},
  {min = 1100, max = 1300},
  {min = 1300, max = 1400},
  {min = 1550, max = 1700},
  {min = 1750, max = 1900},
  {min = 1950, max = 2100},
}

-- The six INCREMENT windows on the value channel, row 1 at the top of the travel. A row's
-- decrement window is this window mirrored about 1500.
M.REFERENCE_ROW_WINDOWS = {
  {min = 1925, max = 1975},
  {min = 1850, max = 1900},
  {min = 1775, max = 1825},
  {min = 1700, max = 1750},
  {min = 1625, max = 1675},
  {min = 1550, max = 1600},
}

--- Which band a microsecond reading falls in, or nil when it sits between two windows.
function M.usToBand(us, bands)
  us = tonumber(us)
  if us == nil or type(bands) ~= "table" then return nil end
  for i = 1, #bands do
    local band = bands[i]
    if type(band) == "table" and us >= band.min and us <= band.max then return i end
  end
  return nil
end

--- The Var value that parks the bank channel in the middle of one band. The middle rather than an
-- edge, so switch, mixer and receiver tolerance all fit inside the window.
function M.bandMidValue(band)
  if type(band) ~= "table" then return nil end
  local mid = (tonumber(band.min) or 0) + (tonumber(band.max) or 0)
  local value = roundToInt(((mid / 2) - CENTRE_US) / US_PER_VALUE_UNIT)
  if value > VALUE_TRAVEL_LIMIT then value = VALUE_TRAVEL_LIMIT end
  if value < -VALUE_TRAVEL_LIMIT then value = -VALUE_TRAVEL_LIMIT end
  return value
end

--- The value-channel magnitude that lands inside row `row`'s increment or decrement window.
-- With `rowValues` (bank -> row -> {up, down}, from the board's own slots) that map decides, and a
-- missing entry is not a request to fall back to the standard ladder. Without it, the documented
-- ladder: rows 15 percent apart, row 1 the outermost (90, 75, 60, 45, 30, 15).
function M.rowCode(row, up, rowValues, bank)
  if rowValues ~= nil then
    local rows = rowValues[bank]
    local values = rows and rows[row]
    if values == nil then return nil end
    if up then return values.up end
    return values.down
  end
  row = tonumber(row)
  if row == nil or row < 1 or row > M.ROW_COUNT then return nil end
  local magnitude = (M.ROW_COUNT + 1 - row) * 15
  if up then return magnitude end
  return -magnitude
end

-- The widest window the flight controller reads at all: range steps of -125..125, five
-- microseconds each (fc/rc_modes.h, isRangeUsable).
local FIRMWARE_WINDOW_MIN_US = 875
local FIRMWARE_WINDOW_MAX_US = 2125

--- A window's microsecond bounds as the flight controller reads them, or nil for a window it never
-- reads: malformed, empty, reversed, or reaching past the range above.
function M.windowBounds(window)
  if type(window) ~= "table" then return nil end
  local low, high = tonumber(window.start), tonumber(window["end"])
  if low == nil or high == nil or low >= high then return nil end
  if low < FIRMWARE_WINDOW_MIN_US or high > FIRMWARE_WINDOW_MAX_US then return nil end
  return low, high
end

--- The channel value, in microseconds, that a Var value puts on the wire.
function M.valueToUs(value)
  return CENTRE_US + value * US_PER_VALUE_UNIT
end

--- A step value inside the board's window, or nil if the mixer cannot reach it. Increment and
-- decrement windows are independent; a decrement need not mirror the increment about centre.
-- Clamping never turns an unreachable window into another row.
function M.windowCode(window)
  local low, high = M.windowBounds(window)
  if low == nil then return nil end
  local value = M.bandMidValue({min = low, max = high})
  local us = M.valueToUs(value)
  if value == 0 or us < low or us >= high then return nil end
  return value
end

--- A raw channel reading (-1024..1024 around centre, as Ethos channel sources answer it) in
-- microseconds. The factor is a half: full travel is 1024 raw and 2012 us on the wire.
function M.channelRawToUs(raw)
  raw = tonumber(raw)
  if raw == nil then return nil end
  if raw >= -1200 and raw <= 1200 then
    return roundToInt(CENTRE_US + (raw * 0.5))
  end
  return nil
end

-- The bank values of the documented setup, computed from the windows above.
M.REFERENCE_BAND_VALUES = {}
for i = 1, #M.REFERENCE_BANDS do
  M.REFERENCE_BAND_VALUES[i] = M.bandMidValue(M.REFERENCE_BANDS[i])
end

-- ---------------------------------------------------------------------------
-- The receiver map, and which wire channel an adjustment slot's field names
-- ---------------------------------------------------------------------------

-- AUX1..AUX13 as fields 0..12 (MAX_SUPPORTED_RC_CHANNEL_COUNT 18 less CONTROL_CHANNEL_COUNT 5).
local AUX_FIELD_COUNT = 13
-- The first AUX member: four sticks and the throttle ahead of it, 0-based (rx/rx.h).
local AUX_MEMBER_BASE = 5
-- The receiver map is 8 bytes (RX_MAPPABLE_CHANNEL_COUNT), five of them the sticks, so it names
-- AUX1, AUX2 and AUX3 and stops.
local MAPPED_AUX_COUNT = 3

M.AUX_FIELD_COUNT = AUX_FIELD_COUNT
M.AUX_MEMBER_BASE = AUX_MEMBER_BASE
M.MAPPED_AUX_COUNT = MAPPED_AUX_COUNT

--- The wire channel (1-based, "CH11" is 11) an AUX field of a slot record names.
--
-- The firmware reads a field as rcInput[field + CONTROL_CHANNEL_COUNT] (fc/rc_adjustments.c).
-- readRxChannels (rx/rx.c) takes positions 0..7 through the receiver map and every position
-- above that from the wire channel of the same number. So fields 0..2 go through the map's
-- aux1..aux3, and fields 3 and up are the identity. `map` is {aux1 =, aux2 =, aux3 =}, 0-based
-- wire members, or nil for the default order.
function M.auxToWireChannel(auxField, map)
  local index = math.floor(tonumber(auxField) or 0)
  if index < 0 or index >= AUX_FIELD_COUNT then return nil end
  local member = nil
  if type(map) == "table" and index < MAPPED_AUX_COUNT then
    if index == 0 then member = tonumber(map.aux1) end
    if index == 1 then member = tonumber(map.aux2) end
    if index == 2 then member = tonumber(map.aux3) end
  end
  if member == nil then member = AUX_MEMBER_BASE + index end
  return member + 1
end

--- The inverse: which field a slot record has to carry to watch wire channel `wire`, or nil when
-- no field reaches it. The mapped positions are tried first, the order the firmware resolves
-- them in.
function M.wireToAuxField(wire, map)
  local wire0 = math.floor(tonumber(wire) or 0) - 1
  if wire0 < 0 then return nil end
  if type(map) == "table" then
    if tonumber(map.aux1) == wire0 then return 0 end
    if tonumber(map.aux2) == wire0 then return 1 end
    if tonumber(map.aux3) == wire0 then return 2 end
  end
  local field = wire0 - AUX_MEMBER_BASE
  if field < MAPPED_AUX_COUNT then return nil end
  if field > (AUX_FIELD_COUNT - 1) then return nil end
  return field
end

-- ---------------------------------------------------------------------------
-- The tuning list: groups of the cells a derived set can step
-- ---------------------------------------------------------------------------

--- A group derivation prepared to run one bank per call, so a caller with an instruction budget
-- can spread it over passes. `set` is bank -> row -> function id, `rowValues` bank -> row ->
-- {up, down}, `bankValues` bank -> value (nil for a refused bank), `stored` the flight list.
function M.newGroupWork(set, rowValues, bankValues, stored)
  return {
    set = set, rowValues = rowValues, bankValues = bankValues,
    wanted = M.flightList(stored), restricted = stored ~= nil and string.find(stored, "%S") ~= nil,
    indexed = {}, cells = {}, present = {}, bank = 0,
  }
end

--- One step of a group derivation: a bank, or, after the last bank, the sort. Answers
-- done, groups, cells, missing. A cell with neither safe direction is absent; a cell with one
-- keeps its entry and marks the other direction unavailable. Selectors are never listed.
function M.groupStep(work)
  if work.bank < M.BANK_COUNT then
    work.bank = work.bank + 1
    local bank, set, rowValues, bankValues = work.bank, work.set, work.rowValues, work.bankValues
    local rows = set and set[bank]
    if rows ~= nil and bankValues and bankValues[bank] ~= nil then
      local indexed, cells, present, wanted = work.indexed, work.cells, work.present, work.wanted
      for row = 1, M.ROW_COUNT do
        local id = rows[row]
        local up = M.rowCode(row, true, rowValues, bank)
        local down = M.rowCode(row, false, rowValues, bank)
        if id ~= nil and not M.SELECTORS[id] and (up ~= nil or down ~= nil) then
          present[id] = true
          if not work.restricted or wanted[id] then
            local index = M.groupOf(id)
            local group = indexed[index]
            if group == nil then
              group = {index = index, id = M.GROUPS[index].id, name = M.GROUPS[index].name, entries = {}, scopes = {}}
              indexed[index] = group
            end
            local scope = M.scopeOf(id)
            group.scopes[scope or "global"] = true
            local entry = {id = id, name = M.shortName(id), bank = bank, row = row, scope = scope,
              order = M.parameterOrder(id), up = up ~= nil, down = down ~= nil}
            group.entries[#group.entries + 1] = entry
            cells[bank] = cells[bank] or {}
            cells[bank][row] = entry
          end
        end
      end
    end
    return false
  end
  local groups, indexed = {}, work.indexed
  for index = 1, #M.GROUPS do
    local group = indexed[index]
    if group ~= nil then
      table.sort(group.entries, function(a, b)
        if a.order ~= b.order then return a.order < b.order end
        if a.bank ~= b.bank then return a.bank < b.bank end
        return a.row < b.row
      end)
      groups[#groups + 1] = group
      for i = 1, #group.entries do
        group.entries[i].group, group.entries[i].index = #groups, i
      end
    end
  end
  local missing = {}
  for id in pairs(work.wanted) do if not work.present[id] then missing[#missing + 1] = id end end
  table.sort(missing)
  return true, groups, work.cells, missing
end

--- The whole group derivation at once.
function M.deriveGroups(set, rowValues, bankValues, stored)
  local work = M.newGroupWork(set, rowValues, bankValues, stored)
  while true do
    local done, groups, cells, missing = M.groupStep(work)
    if done then return groups, cells, missing end
  end
end

--- The groups a flight list keeps, from the unfiltered groups of the board. An empty list keeps
-- everything; a list copies only the entries it keeps, so their group and index fields describe
-- the filtered view. `missing` names listed ids the board does not carry.
function M.filterGroups(all, stored)
  local wanted = M.flightList(stored)
  if next(wanted) == nil then
    local cells = {}
    for _, group in ipairs(all) do
      for _, entry in ipairs(group.entries) do
        cells[entry.bank] = cells[entry.bank] or {}
        cells[entry.bank][entry.row] = entry
      end
    end
    return all, cells, {}
  end
  local groups, cells, present = {}, {}, {}
  for _, group in ipairs(all) do
    local kept
    for _, entry in ipairs(group.entries) do
      present[entry.id] = true
      if wanted[entry.id] then
        if kept == nil then
          kept = {index = group.index, id = group.id, name = group.name, entries = {}, scopes = group.scopes}
          groups[#groups + 1] = kept
        end
        local copy = {id = entry.id, name = entry.name, bank = entry.bank, row = entry.row, scope = entry.scope,
          order = entry.order, up = entry.up, down = entry.down, group = #groups, index = #kept.entries + 1}
        kept.entries[#kept.entries + 1] = copy
        cells[copy.bank] = cells[copy.bank] or {}
        cells[copy.bank][copy.row] = copy
      end
    end
  end
  local missing = {}
  for id in pairs(wanted) do if not present[id] then missing[#missing + 1] = id end end
  table.sort(missing)
  return groups, cells, missing
end

package.loaded["rfsuite.lib.inflight_functions"] = M
return M
