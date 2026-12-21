-- The one FC alert the pilot is shown: main power lost, connected to
-- firmware this suite does not support, or the highest-priority FC status
-- alert from lib/system_alerts.lua (with "(+N)" for the others).
--
-- Shared by the two places it is shown, so they always agree:
--   - tasks/status_toasts.lua puts it in an Ethos system toast (system.toast,
--     Ethos 26.2+) from the background task, so it shows on any screen and
--     without the dashboard;
--   - widgets/dashboard.lua's drawFooterAlert() draws it as the footer banner
--     on radios without system.toast.
--
-- `state` is a session snapshot ("session.update") or the dashboard widget,
-- which carry the same field names. current() is called from paint, so it
-- allocates only when the alert changes.

if package.loaded["rfsuite.lib.status_alert"] then
  return package.loaded["rfsuite.lib.status_alert"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()

local systemAlerts = nil
local mspApiVersion = nil

local statusAlert = {}

-- Ethos 26.2.0 and later: system.toast(text[, color[, duration]]).
function statusAlert.toastAvailable()
  return type(system) == "table" and type(system.toast) == "function"
end

local MAIN_POWER_LOST = {
  id = "main_power_lost",
  critical = true,
  text = "@i18n(app.msg_main_power_lost_banner)@",
}

-- Rebuilt only when the reported API version changes.
local apiEntry = {id = "api_version", critical = true, text = nil}
local apiMajor, apiMinor = nil, nil

local function apiVersionText(major, minor)
  mspApiVersion = mspApiVersion or requireModule("lib/msp_api_version.lua")
  local reason, familyName = mspApiVersion.classifyUnsupported(major, minor)
  if not reason then return nil end
  local version = tostring(major) .. "." .. tostring(minor)
  if reason == "invalid" then
    if familyName then
      return "@i18n(widgets.dashboard.startup_invalid_device)@: " .. familyName .. " (MSP " .. version .. ")"
    end
    return "@i18n(widgets.dashboard.startup_invalid_device)@ (MSP " .. version .. ")"
  end
  return "@i18n(widgets.dashboard.startup_unsupported_version)@ (MSP " .. version .. ")"
end

-- Rebuilt only when the top rule or the count of active rules changes.
local statusEntry = {id = nil, critical = false, text = nil}
local statusRule, statusCount = nil, 0

-- The alert to show, or nil. The returned table is reused: read it, don't
-- keep it. Its text changes whenever what is shown changes (including the
-- "(+N)" count), so callers can compare texts to see a change.
function statusAlert.current(state)
  if state == nil or state.connected ~= true then return nil end

  -- Main power lost outranks the firmware warning and the FC status alerts:
  -- the flight pack is gone while the receiver still runs on backup power
  -- (#2358).
  if state.mainPowerLost == true then return MAIN_POWER_LOST end

  if state.apiVersionSupported == false then
    local major, minor = state.apiVersionMajor, state.apiVersionMinor
    if major ~= apiMajor or minor ~= apiMinor then
      apiMajor, apiMinor = major, minor
      apiEntry.text = apiVersionText(major, minor)
    end
    if apiEntry.text then return apiEntry end
  end

  if state.systemStatus == nil and state.systemConfig == nil then return nil end
  systemAlerts = systemAlerts or requireModule("lib/system_alerts.lua")
  local rule, count = systemAlerts.topBanner(state.systemStatus, state.systemConfig)
  if rule == nil then return nil end

  if rule ~= statusRule or count ~= statusCount then
    statusRule, statusCount = rule, count
    statusEntry.id = rule.id
    statusEntry.critical = rule.level == systemAlerts.LEVEL.CRITICAL
    statusEntry.text = count > 1 and (rule.text .. " (+" .. (count - 1) .. ")") or rule.text
  end
  return statusEntry
end

package.loaded["rfsuite.lib.status_alert"] = statusAlert
return statusAlert
