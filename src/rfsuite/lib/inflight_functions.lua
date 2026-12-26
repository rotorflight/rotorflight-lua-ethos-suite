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
-- (bin/inflight/verify_inflight.lua) all read the same thing.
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

-- Every adjustment function the firmware exposes, by id (1..84). The data is kept as a few flat
-- arrays and strings rather than one table per function: 82 small tables were the largest part of
-- this module's heap (57 kB of 71 kB on a desktop Lua 5.4), and the tuning code needs a function's
-- fields one at a time. M.byId() builds the full record on demand.
--
-- Ids 30 and 31 are absent on purpose (false below): YAW_COLLECTIVE_DYN and YAW_COLLECTIVE_DECAY
-- have no ADJ_ENTRY in 4.6 firmware, so a slot naming them never fires.
M.MAX_ID = 84

-- The names, as the Configurator's adjustments page shows them.
local NAMES = {
  "@i18n(widgets.inflight.fn_rate_profile)@", -- 1
  "@i18n(widgets.inflight.fn_pid_profile)@", -- 2
  "@i18n(widgets.inflight.fn_led_profile)@", -- 3
  "@i18n(widgets.inflight.fn_osd_profile)@", -- 4
  "@i18n(widgets.inflight.fn_pitch_rate)@", -- 5
  "@i18n(widgets.inflight.fn_roll_rate)@", -- 6
  "@i18n(widgets.inflight.fn_yaw_rate)@", -- 7
  "@i18n(widgets.inflight.fn_pitch_rc_rate)@", -- 8
  "@i18n(widgets.inflight.fn_roll_rc_rate)@", -- 9
  "@i18n(widgets.inflight.fn_yaw_rc_rate)@", -- 10
  "@i18n(widgets.inflight.fn_pitch_rc_expo)@", -- 11
  "@i18n(widgets.inflight.fn_roll_rc_expo)@", -- 12
  "@i18n(widgets.inflight.fn_yaw_rc_expo)@", -- 13
  "@i18n(widgets.inflight.fn_pitch_p)@", -- 14
  "@i18n(widgets.inflight.fn_pitch_i)@", -- 15
  "@i18n(widgets.inflight.fn_pitch_d)@", -- 16
  "@i18n(widgets.inflight.fn_pitch_f)@", -- 17
  "@i18n(widgets.inflight.fn_roll_p)@", -- 18
  "@i18n(widgets.inflight.fn_roll_i)@", -- 19
  "@i18n(widgets.inflight.fn_roll_d)@", -- 20
  "@i18n(widgets.inflight.fn_roll_f)@", -- 21
  "@i18n(widgets.inflight.fn_yaw_p)@", -- 22
  "@i18n(widgets.inflight.fn_yaw_i)@", -- 23
  "@i18n(widgets.inflight.fn_yaw_d)@", -- 24
  "@i18n(widgets.inflight.fn_yaw_f)@", -- 25
  "@i18n(widgets.inflight.fn_yaw_cw_stop_gain)@", -- 26
  "@i18n(widgets.inflight.fn_yaw_ccw_stop_gain)@", -- 27
  "@i18n(widgets.inflight.fn_yaw_cyclic_ff)@", -- 28
  "@i18n(widgets.inflight.fn_yaw_collective_ff)@", -- 29
  false, -- 30 (no ADJ_ENTRY in 4.6 firmware)
  false, -- 31 (no ADJ_ENTRY in 4.6 firmware)
  "@i18n(widgets.inflight.fn_pitch_collective_ff)@", -- 32
  "@i18n(widgets.inflight.fn_pitch_gyro_cutoff)@", -- 33
  "@i18n(widgets.inflight.fn_roll_gyro_cutoff)@", -- 34
  "@i18n(widgets.inflight.fn_yaw_gyro_cutoff)@", -- 35
  "@i18n(widgets.inflight.fn_pitch_dterm_cutoff)@", -- 36
  "@i18n(widgets.inflight.fn_roll_dterm_cutoff)@", -- 37
  "@i18n(widgets.inflight.fn_yaw_dterm_cutoff)@", -- 38
  "@i18n(widgets.inflight.fn_rescue_climb_collective)@", -- 39
  "@i18n(widgets.inflight.fn_rescue_hover_collective)@", -- 40
  "@i18n(widgets.inflight.fn_rescue_hover_altitude)@", -- 41
  "@i18n(widgets.inflight.fn_rescue_alt_p)@", -- 42
  "@i18n(widgets.inflight.fn_rescue_alt_i)@", -- 43
  "@i18n(widgets.inflight.fn_rescue_alt_d)@", -- 44
  "@i18n(widgets.inflight.fn_angle_level_gain)@", -- 45
  "@i18n(widgets.inflight.fn_horizon_level_gain)@", -- 46
  "@i18n(widgets.inflight.fn_acro_trainer_gain)@", -- 47
  "@i18n(widgets.inflight.fn_governor_gain)@", -- 48
  "@i18n(widgets.inflight.fn_governor_p)@", -- 49
  "@i18n(widgets.inflight.fn_governor_i)@", -- 50
  "@i18n(widgets.inflight.fn_governor_d)@", -- 51
  "@i18n(widgets.inflight.fn_governor_f)@", -- 52
  "@i18n(widgets.inflight.fn_governor_tta)@", -- 53
  "@i18n(widgets.inflight.fn_governor_cyclic_ff)@", -- 54
  "@i18n(widgets.inflight.fn_governor_collective_ff)@", -- 55
  "@i18n(widgets.inflight.fn_pitch_b)@", -- 56
  "@i18n(widgets.inflight.fn_roll_b)@", -- 57
  "@i18n(widgets.inflight.fn_yaw_b)@", -- 58
  "@i18n(widgets.inflight.fn_pitch_o)@", -- 59
  "@i18n(widgets.inflight.fn_roll_o)@", -- 60
  "@i18n(widgets.inflight.fn_cross_coupling_gain)@", -- 61
  "@i18n(widgets.inflight.fn_cross_coupling_ratio)@", -- 62
  "@i18n(widgets.inflight.fn_cross_coupling_cutoff)@", -- 63
  "@i18n(widgets.inflight.fn_acc_trim_pitch)@", -- 64
  "@i18n(widgets.inflight.fn_acc_trim_roll)@", -- 65
  "@i18n(widgets.inflight.fn_yaw_inertia_precomp_gain)@", -- 66
  "@i18n(widgets.inflight.fn_yaw_inertia_precomp_cutoff)@", -- 67
  "@i18n(widgets.inflight.fn_pitch_setpoint_boost_gain)@", -- 68
  "@i18n(widgets.inflight.fn_roll_setpoint_boost_gain)@", -- 69
  "@i18n(widgets.inflight.fn_yaw_setpoint_boost_gain)@", -- 70
  "@i18n(widgets.inflight.fn_col_setpoint_boost_gain)@", -- 71
  "@i18n(widgets.inflight.fn_yaw_dyn_ceiling_gain)@", -- 72
  "@i18n(widgets.inflight.fn_yaw_dyn_deadband_gain)@", -- 73
  "@i18n(widgets.inflight.fn_yaw_dyn_deadband_filter)@", -- 74
  "@i18n(widgets.inflight.fn_yaw_precomp_cutoff)@", -- 75
  "@i18n(widgets.inflight.fn_gov_idle_throttle)@", -- 76
  "@i18n(widgets.inflight.fn_gov_auto_throttle)@", -- 77
  "@i18n(widgets.inflight.fn_gov_max_throttle)@", -- 78
  "@i18n(widgets.inflight.fn_gov_min_throttle)@", -- 79
  "@i18n(widgets.inflight.fn_gov_headspeed)@", -- 80
  "@i18n(widgets.inflight.fn_gov_yaw_ff)@", -- 81
  "@i18n(widgets.inflight.fn_battery_profile)@", -- 82
  "@i18n(widgets.inflight.fn_cyclic_master_gain)@", -- 83
  "@i18n(widgets.inflight.fn_yaw_master_gain)@", -- 84
}

