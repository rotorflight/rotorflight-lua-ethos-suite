-- Settings -> Audio -> Events -> ESC.
--
-- The ESC temperature alert (a toggle, repeats and vibration), the flight controller's MCU
-- temperature (#2880), and the ESC load (#2880, as the EdgeTX suite's ESC category). The ESC
-- temperature levels are the model's own: Setup > Power > Alerts. Each threshold is greyed until
-- its own alert is on, so a pilot who turns an alert off cannot leave a stale threshold looking
-- configured.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local common = requireModule("app/pages/settings_audio_events_common.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.esc_temperature)@"

-- The threshold is stored in Celsius (the flight controller's ESC temperature is compared
-- with it as it is). On a radio set to Fahrenheit it is shown and typed in Fahrenheit,
-- the way the ActiveLook ESC limit is (#2662).
local function celsiusToFahrenheit(celsius) return celsius * 1.8 + 32 end
local function fahrenheitToCelsius(fahrenheit) return (fahrenheit - 32) / 1.8 end

-- A temperature in degrees Celsius, stored as Celsius. On a Fahrenheit radio it is shown and typed
-- in Fahrenheit, with the range converted too. Same rule for the ESC and the MCU levels.
local function temperatureSpec(fahrenheit, minC, maxC, defaultC)
  return {
    min = fahrenheit and math.floor(celsiusToFahrenheit(minC) + 0.5) or minC,
    max = fahrenheit and math.floor(celsiusToFahrenheit(maxC) + 0.5) or maxC,
    default = defaultC,
    suffix = fahrenheit and "°F" or "°C",
    toShown = fahrenheit and celsiusToFahrenheit or nil,
    toStored = fahrenheit and fahrenheitToCelsius or nil,
  }
end

local function open(opts)
  common.openPage(PAGE_TITLE, opts, function(ctx)
    local fields = ctx.fields
    local fahrenheit = ctx.temperatureUnit() == 1

    local function updateFields()
      ctx.setEnabled(fields.escTempRepeats, ctx.get("temp_esc") == true)
      ctx.setEnabled(fields.escTempHaptic, ctx.get("temp_esc") == true)
      ctx.setEnabled(fields.mcuThreshold, ctx.get("mcu_temperature") == true)
      ctx.setEnabled(fields.mcuCritical, ctx.get("mcu_temperature") == true)
      ctx.setEnabled(fields.escLoadWarn, ctx.get("esc_load") == true)
      ctx.setEnabled(fields.escLoadCritical, ctx.get("esc_load") == true)
      ctx.setEnabled(fields.escLoadHold, ctx.get("esc_load") == true)
    end

    fields.tempEsc = ctx.addBool("@i18n(app.modules.settings.esc_temperature)@", "temp_esc", updateFields)
    fields.escTempRepeats = ctx.addNumber("@i18n(app.modules.settings.alert_max_repeats)@", "temp_esc_repeats",
      {min = 0, max = 10, default = 0, suffix = "x"})
    fields.escTempHaptic = ctx.addBool("@i18n(app.modules.settings.alert_vibrate)@", "temp_esc_haptic")

    -- The flight controller's own temperature. Its two levels: the warning one speaks, the critical
    -- one also vibrates (tasks/audio_events.lua, announceMcuTemp).
    fields.mcuTemp = ctx.addBool("@i18n(app.modules.settings.mcu_temperature)@", "mcu_temperature", updateFields)
    fields.mcuThreshold = ctx.addNumber("@i18n(app.modules.settings.mcu_threshold)@", "mcu_threshold",
      temperatureSpec(fahrenheit, 40, 150, 80))
    fields.mcuCritical = ctx.addNumber("@i18n(app.modules.settings.mcu_critical)@", "mcu_critical",
      temperatureSpec(fahrenheit, 40, 150, 95))

    -- The ESC load: the current as a percentage of the model's speed controller limit. Spoken
    -- while armed, when a level has held for the hold time (tasks/audio_events.lua, announceEscLoad).
    fields.escLoad = ctx.addBool("@i18n(app.modules.settings.esc_load)@", "esc_load", updateFields)
    fields.escLoadWarn = ctx.addNumber("@i18n(app.modules.settings.esc_load_warn)@", "esc_load_warn",
      {min = 10, max = 200, default = 80, suffix = "%"})
    fields.escLoadCritical = ctx.addNumber("@i18n(app.modules.settings.esc_load_critical)@", "esc_load_critical",
      {min = 10, max = 200, default = 100, suffix = "%"})
    fields.escLoadHold = ctx.addNumber("@i18n(app.modules.settings.esc_load_hold)@", "esc_load_hold",
      {min = 0, max = 30, default = 5, suffix = "s"})

    updateFields()
  end)
end

return {open = open}