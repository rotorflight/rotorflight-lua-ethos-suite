-- FC alerts as Ethos system toasts (system.toast, Ethos 26.2+).
--
-- The dashboard used to be the only place an FC alert was shown (its footer
-- banner), so a pilot on another screen, or with a dashboard that failed to
-- load, saw nothing. The background task runs regardless, so on radios with
-- system.toast it shows the same alert (lib/status_alert.lua) as a toast at
-- the bottom of whatever screen is up, and the dashboard stops drawing the
-- banner. Radios without system.toast keep the banner, and the background
-- task does not load this one there (tasks/background.lua, #2976).
--
-- A toast is temporary (at most 10 s) and a new one replaces the last, while
-- the banner stayed up as long as its condition held. So:
--   - an alert is toasted when it appears or changes (a different top alert,
--     or a different "(+N)" count), once it has held for HOLD_S so a
--     flickering condition doesn't spam the screen;
--   - a critical alert that is still active is toasted again every
--     CRITICAL_REPEAT_S; a warning is shown once per appearance;
--   - an alert that clears and comes back is toasted again.
-- "Background task not running" stays a dashboard banner: with the task
-- down, nothing could toast it.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local statusAlert = requireModule("lib/status_alert.lua")

local HOLD_S = 0.5
local CRITICAL_REPEAT_S = 30
local CRITICAL_DURATION_MS = 10000 -- the longest toast Ethos shows
local WARNING_DURATION_MS = 6000

local statusToasts = {}

local session = nil
local pendingText, pendingSince = nil, 0
local shownText, shownAt = nil, 0

-- Same colours as the dashboard banner; Ethos picks black or white text for
-- contrast. Resolved on first use, as lcd may not be ready at load.
local criticalColor, warningColor = nil, nil

local function colorFor(critical)
  if not criticalColor and lcd and lcd.RGB then
    criticalColor = lcd.RGB(180, 20, 20)
    warningColor = lcd.RGB(230, 150, 0)
  end
  if critical then return criticalColor end
  return warningColor
end

local function showToast(alert)
  local duration = alert.critical and CRITICAL_DURATION_MS or WARNING_DURATION_MS
  local color = colorFor(alert.critical)
  local ok, err
  if color then
    ok, err = pcall(system.toast, alert.text, color, duration)
  else
    ok, err = pcall(system.toast, alert.text)
  end
  if not ok then print("[status_toasts] system.toast failed: " .. tostring(err)) end
end

function statusToasts.wakeup()
  local now = os.clock()
  local alert = statusAlert.current(session)
  local text = alert and alert.text

  if text ~= pendingText then
    pendingText, pendingSince = text, now
    return
  end
  if text == nil then
    shownText = nil
    return
  end
  if now - pendingSince < HOLD_S then return end

  if text ~= shownText or (alert.critical and now - shownAt >= CRITICAL_REPEAT_S) then
    shownText, shownAt = text, now
    showToast(alert)
  end
end

local function onSessionUpdate(snapshot)
  session = snapshot
end

bus.subscribe("session.update", onSessionUpdate)

return statusToasts
