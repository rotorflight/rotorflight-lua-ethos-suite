-- Configuration -> Flight Tuning -> Tune Advisor page.
--
-- Turns the FC's in-flight rate-loop statistics (lib/msp_tune_advisor.lua,
-- rotorflight-firmware flight/tune_advisor.c) into concrete changes, one axis
-- at a time: what was measured, which setting to change (named by the page
-- it lives on, in the units that page shows), and why. The firmware only
-- measures; the rules below are the advice, kept here so they can change
-- without a flash. Ported from the Wingflight suite.
--
-- The statistics come from the saved flights, not from the FC:
-- tasks/tune_history.lua saves each flight on disarm and clears the FC, and
-- this page combines the last few flights flown on the current tune
-- (lib/tune_history.lua). The aircraft is the session's mcuId. The FC is
-- asked once, on open and on Reload, only to learn whether its firmware has
-- the tune advisor at all.
--
-- Rules, per axis:
-- - Feed-forward match (gyro / setpoint at the best delay), judged only
--   when the ratio is consistent. Above FF_HOT the heli outruns the stick:
--   lower F and scale the rate curve up by the same factor, which keeps the
--   stick feel. Below FF_LOW, the reverse. One step is capped at
--   FF_STEP_MAX so the pilot flies and re-checks rather than jumping. The
--   curve can only be scaled exactly for Actual, Quick and Rotorflight
--   rates; for the others the page gives a percentage. An axis with F = 0
--   (often the tail) gets no F advice: its PID gains set the response.
-- - Full stick (roll and pitch): cyclic saturated and the rate reached well
--   below the rate asked, so the rate is lowered toward what the heli
--   reaches, again at most FF_STEP_MAX per step. The rate asked is capped by
--   the cyclic ring (below 100%). With polar cyclic on, roll follows the
--   Cyclic rates, so roll gets no rate or F advice (issue #2639, #2640).
-- - |Collective| spread is shown as a fact, last, when there is room.
-- - Shake: the heli oscillates with the stick centred, usually P too high.
--   Less P, and nothing else on that axis: an oscillation also reads as
--   bounce-back after every stop and spoils the F match, so the rules below
--   would otherwise ask for more P and make it worse.
-- - Stick releases: the rebound after a stop. I-term pushing back points at
--   a lower Iterm Relax Cutoff, but only on an axis I-term relax acts on
--   (issue #2642); with F still off, F comes first; otherwise more P (or B).
-- - P is never raised past P_RAISE_MAX times the pilot's own P (the value
--   before this page's own P changes, from changes.csv): when stops still
--   bounce back after that, more P is not the answer.
-- - A change whose new value is outside the range the FC accepts is not
--   given at all, nor any change that goes with it (F with its rates):
--   clamping would give a different change from the one the data asks for.
--   The reasons then say a setting is at its limit.
--
-- Clear (header Tool button) erases the saved flights and resets the FC's
-- statistics.
--
-- Apply (header Save button) writes the shown axis's changes to the FC. It
-- reads PID tuning, PID profile and rates, checks each reply is long enough
-- to hold every field and that the FC still holds the tune the flights were
-- flown on (the same profiles, and P, F, B, Iterm Relax Cutoff, rates type
-- and rates as the newest flight), changes only the advised fields, writes,
-- commits to EEPROM and reads back to confirm. Anything unexpected stops it
-- before the write. A flight can be flown on one profile and landed on another
-- (tasks/tune_history.lua): while other profiles are active than the newest flight's,
-- there is nothing to apply and the page names the profiles to switch to.
-- The progress dialog names each stage. A rate change the
-- page can only give as a percentage (Betaflight, Raceflight, KISS rates)
-- is not applied, and neither is the F change that goes with it: F alone
-- would change the stick feel. The saved flights are kept: the next flight
-- is on a new tune, so tune_history.aggregate() starts again from it, and the
-- firmware resets its statistics when it arms on a changed tune. changes.csv
-- beside the history records each value replaced.
--
-- The header and Axis selector are form fields; everything below them is
-- painted (see open()), like app/pages/logs.lua's graph view. Narrow screens
-- (480 wide: X18, X10) cannot always fit every reason, so a Changes/Why
-- selector beside Axis switches to a view of the reasons alone.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local i18nFormat = requireModule("lib/i18n_format.lua")
local pageModules = requireModule("app/page_modules.lua")

-- Codecs only this page uses (msp_eeprom/msp_status are shared); freed when
-- the page closes, as app/page_runtime.lua's unloadPackageKeys does. The
-- modules the background task also uses are freed only if they were not
-- already loaded before this visit (app/setup_wizard_ui.lua's notLoaded()
-- pattern). tasks/tune_history.lua and lib/tune_history_settings.lua look
-- them up in package.loaded on each use instead of keeping their own
-- reference, so freeing them here while a capture has used them does not
-- leave a second copy behind.
local UNLOAD_PACKAGE_KEYS = {
  "rfsuite.lib.msp_pid_tuning",
  "rfsuite.lib.msp_pid_profile",
  "rfsuite.lib.msp_rc_tuning",
  "rfsuite.lib.rate_curve_scale",
}
for _, key in ipairs({
  "rfsuite.lib.msp_tune_advisor",
  "rfsuite.lib.tune_history",
  "rfsuite.lib.tune_history_reader",
}) do
  if package.loaded[key] == nil then UNLOAD_PACKAGE_KEYS[#UNLOAD_PACKAGE_KEYS + 1] = key end
end
local function unloadPageModules()
  pageModules.release(UNLOAD_PACKAGE_KEYS)
end
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local tuneAdvisor = requireModule("lib/msp_tune_advisor.lua")
local tuneHistory = requireModule("lib/tune_history.lua")
local historyReader = requireModule("lib/tune_history_reader.lua")
local rateCurveScale = requireModule("lib/rate_curve_scale.lua")
local progressDialog = requireModule("app/progress_dialog.lua")
local pidTuning = requireModule("lib/msp_pid_tuning.lua")
local pidProfile = requireModule("lib/msp_pid_profile.lua")
local rcTuning = requireModule("lib/msp_rc_tuning.lua")
local eeprom = requireModule("lib/msp_eeprom.lua")
local statusMsp = requireModule("lib/msp_status.lua")

local PAGE_TITLE = "@i18n(app.modules.tune_advisor.name)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"

local T = {
  axis = "@i18n(app.modules.tune_advisor.axis)@",
  data = "@i18n(app.modules.tune_advisor.data)@",
  dataFlightsFmt = "@i18n(app.modules.tune_advisor.data_flights_fmt)@",
  noFlight = "@i18n(app.modules.tune_advisor.no_flight)@",
  noFlightHint = "@i18n(app.modules.tune_advisor.no_flight_hint)@",
  noAircraft = "@i18n(app.modules.tune_advisor.no_aircraft)@",
  unsupported = "@i18n(app.modules.tune_advisor.unsupported)@",
  reading = "@i18n(app.modules.tune_advisor.reading)@",
  loading = "@i18n(app.msg_loading)@",
  notRead = "@i18n(app.modules.tune_advisor.not_read)@",
  otherProfileFmt = "@i18n(app.modules.tune_advisor.other_profile_fmt)@",
  otherPidFmt = "@i18n(app.modules.tune_advisor.other_pid_fmt)@",
  otherRateFmt = "@i18n(app.modules.tune_advisor.other_rate_fmt)@",
  clearPrompt = "@i18n(app.modules.tune_advisor.clear_prompt)@",
  response = "@i18n(app.modules.tune_advisor.response)@",
  stops = "@i18n(app.modules.tune_advisor.stops)@",
  changes = "@i18n(app.modules.tune_advisor.changes)@",
  changesShort = "@i18n(app.modules.tune_advisor.changes_short)@",
  moreWhy = "@i18n(app.modules.tune_advisor.more_why)@",
  why = "@i18n(app.modules.tune_advisor.why)@",

  respMoreFmt = "@i18n(app.modules.tune_advisor.resp_more_fmt)@",
  respUneven = "@i18n(app.modules.tune_advisor.resp_uneven)@",
  respFastFmt = "@i18n(app.modules.tune_advisor.resp_fast_fmt)@",
  respSlowFmt = "@i18n(app.modules.tune_advisor.resp_slow_fmt)@",
  respOk = "@i18n(app.modules.tune_advisor.resp_ok)@",
  stopsMoreFmt = "@i18n(app.modules.tune_advisor.stops_more_fmt)@",
  stopsValueFmt = "@i18n(app.modules.tune_advisor.stops_value_fmt)@",
  stopsShakeFmt = "@i18n(app.modules.tune_advisor.stops_shake_fmt)@",

  actFlyRoll = "@i18n(app.modules.tune_advisor.act_fly_roll)@",
  actFlyPitch = "@i18n(app.modules.tune_advisor.act_fly_pitch)@",
  actFlyYaw = "@i18n(app.modules.tune_advisor.act_fly_yaw)@",
  actFFmt = "@i18n(app.modules.tune_advisor.act_f_fmt)@",
  actRateFmt = "@i18n(app.modules.tune_advisor.act_rate_fmt)@",
  actRatePctUpFmt = "@i18n(app.modules.tune_advisor.act_rate_pct_up_fmt)@",
  actRatePctDownFmt = "@i18n(app.modules.tune_advisor.act_rate_pct_down_fmt)@",
  actRelaxFmt = "@i18n(app.modules.tune_advisor.act_relax_fmt)@",
  actPFmt = "@i18n(app.modules.tune_advisor.act_p_fmt)@",
  actNone = "@i18n(app.modules.tune_advisor.act_none)@",
  rcRate = "@i18n(app.modules.rates.rc_rate)@",
  rate = "@i18n(app.modules.rates.rate)@",
  cyclic = "@i18n(app.modules.radio_config.cyclic)@",

  whyMore = "@i18n(app.modules.tune_advisor.why_more)@",
  whyUneven = "@i18n(app.modules.tune_advisor.why_uneven)@",
  whyFast = "@i18n(app.modules.tune_advisor.why_fast)@",
  whySlow = "@i18n(app.modules.tune_advisor.why_slow)@",
  whyKeepFeel = "@i18n(app.modules.tune_advisor.why_keep_feel)@",
  whyNoF = "@i18n(app.modules.tune_advisor.why_no_f)@",
  whyFullFmt = "@i18n(app.modules.tune_advisor.why_full_fmt)@",
  whyCollHighFmt = "@i18n(app.modules.tune_advisor.why_coll_high_fmt)@",
  whyCollLowFmt = "@i18n(app.modules.tune_advisor.why_coll_low_fmt)@",
  whyRelax = "@i18n(app.modules.tune_advisor.why_relax)@",
  whyPolar = "@i18n(app.modules.tune_advisor.why_polar)@",
  whyReliefOff = "@i18n(app.modules.tune_advisor.why_relief_off)@",
  whyRingFmt = "@i18n(app.modules.tune_advisor.why_ring_fmt)@",
  whyFixFFmt = "@i18n(app.modules.tune_advisor.why_fix_f_fmt)@",
  whyBrakeFmt = "@i18n(app.modules.tune_advisor.why_brake_fmt)@",
  whyShakeFmt = "@i18n(app.modules.tune_advisor.why_shake_fmt)@",
  whyShakeNoStepFmt = "@i18n(app.modules.tune_advisor.why_shake_no_step_fmt)@",
  whyOk = "@i18n(app.modules.tune_advisor.why_ok)@",
  whyLimit = "@i18n(app.modules.tune_advisor.why_limit)@",
  whyPMaxFmt = "@i18n(app.modules.tune_advisor.why_p_max_fmt)@",
  whyFBelowFmt = "@i18n(app.modules.tune_advisor.why_f_below_fmt)@",
  whyFAboveFmt = "@i18n(app.modules.tune_advisor.why_f_above_fmt)@",
  whyRatesBelowFmt = "@i18n(app.modules.tune_advisor.why_rates_below_fmt)@",
  whyRatesAboveFmt = "@i18n(app.modules.tune_advisor.why_rates_above_fmt)@",

  applyHint = "@i18n(app.modules.tune_advisor.apply_hint)@",
  applyPrompt = "@i18n(app.modules.tune_advisor.apply_prompt)@",
  applied = "@i18n(app.modules.tune_advisor.applied)@",
  appliedNotRecorded = "@i18n(app.modules.tune_advisor.applied_not_recorded)@",
  stageRead = "@i18n(app.modules.tune_advisor.stage_read)@",
  stageWrite = "@i18n(app.modules.tune_advisor.stage_write)@",
  stageSave = "@i18n(app.modules.tune_advisor.stage_save)@",
  stageVerify = "@i18n(app.modules.tune_advisor.stage_verify)@",
  errRead = "@i18n(app.modules.tune_advisor.err_read)@",
  errChanged = "@i18n(app.modules.tune_advisor.err_changed)@",
  errArmed = "@i18n(app.modules.tune_advisor.err_armed)@",
  errWrite = "@i18n(app.modules.tune_advisor.err_write)@",
  errSave = "@i18n(app.modules.tune_advisor.err_save)@",
  errVerify = "@i18n(app.modules.tune_advisor.err_verify)@",
  errSwitched = "@i18n(app.modules.tune_advisor.err_switched)@",
}

-- {label, axis}: axis is the FC's 1-based axis (1 roll, 2 pitch, 3 yaw)
local AXES = {
  {"@i18n(app.modules.tune_advisor.roll)@", 1},
  {"@i18n(app.modules.tune_advisor.pitch)@", 2},
  {"@i18n(app.modules.tune_advisor.yaw)@", 3},
}
local AXIS_ROLL, AXIS_PITCH, AXIS_YAW = 1, 2, 3

-- Feed-forward match
local FF_MIN_COUNT = 1000       -- 10 s of usable 40-200 deg/s stick
local FF_MIN_CORR = 0.85
local FF_HOT = 1.15
local FF_LOW = 0.85
local FF_STEP_MAX = 0.2         -- change F (and rates) by at most 20% per step
-- Lowest rate byte the FC accepts (firmware fc/rc_rates.h, cli/settings.c). The
-- ceiling is lower for some rates_type: the firmware keeps rc_rate and srate within
-- ratesSettingLimits (fc/rc_rates.c) and trims them on every EEPROM write, so the
-- ceiling is rawMaxFor() for the type (#2756).
local RATE_FLOOR = {rcRate = 1, sRate = 0}
local RATE_ROLE = {rcRate = "rcRate", sRate = "srate"}

-- Which rate columns scale the whole curve linearly, per rates_type. The
-- others (Betaflight, Raceflight, KISS) get a percentage instead.
local R = rateCurveScale
local LINEAR_ROLES = {
  [R.RATE_TYPE_ACTUAL] = {"rcRate", "srate"},       -- center sensitivity, max rate
  [R.RATE_TYPE_QUICK] = {"rcRate", "srate"},        -- rc rate, max rate
  [R.RATE_TYPE_ROTORFLIGHT] = {"rcRate"},           -- rate (srate is the shape)
}
-- Max rate asked at full stick (deg/s) from the raw bytes, where the type
-- makes it direct: the firmware's rate curves (fc/rc_rates.c) at full stick.
-- Actual and Quick reach the larger of their two terms.
local function maxRateAsked(a)
  if a.ratesType == R.RATE_TYPE_ACTUAL then return math.max(a.rcRate, a.sRate) * 10 end
  if a.ratesType == R.RATE_TYPE_QUICK then return math.max(a.sRate * 10, a.rcRate * 2) end
  if a.ratesType == R.RATE_TYPE_ROTORFLIGHT then return a.rcRate * 5 end
  return nil
end

-- Collective fact
local BAND_MIN_COUNT = 300
local COLL_SPREAD = 1.25

-- Full stick
local FULL_MIN_COUNT = 100
local FULL_SAT_SHARE = 0.5
local FULL_REACH = 0.8

-- Stick releases
local STOPS_MIN = 10
local REBOUND_BAD = 0.12
local ITERM_PUSH = 0.03         -- I at release, output units
local P_STEP = 1.2
local P_RAISE_MAX = 1.5         -- P at most 50% above the pilot's own: two steps
-- F, and the rates an F step moves, stay within 3/5 to 5/3 of the pilot's own values (60% to
-- 167%): two 20% steps either way, with room for the rounding of each (issue #2788). Compared
-- in integers, as to * 5 < own * 3: with 32-bit floats 100 * 0.6 is not exactly 60.
local OWN_LOW_NUM, OWN_LOW_DEN = 3, 5
local OWN_HIGH_NUM, OWN_HIGH_DEN = 5, 3
local CUTOFF_STEP = 0.8         -- lower Iterm Relax Cutoff = more relax, less bounce-back
local CUTOFF_MIN = 1

-- Shake with the stick centred (firmware payload version 2). A tuned heli
-- holds a few deg/s there; an oscillating loop tens, and its swings also read
-- as bounce-back after every stop.
local SHAKE_MIN_COUNT = 500     -- 5 s of centred stick
local SHAKE_RMS = 15            -- deg/s

local MAX_ACTIONS = 3
local MAX_WHYS = 3

-- Apply: the FC messages holding the tune, read and written in this order
local SOURCES = {
  {key = "tuning", codec = pidTuning},
  {key = "profile", codec = pidProfile},
  {key = "rates", codec = rcTuning},
}
local SOURCE_BY_KEY = {}
for _, source in ipairs(SOURCES) do
  SOURCE_BY_KEY[source.key] = source
  -- Bytes a reply must hold to carry every field: the codecs read a missing
  -- byte as 0, so a short reply would decode to a plausible tune of zeros.
  -- Encoding an empty table writes every field once, at its wire width.
  source.minBytes = #source.codec.encode({})
end
local AXIS_FIELDS = {"roll", "pitch", "yaw"}
-- The simulator's MSP fixtures do not change on a write, so a read-back
-- there cannot show the new values
local IS_SIM = system.getVersion().simulation == true
-- MSP_STATUS bytes up to current_control_rate_profile_index (lib/msp_status.lua)
local STATUS_MIN_BYTES = 26
-- Attempts per Apply write, as many as the MSP queue's own (1 + 5 retries)
local WRITE_ATTEMPTS = 6

-- Where a tune_history TUNE_KEYS value lives on the FC: source key, field
-- name (lib/msp_rc_tuning.lua calls the srate column rates_N)
local function fcField(key, axis)
  if key == "relaxCutoff" then return "profile", "iterm_relax_cutoff_" .. (axis - 1) end
  if key == "relaxType" then return "profile", "iterm_relax_type" end
  if key == "polar" then return "rates", "cyclic_polarity" end
  if key == "ring" then return "rates", "cyclic_ring" end
  if key == "ratesType" then return "rates", "rates_type" end
  if key == "rcRate" then return "rates", "rcRates_" .. axis end
  if key == "sRate" then return "rates", "rates_" .. axis end
  return "tuning", AXIS_FIELDS[axis] .. "_" .. string.lower(key)
end

-- Whether value is one the FC accepts for that setting. A rate column's ceiling
-- depends on the rates_type, so the rate checks pass it.
local function inRange(key, axis, value, rateType)
  local floor = RATE_FLOOR[key]
  if floor then return value >= floor and value <= R.rawMaxFor(rateType, RATE_ROLE[key]) end
  local src, field = fcField(key, axis)
  local meta = SOURCE_BY_KEY[src].codec.FIELD_META[field]
  return meta ~= nil and value >= meta.min and value <= meta.max
end

local function round(v)
  return math.floor(v + 0.5)
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function ffJudged(a)
  return a.ffCount >= FF_MIN_COUNT and a.ffCorr >= FF_MIN_CORR
end

local function ffOff(a)
  return ffJudged(a) and (a.ffGain > FF_HOT or a.ffGain < FF_LOW)
end

-- A raw rate byte as the Rates page shows it for this rates_type
local function rateText(raw, rateType, role)
  local scale = R.scaleFor(rateType, role, "main") or 1
  local decimals = R.decimalsFor(rateType, role, "main") or 0
  return string.format("%." .. decimals .. "f", raw * scale / 100)
end

-- The tune_history key of a LINEAR_ROLES role
local function rateKey(role)
  return (role == "rcRate") and "rcRate" or "sRate"
end

-- Whether scaling the rate curve by k keeps every scaled byte in the range
-- the FC accepts. A percentage-only rates_type has nothing to check.
-- src holds the rate bytes, axis is the axis they are written to (the Cyclic
-- bytes for roll under polar cyclic, #2639).
local function ratesFit(src, axis, k)
  local roles = LINEAR_ROLES[src.ratesType]
  if not roles then return true end
  for _, role in ipairs(roles) do
    local key = rateKey(role)
    if not inRange(key, axis, round(src[key] * k), src.ratesType) then return false end
  end
  return true
end

-- Whether scaling the rate curve by k changes at least one rate byte once
-- rounded: at very low rates it can round back to the same values, and F
-- must not change without them. A percentage-only rates_type has none.
local function ratesMove(a, k)
  local roles = LINEAR_ROLES[a.ratesType]
  if not roles then return true end
  for _, role in ipairs(roles) do
    local key = rateKey(role)
    if round(a[key] * k) ~= a[key] then return true end
  end
  return false
end

-- Suggests scaling the rate curve by k (e.g. 1.25 = 25% faster everywhere);
-- callers check ratesFit() first. change(text, key, from, to, axis) adds a line
-- Apply can write, to the given axis; a percentage (no linear column for this
-- rates_type) is only shown.
local function rateActions(src, name, k, act, change, axis)
  local roles = LINEAR_ROLES[src.ratesType]
  if not roles then
    local pct = round(math.abs(k - 1) * 100)
    act(i18nFormat.format(k > 1 and T.actRatePctUpFmt or T.actRatePctDownFmt, name, pct))
    return
  end
  for _, role in ipairs(roles) do
    local key = rateKey(role)
    local raw = src[key]
    local newRaw = round(raw * k)
    change(i18nFormat.format(T.actRateFmt, name, (role == "rcRate") and T.rcRate or T.rate,
      rateText(raw, src.ratesType, role), rateText(newRaw, src.ratesType, role)), key, raw, newRaw, axis)
  end
end

-- Whether a step from `from` to `to` stays within the bound around the pilot's own value. A
-- step back toward the pilot's own value is never held back, so a record from before this bound
-- does not lock a setting. An own value of 0 or less has no bound.
local function withinOwn(from, to, own)
  if not own or own <= 0 then return true end
  if math.abs(to - own) < math.abs(from - own) then return true end
  return to * OWN_LOW_DEN >= own * OWN_LOW_NUM and to * OWN_HIGH_DEN <= own * OWN_HIGH_NUM
end

-- How far `value` is from `own`, in percent, and whether it is below
local function offOwn(value, own)
  return round(math.abs(value / own - 1) * 100), value < own
end

-- The first rate the F step would scale past the bound, as key and new value, or nil
local function rateOffOwn(src, k, own)
  local roles = LINEAR_ROLES[src.ratesType]
  if not roles or not own then return nil end
  for _, role in ipairs(roles) do
    local key = rateKey(role)
    local newRaw = round(src[key] * k)
    if not withinOwn(src[key], newRaw, own[key]) then return key, newRaw end
  end
  return nil
end

-- How many lines rateActions() adds for this rates_type
local function rateActionCount(a)
  local roles = LINEAR_ROLES[a.ratesType]
  return roles and #roles or 1
end

-- Fills actions/whys/changes (cleared by the caller) for one axis; returns
-- the Response and Stops values. changes holds what Apply writes, one
-- {key, from, to, text} per setting action: key is a tune_history TUNE_KEYS
-- name, text the action line.
--
-- A change and its reason go in together or not at all, so a reason never
-- shows for a change that was left out: a later change first checks room().
-- The first change (fly more, F with its rates, or full-stick rates) always
-- fits. The reasons for changes stay within MAX_WHYS; only the closing
-- |collective| fact can be cut.
--
-- pilotP is the pilot's own P for this axis (tune_history.pilotValue()); own holds the
-- pilot's own F and rate values the same way ({F, rcRate, sRate}), or nil.
--
-- A change that would leave the range the FC accepts is dropped with
-- anything tied to it, and the reasons say so once (atLimit).
-- cyc is the Cyclic (pitch) axis's record, passed for roll under polar cyclic (#2639).
local function advise(a, axis, name, pilotP, actions, whys, changes, cyc, own)
  local function room(n) return #actions + n <= MAX_ACTIONS end
  local function act(s) if #actions < MAX_ACTIONS then actions[#actions + 1] = s end end
  local function why(s) if #whys < MAX_WHYS then whys[#whys + 1] = s end end
  -- A setting action: callers check room() first, so it is never dropped.
  -- target is the axis the setting is written to (the axis itself by default).
  local function change(text, key, from, to, target)
    act(text)
    if from ~= to then
      changes[#changes + 1] = {key = key, from = from, to = to, text = text, axis = target or axis}
    end
  end
  local limited = false
  -- F was not stepped because it, or a rate it moves, is as far from the pilot's own value as
  -- this page goes: the stops are not told to fix F first, and P is not raised for this axis.
  local ownHeld = false
  local function atLimit()
    if not limited then limited = true; why(T.whyLimit) end
  end

  local shaking = a.shakeCount >= SHAKE_MIN_COUNT and a.shakeRms >= SHAKE_RMS
  -- Polar cyclic: roll follows the Cyclic rates, so roll's own rate bytes are
  -- not what the FC uses (issue #2639). The full-stick rate advice for roll is
  -- then worked out from the Cyclic bytes and written to them; F gets none.
  local polarRoll = axis == AXIS_ROLL and a.polar == 1
  local rates, rateAxis, rateName = a, axis, name
  if polarRoll then
    rates, rateAxis, rateName = cyc, AXIS_PITCH, T.cyclic
  end
  -- I-term relax acts only on the axes its type names (issue #2642): RP is
  -- roll and pitch, RPY all three, OFF none.
  local reliefCovers = a.relaxType == 2 or (a.relaxType == 1 and axis ~= AXIS_YAW)

  -- Response: feed-forward match
  local response
  if a.ffCount < FF_MIN_COUNT then
    response = string.format(T.respMoreFmt, math.floor(100 * a.ffCount / FF_MIN_COUNT))
    act(axis == AXIS_ROLL and T.actFlyRoll or axis == AXIS_PITCH and T.actFlyPitch or T.actFlyYaw)
    why(T.whyMore)
  elseif a.ffCorr < FF_MIN_CORR then
    response = T.respUneven
    why(T.whyUneven)
  elseif ffOff(a) then
    local g = a.ffGain
    local hot = g > FF_HOT
    response = string.format(hot and T.respFastFmt or T.respSlowFmt, round(math.abs(g - 1) * 100))
    if shaking then
      -- The shake comes first: see Stops
    elseif polarRoll then
      why(T.whyPolar)
    elseif a.F > 0 then
      local newF = round(a.F * clamp(1 / g, 1 - FF_STEP_MAX, 1 + FF_STEP_MAX))
      local rateKeyOff = newF >= 1 and rateOffOwn(a, a.F / newF, own) or nil
      -- Keep the stick feel: F x rate is what the pilot feels. F is applied
      -- only with its rates, so a percentage-only rates_type applies neither,
      -- and F is not given at all when F or a rate would leave its range.
      if newF >= 1 and own and not withinOwn(a.F, newF, own.F) then
        -- As far from the pilot's own F as this page goes (#2788)
        ownHeld = true
        local pct, below = offOwn(a.F, own.F)
        why(hot and T.whyFast or T.whySlow)
        why(string.format(below and T.whyFBelowFmt or T.whyFAboveFmt, pct))
      elseif rateKeyOff then
        ownHeld = true
        local pct, below = offOwn(a[rateKeyOff], own[rateKeyOff])
        why(hot and T.whyFast or T.whySlow)
        why(string.format(below and T.whyRatesBelowFmt or T.whyRatesAboveFmt, pct))
      elseif newF < 1 or not inRange("F", axis, newF) or not ratesFit(a, axis, a.F / newF) then
        why(hot and T.whyFast or T.whySlow)
        atLimit()
      elseif not ratesMove(a, a.F / newF) then
        -- The rates round back to the same values: F alone would change the feel
        why(hot and T.whyFast or T.whySlow)
      else
        local text = i18nFormat.format(T.actFFmt, name, a.F, newF)
        if LINEAR_ROLES[a.ratesType] then change(text, "F", a.F, newF) else act(text) end
        rateActions(a, name, a.F / newF, act, change, axis)
        why(hot and T.whyFast or T.whySlow)
        why(T.whyKeepFeel)
      end
    else
      why(T.whyNoF)
    end
  else
    response = T.respOk
    -- The rate the FC asks for at full stick, from the bytes it uses: roll's own,
    -- or the Cyclic bytes under polar cyclic (rates is nil only without them)
    local asked = rates and maxRateAsked(rates)
    -- The FC limits the cyclic setpoint by the cyclic ring too (issue #2640): a
    -- ring below 100% caps the rate it asks for at that share of the curve.
    -- Ring 0 is no limit in the firmware.
    local ringCaps = asked ~= nil and a.ring > 0 and a.ring < 100
    if ringCaps then asked = asked * a.ring / 100 end
    if not shaking and axis ~= AXIS_YAW and asked and a.fullCount >= FULL_MIN_COUNT
        and a.fullSatCount >= FULL_SAT_SHARE * a.fullCount
        and a.fullMaxRate < FULL_REACH * asked and room(rateActionCount(rates)) then
      local k = math.max(a.fullMaxRate / asked, 1 - FF_STEP_MAX)
      local fits = ratesFit(rates, rateAxis, k)
      -- Roll's reach is compared with the Cyclic rate: say so first
      if polarRoll then why(T.whyPolar) end
      if fits then rateActions(rates, rateName, k, act, change, rateAxis) end
      -- The asked rate is the ring's share of the curve: say so, or the number reads as wrong
      if ringCaps then why(string.format(T.whyRingFmt, a.ring)) end
      why(i18nFormat.format(T.whyFullFmt, asked, a.fullMaxRate))
      if not fits then atLimit() end
    end
  end

  -- Stops: rebound after a release
  local stops
  if shaking then
    local rms = round(a.shakeRms)
    stops = string.format(T.stopsShakeFmt, rms)
    if a.P > 1 and room(1) then
      local newP = clamp(round(a.P / P_STEP), 1, a.P - 1)
      change(i18nFormat.format(T.actPFmt, name, a.P, newP), "P", a.P, newP)
      why(string.format(T.whyShakeFmt, rms))
    else
      -- No P step (P at its floor, or the slots are full): still name the shake
      why(string.format(T.whyShakeNoStepFmt, rms))
    end
  elseif a.releases < STOPS_MIN then
    stops = i18nFormat.format(T.stopsMoreFmt, a.releases, STOPS_MIN)
  else
    local rebound = round(a.meanRebound * 100)
    stops = string.format(T.stopsValueFmt, rebound)
    if a.meanRebound >= REBOUND_BAD then
      -- No room for the cutoff only after F and two rate lines; F is off
      -- then, so the next branch says to fix F first.
      -- Relax off for this axis: a lower cut-off would change nothing in flight
      if a.meanIterm >= ITERM_PUSH and not reliefCovers then why(T.whyReliefOff) end
      if a.meanIterm >= ITERM_PUSH and reliefCovers and a.relaxCutoff > CUTOFF_MIN and room(1) then
        local newCutoff = math.min(round(a.relaxCutoff * CUTOFF_STEP), a.relaxCutoff - 1)
        if inRange("relaxCutoff", axis, newCutoff) then
          change(i18nFormat.format(T.actRelaxFmt, name, a.relaxCutoff, newCutoff), "relaxCutoff", a.relaxCutoff, newCutoff)
          why(T.whyRelax)
        else
          atLimit()
        end
      elseif ffOff(a) and a.F > 0 then
        -- F first, unless F was at its limit: then nothing is advised here.
        -- Roll under polar cyclic gets no F advice (issue #2639): the reason
        -- says so instead of sending the pilot to F
        if polarRoll then
          why(T.whyPolar)
        elseif not limited and not ownHeld then
          why(string.format(T.whyFixFFmt, rebound))
        end
      elseif room(1) then
        local newP = math.max(round(a.P * P_STEP), a.P + 1)
        if not inRange("P", axis, newP) then
          atLimit()
        elseif newP > math.floor(pilotP * P_RAISE_MAX) then
          -- Already raised as far as this page goes; a P of 0 or 1 gets no raise
          if a.P > pilotP and pilotP > 0 then
            why(string.format(T.whyPMaxFmt, round((a.P / pilotP - 1) * 100)))
          else
            atLimit()
          end
        else
          change(i18nFormat.format(T.actPFmt, name, a.P, newP), "P", a.P, newP)
          why(string.format(T.whyBrakeFmt, rebound))
        end
      end
    end
  end

  -- Least important last: a fact, no action
  if ffJudged(a) then
    local lo, hi = a.collBands[1], a.collBands[3]
    if lo.count >= BAND_MIN_COUNT and hi.count >= BAND_MIN_COUNT and lo.gain > 0 and hi.gain > 0 then
      local spread = math.max(lo.gain, hi.gain) / math.min(lo.gain, hi.gain)
      if spread >= COLL_SPREAD then
        why(string.format(hi.gain > lo.gain and T.whyCollHighFmt or T.whyCollLowFmt, round((spread - 1) * 100)))
      end
    end
  end

  if #actions == 0 then
    act(T.actNone)
    if #whys == 0 then why(T.whyOk) end
  end

  return response, stops
end

-- Painted layout below the form (the header and Axis selector are form
-- fields). Form lines each take a full touch-target row, which left large
-- gaps around short text lines; painting packs the text at font height.
local PAD_X = 8
local VALUE_COL = 0.42          -- value column, fraction of the width
local SECTION_GAP = 0.6         -- extra space before a heading, in line heights
local COMPACT_WIDTH = 600       -- narrower screens show one section at a time
local LINE_PAD = 4              -- pixels between lines
local LINE_PAD_COMPACT = 2
local OVERFLOW_MARK = "..."

local SECTION_CHANGES, SECTION_WHY = 1, 2

local cachedColors, cachedDark = nil, nil

-- Theme colours, rebuilt only when the radio switches light/dark
local function colors()
  local isDark = lcd.darkMode()
  if cachedColors and cachedDark == isDark then return cachedColors end
  cachedDark = isDark
  cachedColors = {
    text = isDark and lcd.RGB(235, 235, 235) or lcd.RGB(20, 20, 20),
    muted = isDark and lcd.GREY(170) or lcd.GREY(90),
    accent = isDark and lcd.RGB(255, 170, 0) or lcd.RGB(200, 90, 0),
    rule = isDark and lcd.GREY(70) or lcd.GREY(200),
  }
  return cachedColors
end

local function isContinuationByte(b)
  return b ~= nil and b >= 0x80 and b < 0xC0
end

-- Bytes of the longest leading piece of word no wider than maxW, cut on a
-- UTF-8 character boundary; at least one character
local function fitBytes(word, maxW)
  for n = #word - 1, 1, -1 do
    if not isContinuationByte(word:byte(n + 1)) and lcd.getTextSize(word:sub(1, n)) <= maxW then
      return n
    end
  end
  local n = 1                     -- not even one character fits: take one anyway
  while isContinuationByte(word:byte(n + 1)) do n = n + 1 end
  return n
end

-- Word-wrap text into lines no wider than maxW (in the current lcd.font).
-- A word too wide for a line of its own (a long token in a translation) is
-- cut into pieces that fit: drawText does not clip.
local function wrapInto(out, text, maxW)
  local line = ""
  for word in text:gmatch("%S+") do
    local candidate = (line == "") and word or (line .. " " .. word)
    if lcd.getTextSize(candidate) <= maxW then
      line = candidate
    else
      if line ~= "" then out[#out + 1] = line end
      while lcd.getTextSize(word) > maxW do
        local n = fitBytes(word, maxW)
        if n >= #word then break end
        out[#out + 1] = word:sub(1, n)
        word = word:sub(n + 1)
      end
      line = word
    end
  end
  if line ~= "" then out[#out + 1] = line end
end

local function clearList(list)
  for i = #list, 1, -1 do list[i] = nil end
end

-- A setting the Apply record holds no row for
local NO_ROWS = {}

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle = nil
  local probing = false
  local unsupported = false       -- the FC refused the command: until Reload
  -- tasks/tune_history.lua's capture: "reading" (a flight since the disarm
  -- not saved yet), "failed" (it gave up until the next disarm), "unread"
  -- (the FC holds a flight this suite refuses to read) or "idle"
  local capture = "idle"
  local toolEnabled = nil
  local mcuId = nil               -- the session's aircraft
  local flights = nil             -- the saved flights, nil until loaded
  local changeLog = nil           -- the Apply record by setting (reader.byKey), loaded with flights
  local loader = nil              -- lib/tune_history_reader.lua while it reads both
  local deferredLoad = false      -- a load (or record-only read) was asked for while the capture is reading
  local selected = 1              -- index into AXES
  local section = SECTION_CHANGES -- compact screens only
  local actions, whys = {}, {}
  local compact = lcd.getWindowSize() < COMPACT_WIDTH
  local link = {connected = false, armed = false, pidProfile = nil, rateProfile = nil}

  -- What paint shows. layout (the wrapped lines) is rebuilt on the next
  -- paint after a change, never on a paint with nothing new. changes and
  -- tune (the tune the advice is for) are what Apply writes and checks.
  -- flownPid, flownRate: the profiles the newest flight names, nil when it does not
  -- name them. Apply holds the FC to these.
  local view = {data = "-", response = "-", stops = "-", actions = {}, whys = {}, layout = nil,
    axis = nil, changes = {}, tune = {}, flownPid = nil, flownRate = nil}

  -- Apply state. applying is set from the press until the wakeup handler
  -- takes applyResult (true, or the error text) set by the MSP callbacks;
  -- applyStage is the progress dialog message, also shown from wakeup.
  local applying = nil
  local applyDialog = nil
  local applyResult = nil
  local applyStage, shownStage = nil, nil
  local applied = {}              -- by axis: written since the flights were loaded
  local saveEnabled = nil

  -- MSP replies and bus events arrive in the background task, where
  -- lcd.invalidate() does not reach this page's window: flag it and
  -- invalidate from our own wakeup (as app/pages/curves.lua and logs.lua do).
  local needsPaint = false
  local function changed()
    view.layout = nil
    needsPaint = true
  end

  local function showOnly(text)
    view.data, view.response, view.stops = text, "-", "-"
    clearList(view.actions)
    clearList(view.whys)
    clearList(view.changes)
    changed()
  end

  -- A flight the FC holds that this suite did not read: "failed" gave up,
  -- "unread" refused the layout. Telling the pilot to fly again would be wrong.
  local function flightNotRead()
    return capture == "failed" or capture == "unread"
  end

  -- No flight saved yet (the FC counted no rate flight at the last disarm,
  -- or none has been read): say so, with the reason, instead of an empty
  -- "0m 00s, 0/5 flights" and the advice for too little data.
  local function showNoFlight()
    view.data, view.response, view.stops = T.noFlight, "-", "-"
    clearList(view.actions)
    clearList(view.whys)
    clearList(view.changes)
    if flightNotRead() then
      view.actions[1] = T.notRead
    else
      view.actions[1] = T.noFlightHint
    end
    changed()
  end

  -- The pilot's own value of one setting on this axis (tune_history.pilotValue()),
  -- following only that setting's rows of the Apply record, on the given PID profile
  local function ownValue(axis, key, value, pidProfile)
    local rows = changeLog and changeLog[axis .. "|" .. key] or NO_ROWS
    return tuneHistory.pilotValue(rows, axis, key, value, pidProfile)
  end

  -- The hint that the advice was flown on other profiles, naming only those the
  -- radio knows: a profile the flight and the telemetry both lack is not named
  local function otherProfileText(pid, rate)
    if pid and rate then return i18nFormat.format(T.otherProfileFmt, pid, rate) end
    if pid then return string.format(T.otherPidFmt, pid) end
    return string.format(T.otherRateFmt, rate)
  end

  local function render()
    if disposed then return end
    if unsupported then showOnly(T.unsupported) return end
    if not mcuId then showOnly(T.noAircraft) return end
    -- The advice would change in a few seconds: show none until it does
    if capture == "reading" then showOnly(T.reading) return end
    if loader then showOnly(T.loading) return end
    if not flights then return end
    if #flights == 0 then showNoFlight() return end

    local axis = AXES[selected][2]
    local a, used, seconds = tuneHistory.aggregate(flights, axis)
    view.data = i18nFormat.format(T.dataFlightsFmt, math.floor(seconds / 60), seconds % 60,
      used, tuneHistory.MAX_FLIGHTS)

    clearList(actions)
    clearList(whys)
    clearList(view.changes)
    -- The profiles the newest flight was flown on, when the radio knew them
    local newest = flights[#flights].axes[axis]
    local knownPid = newest and (newest.pidProfile or 0) > 0 and newest.pidProfile or nil
    local knownRate = newest and (newest.rateProfile or 0) > 0 and newest.rateProfile or nil
    view.flownPid, view.flownRate = knownPid, knownRate
    local flownPid = knownPid or link.pidProfile
    local flownRate = knownRate or link.rateProfile
    local pilotP = ownValue(axis, "P", a.P, flownPid)
    -- The pilot's own F and rates on this axis, followed back the same way (#2788)
    local own = {
      F = ownValue(axis, "F", a.F, flownPid),
      rcRate = ownValue(axis, "rcRate", a.rcRate, flownPid),
      sRate = ownValue(axis, "sRate", a.sRate, flownPid),
    }
    -- Roll under polar cyclic is advised on the Cyclic (pitch) rate bytes (#2639)
    local cyc = nil
    if axis == AXIS_ROLL and a.polar == 1 then cyc = tuneHistory.aggregate(flights, AXIS_PITCH) end
    view.response, view.stops = advise(a, axis, AXES[selected][1], pilotP, actions, whys, view.changes, cyc, own)
    view.axis = axis
    -- The rate bytes Apply holds the FC to are those of the axis the rates were advised on
    local rateSrc = cyc or a
    view.rateAxis = cyc and AXIS_PITCH or axis
    for _, k in ipairs(tuneHistory.TUNE_KEYS) do
      if k == "rcRate" or k == "sRate" then view.tune[k] = rateSrc[k] else view.tune[k] = a[k] end
    end
    clearList(view.actions)
    clearList(view.whys)
    if applied[axis] then
      -- The advice was for the tune just replaced: nothing to do but fly
      clearList(view.changes)
      view.actions[1] = T.applied
    else
      for i = 1, #actions do view.actions[i] = actions[i] end
      for i = 1, #whys do view.whys[i] = whys[i] end
      -- After the changes, so the compact Changes view never cuts it
      if #view.changes > 0 then
        local otherPid = link.pidProfile ~= nil and link.pidProfile ~= flownPid
        local otherRate = link.rateProfile ~= nil and link.rateProfile ~= flownRate
        if not IS_SIM and (otherPid or otherRate) then
          -- Save writes to the active profiles: not the ones this advice is for
          clearList(view.changes)
          view.actions[#view.actions + 1] = otherProfileText(flownPid, flownRate)
        else
          view.actions[#view.actions + 1] = T.applyHint
        end
      end
    end
    if flightNotRead() then table.insert(view.actions, 1, T.notRead) end
    changed()
  end

  local function stopLoad()
    if loader then loader:close() end
    loader = nil
  end

  -- Starts reading the saved flights (unless withFlights is false: the Apply
  -- record only) and the Apply record. Nothing is parsed here: the page's
  -- wakeup steps the reader, a flight per wakeup, and renders once it is done.
  -- load() runs from the open press and from bus handlers, which run inside
  -- the background task's tick, and five flights parsed there in one go took
  -- that tick past Ethos' 20000-instruction limit.
  local function load(withFlights)
    stopLoad()
    if withFlights ~= false then
      flights = nil
      for k in pairs(applied) do applied[k] = nil end
    end
    changeLog = nil
    if mcuId then
      if capture == "reading" then
        -- Reading the files now would be thrown away: render() shows the
        -- capture until it ends. Wait for it, so opening the page, Reload or
        -- a saved flight during a capture parses the flight files once, after
        -- the capture has finished, rather than holding them beside it.
        deferredLoad = true
      else
        deferredLoad = false
        -- flights is still nil when this replaces a read that had not finished
        loader = historyReader.new(mcuId, flights == nil, true)
      end
    else
      deferredLoad = false
    end
    render()
  end

  -- Wakeup side of load()
  local function stepLoad()
    if not loader or not loader:step() then return end
    flights, changeLog = loader.flights or flights, loader.byKey
    loader = nil
    render()
  end

  -- reason true is the FC's MSP error reply, the only answer that means the
  -- firmware lacks the command. Any other reason is the link: the saved
  -- flights do not need it.
  local function onProbeData()
    probing = false
  end

  local function onProbeError(reason)
    probing = false
    if disposed or reason ~= true then return end
    unsupported = true
    render()
  end

  -- The probe runs once per aircraft, and only once the firmware version is known
  -- (issue #2579). Firmware older than the Tune Advisor is shown as unsupported
  -- without any request; an unknown version waits.
  local fcVersion = nil
  local probedFor = nil

  local function probe()
    -- The capture owns the MSP queue while it reads and paces its requests so
    -- telemetry keeps flowing; a probe would compete with them for the same
    -- command. It is asked once the capture ends (onCaptureState).
    if disposed or probing or not mcuId or probedFor == mcuId or capture == "reading" then return end
    local support = tuneAdvisor.supportFor(fcVersion)
    if support == false then
      probedFor = mcuId
      if not unsupported then
        unsupported = true
        render()
      end
      return
    end
    if support ~= true then return end
    probedFor = mcuId
    probing = true
    bus.publish("msp.request", tuneAdvisor.buildReadMessage(1, onProbeData, onProbeError))
  end

  local function onSession(snapshot)
    if disposed then return end
    local profileChanged = false
    if snapshot then
      link.connected = snapshot.connected == true
      link.armed = snapshot.isArmed == true
      profileChanged = link.pidProfile ~= snapshot.pidProfile or link.rateProfile ~= snapshot.rateProfile
      link.pidProfile, link.rateProfile = snapshot.pidProfile, snapshot.rateProfile
      if snapshot.fcVersion ~= nil then fcVersion = snapshot.fcVersion end
    end
    -- A link loss keeps the aircraft: its saved flights do not need the link
    local nextMcuId = snapshot and snapshot.mcuId or nil
    if nextMcuId == nil or nextMcuId == mcuId then
      -- Whether the advice can be saved depends on the active profiles
      if profileChanged then render() end
      probe()
      return
    end
    mcuId = nextMcuId
    probedFor = nil
    unsupported = false
    load()
    probe()
  end

  local function onSaved(savedMcuId)
    if disposed or savedMcuId ~= mcuId then return end
    load()
  end

  local function onCaptureState(nextState)
    if disposed or nextState == capture then return end
    local wasReading = capture == "reading"
    capture = nextState
    if nextState == "reading" then
      -- Stop a read that is still going, and let it start again when the
      -- capture ends: the advice is hidden until then.
      if loader then
        stopLoad()
        deferredLoad = true
      end
      render()
      return
    end
    if wasReading and deferredLoad then
      deferredLoad = false
      -- false keeps flights and applied when this was the Apply record's read.
      -- A full load() that cleared them before deferring reads them again here
      -- because flights is nil.
      load(false)                   -- renders
    else
      render()
    end
    if wasReading then probe() end
  end

  local function unsubscribe()
    bus.unsubscribe("session.update", onSession)
    bus.unsubscribe("tune_history.saved", onSaved)
    bus.unsubscribe("tune_history.state", onCaptureState)
  end

  local function clear()
    if disposed or not mcuId then return end
    tuneHistory.erase(mcuId)
    -- The FC is asked to clear only when its firmware has the command (issue #2579).
    if tuneAdvisor.supportFor(fcVersion) == true then
      bus.publish("msp.request", tuneAdvisor.buildClearMessage(nil, nil))
    end
    load()
  end

  -- Apply (header Save). Each step runs from the previous one's MSP reply;
  -- any failure ends it through finish(), and the wakeup handler reports.
  -- The write checks the PID profile the advice was made on, so an unknown
  -- profile cannot be recorded against the Apply.
  local function canApply()
    return not applying and not unsupported and mcuId ~= nil and link.connected
      and not link.armed and capture ~= "reading" and #view.changes > 0
      and link.pidProfile ~= nil
  end

  local function finish(result)
    if disposed or not applying or applyResult ~= nil then return end
    applyResult = result
  end

  -- Reads every source into `into`; fails with errText on an error or a
  -- reply too short to hold every field
  local function readAll(index, into, errText, onDone)
    if disposed or not applying or applyResult ~= nil then return end
    local source = SOURCES[index]
    if not source then onDone() return end
    local msg = source.codec.buildReadMessage(function(data)
      into[source.key] = data
      readAll(index + 1, into, errText, onDone)
    end, function() finish(errText) end)
    local decode = msg.processReply
    msg.processReply = function(self, buf)
      if type(buf) ~= "table" or #buf < source.minBytes then finish(errText) return end
      decode(self, buf)
    end
    bus.publish("msp.request", msg)
  end

  -- The FC writes a PID or rate record into whichever profile is active when
  -- the write arrives, so the profiles are asked of the FC (MSP_STATUS: the
  -- telemetry value can lag or be absent) before the reads, before each write,
  -- before the EEPROM commit and after the read-back (issue #2808). The first
  -- answer must be the profiles the advice was made on, and every later one
  -- the same as the first. failText ends the Apply when the FC does not
  -- answer, changedText when the profiles differ.
  local function checkProfiles(failText, changedText, onSame)
    if disposed or not applying or applyResult ~= nil then return end
    local msg = statusMsp.buildReadMessage(function(status)
      if disposed or not applying or applyResult ~= nil then return end
      local pid = status.current_pid_profile_index + 1
      local rate = status.current_control_rate_profile_index + 1
      if applying.fcPid == nil then
        -- The simulator's MSP_STATUS fixture is not its telemetry profile
        if not IS_SIM and (pid ~= applying.pidProfile
            or (applying.rateProfile ~= nil and rate ~= applying.rateProfile)) then
          finish(changedText)
          return
        end
        applying.fcPid, applying.fcRate = pid, rate
      elseif pid ~= applying.fcPid or rate ~= applying.fcRate then
        finish(changedText)
        return
      end
      onSame()
    end, function() finish(failText) end)
    local decode = msg.processReply
    msg.processReply = function(self, buf)
      if type(buf) ~= "table" or #buf < STATUS_MIN_BYTES then finish(failText) return end
      decode(self, buf)
    end
    bus.publish("msp.request", msg)
  end

  local function verify()
    if disposed or not applying then return end
    applyStage = T.stageVerify
    local readBack = {}
    readAll(1, readBack, T.errVerify, function()
      -- A read-back from another profile confirms nothing
      checkProfiles(T.errVerify, T.errVerify, function()
        if not IS_SIM then
          for _, c in ipairs(applying.changes) do
            local src, field = fcField(c.key, c.axis or applying.axis)
            if readBack[src][field] ~= c.to then finish(T.errVerify) return end
          end
        end
        finish(true)
      end)
    end)
  end

  local function write()
    local data, axis = applying.data, applying.axis
    -- The FC must still hold the tune the advice was worked out for
    if link.armed then finish(T.errArmed) return end
    if link.pidProfile ~= applying.linkPid or link.rateProfile ~= applying.linkRate then
      finish(T.errChanged) return
    end
    for k, value in pairs(applying.tune) do
      -- The rate bytes are those of the rate axis (the Cyclic axis under polar cyclic, #2639)
      local ax = (k == "rcRate" or k == "sRate") and (applying.rateAxis or axis) or axis
      local src, field = fcField(k, ax)
      if data[src][field] ~= value then finish(T.errChanged) return end
    end
    local dirty = {}
    for _, c in ipairs(applying.changes) do
      local ax = c.axis or axis
      local src, field = fcField(c.key, ax)
      if data[src][field] ~= c.from or not inRange(c.key, ax, c.to, applying.tune.ratesType) then
        finish(T.errChanged)
        return
      end
      data[src][field] = c.to
      dirty[src] = true
    end

    applyStage = T.stageWrite
    -- Until the first write is sent, a stop changes nothing
    local sent = false
    -- Each write leaves the queue once (maxRetries = 0) and is resent from
    -- here, after the profiles are checked again: the queue's own resend, up
    -- to seconds later, could reach a profile selected since the check.
    local function writeNext(index, attempt)
      if disposed or not applying then return end
      local source = SOURCES[index]
      if not source then
        -- Every write was acknowledged: the FC holds the changes from here on,
        -- whatever the commit and the read-back answer (issue #2837)
        applying.allWritten = true
        checkProfiles(T.errWrite, T.errSwitched, function()
          applyStage = T.stageSave
          -- A failed commit is not a failed save (issue #2829): its answer
          -- can be lost after the FC stored the values, and an armed FC that
          -- refuses it marks the config dirty and stores it at the disarm.
          bus.publish("msp.request", eeprom.buildWriteMessage(verify, function()
            finish(T.errSave)
          end))
        end)
        return
      end
      if not dirty[source.key] then writeNext(index + 1, 1) return end
      checkProfiles(sent and T.errWrite or T.errRead, sent and T.errSwitched or T.errChanged, function()
        sent = true
        local msg = source.codec.buildWriteMessage(data[source.key],
          function() writeNext(index + 1, 1) end,
          function()
            if attempt < WRITE_ATTEMPTS then writeNext(index, attempt + 1) else finish(T.errWrite) end
          end)
        msg.maxRetries = 0
        bus.publish("msp.request", msg)
      end)
    end
    writeNext(1, 1)
  end

  local function apply()
    if disposed or not canApply() then return end
    local tune, changes = {}, {}
    for k, v in pairs(view.tune) do tune[k] = v end
    for i, c in ipairs(view.changes) do changes[i] = c end
    -- The FC must be on the profiles the newest flight names, whatever the telemetry
    -- says or lacks: the first MSP_STATUS check holds it to them. Profiles the flight
    -- does not name are the active ones, as before. linkPid and linkRate are the
    -- telemetry's, which must not change while the Apply runs.
    applying = {axis = view.axis, rateAxis = view.rateAxis, tune = tune, changes = changes, data = {},
      pidProfile = view.flownPid or link.pidProfile, rateProfile = view.flownRate or link.rateProfile,
      linkPid = link.pidProfile, linkRate = link.rateProfile}
    applyResult = nil
    applyStage, shownStage = T.stageRead, T.stageRead
    applyDialog = progressDialog.open({title = PAGE_TITLE, message = T.stageRead})
    checkProfiles(T.errRead, T.errChanged, function()
      readAll(1, applying.data, T.errRead, write)
    end)
  end

  local function confirmApply()
    if not canApply() then return end
    local lines = {}
    for i, c in ipairs(view.changes) do lines[i] = c.text end
    lines[#lines + 1] = ""
    lines[#lines + 1] = T.applyPrompt
    form.openDialog({
      title = PAGE_TITLE,
      message = table.concat(lines, "\n"),
      buttons = {
        {label = BTN_OK, action = function() apply(); return true end},
        {label = BTN_CANCEL, action = function() return true end},
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  local function closeApplyDialog()
    if not applyDialog then return end
    applyDialog:close(true)         -- now: the outcome dialog follows at once
    applyDialog = nil
  end

  -- Wakeup side of Apply: the dialog's stage text and the outcome
  local function updateApply()
    if applyDialog and shownStage ~= applyStage then
      shownStage = applyStage
      applyDialog:message(applyStage)
    end
    if applyResult == nil then return end
    local result, done = applyResult, applying
    applyResult, applying = nil, nil
    closeApplyDialog()
    -- The FC write has already succeeded; a record that cannot be written is
    -- reported, not rolled back.
    local recorded = true
    if result == true or done.allWritten then
      -- Recorded once every write was acknowledged, also when the commit or the
      -- read-back then failed: the commit's answer can be lost after the FC stored
      -- the values, and an armed FC stores them at the disarm. Without the record
      -- the next advice took the advised values as the pilot's own (issue #2837).
      -- A row the FC did not keep costs nothing: pilotValue() stops at a row that
      -- does not end at the current value.
      recorded = tuneHistory.logChanges(mcuId, done.axis, done.changes, done.pidProfile) == true
      if result == true then applied[done.axis] = true end
      -- The record is read again over the next wakeups, as on open
      load(false)
    end
    local message = result
    if result == true then
      message = recorded and T.applied or T.appliedNotRecorded
    end
    -- Give the form its focus back before the outcome dialog opens: Ethos drops
    -- it when the progress dialog closes (app/header.lua). Done after the
    -- dialog opens, it moved focus to the header behind the dialog, and on a
    -- radio without a touch screen (X14) its OK could then not be reached: the
    -- encoder moved the page's focus and Enter pressed Save under the dialog.
    if headerHandle then headerHandle.focusMenu() end
    form.openDialog({
      title = PAGE_TITLE,
      message = message,
      buttons = {{label = BTN_OK, action = function() return true end}},
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  local function confirmClear()
    form.openDialog({
      title = PAGE_TITLE,
      message = T.clearPrompt,
      buttons = {
        {label = BTN_OK, action = function() clear(); return true end},
        {label = BTN_CANCEL, action = function() return true end},
      },
      wakeup = function() end,
      paint = function() end,
    })
  end

  local function goBack()
    disposed = true
    unsubscribe()
    stopLoad()
    closeApplyDialog()
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setPaintHandler then opts.setPaintHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    unloadPageModules()
    if opts.onBack then opts.onBack() end
  end

  local function buildLayout(w, showing)
    local layout = {}
    local valueX = math.floor(w * VALUE_COL)
    local indent = PAD_X * 2
    local wrapW = w - PAD_X - indent - PAD_X
    local wrapped = {}

    local function pair(label, value)
      layout[#layout + 1] = {kind = "pair", text = label, value = value, x = PAD_X, valueX = valueX}
    end
    -- The heading is left out on compact screens: the selector names the section
    local function section(title, items, kind, withHeading)
      if #items == 0 then return end
      layout[#layout + 1] = {kind = withHeading and "heading" or "rule", text = title, x = PAD_X}
      for _, s in ipairs(items) do
        clearList(wrapped)
        wrapInto(wrapped, s, wrapW)
        for _, line in ipairs(wrapped) do
          layout[#layout + 1] = {kind = kind, text = line, x = PAD_X + indent}
        end
      end
    end

    pair(T.data, view.data)
    pair(T.response, view.response)
    pair(T.stops, view.stops)
    -- Compact screens: Changes shows the reasons too, as far as they fit
    -- (paint marks the rest with "..."); Why shows only the reasons, in full.
    if not compact or showing == SECTION_CHANGES then
      section(T.changes, view.actions, "action", true)
      section(T.why, view.whys, "why", true)
    else
      section(T.why, view.whys, "why", false)
    end
    return layout
  end

  local function paint()
    if disposed then return end
    local w, h = lcd.getWindowSize()
    lcd.font(FONT_S)
    if not view.layout then view.layout = buildLayout(w, section) end

    local c = colors()
    local _, textH = lcd.getTextSize("Ag")
    local lineH = textH + (compact and LINE_PAD_COMPACT or LINE_PAD)
    local y = form.height() + (compact and 3 or 6)

    for i, item in ipairs(view.layout) do
      if item.kind == "heading" or item.kind == "rule" then
        y = y + math.floor(lineH * SECTION_GAP)
        lcd.color(c.rule)
        lcd.drawLine(PAD_X, y - 3, w - PAD_X, y - 3)
      end
      -- Out of room: the last line that fits says so instead, rather than
      -- showing some reasons and silently dropping the rest. In the compact
      -- Changes view it points at the Why view, which shows them all.
      if y + lineH > h then break end
      if i < #view.layout and y + 2 * lineH > h then
        lcd.color(c.muted)
        lcd.drawText(item.x, y, (compact and section == SECTION_CHANGES) and T.moreWhy or OVERFLOW_MARK, LEFT)
        break
      end
      if item.kind == "rule" then
        -- divider only; the next item takes this y
      elseif item.kind == "pair" then
        lcd.color(c.muted)
        lcd.drawText(item.x, y, item.text, LEFT)
        lcd.color(c.text)
        lcd.drawText(item.valueX, y, item.value, LEFT)
      else
        lcd.color(item.kind == "heading" and c.accent or item.kind == "action" and c.text or c.muted)
        lcd.drawText(item.x, y, item.text, LEFT)
      end
      if item.kind ~= "rule" then y = y + lineH end
    end
  end

  form.clear()
  headerHandle = header.build(PAGE_TITLE, {
    onBack = goBack,
    onSave = confirmApply,
    onReload = function()
      unsupported = false         -- ask again, e.g. after a firmware update
      load()                      -- waits for the capture when it is reading
      probe()
      if headerHandle then headerHandle.focusReload() end
    end,
    toolIcon = "app/gfx/nav/erase.png",
    onTool = confirmClear,
  })

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      unsubscribe()
      stopLoad()
      closeApplyDialog()
      applying = nil
      flights = nil
      changeLog = nil
      view.layout = nil
      unloadPageModules()
    end)
  end
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      stepLoad()
      updateApply()
      local canSave = canApply()
      if saveEnabled ~= canSave then
        saveEnabled = canSave
        headerHandle.setSaveEnabled(canSave)
      end
      -- Erasing mid-capture would race the flight being saved
      local canClear = capture ~= "reading"
      if toolEnabled ~= canClear then
        toolEnabled = canClear
        headerHandle.setToolEnabled(canClear)
      end
      if needsPaint then
        needsPaint = false
        if lcd.invalidate then lcd.invalidate() end
      end
    end)
  end
  if opts.setPaintHandler then opts.setPaintHandler(paint) end

  local function onAxis(value)
    for i, entry in ipairs(AXES) do
      if entry[2] == value then selected = i end
    end
    render()
  end

  local axisLine = form.addLine(T.axis)
  if compact then
    -- Two equal selectors right of the label, split by hand from one slot
    local row = form.getFieldSlots(axisLine, {0})[1]
    local right = row.x + row.w
    local left = math.floor(right * 0.25)
    local gap = 8
    local w = math.floor((right - left - gap) / 2)
    local slots = {
      {x = left, y = row.y, w = w, h = row.h},
      {x = left + w + gap, y = row.y, w = right - left - w - gap, h = row.h},
    }
    form.addChoiceField(axisLine, slots[1], AXES, function() return AXES[selected][2] end, onAxis)
    form.addChoiceField(axisLine, slots[2], {{T.changesShort, SECTION_CHANGES}, {T.why, SECTION_WHY}},
      function() return section end,
      function(value) section = value; changed() end)
  else
    form.addChoiceField(axisLine, nil, AXES, function() return AXES[selected][2] end, onAxis)
  end

  changed()
  -- Retained: this delivers the capture's current state now, before the
  -- retained session.update below can start a read or a probe during a capture.
  bus.subscribe("tune_history.state", onCaptureState)
  -- session.update is retained: this delivers the current aircraft now
  bus.subscribe("session.update", onSession)
  bus.subscribe("tune_history.saved", onSaved)
  if not mcuId then render() end
end

return {open = open}