-- The value range the Configurator's adjustments page uses: the bounds a standard slot is written
-- with. Indexed by id.
local MIN = {1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 25, 25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, -300, -300, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 25, 25}
local MAX = {6, 6, 4, 3, 255, 255, 255, 255, 255, 255, 100, 100, 100, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 0, 0, 250, 250, 250, 250, 250, 250, 250, 1000, 1000, 2500, 250, 250, 250, 200, 200, 255, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 250, 200, 250, 300, 300, 250, 250, 255, 255, 255, 255, 250, 250, 250, 250, 250, 250, 100, 100, 10000, 250, 6, 200, 200}

-- Where the firmware's own table (fc/rc_adjustments.c, ADJ_ENTRY) allows a wider range: its upper
-- bound. The lower bound is the same as MIN for all of them (0). A value read from the board is
-- only refused outside this range.
local FW_MAX = {[14] = 1000, [15] = 1000, [16] = 1000, [17] = 1000, [18] = 1000, [19] = 1000, [20] = 1000, [21] = 1000, [22] = 1000, [23] = 1000, [24] = 1000, [25] = 1000, [42] = 1000, [43] = 1000, [44] = 1000, [56] = 1000, [57] = 1000, [58] = 1000, [59] = 1000, [60] = 1000, [80] = 50000}

