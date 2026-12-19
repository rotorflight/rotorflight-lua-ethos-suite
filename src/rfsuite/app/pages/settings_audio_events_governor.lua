-- Settings -> Audio -> Events -> Governor.
--
-- The governor state callouts: the master switch and one switch per state the
-- governor reports, as the EdgeTX suite has them (#2880). The master is the one
-- that was on the State callouts page; the states are new. Every state defaults
-- to on, so a pilot who only switched the master on hears what they always did.
--
-- The state rows are greyed while the master is off, the same rule the rest of
-- the Events pages use for a dependent field.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local common = requireModule("app/pages/settings_audio_events_common.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.governor_state)@"

local function open(opts)
  common.openPage(PAGE_TITLE, opts, function(ctx)
    local fields = ctx.fields

    local function updateFields()
      local enabled = ctx.get("governor") == true
      ctx.setEnabled(fields.stateOff, enabled)
      ctx.setEnabled(fields.stateIdle, enabled)
      ctx.setEnabled(fields.stateSpoolup, enabled)
      ctx.setEnabled(fields.stateRecovery, enabled)
      ctx.setEnabled(fields.stateActive, enabled)
      ctx.setEnabled(fields.stateThrOff, enabled)
      ctx.setEnabled(fields.stateLostHs, enabled)
      ctx.setEnabled(fields.stateAutorot, enabled)
      ctx.setEnabled(fields.stateBailout, enabled)
      ctx.setEnabled(fields.stateBypass, enabled)
    end

    fields.governor = ctx.addBool("@i18n(app.modules.settings.governor_state)@", "governor", updateFields)
    fields.stateOff = ctx.addBool("@i18n(app.modules.settings.governor_state_off)@", "governor_state_off")
    fields.stateIdle = ctx.addBool("@i18n(app.modules.settings.governor_state_idle)@", "governor_state_idle")
    fields.stateSpoolup = ctx.addBool("@i18n(app.modules.settings.governor_state_spoolup)@", "governor_state_spoolup")
    fields.stateRecovery = ctx.addBool("@i18n(app.modules.settings.governor_state_recovery)@", "governor_state_recovery")
    fields.stateActive = ctx.addBool("@i18n(app.modules.settings.governor_state_active)@", "governor_state_active")
    fields.stateThrOff = ctx.addBool("@i18n(app.modules.settings.governor_state_thr_off)@", "governor_state_thr_off")
    fields.stateLostHs = ctx.addBool("@i18n(app.modules.settings.governor_state_lost_hs)@", "governor_state_lost_hs")
    fields.stateAutorot = ctx.addBool("@i18n(app.modules.settings.governor_state_autorot)@", "governor_state_autorot")
    fields.stateBailout = ctx.addBool("@i18n(app.modules.settings.governor_state_bailout)@", "governor_state_bailout")
    fields.stateBypass = ctx.addBool("@i18n(app.modules.settings.governor_state_bypass)@", "governor_state_bypass")

    updateFields()
  end)
end

return {open = open}
