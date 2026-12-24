-- Menu tree for the system tool: the root tile list and every submenu.
--
-- Data only. app/tool.lua loads this file on the first create(), not at boot:
-- building every menu entry is kept off the boot floor for a session that
-- never opens the tool (docs/memory-and-module-lifecycle.md section 10;
-- app/tool.lua already defers its UI subtree the same way).
--
-- `icon` is the mask's path, not an lcd.loadMask() handle: app/menu_container.lua
-- loads the masks for the screen actually shown and lets the previous
-- screen's masks go with its form.clear(). Preloading a handle per entry here
-- (as this file used to) left every browsed menu's tile bitmaps in the shared
-- bitmap arena until the tool closed, plus a second copy for each repeated
-- path on one screen.
--
-- Parsers read these tables from this file (bin/sim/test_pages.py,
-- bin/docs/generate_menu_docs.py, bin/i18n/check-fit.py and several harnesses);
-- keep ROOT_ENTRIES and MENUS spelled as before.

if package.loaded["rfsuite.app.menu_data"] then
  return package.loaded["rfsuite.app.menu_data"]
end

-- This tool's top-level tile list, and the submenu tree it opens into.
-- Both mirror the real menu tree in rotorflight-lua-ethos-suite's own
-- app/modules/manifest.lua -- reviewed directly rather than re-derived,
-- so pages land in the same place a pilot already familiar with that
-- suite would expect, without reusing any of that project's actual
-- module code. `group` renders as a section label above its tile row
-- (see app/menu_container.lua) -- matching that suite's own section
-- labels ("Configuration", "System").
--
-- ROOT_ENTRIES is the root screen: "Configuration" (Flight Tuning, Setup,
-- Wizards) then "System" (Tools, Logs, Settings). Logs opens
-- app/pages/logs.lua directly; logs_menu below is an empty placeholder kept
-- for the menu parsers and harnesses. Every other root tile opens a submenu
-- in MENUS whose entries point at real pages; Developer in tools_menu is
-- shown only while developer mode is enabled.
-- Tile titles reuse the exact same i18n tag each page uses for its own
-- PAGE_TITLE (e.g. app/pages/pids.lua) rather than a separate literal --
-- i18n tags resolve via build-time text substitution (see
-- .vscode/scripts/resolve_i18n_tags.py), so every occurrence of the same
-- tag always resolves identically; two different literals for "the same
-- name" could silently drift out of sync with each other.
-- Filled in by app/tool.lua's syncDeveloperMode(): the Developer tile's
-- visibleWhen reads this table because a separate module cannot see
-- tool.lua's own local.
local menu_data = {developerModeEnabled = false}

