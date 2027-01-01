-- Lets go of the modules a page loaded for itself when the page closes (#2975).
--
-- Every page release goes through release(): app/page_runtime.lua's
-- unloadPackageKeys, the UNLOAD_PACKAGE_KEYS lists of the pages that keep their own
-- state, the setup wizard (app/setup_wizard_ui.lua's unload()) and the read-only
-- diagnostics pages (app/diagnostics_common.lua). lib/require.lua memoises in
-- package.loaded, so a key left there holds its parse heap until the tool closes.
--
-- A key is not dropped while another owner still holds the module:
--   * lib/require.lua marks it shared: the background task or the dashboard asked
--     for it too (tasks/session.lua keeps msp_governor_config, for example).
--   * A module in HELD_BY below is loaded. Such a holder keeps the codec in an
--     upvalue. Dropping the key would not free it: the next visit parses a second
--     copy beside the held one. A shared page file that is let go of with its page
--     stands in front of the codecs in its list for that reason.
-- bin/page_modules/verify_page_modules.lua derives HELD_BY from the sources, for the
-- holders that no other file names for release, and fails when such an entry is missing
-- or when the holder of any entry no longer requires its key.

if package.loaded["rfsuite.app.page_modules"] then
  return package.loaded["rfsuite.app.page_modules"]
end

local HELD_BY = {
  -- Installed by app/tool.lua when the tool opens.
  ["rfsuite.lib.msp_esc_sensor_config"] = "rfsuite.app.esc_protocol_guard",
  ["rfsuite.lib.msp_serial_config"] = "rfsuite.app.servo_bus_guard",
  -- Shared page files, let go of with their page (their UNLOAD_PACKAGE_KEYS).
  ["rfsuite.lib.msp_beeper_config"] = "rfsuite.app.pages.beepers_page",
  ["rfsuite.lib.msp_blackbox_config"] = "rfsuite.app.pages.blackbox_edit_page",
  ["rfsuite.lib.msp_feature_config"] = "rfsuite.app.pages.blackbox_edit_page",
  ["rfsuite.lib.msp_sdcard_summary"] = "rfsuite.app.pages.blackbox_edit_page",
  ["rfsuite.lib.msp_motor_config"] = "rfsuite.app.pages.esc_forward_4way",
  ["rfsuite.lib.msp_4wif_esc_fwd_prog"] = "rfsuite.app.pages.esc_forward_vendor",
  ["rfsuite.app.esc_error"] = "rfsuite.app.pages.esc_forward_vendor",
  -- Cached when app/pages/esc_forward_goosky.lua loads it through requireModule.
  ["rfsuite.lib.msp_esc_parameters_am32"] = "rfsuite.app.pages.esc_forward_am32",
  -- Cached by app/pages/esc_forward_vendor.lua, which loads it at file level.
  -- No page release list names it today: the tool releases it on close, from
  -- Ethos 26.2.2 on (app/tool.lua, lib/ethos_version.lua), and tool close clears
  -- the holder in the same pass, so no second copy is parsed. This entry is what
  -- page_modules.release() would respect if a page list ever named the key.
  ["rfsuite.app.field_layout"] = "rfsuite.app.pages.esc_forward_vendor",
  -- Kept by app/pages/setup_wizard_esctelemetry.lua.
  ["rfsuite.lib.msp_battery_config"] = "rfsuite.app.setup_wizard_power",
  ["rfsuite.lib.msp_battery_profile"] = "rfsuite.app.setup_wizard_power",
  ["rfsuite.lib.msp_smartfuel_config"] = "rfsuite.app.setup_wizard_power",
  -- Kept by app/pages/diagnostics_elrs_link.lua and the receiver step.
  ["rfsuite.lib.msp_telemetry_config"] = "rfsuite.lib.elrslink_task",
}

local page_modules = {}

function page_modules.held(key)
  local capture = package.loaded["rfsuite.lib.require_capture"]
  if capture and capture.isShared and capture.isShared(key) then return true end
  local holder = HELD_BY[key]
  return holder ~= nil and package.loaded[holder] ~= nil
end

function page_modules.release(keys)
  if not keys then return end
  for i = 1, #keys do
    local key = keys[i]
    if not page_modules.held(key) then package.loaded[key] = nil end
  end
end

-- A page file that several pages share, and the codecs that go with it, in that order. Only from Ethos 26.2.2
-- on: before that Ethos can keep callbacks of a closed form or dialog, and one that it keeps holds the
-- file it was made in, so a visit could leave one more copy behind. There it stays loaded.
function page_modules.releaseShared(keys)
  local requireModule = package.loaded["rfsuite.lib.require"]
  if requireModule("lib/ethos_version.lua").fieldCacheReleasable() then page_modules.release(keys) end
end

page_modules.HELD_BY = HELD_BY

package.loaded["rfsuite.app.page_modules"] = page_modules
return page_modules
