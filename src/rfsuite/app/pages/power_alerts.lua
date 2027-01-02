-- Setup -> Power -> Alerts page.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local modelPreferences = requireModule("lib/model_preferences.lua")
local settingsSave = requireModule("app/settings_save.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")
local settingsStore = requireModule("lib/settings_store.lua")

local PAGE_TITLE = "@i18n(app.modules.power.alert_name)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.modules.power.save_alerts_prompt)@"
local MSG_RELOAD_TITLE = "@i18n(reload)@"
local MSG_RELOAD_BODY = "@i18n(app.modules.power.reload_alerts_prompt)@"

-- The ESC temperature levels are kept in Celsius, as the flight controller reports them. On a radio
-- set to Fahrenheit they are shown and typed in Fahrenheit, the range converted too (as on the
-- Audio > Events pages).
local function celsiusToFahrenheit(celsius) return celsius * 1.8 + 32 end
local function fahrenheitToCelsius(fahrenheit) return (fahrenheit - 32) / 1.8 end

local function copyAlerts(alerts)
  return {
    flighttime = alerts and alerts.flighttime or 300,
    becAlert = alerts and alerts.becAlert == true,
    rxAlert = alerts and alerts.rxAlert == true,
    becalertvalue = alerts and alerts.becalertvalue or 6.5,
    rxalertvalue = alerts and alerts.rxalertvalue or 7.5,
    escTempWarn = alerts and alerts.escTempWarn or 90,
    escTempCritical = alerts and alerts.escTempCritical or 110,
  }
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle = nil
  local sessionHandler = nil
  local loaded = false
  local mcuId = nil
  local prefs = nil
  local prefsFile = nil
  local alerts = copyAlerts()
  local originalAlerts = copyAlerts()
  local fields = {}
  local fahrenheit = settingsStore.temperatureUnit(settingsStore.load()) == 1

  local function isDirty()
    return alerts.flighttime ~= originalAlerts.flighttime
      or alerts.becAlert ~= originalAlerts.becAlert
      or alerts.rxAlert ~= originalAlerts.rxAlert
      or alerts.becalertvalue ~= originalAlerts.becalertvalue
      or alerts.rxalertvalue ~= originalAlerts.rxalertvalue
      or alerts.escTempWarn ~= originalAlerts.escTempWarn
      or alerts.escTempCritical ~= originalAlerts.escTempCritical
  end

  local function updateEnabled()
    local enabled = loaded and mcuId ~= nil
    if fields.flighttime and fields.flighttime.enable then fields.flighttime:enable(enabled) end
    if fields.becAlertSwitch and fields.becAlertSwitch.enable then fields.becAlertSwitch:enable(enabled) end
    if fields.rxAlertSwitch and fields.rxAlertSwitch.enable then fields.rxAlertSwitch:enable(enabled) end
    if fields.becAlert and fields.becAlert.enable then fields.becAlert:enable(enabled and alerts.becAlert) end
    if fields.rxAlert and fields.rxAlert.enable then fields.rxAlert:enable(enabled and alerts.rxAlert) end
    if headerHandle then
      headerHandle.setReloadEnabled(mcuId ~= nil)
      headerHandle.setSaveEnabled(enabled and isDirty())
    end
  end

  local function loadLocal()
    if not mcuId then
      loaded = false
      prefs = nil
      prefsFile = nil
      alerts = copyAlerts()
      originalAlerts = copyAlerts()
      updateEnabled()
      return
    end
    prefs, prefsFile = modelPreferences.load(mcuId)
    alerts = copyAlerts(modelPreferences.powerAlerts(prefs))
    originalAlerts = copyAlerts(alerts)
    loaded = true
    updateEnabled()
    if form.invalidate then form.invalidate() end
  end

  local function leave()
    if disposed then return end
    disposed = true
    if sessionHandler then bus.unsubscribe("session.update", sessionHandler) end
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    prefs = nil
    prefsFile = nil
    alerts = nil
    originalAlerts = nil
    fields = nil
    if opts.onBack then opts.onBack() end
  end

  -- The session's copy of the file's alerts. Its cache must hold what the file holds, or its next
  -- save writes the old alerts back (#3066).
  local function publishAlerts(values)
    bus.publish("model.power_alerts.update", {
      mcuId = mcuId,
      alerts = copyAlerts(values),
    })
  end

  local function save(focusFn)
    if disposed or not loaded or not mcuId then return end
    -- The file as it is now, not the copy read when the page opened: the session writes stats and
    -- the craft name to the same file while the page is open, and the save writes the whole file.
    prefs, prefsFile = modelPreferences.load(mcuId)
    prefs = modelPreferences.setPowerAlerts(prefs, alerts)
    -- What the file will hold: model_preferences raises a critical level below the warning level,
    -- and the page must not keep the typed value that is no longer on disk.
    local stored = copyAlerts(modelPreferences.powerAlerts(prefs))
    -- The session's copy takes the stored alerts before the file is written, so a save cut off at
    -- the write does not leave the copy with the old ones (#3066). The alerts carry the flight time
    -- too, so the session's copy needs no separate timer update, which would write the file again.
    publishAlerts(stored)
    local ok, saved = pcall(modelPreferences.save, prefsFile, prefs)
    if not ok or not saved then
      -- A refused or interrupted write leaves the file as it was: the copy goes back to the previous
      -- alerts, and the page stays dirty (#2545).
      publishAlerts(originalAlerts)
      settingsSave.reportFailure(focusFn)
      return
    end
    alerts = copyAlerts(stored)
    originalAlerts = copyAlerts(alerts)
    updateEnabled()
    if form.invalidate then form.invalidate() end
    if focusFn then focusFn() end
  end

  local function confirmSave(focusFn)
    if not isDirty() then
      if focusFn then focusFn() end
      return
    end
    form.openDialog({
      title = MSG_SAVE_TITLE,
      message = MSG_SAVE_BODY,
      buttons = {
        {label = BTN_OK, action = function() save(focusFn); return true end},
        {label = BTN_CANCEL, action = function() if focusFn then focusFn() end; return true end},
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  local function confirmReload(focusFn)
    form.openDialog({
      title = MSG_RELOAD_TITLE,
      message = MSG_RELOAD_BODY,
      buttons = {
        {label = BTN_OK, action = function() loadLocal(); if focusFn then focusFn() end; return true end},
        {label = BTN_CANCEL, action = function() if focusFn then focusFn() end; return true end},
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  local function onSessionUpdate(snapshot)
    if disposed then return end
    local nextMcuId = snapshot and snapshot.mcuId or nil
    if nextMcuId ~= mcuId then
      mcuId = nextMcuId
      loadLocal()
      return
    end
    if not isDirty() and snapshot and snapshot.timerTarget then
      alerts.flighttime = tonumber(snapshot.timerTarget) or 300
      originalAlerts = copyAlerts(alerts)
      loaded = true
      updateEnabled()
      if form.invalidate then form.invalidate() end
    end
  end

  form.clear()
  -- Back with unsaved changes asks first (issue #2504): Save saves and keeps the page,
  -- Discard leaves it, Stay keeps it.
  local function goBack()
    if disposed then return end
    if isDirty() then
      form.openDialog(leaveConfirm.args({
        canSave = true,
        save = function() save(nil) end,
        discard = function() leave() end,
        focus = function()
          if headerHandle and headerHandle.focusSave then
            headerHandle.focusSave()
          end
        end,
      }))
      return
    end
    leave()
  end

  headerHandle = header.build(PAGE_TITLE, {
    onBack = goBack,
    onSave = function() confirmSave(headerHandle and headerHandle.focusSave) end,
    onReload = function() confirmReload(headerHandle and headerHandle.focusReload) end,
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
      if sessionHandler then bus.unsubscribe("session.update", sessionHandler) end
      prefs = nil
      prefsFile = nil
      alerts = nil
      originalAlerts = nil
      fields = nil
    end)
  end
  if opts.setWakeupHandler then opts.setWakeupHandler(updateEnabled) end

  local line = form.addLine("@i18n(app.modules.power.timer)@")
  fields.flighttime = form.addNumberField(line, nil, 0, 3600, function()
    return alerts and alerts.flighttime or 300
  end, function(value)
    if not alerts then return end
    alerts.flighttime = value or 300
    updateEnabled()
  end)
  if fields.flighttime and fields.flighttime.suffix then fields.flighttime:suffix("s") end

  -- Each voltage alert has its own switch and its own threshold, as in Audio > Events before
  -- (issue #2880). The threshold is greyed out while its switch is off.
  line = form.addLine("@i18n(app.modules.settings.bec_voltage_alert)@")
  fields.becAlertSwitch = form.addBooleanField(line, nil, function()
    return alerts and alerts.becAlert == true
  end, function(value)
    if not alerts then return end
    alerts.becAlert = value == true
    updateEnabled()
  end)

  line = form.addLine("@i18n(app.modules.power.bec_voltage_alert)@")
  fields.becAlert = form.addNumberField(line, nil, 30, 150, function()
    local value = alerts and alerts.becalertvalue or 6.5
    return math.floor((value * 10) + 0.5)
  end, function(value)
    if not alerts then return end
    alerts.becalertvalue = (value or 65) / 10
    updateEnabled()
  end)
  if fields.becAlert then
    if fields.becAlert.decimals then fields.becAlert:decimals(1) end
    if fields.becAlert.suffix then fields.becAlert:suffix("V") end
  end

  line = form.addLine("@i18n(app.modules.settings.rx_voltage_alert)@")
  fields.rxAlertSwitch = form.addBooleanField(line, nil, function()
    return alerts and alerts.rxAlert == true
  end, function(value)
    if not alerts then return end
    alerts.rxAlert = value == true
    updateEnabled()
  end)

  line = form.addLine("@i18n(app.modules.power.rx_voltage_alert)@")
  fields.rxAlert = form.addNumberField(line, nil, 30, 150, function()
    local value = alerts and alerts.rxalertvalue or 7.5
    return math.floor((value * 10) + 0.5)
  end, function(value)
    if not alerts then return end
    alerts.rxalertvalue = (value or 75) / 10
    updateEnabled()
  end)
  if fields.rxAlert then
    if fields.rxAlert.decimals then fields.rxAlert:decimals(1) end
    if fields.rxAlert.suffix then fields.rxAlert:suffix("V") end
  end

  -- The ESC temperature levels: the alert itself is switched on in Audio > Events, its levels are
  -- the model's own (issue #2880). Warning speaks; Critical speaks and vibrates.
  local function shownTemperature(celsius)
    if fahrenheit then return math.floor(celsiusToFahrenheit(celsius) + 0.5) end
    return celsius
  end
  -- Stored to one decimal, as lib/model_preferences.lua keeps it.
  local function storedTemperature(value)
    if fahrenheit then return math.floor(fahrenheitToCelsius(value) * 10 + 0.5) / 10 end
    return value
  end

  line = form.addLine("@i18n(app.modules.power.esc_temp_warning)@")
  local tempMin = shownTemperature(60)
  local tempMax = shownTemperature(300)
  fields.escTempWarn = form.addNumberField(line, nil, tempMin, tempMax, function()
    return shownTemperature(alerts and alerts.escTempWarn or 90)
  end, function(value)
    if not alerts then return end
    alerts.escTempWarn = storedTemperature(value or shownTemperature(90))
    updateEnabled()
  end)
  if fields.escTempWarn and fields.escTempWarn.suffix then
    fields.escTempWarn:suffix(fahrenheit and "°F" or "°C")
  end

  line = form.addLine("@i18n(app.modules.power.esc_temp_critical)@")
  fields.escTempCritical = form.addNumberField(line, nil, tempMin, tempMax, function()
    return shownTemperature(alerts and alerts.escTempCritical or 110)
  end, function(value)
    if not alerts then return end
    alerts.escTempCritical = storedTemperature(value or shownTemperature(110))
    updateEnabled()
  end)
  if fields.escTempCritical and fields.escTempCritical.suffix then
    fields.escTempCritical:suffix(fahrenheit and "°F" or "°C")
  end

  sessionHandler = bus.subscribe("session.update", onSessionUpdate)
  updateEnabled()
end

return {open = open}