-- Which profile a parameter lives in, one character per id: "p" PID profile, "r" rate profile,
-- "-" neither. The adjustment functions act on the ACTIVE profile. Derived from the MSP command
-- that reads each value: 112 pid_tuning, 94 pid_profile, 146 rescue_profile and 148
-- governor_profile follow the PID profile, 111 rc_tuning follows the rate profile, and 142
-- governor_config, 240 acc_trim, 175 battery_profile and 101 status follow neither.
local SCOPES = "----rrrrrrrrrpppppppppppppppp--pppppppppppppppppppppppppppppppp--pprrrrrrrp--pppp-pp"

M.BANK_COUNT = 6
M.ROW_COUNT = 6

--- The function with this id as {id, name, min, max, fwMin, fwMax}, or nil when the firmware has
-- none. Built on each call; meant for the ground screens, not for a per-frame path.
function M.byId(id)
  id = tonumber(id)
  local name = id and NAMES[id]
  if not name then return nil end
  local fwMax = FW_MAX[id]
  return {id = id, name = name, min = MIN[id], max = MAX[id], fwMin = fwMax and MIN[id] or nil, fwMax = fwMax}
end

--- An iterator over every function id the firmware has, in rising order.
function M.functionIds()
  local id = 0
  return function()
    repeat id = id + 1 until id > M.MAX_ID or NAMES[id]
    if id <= M.MAX_ID then return id end
  end
end

--- What a parameter is called on screen. An id with no entry is named by its number rather than
-- left blank: an unnamed row the pilot is about to step is worse than an ugly one.
function M.nameOf(id)
  local name = NAMES[tonumber(id) or -1]
  if name then return name end
  return "@i18n(widgets.inflight.fn_unknown)@ " .. tostring(math.floor(tonumber(id) or 0))
end

--- Whether a value read from the board lies inside the firmware's range for its function. A
-- value outside it means a wrong read, not a tuned value. Unknown functions are not judged.
function M.inFirmwareRange(id, value)
  id, value = tonumber(id), tonumber(value)
  if id == nil or value == nil or not NAMES[id] then return true end
  return value >= MIN[id] and value <= (FW_MAX[id] or MAX[id])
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

M.SCOPE_PID = "pid"
M.SCOPE_RATE = "rate"

