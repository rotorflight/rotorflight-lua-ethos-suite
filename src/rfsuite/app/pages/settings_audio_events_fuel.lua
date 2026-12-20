-- Settings -> Audio -> Events -> Fuel.
--
-- The SmartFuel callout block: the master toggle, the callout cadence, how
-- often a standing low value repeats, and the haptic counterpart. Four
-- fields, and the three below the toggle are all gated by it.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local common = requireModule("app/pages/settings_audio_events_common.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.fuel)@"

local FUEL_CHOICES = {
  {"@i18n(app.modules.settings.fuel_callout_default)@", 0},
  {"@i18n(app.modules.settings.fuel_callout_5)@", 5},
  {"@i18n(app.modules.settings.fuel_callout_10)@", 10},
  {"@i18n(app.modules.settings.fuel_callout_20)@", 20},
  {"@i18n(app.modules.settings.fuel_callout_25)@", 25},
  {"@i18n(app.modules.settings.fuel_callout_50)@", 50},
}

-- The finer callout below a level (#2880, as the EdgeTX suite). 0 is off.
local FINER_BELOW_CHOICES = {
  {"@i18n(app.modules.settings.fuel_finer_off)@", 0},
  {"10%", 10},
  {"15%", 15},
  {"20%", 20},
  {"25%", 25},
  {"30%", 30},
  {"40%", 40},
  {"50%", 50},
}

local FINER_STEP_CHOICES = {
  {"1%", 1},
  {"2%", 2},
  {"5%", 5},
}

local function open(opts)
  common.openPage(PAGE_TITLE, opts, function(ctx)
    local fields = ctx.fields

    local function updateFields()
      local enabled = ctx.get("smartfuel") == true
      ctx.setEnabled(fields.smartfuelcallout, enabled)
      ctx.setEnabled(fields.smartfuelrepeats, enabled)
      ctx.setEnabled(fields.smartfuelhaptic, enabled)
      ctx.setEnabled(fields.finerBelow, enabled)
      ctx.setEnabled(fields.finerStep, enabled)
    end

    fields.smartfuel = ctx.addBool("@i18n(app.modules.settings.fuel)@", "smartfuel", updateFields)
    fields.smartfuelcallout = ctx.addChoice("@i18n(app.modules.settings.fuel_callout_percent)@",
      "smartfuelcallout", FUEL_CHOICES, {default = 0})
    fields.smartfuelrepeats = ctx.addNumber("@i18n(app.modules.settings.fuel_repeats_below)@", "smartfuelrepeats",
      {min = 1, max = 10, default = 1, suffix = "x"})
    fields.smartfuelhaptic = ctx.addBool("@i18n(app.modules.settings.fuel_haptic_below)@", "smartfuelhaptic")
    -- A finer callout below a level, in steps of the given size (#2880). Radio-wide.
    fields.finerBelow = ctx.addChoice("@i18n(app.modules.settings.fuel_finer_below)@",
      "fuel_finer_below", FINER_BELOW_CHOICES, {default = 0})
    fields.finerStep = ctx.addChoice("@i18n(app.modules.settings.fuel_finer_step)@",
      "fuel_finer_step", FINER_STEP_CHOICES, {default = 5})

    updateFields()
  end)
end

return {open = open}