-- Settings -> Audio -> Events -> Rescue.
--
-- Two switches: the start of a rescue and its end (#2880, as the EdgeTX suite).
-- Each is spoken once at the edge, with no repeat and no vibration, so the page
-- has no enable rules. The reading is the System Status word the flight
-- controller sends, or the rescue sensor when it sends no such word
-- (tasks/audio_events.lua, announceRescue).

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local common = requireModule("app/pages/settings_audio_events_common.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.rescue_alerts)@"

local function open(opts)
  common.openPage(PAGE_TITLE, opts, function(ctx)
    ctx.fields.rescueActive = ctx.addBool("@i18n(app.modules.settings.rescue_active)@", "rescue_active")
    ctx.fields.rescueOff = ctx.addBool("@i18n(app.modules.settings.rescue_off)@", "rescue_off")
  end)
end

return {open = open}