--- Which profile the parameter `id` belongs to, or nil when it belongs to neither.
function M.scopeOf(id)
  id = tonumber(id)
  if id == nil or id < 1 or id > M.MAX_ID then return nil end
  local c = string.sub(SCOPES, id, id)
  if c == "p" then return M.SCOPE_PID end
  if c == "r" then return M.SCOPE_RATE end
  return nil
end

-- The groups of the tuning list, in the order they are shown.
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
-- The group of each id, one letter per id: "a" is M.GROUPS[1] (Cyclic), "b" Roll ... "j" Acc
-- Trim; "-" for the profile selectors and the absent ids. Data, independent of the slot layout
-- and of translated names.
local GROUP_LETTERS = "----fffffffffccccbbbbdddddddd--cggggggiiiiiiiiieeeeeeeecbdcbhhhjjddfffffffdeeeeee-ad"
-- Profile selectors (rate, PID, LED, OSD, battery) are never offered for tuning.
M.SELECTORS = {[1] = true, [2] = true, [3] = true, [4] = true, [82] = true}
-- Within an axis, P, I, D, F, B, O come first; the governor's P, I, D, F likewise.
local termOrder = {
  [14] = 1, [15] = 2, [16] = 3, [17] = 4, [56] = 5, [59] = 6,
  [18] = 1, [19] = 2, [20] = 3, [21] = 4, [57] = 5, [60] = 6,
  [22] = 1, [23] = 2, [24] = 3, [25] = 4, [58] = 5,
  [49] = 1, [50] = 2, [51] = 3, [52] = 4,
}

--- The group index of a function; unknown functions go to Other.
function M.groupOf(id)
  id = tonumber(id)
  if id ~= nil and id >= 1 and id <= M.MAX_ID then
    local b = string.byte(GROUP_LETTERS, id)
    if b ~= 45 then return b - 96 end -- 45 is "-"
  end
  return #M.GROUPS
end

--- The sort key inside a group: the axis terms first, then the firmware's own order (which is the
-- order of the ids), then unknown ids by number.
function M.parameterOrder(id)
  return termOrder[id] or (10 + ((NAMES[id] and id) or (1000 + id)))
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
    if type(band) == "table" and us >= band.min and us < band.max then return i end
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

-- Ids the firmware has no adjustment entry for (ADJ_ENTRY), so a slot naming one never runs: the
-- firmware skips an entry without a name (fc/rc_adjustments.c). Checked at release/4.6.0 and master.
M.NO_ENTRY = {[30] = true, [31] = true}

--- Whether a window holds the value channel's resting centre (1500 us). The firmware tests the level of
-- the channel, not a change, with start inclusive and end exclusive (rc_modes.h, isRangeActive). A
-- stepped window that holds the centre steps its parameter on its own, every REPEAT_DELAY.
function M.windowHoldsRest(window)
  local low, high = M.windowBounds(window)
  return low ~= nil and low <= CENTRE_US and CENTRE_US < high
end

-- Entries the firmware gained after release 4.6.0: release/4.6.0 has no ADJ_ENTRY for them, master
-- has them (rc_adjustments.c, commit 3bc524d17). Gated on the firmware version {major, minor}, read at
-- the handshake (FC_VERSION), not on the MSP API minor, which 4.6.0 and master share in part.
M.SINCE = {[83] = {4, 7}, [84] = {4, 7}}

--- Whether a gated id is known to be in the firmware. Used for the tuning list: a row for an id that the
-- firmware does not have steps nothing, so an unreadable version does not show a gated id. Other ids
-- answer as entryAvailable does.
function M.entryKnownAvailable(id, fw)
  id = tonumber(id)
  local since = id ~= nil and M.SINCE[id] or nil
  if since == nil then return M.entryAvailable(id, fw) end
  local major, minor = M.parseVersion(fw)
  if major == nil then return false end
  return major > since[1] or (major == since[1] and minor >= since[2])
end