local ROOT_ENTRIES = {
  {title = "@i18n(app.menu_section_flight_tuning)@", icon = "app/gfx/flight_tuning.png", menuId = "flight_tuning_menu", group = "@i18n(app.header_configuration)@"},
  {title = "@i18n(app.modules.hardware_setup.name)@", icon = "app/gfx/hardware.png", menuId = "setup_menu", group = "@i18n(app.header_configuration)@"},
  -- Wizards, beside Setup as in the EdgeTX suite (app/manifest.lua's wizards_menu).
  {title = "@i18n(app.modules.wizards.name)@", icon = "app/gfx/setup_wizard.png", menuId = "wizards_menu", group = "@i18n(app.header_configuration)@"},
  {title = "@i18n(app.menu_section_tools)@", icon = "app/gfx/tools.png", menuId = "tools_menu", group = "@i18n(app.header_system)@", offline = true},
  {title = "@i18n(app.modules.logs.name)@", icon = "app/gfx/logs.png", script = "app/pages/logs.lua", group = "@i18n(app.header_system)@", offline = true},
  {title = "@i18n(app.modules.settings.name)@", icon = "app/gfx/settings.png", menuId = "settings_menu", group = "@i18n(app.header_system)@", offline = true},
}

-- {menuId -> {title=, entries={...}}} -- see app/menu_container.lua's
-- menuId handling.
local MENUS = {
  -- Setup is one screen of tiles sorted under group labels (Board & Radio,
  -- Sensors, Mixer & Servos, Power & Motors) -- see ROOT_ENTRIES' own comment
  -- for why the other root tiles stay as they are, and
  -- app/menu_container.lua for the `group` field's own contract.
  --
  -- `lockedWhileArmed = true` marks an entry that leads to a flight-critical
  -- write path -- an FC or ESC parameter page. Issue #2302 badges those tiles
  -- and refuses to navigate while the model is armed, so the pilot is warned
  -- before the form is on screen rather than by PageRuntime:showSaveArmed()
  -- afterwards. Submenu entries are never marked by hand: app/armed_gating.lua
  -- derives them from their children.
  --
  -- The policy is "mark every page that writes to the flight controller or
  -- an ESC, leave read-only and radio-local pages alone" -- the two are not
  -- the same thing here, which is why radio_config is locked despite its name
  -- (it edits MSP_RC_CONFIG / MSP_SET_RC_CONFIG, cmd 66/67, on the FC) while
  -- Settings, Logs, Diagnostics and Stats stay open, because a pilot checking
  -- link quality or flight stats while armed wants those reachable.
  --
  -- `minLevel` is the lowest user level that shows the entry (issue #2898): 2
  -- Intermediate, 3 Advanced, as indexes into lib/settings_store.lua's
  -- USER_LEVELS. An entry without it shows on every level, Beginner included.
  -- A submenu whose entries all need a higher level carries that level itself,
  -- so no level opens an empty screen. It is a field of its own, not a
  -- visibleWhen: app/armed_gating.lua treats a visibleWhen entry as unlocked,
  -- and a level must never lift an armed lock. app/menu_container.lua reads it.
  setup_menu = {
    title = "@i18n(app.modules.hardware_setup.name)@",
    entries = {
      {title = "@i18n(app.modules.configuration.name)@", icon = "app/gfx/configuration.png", script = "app/pages/configuration.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.ports.name)@", icon = "app/gfx/ports.png", script = "app/pages/ports.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.radio_config.name)@", icon = "app/gfx/radio_config.png", script = "app/pages/radio_config.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.telemetry.name)@", icon = "app/gfx/telemetry.png", script = "app/pages/telemetry.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.menu_section_controls)@", icon = "app/gfx/controls.png", menuId = "controls_menu", group = "@i18n(app.menu_section_board_radio)@"},
      {title = "@i18n(app.modules.accelerometer.name)@", icon = "app/gfx/accelerometer.png", script = "app/pages/accelerometer.lua", group = "@i18n(app.menu_section_sensors)@", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.alignment.name)@", icon = "app/gfx/alignment.png", script = "app/pages/alignment.lua", group = "@i18n(app.menu_section_sensors)@", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.mixer.name)@", icon = "app/gfx/mixer.png", menuId = "mixer_menu", group = "@i18n(app.menu_section_mixer_servos)@"},
      {title = "@i18n(app.modules.servos.name)@", icon = "app/gfx/servos.png", menuId = "servos_menu", group = "@i18n(app.menu_section_mixer_servos)@", minLevel = 2},
      {title = "@i18n(app.modules.power.name)@", icon = "app/gfx/power.png", menuId = "power_menu", group = "@i18n(app.menu_section_power_motors)@"},
      {title = "@i18n(app.modules.esc_motors.name)@", icon = "app/gfx/esc_motors.png", menuId = "esc_motors_menu", group = "@i18n(app.menu_section_power_motors)@", minLevel = 2},
      {title = "@i18n(app.modules.governor.name)@", icon = "app/gfx/setup_governor.png", menuId = "setup_governor_menu", group = "@i18n(app.menu_section_power_motors)@"},
    },
  },
  mixer_menu = {
    title = "@i18n(app.modules.mixer.name)@",
    entries = {
      {title = "@i18n(app.modules.mixer.swash)@", icon = "app/gfx/mixer_swash.png", script = "app/pages/mixer_swash.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.mixer.geometry)@", icon = "app/gfx/mixer_geometry.png", script = "app/pages/mixer_geometry.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.mixer.tail)@", icon = "app/gfx/mixer_tail.png", script = "app/pages/mixer_tail.lua", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.mixer.trims)@", icon = "app/gfx/mixer_trims.png", script = "app/pages/mixer_trims.lua", lockedWhileArmed = true, minLevel = 2},
    },
  },
  servos_menu = {
    title = "@i18n(app.modules.servos.name)@",
    entries = {
      {title = "@i18n(app.modules.servos.pwm)@", icon = "app/gfx/servos_pwm.png", script = "app/pages/servos_pwm.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.servos.bus)@", icon = "app/gfx/servos_bus.png", script = "app/pages/servos_bus.lua", requiresServoBus = true, lockedWhileArmed = true, minLevel = 3},
    },
  },
  controls_menu = {
    title = "@i18n(app.menu_section_controls)@",
    entries = {
      {title = "@i18n(app.modules.modes.name)@", icon = "app/gfx/modes.png", script = "app/pages/modes.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.adjustments.name)@", icon = "app/gfx/adjustments.png", script = "app/pages/adjustments.lua", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.failsafe.name)@", icon = "app/gfx/failsafe.png", script = "app/pages/failsafe.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.beepers.name)@", icon = "app/gfx/beepers.png", menuId = "beepers_menu", minLevel = 3},
      {title = "@i18n(app.modules.blackbox.name)@", icon = "app/gfx/blackbox.png", menuId = "blackbox_menu"},
      -- Deliberately NOT locked: Stats reads the locally stored
      -- model.stats.update record, never writes the FC. Keeping it
      -- reachable is also what keeps controls_menu itself unlocked (see
      -- app/armed_gating.lua's "all children locked" rule), so
      -- Modes/Adjustments/Failsafe get their own badges instead. At
      -- Beginner Stats is hidden, and the rule counts only the tiles the
      -- level shows: every shown tile is locked, so the Controls tile is
      -- locked while armed rather than opening onto a screen of locks.
      {title = "@i18n(app.modules.stats.name)@", icon = "app/gfx/stats.png", script = "app/pages/stats.lua", minLevel = 2},
    },
  },
  beepers_menu = {
    title = "@i18n(app.modules.beepers.name)@",
    entries = {
      {title = "@i18n(app.modules.beepers.menu_configuration)@", icon = "app/gfx/beepers_configuration.png", script = "app/pages/beepers_configuration.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.beepers.menu_dshot)@", icon = "app/gfx/beepers_dshot.png", script = "app/pages/beepers_dshot.lua", lockedWhileArmed = true},
    },
  },
  blackbox_menu = {
    title = "@i18n(app.modules.blackbox.name)@",
    entries = {
      {title = "@i18n(app.modules.blackbox.menu_configuration)@", icon = "app/gfx/blackbox_configuration.png", script = "app/pages/blackbox_configuration.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.blackbox.menu_logging)@", icon = "app/gfx/blackbox_logging.png", script = "app/pages/blackbox_logging.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.blackbox.menu_status)@", icon = "app/gfx/blackbox_status.png", script = "app/pages/blackbox_status.lua", lockedWhileArmed = true},
    },
  },
  power_menu = {
    title = "@i18n(app.modules.power.name)@",
    entries = {
      {title = "@i18n(app.modules.power.battery_name)@", icon = "app/gfx/power_battery.png", script = "app/pages/power_battery.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.power.alert_name)@", icon = "app/gfx/power.png", script = "app/pages/power_alerts.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.power.source_name)@", icon = "app/gfx/power_source.png", script = "app/pages/power_source.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.power.smartfuel_name)@", icon = "app/gfx/power_smartfuel.png", script = "app/pages/power_smartfuel.lua", lockedWhileArmed = true, minLevel = 2},
      -- Deliberately not marked: this page stores the model's own ESC current limit and asks the
      -- flight controller for nothing, so it stays open while armed -- the policy above.
      -- Hidden at Beginner, so there the Power tile is locked while armed, see Stats.
      {title = "@i18n(app.modules.power.preferences_name)@", icon = "app/gfx/power.png", script = "app/pages/power_preferences.lua", minLevel = 2},
    },
  },
  esc_motors_menu = {
    title = "@i18n(app.modules.esc_motors.name)@",
    entries = {
      {title = "@i18n(app.modules.esc_motors.motor_override)@", icon = "app/gfx/esc_motors_motor_override.png", script = "app/pages/motor_override.lua", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.esc_motors.throttle)@", icon = "app/gfx/esc_motors_throttle.png", script = "app/pages/esc_motors_throttle.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_motors.telemetry)@", icon = "app/gfx/esc_motors_telemetry.png", script = "app/pages/esc_motors_telemetry.lua", lockedWhileArmed = true},
      -- Lit only on SRXL2 ESC telemetry (14): the firmware forces that protocol
      -- whenever a serial port carries the SRXL2 ESC function, which is when
      -- these settings mean anything.
      {title = "@i18n(app.modules.esc_motors.srxl2)@", icon = "app/gfx/esc_motors_telemetry.png", script = "app/pages/esc_motors_srxl2.lua", escProtocolId = 14, lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.esc_motors.rpm)@", icon = "app/gfx/esc_motors_rpm.png", script = "app/pages/esc_motors_rpm.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.name)@", icon = "app/gfx/esc_tools.png", menuId = "esc_forward_menu", minLevel = 3},
    },
  },
  esc_forward_menu = {
    title = "@i18n(app.modules.esc_tools.name)@",
    -- All of these flash or write ESC firmware over a serial link -- the
    -- most destructive thing this tool can do, and the reason #2307 adds
    -- its own armed gating to the ESC pages themselves.
    entries = {
      {title = "@i18n(app.modules.esc_tools.mfg.hw5.name)@", icon = "app/gfx/esc_mfg_hw5.png", script = "app/pages/esc_forward_hw5.lua", escProtocolId = 3, lockedWhileArmed = true},
      -- Goosky ESCs run AM32 firmware; protocol 16 (Goosky, API 12.10) is the firmware's
      -- alias of 1 (BLHeli32), so AM32 answers under either and Goosky is the same editor
      -- under its own brand.
      {title = "@i18n(app.modules.esc_tools.mfg.am32.name)@", icon = "app/gfx/esc_mfg_am32.png", script = "app/pages/esc_forward_am32.lua", escProtocolIds = {1, 16}, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.goosky.name)@", icon = "app/gfx/esc_mfg_goosky.png", script = "app/pages/esc_forward_goosky.lua", escProtocolIds = {16, 1}, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.blheli_s.name)@", icon = "app/gfx/esc_mfg_blheli_s.png", script = "app/pages/esc_forward_blheli_s.lua", escProtocolId = 1, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.bluejay.name)@", icon = "app/gfx/esc_mfg_bluejay.png", script = "app/pages/esc_forward_bluejay.lua", escProtocolId = 1, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.flrtr.name)@", icon = "app/gfx/esc_mfg_flyrotor.png", script = "app/pages/esc_forward_flyrotor.lua", escProtocolId = 10, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.omp.name)@", icon = "app/gfx/esc_mfg_omp.png", script = "app/pages/esc_forward_omp.lua", escProtocolId = 6, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.scorp.name)@", icon = "app/gfx/esc_mfg_scorpion.png", script = "app/pages/esc_forward_scorpion.lua", escProtocolId = 4, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.xdfly.name)@", icon = "app/gfx/esc_mfg_xdfly.png", script = "app/pages/esc_forward_xdfly.lua", escProtocolId = 12, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.yge.name)@", icon = "app/gfx/esc_mfg_yge.png", script = "app/pages/esc_forward_yge.lua", escProtocolId = 9, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.ztw.name)@", icon = "app/gfx/esc_mfg_ztw.png", script = "app/pages/esc_forward_ztw.lua", escProtocolId = 7, lockedWhileArmed = true},
    },
  },
  setup_governor_menu = {
    title = "@i18n(app.modules.governor.name)@",
    entries = {
      {title = "@i18n(app.modules.governor.menu_general)@", icon = "app/gfx/setup_governor_general.png", script = "app/pages/setup_governor_general.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.menu_time)@", icon = "app/gfx/setup_governor_time.png", script = "app/pages/setup_governor_time.lua", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.governor.menu_filters)@", icon = "app/gfx/setup_governor_filters.png", script = "app/pages/setup_governor_filters.lua", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.governor.menu_curves)@", icon = "app/gfx/setup_governor_curves.png", script = "app/pages/setup_governor_curves.lua", lockedWhileArmed = true, minLevel = 2},
    },
  },
  -- The guided setups. Model setup (app/pages/setup_wizard.lua) moves servos
  -- and writes the whole setup, so it is locked while armed.
  wizards_menu = {
    title = "@i18n(app.modules.wizards.name)@",
    entries = {
      {title = "@i18n(app.modules.wizards.model_setup)@", icon = "app/gfx/setup_wizard.png", script = "app/pages/setup_wizard.lua", lockedWhileArmed = true},
    },
  },
  tools_menu = {
    title = "@i18n(app.menu_section_tools)@",
    entries = {
      -- Both read and write FC profiles (MSP_SET_OTHER_CFG), so both are
      -- locked. That leaves Diagnostics and Developer unlocked below, which
      -- is the intent: link/ELRS diagnostics are exactly what a pilot wants
      -- reachable while armed, so this menu stays open and badges only its
      -- two write entries.
      {title = "@i18n(app.modules.copyprofiles.name)@", icon = "app/gfx/copy_profiles.png", script = "app/pages/copy_profiles.lua", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.profile_select.name)@", icon = "app/gfx/profile_select.png", script = "app/pages/profile_select.lua", lockedWhileArmed = true},
      -- The flight log reads the card only, so it opens without a flight controller. It is the one
      -- offline page locked while armed, as in the EdgeTX suite: it writes nothing to the flight
      -- controller, but reading the whole file costs RAM and CPU the flight needs
      -- (bin/armed_gating/suite_armed_gating.lua, rule 2d, names it as the exception).
      {title = "@i18n(app.modules.flight_log.name)@", icon = "app/gfx/logs.png", script = "app/pages/flight_log.lua", offline = true, lockedWhileArmed = true},
      {title = "@i18n(app.modules.diagnostics.name)@", icon = "app/gfx/diagnostics.png", menuId = "diagnostics_menu", offline = true, minLevel = 2},
      {title = "@i18n(app.modules.settings.txt_developer)@", icon = "app/gfx/developer.png", menuId = "developer_menu", visibleWhen = function() return menu_data.developerModeEnabled == true end},
    },
  },
  diagnostics_menu = {
    title = "@i18n(app.modules.diagnostics.name)@",
    entries = {
      {title = "@i18n(app.modules.rfstatus.name)@", icon = "app/gfx/diagnostics_rfstatus.png", script = "app/pages/diagnostics_rfstatus.lua", offline = true},
      {title = "@i18n(app.modules.elrs_telemetry.name)@", icon = "app/gfx/diagnostics_elrs_link.png", script = "app/pages/diagnostics_elrs_link.lua"},
      {title = "@i18n(app.modules.fblstatus.name)@", icon = "app/gfx/diagnostics_fblstatus.png", script = "app/pages/diagnostics_fblstatus.lua"},
      {title = "@i18n(app.modules.info.name)@", icon = "app/gfx/diagnostics_info.png", script = "app/pages/diagnostics_info.lua", offline = true},
    },
  },
  logs_menu = {title = "@i18n(app.modules.logs.name)@", entries = {}},
  settings_menu = {
    title = "@i18n(app.modules.settings.name)@",
    entries = {
      {title = "@i18n(app.modules.settings.txt_general)@", icon = "app/gfx/settings.png", script = "app/pages/settings_general.lua", offline = true},
      {title = "@i18n(app.modules.settings.dashboard)@", icon = "app/gfx/settings_dashboard.png", menuId = "settings_dashboard_menu", offline = true},
      {title = "ActiveLook", icon = "app/gfx/settings_activelook.png", menuId = "settings_activelook_menu", offline = true, minLevel = 2},
      {title = "@i18n(app.modules.settings.audio)@", icon = "app/gfx/settings_audio.png", menuId = "settings_audio_menu", offline = true, minLevel = 2},
      {title = "@i18n(app.modules.settings.txt_developer)@", icon = "app/gfx/developer.png", script = "app/pages/developer_settings.lua", offline = true, minLevel = 3},
    },
  },
  settings_dashboard_menu = {
    title = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.dashboard)@",
    entries = {
      {title = "@i18n(app.modules.settings.dashboard_theme)@", icon = "app/gfx/settings_dashboard_theme.png", script = "app/pages/settings_dashboard_theme.lua", offline = true},
      {title = "@i18n(app.modules.settings.dashboard_settings)@", icon = "app/gfx/settings_dashboard_settings.png", script = "app/pages/settings_dashboard_settings.lua", offline = true},
      {title = "@i18n(app.modules.settings.dashboard_toolbar)@", icon = "app/gfx/settings_dashboard.png", script = "app/pages/settings_dashboard_toolbar.lua", offline = true},
    },
  },
  settings_activelook_menu = {
    title = "@i18n(app.modules.settings.name)@ / ActiveLook",
    entries = {
      {title = "@i18n(app.modules.settings.activelook_settings)@", icon = "app/gfx/settings_activelook_settings.png", script = "app/pages/settings_activelook_settings.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_preflight)@", icon = "app/gfx/settings_activelook_preflight.png", script = "app/pages/settings_activelook_preflight.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_inflight)@", icon = "app/gfx/settings_activelook_inflight.png", script = "app/pages/settings_activelook_inflight.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_postflight)@", icon = "app/gfx/settings_activelook_postflight.png", script = "app/pages/settings_activelook_postflight.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_alerts)@", icon = "app/gfx/settings_audio_events.png", script = "app/pages/settings_activelook_alerts.lua", offline = true},
    },
  },
  settings_audio_menu = {
    title = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@",
    entries = {
      {title = "@i18n(app.modules.settings.txt_audio_events)@", icon = "app/gfx/settings_audio_events.png", menuId = "settings_audio_events_menu", offline = true},
      {title = "@i18n(app.modules.settings.txt_audio_switches)@", icon = "app/gfx/settings_audio_switches.png", script = "app/pages/settings_audio_switches.lua", offline = true},
      {title = "@i18n(app.modules.settings.txt_audio_timer)@", icon = "app/gfx/settings_audio_timer.png", script = "app/pages/settings_audio_timer.lua", offline = true},
    },
  },
  -- Issue #2308. This was one page, settings_audio_events.lua, holding every
  -- settings.events key as a run of expansion panels; on a 480x320 radio that
  -- meant scrolling past every unrelated event to change one, and it built
  -- every widget for every event at once. It is a menu of category pages now,
  -- each of which builds only its own fields on open.
  --
  -- The FC status entry is PR #2488's "Status alerts" panel, kept as its own
  -- tile for the reasons on settings_audio_events_status.lua: it is the only
  -- category that needs a live flight controller, and #2488 drew that boundary
  -- deliberately.
  --
  -- The Link entry is issue #2311's telemetry lost/recovered pair. A Link tile
  -- used to be offered by nothing on purpose: settings.events had no link key
  -- and tasks/audio_events.lua answered a down link by clearing its alert state
  -- and returning -- it announced nothing about the link, so there was nothing
  -- for a toggle to switch. That is no longer true, and the announcement is
  -- gated on the model having been armed when the link went, which is what
  -- keeps a bench power-down silent.
  --
  -- Every entry carries offline = true: the whole subtree is local settings
  -- with no MSP read, which is why it was reachable without a flight
  -- controller before and must stay reachable now.
  settings_audio_events_menu = {
    title = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@ / @i18n(app.modules.settings.txt_audio_events)@",
    entries = {
      {title = "@i18n(app.modules.settings.voltage)@", icon = "app/gfx/power_battery.png", script = "app/pages/settings_audio_events_voltage.lua", offline = true},
      {title = "@i18n(app.modules.settings.esc_temperature)@", icon = "app/gfx/esc_motors.png", script = "app/pages/settings_audio_events_esc.lua", offline = true},
      {title = "@i18n(app.modules.settings.fuel)@", icon = "app/gfx/power_smartfuel.png", script = "app/pages/settings_audio_events_fuel.lua", offline = true},
      {title = "@i18n(app.modules.settings.governor_state)@", icon = "app/gfx/governor.png", script = "app/pages/settings_audio_events_governor.lua", offline = true},
      {title = "@i18n(app.modules.settings.audio_event_state)@", icon = "app/gfx/governor.png", script = "app/pages/settings_audio_events_state.lua", offline = true},
      {title = "@i18n(app.modules.settings.status_alerts)@", icon = "app/gfx/diagnostics_info.png", script = "app/pages/settings_audio_events_status.lua", offline = true},
      {title = "@i18n(app.modules.settings.link)@", icon = "app/gfx/diagnostics_elrs_link.png", script = "app/pages/settings_audio_events_link.lua", offline = true},
      {title = "@i18n(app.modules.settings.rescue_alerts)@", icon = "app/gfx/rescue.png", script = "app/pages/settings_audio_events_rescue.lua", offline = true},
      {title = "@i18n(app.modules.settings.on_connect)@", icon = "app/gfx/beepers.png", script = "app/pages/settings_audio_events_connect.lua", offline = true},
    },
  },
  developer_menu = {
    title = "@i18n(app.modules.settings.txt_developer)@",
    entries = {
      {title = "@i18n(app.modules.msp_speed.name)@", icon = "app/gfx/developer_msp_speed.png", script = "app/pages/developer_msp_speed.lua"},
      {title = "@i18n(app.modules.msp_exp.name)@", icon = "app/gfx/developer_msp_exp.png", script = "app/pages/developer_msp_exp.lua"},
    },
  },
  -- Matches the original's own `flight_tuning_menu` manifest entry. This
  -- used to be ROOT_ENTRIES itself -- see that variable's own comment above
  -- for why it moved one level deeper. Its entries carry `group` labels;
  -- the first ("Flight Tuning") becomes the screen header. Advanced used to
  -- be a submenu of its own (the original manifest's `advanced_menu`); it
  -- is now a group here, so every tuning page is one tap from Flight Tuning.
  -- `lockedWhileArmed` marks every entry here that writes to the FC -- see the
  -- setup_menu comment above for the policy. Entries with a menuId are never
  -- marked by hand: app/armed_gating.lua derives them from their children.
  flight_tuning_menu = {
    title = "@i18n(app.menu_section_flight_tuning)@",
    entries = {
      {title = "@i18n(app.modules.pids.name)@", icon = "app/gfx/pids.png", script = "app/pages/pids.lua", group = "@i18n(app.menu_section_flight_tuning)@", lockedWhileArmed = true, minLevel = 2},
      {title = "@i18n(app.modules.rates.name)@", icon = "app/gfx/rates.png", script = "app/pages/rates.lua", group = "@i18n(app.menu_section_flight_tuning)@", lockedWhileArmed = true},
      -- Reads what the FC measured in flight and suggests changes to the pages around it.
      -- Gated anyway: the Clear button sends MSP2_CLEAR_TUNE_ADVISOR
      -- (0x5F11, write -- lib/msp_tune_advisor.lua:3 and :34), which resets the
      -- FC's statistics. That is a write to the flight controller, which is
      -- what this menu's policy gates on (see the ROOT_ENTRIES comment), and
      -- the advice on screen is worthless without the numbers behind it.
      {title = "@i18n(app.modules.tune_advisor.name)@", icon = "app/gfx/tune_advisor.png", script = "app/pages/tune_advisor.lua", group = "@i18n(app.menu_section_flight_tuning)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.name)@", icon = "app/gfx/governor.png", menuId = "governor_menu", group = "@i18n(app.menu_section_flight_tuning)@"},
      -- Advanced used to be a submenu of its own; master dissolved it into
      -- groups here (#2473), so these entries carry the group label instead.
      -- All of them are FC writes, so all of them are marked.
      {title = "@i18n(app.modules.filters.name)@", icon = "app/gfx/filters.png", script = "app/pages/filters.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.pid_controller.name)@", icon = "app/gfx/pid_controller.png", script = "app/pages/pid_controller.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.pid_bandwidth.name)@", icon = "app/gfx/pid_bandwidth.png", script = "app/pages/pid_bandwidth.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.autolevel.name)@", icon = "app/gfx/autolevel.png", script = "app/pages/autolevel.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.main_rotor.name)@", icon = "app/gfx/main_rotor.png", script = "app/pages/main_rotor.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.tail_rotor.name)@", icon = "app/gfx/tail_rotor.png", script = "app/pages/tail_rotor.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.rescue.name)@", icon = "app/gfx/rescue.png", script = "app/pages/rescue.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true, minLevel = 3},
      {title = "@i18n(app.modules.rates_advanced.name)@", icon = "app/gfx/rates_advanced.png", menuId = "rates_advanced_menu", group = "@i18n(app.menu_section_advanced)@", minLevel = 3},
    },
  },
  -- Matches the original's own `profile_governor` manifest entry
  -- (General, Flags) -- both now exist as real pages.
  governor_menu = {
    title = "@i18n(app.modules.governor.name)@",
    entries = {
      {title = "@i18n(app.modules.governor.menu_general)@", icon = "app/gfx/governor_general.png", script = "app/pages/governor_general.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.menu_flags)@", icon = "app/gfx/governor_flags.png", script = "app/pages/governor_flags.lua", lockedWhileArmed = true, minLevel = 2},
    },
  },
  -- Matches the original's own `rates_advanced` manifest entry --
  -- every entry now exists (Advanced, Cyclic Behaviour, Rate Table),
  -- plus Collective Curve, which the original does not have.
  -- app/pages/rates_type.lua is the *only* place rates_type can be
  -- changed, matching the original's own page separation -- see its
  -- header comment and app/pages/rates.lua's own for why.
  rates_advanced_menu = {
    title = "@i18n(app.modules.rates_advanced.name)@",
    entries = {
      {title = "@i18n(app.modules.rates_advanced.menu_advanced)@", icon = "app/gfx/rates_advanced_grid.png", script = "app/pages/rates_advanced.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates_advanced.cyclic_behaviour)@", icon = "app/gfx/rates_cyclic.png", script = "app/pages/rates_cyclic.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates_advanced.collective_curve)@", icon = "app/gfx/setup_governor_curves.png", script = "app/pages/rates_collective.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates_advanced.rate_table)@", icon = "app/gfx/rates_type.png", script = "app/pages/rates_type.lua", lockedWhileArmed = true},
    },
  },
}

menu_data.ROOT_ENTRIES = ROOT_ENTRIES
menu_data.MENUS = MENUS

package.loaded["rfsuite.app.menu_data"] = menu_data
return menu_data
