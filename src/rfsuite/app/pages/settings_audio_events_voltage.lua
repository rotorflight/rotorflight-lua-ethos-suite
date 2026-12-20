-- Settings -> Audio -> Events -> Voltage.
--
-- One category of app/pages/settings_audio_events.lua as it stood before
-- issue #2308: the pack voltage alert with its repeat interval, plus the BEC
-- and RX alerts with their thresholds. The three used to sit in two expansion
-- panels on the one long form; they share a page here because they are all
-- "this rail has dropped below X" and each threshold belongs to the toggle
-- above it.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local common = requireModule("app/pages/settings_audio_events_common.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.voltage)@"

-- What the low-voltage callout speaks once it fires (issue #2309). Values are
-- stored as numbers because the store holds scalars; 0 keeps the alert-only
-- tone the suite had before this option existed.
local VOLTAGE_CALLOUT_CHOICES = {
  {"@i18n(app.modules.settings.voltage_callout_none)@", 0},
  {"@i18n(app.modules.settings.voltage_callout_pack)@", 1},
  {"@i18n(app.modules.settings.voltage_callout_cell)@", 2},
}

local function open(opts)
  common.openPage(PAGE_TITLE, opts, function(ctx)
    local fields = ctx.fields

    local function updateFields()
      local voltageOn = ctx.get("voltage") == true
      ctx.setEnabled(fields.voltageCallout, voltageOn)
      ctx.setEnabled(fields.voltageHold, voltageOn)
      ctx.setEnabled(fields.voltageReset, voltageOn)
      ctx.setEnabled(fields.voltageRepeat, voltageOn)
      ctx.setEnabled(fields.voltageRepeats, voltageOn)
      ctx.setEnabled(fields.voltageHaptic, voltageOn)
    end

    fields.voltage = ctx.addBool("@i18n(app.modules.settings.low_voltage_alert)@", "voltage", updateFields)
    fields.voltageCallout = ctx.addChoice("@i18n(app.modules.settings.voltage_callout)@",
      "voltage_callout", VOLTAGE_CALLOUT_CHOICES, {default = 0})
    fields.voltageHold = ctx.addNumber("@i18n(app.modules.settings.voltage_hold)@", "voltage_hold",
      {min = 0, max = 100, default = 2.0, scale = 10, decimals = 1, suffix = "s"})
    fields.voltageReset = ctx.addNumber("@i18n(app.modules.settings.voltage_reset)@", "voltage_reset",
      {min = 50, max = 500, default = 100, suffix = "mV"})
    fields.voltageRepeat = ctx.addNumber("@i18n(app.modules.settings.alert_repeat_interval)@", "voltage_repeat_interval",
      {min = 5, max = 120, default = 10, suffix = "s"})
    fields.voltageRepeats = ctx.addNumber("@i18n(app.modules.settings.alert_max_repeats)@", "voltage_repeats",
      {min = 0, max = 10, default = 0, suffix = "x"})
    fields.voltageHaptic = ctx.addBool("@i18n(app.modules.settings.alert_vibrate)@", "voltage_haptic")

    -- Not a threshold on the pack voltage above but a different event that
    -- happens to be read off the same sensor: the pack reading as gone while
    -- the BEC stays up. It sits between the pack and BEC groups because it
    -- needs both readings to mean anything (issue #2310).
    fields.mainPowerLost = ctx.addBool("@i18n(app.modules.settings.main_power_lost)@", "main_power_lost")

    -- The BEC and RX alerts (switch and threshold) moved to Setup > Power > Alerts, per model
    -- (issue #2880). The RX repeat and vibration settings stay here, radio-wide: they apply to
    -- the RX alert of whichever model is connected.
    -- The RX switch and threshold are no longer on this page, so the two RX settings below carry
    -- the [RX] tag in their labels: the pilot can tell them from the pack controls above.
    fields.rxVoltageRepeats = ctx.addNumber("@i18n(app.modules.ports.rx_tag)@ @i18n(app.modules.settings.alert_max_repeats)@", "rx_voltage_repeats",
      {min = 0, max = 10, default = 0, suffix = "x"})
    fields.rxVoltageHaptic = ctx.addBool("@i18n(app.modules.ports.rx_tag)@ @i18n(app.modules.settings.alert_vibrate)@", "rx_voltage_haptic")

    -- Runs once here and again on every toggle change, so the greyed fields are right from the
    -- first frame rather than after the pilot touches the pack alert above them.
    updateFields()
  end)
end

return {open = open}