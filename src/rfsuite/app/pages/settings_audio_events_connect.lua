-- Settings -> Audio -> Events -> On Connect.
--
-- What is said once when a model connects, in the order the EdgeTX suite speaks it (#2880): the
-- model's recorded name, the pack check (Pack Not Full, with its margin), the battery profile's
-- capacity, and the SmartFuel level. The behaviour lives in tasks/audio_events.lua
-- (announceCraftName, announcePackNotFull, announceBatteryProfile, announceInitialFuel).

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local common = requireModule("app/pages/settings_audio_events_common.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.on_connect)@"

local function open(opts)
  common.openPage(PAGE_TITLE, opts, function(ctx)
    local fields = ctx.fields

    local function updateFields()
      ctx.setEnabled(fields.packNotFullMargin, ctx.get("pack_not_full") == true)
    end

    fields.craftName = ctx.addBool("@i18n(app.modules.settings.model_announcement)@", "craft_name")
    fields.packNotFull = ctx.addBool("@i18n(app.modules.settings.pack_not_full)@", "pack_not_full", updateFields)
    fields.packNotFullMargin = ctx.addNumber("@i18n(app.modules.settings.pack_not_full_margin)@", "pack_not_full_margin",
      {min = 0, max = 500, default = 0, suffix = "mV"})
    fields.batteryProfile = ctx.addBool("@i18n(app.modules.settings.battery_profile_event)@", "battery_profile")
    fields.initialFuel = ctx.addBool("@i18n(app.modules.settings.initial_fuel)@", "initial_fuel")

    updateFields()
  end)
end

return {open = open}