--- Whether the firmware has an adjustment entry for `id`. A version {major, minor} gates the ids in
-- M.SINCE; with no version every id counts, as before. An id the table does not name counts too, so a
-- newer firmware's function still fires. Ids in M.NO_ENTRY never count.
--- A firmware version as major and minor, from a {major =, minor =} table or a "4.7.0" string
-- (session.fcVersion is the string). Nil when it cannot be read.
function M.parseVersion(v)
  if type(v) == "table" then
    local major, minor = tonumber(v.major), tonumber(v.minor)
    if major ~= nil and minor ~= nil then return major, minor end
    return nil
  end
  if type(v) == "string" then
    local major, minor = string.match(v, "^%s*(%d+)%.(%d+)")
    if major ~= nil then return tonumber(major), tonumber(minor) end
  end
  return nil
end

function M.entryAvailable(id, fw)
  id = tonumber(id)
  if id == nil or M.NO_ENTRY[id] then return false end
  local since = M.SINCE[id]
  if since == nil then return true end
  local major, minor = M.parseVersion(fw)
  -- An unknown version counts the id: the safe side, as a version not yet read is not 4.6.
  if major == nil then return true end
  return major > since[1] or (major == since[1] and minor >= since[2])
end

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
local MAP_KEYS = {"aux1", "aux2", "aux3"}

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
  -- With a receiver map, fields 0..2 are the map's AUX1..AUX3 and nothing else reaches them. Without
  -- one, auxToWireChannel uses the default order for them, so the inverse has to as well.
  if field < 0 then return nil end
  -- A field the map sets explicitly is reached through the map only; its default is not reached.
  if type(map) == "table" and field < MAPPED_AUX_COUNT and tonumber(map[MAP_KEYS[field + 1]]) ~= nil then
    return nil
  end
  if field > (AUX_FIELD_COUNT - 1) then return nil end
  return field
end

-- ---------------------------------------------------------------------------
-- The tuning list: groups of the cells a derived set can step
-- ---------------------------------------------------------------------------

--- A group derivation prepared to run one bank per call, so a caller with an instruction budget
-- can spread it over passes. `set` is bank -> row -> function id, `rowValues` bank -> row ->
-- {up, down}, `bankValues` bank -> value (nil for a refused bank), `stored` the flight list.
function M.newGroupWork(set, rowValues, bankValues, stored, fw)
  return {
    set = set, rowValues = rowValues, bankValues = bankValues, fw = fw,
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
        if id ~= nil and not M.SELECTORS[id] and (up ~= nil or down ~= nil) and M.entryKnownAvailable(id, work.fw) then
          present[id] = true
          if not work.restricted or wanted[id] then
            local index = M.groupOf(id)
            local group = indexed[index]
            if group == nil then
              group = {index = index, id = M.GROUPS[index].id, name = M.GROUPS[index].name, entries = {}, scopes = {}}
              indexed[index] = group
            end
            group.scopes[M.scopeOf(id) or "global"] = true
            -- Eight fields, the most a Lua table holds in its smallest hash part: the profile scope
            -- and the sort key are asked of M.scopeOf / M.parameterOrder instead of being stored.
            local entry = {id = id, name = M.shortName(id), bank = bank, row = row, up = up ~= nil, down = down ~= nil}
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
        local first, second = M.parameterOrder(a.id), M.parameterOrder(b.id)
        if first ~= second then return first < second end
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
function M.deriveGroups(set, rowValues, bankValues, stored, fw)
  local work = M.newGroupWork(set, rowValues, bankValues, stored, fw)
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
          kept = {index = group.index, id = group.id, name = group.name, entries = {}, scopes = {}}
          groups[#groups + 1] = kept
        end
        local copy = {id = entry.id, name = entry.name, bank = entry.bank, row = entry.row,
          up = entry.up, down = entry.down, group = #groups, index = #kept.entries + 1}
        kept.entries[#kept.entries + 1] = copy
        -- The scopes of the retained entries only, as the derivation would have built them.
        kept.scopes[M.scopeOf(copy.id) or "global"] = true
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
