-- Rotorflight system tool.
--
-- Wires together the menu tree (app/menu_container.lua), the
-- return-context stack that makes Back correct at any depth
-- (app/navigation.lua), and Ethos's own physical-Back-key event, then
-- gets out of the way -- app/menu_container.lua does the actual screen
-- building, and each page (e.g. app/pages/pids.lua, app/pages/
-- pid_controller.lua) owns its own form once opened. Following
-- rotorflight-lua-ethos-suite's navigation structure, trimmed to this
-- rebuild's still-small page count; see the comments in
-- app/menu_container.lua for exactly what was cut.
--
-- Owns its own private state. It does not read or write the dashboard
-- widget's or background task's state; the only cross-subsystem talking
-- it does is via lib/bus.lua's "msp.request" topic, and only indirectly,
-- via whichever page is currently open.

-- ── Loaded with the tool, not at boot ───────────────────────────────────────
-- Everything below is only reachable from create() (or from close(), for
-- nav). None of it runs while the background task and the dashboard are up and
-- the tool is closed, which is the state the reported heap figure describes.
--
-- Measured on an X18RS: the ten files reachable from here cost ~42 kB of the
-- Lua heap, and lib/memstats.lua another 2.3 kB, entirely on the radio's
-- permanent floor. That is 3 % of the measured total -- small, but it is the
-- cheapest part of the budget to remove and it removes it from every boot
-- that never opens the tool.
--
-- lib/require.lua memoises into package.loaded, so the second and later calls
-- are a table lookup rather than a re-read and re-parse. The one-liners below
-- are therefore cheap enough to be the right form everywhere.
--
-- NOT deferred: lib/bus.lua, lib/settings_store.lua. The bus subscriptions at
-- module level and settingsStore.developerModeEnabled() both run from here at
-- boot, and the whole point of a deferred load is that it does not.
local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local settingsStore = requireModule("lib/settings_store.lua")
-- Loaded at its one call site in init(), not here: it is only needed when the tool
-- opens, so the module stays out of the boot closure.
local armedGating = nil

local navigation = nil
local menuContainer = nil
local escProtocolGuard = nil
local servoBusGuard = nil
local memstats = nil

local function ensureNavigation()
  if not navigation then
    navigation = requireModule("app/navigation.lua")
  end
  return navigation
end

local function ensureMenuContainer()
  if not menuContainer then
    menuContainer = requireModule("app/menu_container.lua")
  end
  return menuContainer
end

local function ensureEscProtocolGuard()
  if not escProtocolGuard then
    escProtocolGuard = requireModule("app/esc_protocol_guard.lua")
  end
  return escProtocolGuard
end

local function ensureServoBusGuard()
  if not servoBusGuard then
    servoBusGuard = requireModule("app/servo_bus_guard.lua")
  end
  return servoBusGuard
end

local function ensureMemstats()
  if not memstats then
    memstats = requireModule("lib/memstats.lua")
  end
  return memstats
end

local developerModeEnabled = false

local APP_SESSION_PACKAGE_KEYS = {
  "rfsuite.app.pages.esc_forward_4way",
  "rfsuite.app.pages.esc_forward_vendor",
}

-- This tool's top-level tile list, and the submenu tree it opens into.
-- Both mirror the real menu tree in rotorflight-lua-ethos-suite's own
-- app/modules/manifest.lua -- reviewed directly rather than re-derived,
-- so pages land in the same place a pilot already familiar with that
-- suite would expect, without reusing any of that project's actual
-- module code. `group` renders as a section label above its tile row
-- (see app/menu_container.lua) -- matching that suite's own section
-- labels ("Configuration", "System").
--
-- **Root screen is "Configuration", not a flat tile list** -- corrected
-- after a live screenshot of the original's own actual root showed two
-- section groups: "Configuration" (Flight Tuning, Setup) and "System"
-- (Tools, Logs, Settings, Developer), not PIDs/Rates/Governor/Advanced
-- sitting directly at the top level the way an earlier version of this
-- rebuild had them (before the manifest was reviewed this closely).
-- ROOT_ENTRIES now has all 6 of the original's own root tiles, matching
-- its section grouping/order exactly -- "Flight Tuning" is one of two
-- with a real destination (MENUS.flight_tuning_menu, which holds what
-- used to be ROOT_ENTRIES itself: PIDs/Rates/Governor/Advanced,
-- unchanged relative order); "Setup" is the other, now that
-- MENUS.setup_menu has its own first real entry (Configuration -- see
-- app/pages/configuration.lua). The remaining 4 (Tools, Logs, Settings,
-- Developer) are **scaffolded, not built**: each opens an empty tile
-- screen (just the header + Back, via its own zero-entry MENUS.*_menu
-- below) rather than a dead/crashing tile or a placeholder page file,
-- since none of those modules exist in this rebuild yet -- add real
-- entries to the matching *_menu table below as each one actually gets
-- built, same structure-only convention as everywhere else in this
-- file. (The original's own Logs/Developer tiles are single leaf pages,
-- not submenus -- using an empty submenu placeholder for those two as
-- well, rather than a dummy page file, keeps every still-scaffolded tile
-- uniform until there's real content behind it. Setup's own remaining 10
-- entries -- Radio Config, Telemetry, Accelerometer, Alignment, Ports,
-- Mixer, Servos, Controls, Power, ESC & Motors, Governor -- are
-- similarly still unbuilt; MENUS.setup_menu just isn't *entirely* empty
-- any more.)
-- Tile titles reuse the exact same i18n tag each page uses for its own
-- PAGE_TITLE (e.g. app/pages/pids.lua) rather than a separate literal --
-- i18n tags resolve via build-time text substitution (see
-- .vscode/scripts/resolve_i18n_tags.py), so every occurrence of the same
-- tag always resolves identically; two different literals for "the same
-- name" could silently drift out of sync with each other.
local ROOT_ENTRIES = {
  {title = "@i18n(app.menu_section_flight_tuning)@", icon = lcd.loadMask("app/gfx/flight_tuning.png"), menuId = "flight_tuning_menu", group = "@i18n(app.header_configuration)@"},
  {title = "@i18n(app.modules.hardware_setup.name)@", icon = lcd.loadMask("app/gfx/hardware.png"), menuId = "setup_menu", group = "@i18n(app.header_configuration)@"},
  -- Wizards, beside Setup as in the EdgeTX suite (app/manifest.lua's wizards_menu).
  {title = "@i18n(app.modules.wizards.name)@", icon = lcd.loadMask("app/gfx/setup_wizard.png"), menuId = "wizards_menu", group = "@i18n(app.header_configuration)@"},
  {title = "@i18n(app.menu_section_tools)@", icon = lcd.loadMask("app/gfx/tools.png"), menuId = "tools_menu", group = "@i18n(app.header_system)@", offline = true},
  {title = "@i18n(app.modules.logs.name)@", icon = lcd.loadMask("app/gfx/logs.png"), script = "app/pages/logs.lua", group = "@i18n(app.header_system)@", offline = true},
  {title = "@i18n(app.modules.settings.name)@", icon = lcd.loadMask("app/gfx/settings.png"), menuId = "settings_menu", group = "@i18n(app.header_system)@", offline = true},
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
  setup_menu = {
    title = "@i18n(app.modules.hardware_setup.name)@",
    entries = {
      {title = "@i18n(app.modules.configuration.name)@", icon = lcd.loadMask("app/gfx/configuration.png"), script = "app/pages/configuration.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.ports.name)@", icon = lcd.loadMask("app/gfx/ports.png"), script = "app/pages/ports.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.radio_config.name)@", icon = lcd.loadMask("app/gfx/radio_config.png"), script = "app/pages/radio_config.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.telemetry.name)@", icon = lcd.loadMask("app/gfx/telemetry.png"), script = "app/pages/telemetry.lua", group = "@i18n(app.menu_section_board_radio)@", lockedWhileArmed = true},
      {title = "@i18n(app.menu_section_controls)@", icon = lcd.loadMask("app/gfx/controls.png"), menuId = "controls_menu", group = "@i18n(app.menu_section_board_radio)@"},
      {title = "@i18n(app.modules.accelerometer.name)@", icon = lcd.loadMask("app/gfx/accelerometer.png"), script = "app/pages/accelerometer.lua", group = "@i18n(app.menu_section_sensors)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.alignment.name)@", icon = lcd.loadMask("app/gfx/alignment.png"), script = "app/pages/alignment.lua", group = "@i18n(app.menu_section_sensors)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.mixer.name)@", icon = lcd.loadMask("app/gfx/mixer.png"), menuId = "mixer_menu", group = "@i18n(app.menu_section_mixer_servos)@"},
      {title = "@i18n(app.modules.servos.name)@", icon = lcd.loadMask("app/gfx/servos.png"), menuId = "servos_menu", group = "@i18n(app.menu_section_mixer_servos)@"},
      {title = "@i18n(app.modules.power.name)@", icon = lcd.loadMask("app/gfx/power.png"), menuId = "power_menu", group = "@i18n(app.menu_section_power_motors)@"},
      {title = "@i18n(app.modules.esc_motors.name)@", icon = lcd.loadMask("app/gfx/esc_motors.png"), menuId = "esc_motors_menu", group = "@i18n(app.menu_section_power_motors)@"},
      {title = "@i18n(app.modules.governor.name)@", icon = lcd.loadMask("app/gfx/setup_governor.png"), menuId = "setup_governor_menu", group = "@i18n(app.menu_section_power_motors)@"},
    },
  },
  mixer_menu = {
    title = "@i18n(app.modules.mixer.name)@",
    entries = {
      {title = "@i18n(app.modules.mixer.swash)@", icon = lcd.loadMask("app/gfx/mixer_swash.png"), script = "app/pages/mixer_swash.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.mixer.geometry)@", icon = lcd.loadMask("app/gfx/mixer_geometry.png"), script = "app/pages/mixer_geometry.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.mixer.tail)@", icon = lcd.loadMask("app/gfx/mixer_tail.png"), script = "app/pages/mixer_tail.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.mixer.trims)@", icon = lcd.loadMask("app/gfx/mixer_trims.png"), script = "app/pages/mixer_trims.lua", lockedWhileArmed = true},
    },
  },
  servos_menu = {
    title = "@i18n(app.modules.servos.name)@",
    entries = {
      {title = "@i18n(app.modules.servos.pwm)@", icon = lcd.loadMask("app/gfx/servos_pwm.png"), script = "app/pages/servos_pwm.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.servos.bus)@", icon = lcd.loadMask("app/gfx/servos_bus.png"), script = "app/pages/servos_bus.lua", requiresServoBus = true, lockedWhileArmed = true},
    },
  },
  controls_menu = {
    title = "@i18n(app.menu_section_controls)@",
    entries = {
      {title = "@i18n(app.modules.modes.name)@", icon = lcd.loadMask("app/gfx/modes.png"), script = "app/pages/modes.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.adjustments.name)@", icon = lcd.loadMask("app/gfx/adjustments.png"), script = "app/pages/adjustments.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.failsafe.name)@", icon = lcd.loadMask("app/gfx/failsafe.png"), script = "app/pages/failsafe.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.beepers.name)@", icon = lcd.loadMask("app/gfx/beepers.png"), menuId = "beepers_menu"},
      {title = "@i18n(app.modules.blackbox.name)@", icon = lcd.loadMask("app/gfx/blackbox.png"), menuId = "blackbox_menu"},
      -- Deliberately NOT locked: Stats reads the locally stored
      -- model.stats.update record, never writes the FC. Keeping it
      -- reachable is also what keeps controls_menu itself unlocked (see
      -- app/armed_gating.lua's "all children locked" rule), so
      -- Modes/Adjustments/Failsafe get their own badges instead.
      {title = "@i18n(app.modules.stats.name)@", icon = lcd.loadMask("app/gfx/stats.png"), script = "app/pages/stats.lua"},
    },
  },
  beepers_menu = {
    title = "@i18n(app.modules.beepers.name)@",
    entries = {
      {title = "@i18n(app.modules.beepers.menu_configuration)@", icon = lcd.loadMask("app/gfx/beepers_configuration.png"), script = "app/pages/beepers_configuration.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.beepers.menu_dshot)@", icon = lcd.loadMask("app/gfx/beepers_dshot.png"), script = "app/pages/beepers_dshot.lua", lockedWhileArmed = true},
    },
  },
  blackbox_menu = {
    title = "@i18n(app.modules.blackbox.name)@",
    entries = {
      {title = "@i18n(app.modules.blackbox.menu_configuration)@", icon = lcd.loadMask("app/gfx/blackbox_configuration.png"), script = "app/pages/blackbox_configuration.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.blackbox.menu_logging)@", icon = lcd.loadMask("app/gfx/blackbox_logging.png"), script = "app/pages/blackbox_logging.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.blackbox.menu_status)@", icon = lcd.loadMask("app/gfx/blackbox_status.png"), script = "app/pages/blackbox_status.lua", lockedWhileArmed = true},
    },
  },
  power_menu = {
    title = "@i18n(app.modules.power.name)@",
    entries = {
      {title = "@i18n(app.modules.power.battery_name)@", icon = lcd.loadMask("app/gfx/power_battery.png"), script = "app/pages/power_battery.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.power.alert_name)@", icon = lcd.loadMask("app/gfx/power.png"), script = "app/pages/power_alerts.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.power.source_name)@", icon = lcd.loadMask("app/gfx/power_source.png"), script = "app/pages/power_source.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.power.smartfuel_name)@", icon = lcd.loadMask("app/gfx/power_smartfuel.png"), script = "app/pages/power_smartfuel.lua", lockedWhileArmed = true},
      -- Deliberately not marked: this page stores the model's own ESC current limit and asks the
      -- flight controller for nothing, so it stays open while armed -- the policy above.
      {title = "@i18n(app.modules.power.preferences_name)@", icon = lcd.loadMask("app/gfx/power.png"), script = "app/pages/power_preferences.lua"},
    },
  },
  esc_motors_menu = {
    title = "@i18n(app.modules.esc_motors.name)@",
    entries = {
      {title = "@i18n(app.modules.esc_motors.motor_override)@", icon = lcd.loadMask("app/gfx/esc_motors_motor_override.png"), script = "app/pages/motor_override.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_motors.throttle)@", icon = lcd.loadMask("app/gfx/esc_motors_throttle.png"), script = "app/pages/esc_motors_throttle.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_motors.telemetry)@", icon = lcd.loadMask("app/gfx/esc_motors_telemetry.png"), script = "app/pages/esc_motors_telemetry.lua", lockedWhileArmed = true},
      -- Lit only on SRXL2 ESC telemetry (14): the firmware forces that protocol
      -- whenever a serial port carries the SRXL2 ESC function, which is when
      -- these settings mean anything.
      {title = "@i18n(app.modules.esc_motors.srxl2)@", icon = lcd.loadMask("app/gfx/esc_motors_telemetry.png"), script = "app/pages/esc_motors_srxl2.lua", escProtocolId = 14, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_motors.rpm)@", icon = lcd.loadMask("app/gfx/esc_motors_rpm.png"), script = "app/pages/esc_motors_rpm.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.name)@", icon = lcd.loadMask("app/gfx/esc_tools.png"), menuId = "esc_forward_menu"},
    },
  },
  esc_forward_menu = {
    title = "@i18n(app.modules.esc_tools.name)@",
    -- All of these flash or write ESC firmware over a serial link -- the
    -- most destructive thing this tool can do, and the reason #2307 adds
    -- its own armed gating to the ESC pages themselves.
    entries = {
      {title = "@i18n(app.modules.esc_tools.mfg.hw5.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_hw5.png"), script = "app/pages/esc_forward_hw5.lua", escProtocolId = 3, lockedWhileArmed = true},
      -- Goosky ESCs run AM32 firmware; protocol 16 (Goosky, API 12.10) is the firmware's
      -- alias of 1 (BLHeli32), so AM32 answers under either and Goosky is the same editor
      -- under its own brand.
      {title = "@i18n(app.modules.esc_tools.mfg.am32.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_am32.png"), script = "app/pages/esc_forward_am32.lua", escProtocolIds = {1, 16}, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.goosky.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_goosky.png"), script = "app/pages/esc_forward_goosky.lua", escProtocolIds = {16, 1}, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.blheli_s.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_blheli_s.png"), script = "app/pages/esc_forward_blheli_s.lua", escProtocolId = 1, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.bluejay.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_bluejay.png"), script = "app/pages/esc_forward_bluejay.lua", escProtocolId = 1, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.flrtr.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_flyrotor.png"), script = "app/pages/esc_forward_flyrotor.lua", escProtocolId = 10, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.omp.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_omp.png"), script = "app/pages/esc_forward_omp.lua", escProtocolId = 6, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.scorp.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_scorpion.png"), script = "app/pages/esc_forward_scorpion.lua", escProtocolId = 4, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.xdfly.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_xdfly.png"), script = "app/pages/esc_forward_xdfly.lua", escProtocolId = 12, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.yge.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_yge.png"), script = "app/pages/esc_forward_yge.lua", escProtocolId = 9, lockedWhileArmed = true},
      {title = "@i18n(app.modules.esc_tools.mfg.ztw.name)@", icon = lcd.loadMask("app/gfx/esc_mfg_ztw.png"), script = "app/pages/esc_forward_ztw.lua", escProtocolId = 7, lockedWhileArmed = true},
    },
  },
  setup_governor_menu = {
    title = "@i18n(app.modules.governor.name)@",
    entries = {
      {title = "@i18n(app.modules.governor.menu_general)@", icon = lcd.loadMask("app/gfx/setup_governor_general.png"), script = "app/pages/setup_governor_general.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.menu_time)@", icon = lcd.loadMask("app/gfx/setup_governor_time.png"), script = "app/pages/setup_governor_time.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.menu_filters)@", icon = lcd.loadMask("app/gfx/setup_governor_filters.png"), script = "app/pages/setup_governor_filters.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.menu_curves)@", icon = lcd.loadMask("app/gfx/setup_governor_curves.png"), script = "app/pages/setup_governor_curves.lua", lockedWhileArmed = true},
    },
  },
  -- The guided setups. Model setup (app/pages/setup_wizard.lua) moves servos
  -- and writes the whole setup, so it is locked while armed.
  wizards_menu = {
    title = "@i18n(app.modules.wizards.name)@",
    entries = {
      {title = "@i18n(app.modules.wizards.model_setup)@", icon = lcd.loadMask("app/gfx/setup_wizard.png"), script = "app/pages/setup_wizard.lua", lockedWhileArmed = true},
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
      {title = "@i18n(app.modules.copyprofiles.name)@", icon = lcd.loadMask("app/gfx/copy_profiles.png"), script = "app/pages/copy_profiles.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.profile_select.name)@", icon = lcd.loadMask("app/gfx/profile_select.png"), script = "app/pages/profile_select.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.diagnostics.name)@", icon = lcd.loadMask("app/gfx/diagnostics.png"), menuId = "diagnostics_menu", offline = true},
      {title = "@i18n(app.modules.settings.txt_developer)@", icon = lcd.loadMask("app/gfx/developer.png"), menuId = "developer_menu", visibleWhen = function() return developerModeEnabled == true end},
    },
  },
  diagnostics_menu = {
    title = "@i18n(app.modules.diagnostics.name)@",
    entries = {
      {title = "@i18n(app.modules.rfstatus.name)@", icon = lcd.loadMask("app/gfx/diagnostics_rfstatus.png"), script = "app/pages/diagnostics_rfstatus.lua", offline = true},
      {title = "@i18n(app.modules.elrs_telemetry.name)@", icon = lcd.loadMask("app/gfx/diagnostics_elrs_link.png"), script = "app/pages/diagnostics_elrs_link.lua"},
      {title = "@i18n(app.modules.fblstatus.name)@", icon = lcd.loadMask("app/gfx/diagnostics_fblstatus.png"), script = "app/pages/diagnostics_fblstatus.lua"},
      {title = "@i18n(app.modules.info.name)@", icon = lcd.loadMask("app/gfx/diagnostics_info.png"), script = "app/pages/diagnostics_info.lua", offline = true},
    },
  },
  logs_menu = {title = "@i18n(app.modules.logs.name)@", entries = {}},
  settings_menu = {
    title = "@i18n(app.modules.settings.name)@",
    entries = {
      {title = "@i18n(app.modules.settings.txt_general)@", icon = lcd.loadMask("app/gfx/settings.png"), script = "app/pages/settings_general.lua", offline = true},
      {title = "@i18n(app.modules.settings.dashboard)@", icon = lcd.loadMask("app/gfx/settings_dashboard.png"), menuId = "settings_dashboard_menu", offline = true},
      {title = "ActiveLook", icon = lcd.loadMask("app/gfx/settings_activelook.png"), menuId = "settings_activelook_menu", offline = true},
      {title = "@i18n(app.modules.settings.audio)@", icon = lcd.loadMask("app/gfx/settings_audio.png"), menuId = "settings_audio_menu", offline = true},
      {title = "@i18n(app.modules.settings.txt_developer)@", icon = lcd.loadMask("app/gfx/developer.png"), script = "app/pages/developer_settings.lua", offline = true},
    },
  },
  settings_dashboard_menu = {
    title = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.dashboard)@",
    entries = {
      {title = "@i18n(app.modules.settings.dashboard_theme)@", icon = lcd.loadMask("app/gfx/settings_dashboard_theme.png"), script = "app/pages/settings_dashboard_theme.lua", offline = true},
      {title = "@i18n(app.modules.settings.dashboard_settings)@", icon = lcd.loadMask("app/gfx/settings_dashboard_settings.png"), script = "app/pages/settings_dashboard_settings.lua", offline = true},
      {title = "@i18n(app.modules.settings.dashboard_toolbar)@", icon = lcd.loadMask("app/gfx/settings_dashboard.png"), script = "app/pages/settings_dashboard_toolbar.lua", offline = true},
    },
  },
  settings_activelook_menu = {
    title = "@i18n(app.modules.settings.name)@ / ActiveLook",
    entries = {
      {title = "@i18n(app.modules.settings.activelook_settings)@", icon = lcd.loadMask("app/gfx/settings_activelook_settings.png"), script = "app/pages/settings_activelook_settings.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_preflight)@", icon = lcd.loadMask("app/gfx/settings_activelook_preflight.png"), script = "app/pages/settings_activelook_preflight.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_inflight)@", icon = lcd.loadMask("app/gfx/settings_activelook_inflight.png"), script = "app/pages/settings_activelook_inflight.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_postflight)@", icon = lcd.loadMask("app/gfx/settings_activelook_postflight.png"), script = "app/pages/settings_activelook_postflight.lua", offline = true},
      {title = "@i18n(app.modules.settings.activelook_alerts)@", icon = lcd.loadMask("app/gfx/settings_audio_events.png"), script = "app/pages/settings_activelook_alerts.lua", offline = true},
    },
  },
  settings_audio_menu = {
    title = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.audio)@",
    entries = {
      {title = "@i18n(app.modules.settings.txt_audio_events)@", icon = lcd.loadMask("app/gfx/settings_audio_events.png"), menuId = "settings_audio_events_menu", offline = true},
      {title = "@i18n(app.modules.settings.txt_audio_switches)@", icon = lcd.loadMask("app/gfx/settings_audio_switches.png"), script = "app/pages/settings_audio_switches.lua", offline = true},
      {title = "@i18n(app.modules.settings.txt_audio_timer)@", icon = lcd.loadMask("app/gfx/settings_audio_timer.png"), script = "app/pages/settings_audio_timer.lua", offline = true},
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
      {title = "@i18n(app.modules.settings.voltage)@", icon = lcd.loadMask("app/gfx/power_battery.png"), script = "app/pages/settings_audio_events_voltage.lua", offline = true},
      {title = "@i18n(app.modules.settings.esc_temperature)@", icon = lcd.loadMask("app/gfx/esc_motors.png"), script = "app/pages/settings_audio_events_esc.lua", offline = true},
      {title = "@i18n(app.modules.settings.fuel)@", icon = lcd.loadMask("app/gfx/power_smartfuel.png"), script = "app/pages/settings_audio_events_fuel.lua", offline = true},
      {title = "@i18n(app.modules.settings.audio_event_state)@", icon = lcd.loadMask("app/gfx/governor.png"), script = "app/pages/settings_audio_events_state.lua", offline = true},
      {title = "@i18n(app.modules.settings.status_alerts)@", icon = lcd.loadMask("app/gfx/diagnostics_info.png"), script = "app/pages/settings_audio_events_status.lua", offline = true},
      {title = "@i18n(app.modules.settings.link)@", icon = lcd.loadMask("app/gfx/diagnostics_elrs_link.png"), script = "app/pages/settings_audio_events_link.lua", offline = true},
      {title = "@i18n(app.modules.settings.model_announcement)@", icon = lcd.loadMask("app/gfx/beepers.png"), script = "app/pages/settings_audio_events_announcement.lua", offline = true},
    },
  },
  developer_menu = {
    title = "@i18n(app.modules.settings.txt_developer)@",
    entries = {
      {title = "@i18n(app.modules.msp_speed.name)@", icon = lcd.loadMask("app/gfx/developer_msp_speed.png"), script = "app/pages/developer_msp_speed.lua"},
      {title = "@i18n(app.modules.msp_exp.name)@", icon = lcd.loadMask("app/gfx/developer_msp_exp.png"), script = "app/pages/developer_msp_exp.lua"},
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
{title = "@i18n(app.modules.pids.name)@", icon = lcd.loadMask("app/gfx/pids.png"), script = "app/pages/pids.lua", group = "@i18n(app.menu_section_flight_tuning)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates.name)@", icon = lcd.loadMask("app/gfx/rates.png"), script = "app/pages/rates.lua", group = "@i18n(app.menu_section_flight_tuning)@", lockedWhileArmed = true},
      -- Reads what the FC measured in flight and suggests changes to the pages around it.
      -- Gated anyway: the Clear button sends MSP2_CLEAR_TUNE_ADVISOR
      -- (0x5F11, write -- lib/msp_tune_advisor.lua:3 and :34), which resets the
      -- FC's statistics. That is a write to the flight controller, which is
      -- what this menu's policy gates on (see the ROOT_ENTRIES comment), and
      -- the advice on screen is worthless without the numbers behind it.
      {title = "@i18n(app.modules.tune_advisor.name)@", icon = lcd.loadMask("app/gfx/tune_advisor.png"), script = "app/pages/tune_advisor.lua", group = "@i18n(app.menu_section_flight_tuning)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.name)@", icon = lcd.loadMask("app/gfx/governor.png"), menuId = "governor_menu", group = "@i18n(app.menu_section_flight_tuning)@"},
      -- Advanced used to be a submenu of its own; master dissolved it into
      -- groups here (#2473), so these entries carry the group label instead.
      -- All of them are FC writes, so all of them are marked.
      {title = "@i18n(app.modules.filters.name)@", icon = lcd.loadMask("app/gfx/filters.png"), script = "app/pages/filters.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.pid_controller.name)@", icon = lcd.loadMask("app/gfx/pid_controller.png"), script = "app/pages/pid_controller.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.pid_bandwidth.name)@", icon = lcd.loadMask("app/gfx/pid_bandwidth.png"), script = "app/pages/pid_bandwidth.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.autolevel.name)@", icon = lcd.loadMask("app/gfx/autolevel.png"), script = "app/pages/autolevel.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.main_rotor.name)@", icon = lcd.loadMask("app/gfx/main_rotor.png"), script = "app/pages/main_rotor.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.tail_rotor.name)@", icon = lcd.loadMask("app/gfx/tail_rotor.png"), script = "app/pages/tail_rotor.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rescue.name)@", icon = lcd.loadMask("app/gfx/rescue.png"), script = "app/pages/rescue.lua", group = "@i18n(app.menu_section_advanced)@", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates_advanced.name)@", icon = lcd.loadMask("app/gfx/rates_advanced.png"), menuId = "rates_advanced_menu", group = "@i18n(app.menu_section_advanced)@"},
    },
  },
  -- Matches the original's own `profile_governor` manifest entry
  -- (General, Flags) -- both now exist as real pages.
  governor_menu = {
    title = "@i18n(app.modules.governor.name)@",
    entries = {
      {title = "@i18n(app.modules.governor.menu_general)@", icon = lcd.loadMask("app/gfx/governor_general.png"), script = "app/pages/governor_general.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.governor.menu_flags)@", icon = lcd.loadMask("app/gfx/governor_flags.png"), script = "app/pages/governor_flags.lua", lockedWhileArmed = true},
    },
  },
  -- Matches the original's own `rates_advanced` manifest entry --
  -- every entry now exists (Advanced, Cyclic Behaviour, Rate Table).
  -- app/pages/rates_type.lua is the *only* place rates_type can be
  -- changed, matching the original's own page separation -- see its
  -- header comment and app/pages/rates.lua's own for why.
  rates_advanced_menu = {
    title = "@i18n(app.modules.rates_advanced.name)@",
    entries = {
      {title = "@i18n(app.modules.rates_advanced.menu_advanced)@", icon = lcd.loadMask("app/gfx/rates_advanced_grid.png"), script = "app/pages/rates_advanced.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates_advanced.cyclic_behaviour)@", icon = lcd.loadMask("app/gfx/rates_cyclic.png"), script = "app/pages/rates_cyclic.lua", lockedWhileArmed = true},
      {title = "@i18n(app.modules.rates_advanced.rate_table)@", icon = lcd.loadMask("app/gfx/rates_type.png"), script = "app/pages/rates_type.lua", lockedWhileArmed = true},
    },
  },
}

-- The navigation stack itself. Created alongside the first tool open, because
-- that is the first moment anything can push onto it -- create() threads it
-- into menu_container.openRoot(), and close() clears it. Both of those are
-- inside the tool's own lifecycle, so holding a nil here costs one table plus
-- three closures and saves navigation.lua's module code on every boot that
-- never opens the tool.
local nav = nil

local function ensureNav()
  if not nav then
    nav = ensureNavigation().new()
  end
  return nav
end

local currentEventHandler = nil
local currentCleanupHandler = nil
local currentPaintHandler = nil
-- Forwards this tool's own registered `wakeup` (called by Ethos on every
-- tick while THIS tool owns the screen) to whichever page is currently
-- open -- see app/pages/pids.lua's use of this for why a page needs it:
-- form.openProgressDialog() only works reliably when called from here, not
-- from a callback nested inside the background task's own wakeup (even
-- though lib/bus.lua's pub/sub technically runs in the same Lua state,
-- Ethos still distinguishes "the active tool's own tick" from "some other
-- subsystem's callback chain" for spawning new UI like a modal dialog).
local currentWakeupHandler = nil

-- Background task publishes "task.status" every 0.5s (tasks/background.lua's
-- TASK_STATUS_INTERVAL) whenever its own wakeup fires -- but Ethos only calls
-- that wakeup on its own schedule, and under heavy CPU load (big pcall'd
-- work elsewhere, LCD paint spikes, etc.) a cycle or two can be skipped. A
-- tight timeout here turned a transient scheduling delay into a false
-- "background task missing" alert while the task was in fact still alive
-- and about to catch up. Give it enough slack (~6 missed heartbeats) to
-- ride out ordinary load spikes without masking a genuinely dead task for
-- long.
local TASK_STATUS_TIMEOUT = 3.0
-- A deliberately generous margin (10s) so a normal, if slightly slow,
-- device boot never trips this alert as a false positive before the
-- background task has had a real chance to publish its first
-- "task.status" -- widened well past its original 0.75s after that
-- exact false positive was caught live.
local TASK_ALERT_GRACE = 10.0
local TASK_ALERT_TITLE = "@i18n(app.msg_background_task_missing_title)@"
local TASK_ALERT_BODY = "@i18n(app.msg_background_task_missing_body)@"
local BTN_OK = "@i18n(app.btn_ok)@"

local appOpenedAt = nil
local taskStatusAt = nil
local sessionConnected = false
-- Armed state, fed by the "session.update" subscription below and read by
-- app/menu_container.lua's tile badging (#2302) through the closure passed
-- to openRoot -- menu_container gets a function, not this value, because
-- it polls the current state on its own wakeup rather than being rebuilt
-- on every session publish.
local sessionArmed = false
local taskAlertPending = false
local taskAlertOpen = false
local taskAlertShown = false

local function isBackgroundTaskRunning()
  return taskStatusAt ~= nil and (os.clock() - taskStatusAt) <= TASK_STATUS_TIMEOUT
end

local function backgroundTaskGraceExpired()
  return appOpenedAt ~= nil and (os.clock() - appOpenedAt) >= TASK_ALERT_GRACE
end

local function requestBackgroundTaskAlert()
  if taskAlertOpen or taskAlertShown then return end
  taskAlertPending = true
end

local function showBackgroundTaskAlert()
  if not taskAlertPending or taskAlertOpen or taskAlertShown then return end
  taskAlertPending = false
  taskAlertOpen = true
  taskAlertShown = true
  form.openDialog({
    title = TASK_ALERT_TITLE,
    message = TASK_ALERT_BODY,
    buttons = {
      {label = BTN_OK, action = function()
        taskAlertOpen = false
        return true
      end},
    },
    wakeup = function() end,
    paint = function() end,
    options = TEXT_LEFT,
  })
end

local taskGuard = {
  isRunning = isBackgroundTaskRunning,
  isConnected = function() return sessionConnected == true end,
  graceExpired = backgroundTaskGraceExpired,
  requestAlert = requestBackgroundTaskAlert,
}

-- The two menu guards are attached to their menus on first tool open, not at
-- module level. escProtocolGuard.new() and servoBusGuard.new() are the only
-- call sites, and the guard objects are only consulted by menu_container while
-- it decides whether an entry is enterable -- which cannot happen before
-- create(). Assigning them here rather than at parse time is what keeps
-- lib/msp_esc_sensor_config.lua and lib/msp_serial_config.lua off the boot
-- floor; see the file header for the measured figure.
local function installMenuGuards()
  MENUS.esc_forward_menu.guard = ensureEscProtocolGuard().new({
    canRequest = function()
      return isBackgroundTaskRunning() and sessionConnected == true
    end,
  })

  -- Gates only the SRXL2 ESC entry; the others carry no escProtocolId.
  MENUS.esc_motors_menu.guard = ensureEscProtocolGuard().new({
    canRequest = function()
      return isBackgroundTaskRunning() and sessionConnected == true
    end,
  })

  MENUS.servos_menu.guard = ensureServoBusGuard().new({
    canRequest = function()
      return isBackgroundTaskRunning() and sessionConnected == true
    end,
  })
end

bus.subscribe("task.status", function(status)
  if status and status.running then
    taskStatusAt = tonumber(status.updatedAt) or os.clock()
    taskAlertPending = false
    taskAlertShown = false
  end
end)

bus.subscribe("session.update", function(session)
  -- An unsupported FC (wrong firmware family, or below this suite's own
  -- MSP API floor -- see lib/msp_api_version.lua) must gate every
  -- connection-only menu/tool the exact same way a dead link does: the
  -- link being up doesn't mean any of the MSP traffic those pages depend
  -- on can be trusted. apiVersionSupported ~= false (not a strict ==
  -- true) so a not-yet-completed handshake doesn't wrongly lock out menus
  -- before the version read has had a chance to answer.
  sessionConnected = session and session.connected == true and session.apiVersionSupported ~= false
  -- Armed state for #2302's menu tile badging. Deliberately a strict
  -- `== true`: tasks/session.lua publishes isArmed as nil until the FC's
  -- armflags sensor has reported at least once, and "not known yet" has to
  -- read as disarmed or every connection-gated menu would badge itself
  -- during the seconds before the first telemetry frame lands.
  sessionArmed = session ~= nil and session.isArmed == true
end)

local function updateDeveloperMode(settings)
  settings = settings or settingsStore.load()
  developerModeEnabled = settingsStore.developerModeEnabled(settings)
  return settings
end

bus.subscribe("settings.update", updateDeveloperMode)

local function setEventHandler(handler)
  currentEventHandler = handler
end

local function setWakeupHandler(handler)
  currentWakeupHandler = handler
end

local function setPaintHandler(handler)
  currentPaintHandler = handler
end

local function setCleanupHandler(handler)
  currentCleanupHandler = handler
end

local function create()
  appOpenedAt = os.clock()
  taskAlertPending = false
  taskAlertOpen = false
  taskAlertShown = false
  local settings = updateDeveloperMode()
  -- Reuse this read: a second full load during the cold menu build can exceed
  -- Ethos's create() instruction budget before any tiles have been created.
  ensureMemstats().setSettings(settings)
  -- Guards first: menu_container consults them while building the first
  -- screen, so they have to be in place before openRoot() runs.
  installMenuGuards()
  -- Then the armed gating, and the order is not interchangeable: resolve()
  -- reads the guard assignments out of MENUS, so it has to run after
  -- installMenuGuards() has put them there, and before openRoot() builds the
  -- tiles from what it resolved.
  armedGating = armedGating or requireModule("app/armed_gating.lua")
  armedGating.resolve(ROOT_ENTRIES, MENUS)
  -- ensureNav() rather than the `nav` local, because master made the
  -- navigation module lazy in #2421. The ninth argument is this pull
  -- request's armedState getter; menu_container.openRoot takes it
  -- (menu_container.lua:521).
  -- A jump from the dashboard toolbar opens its target directly; the root is
  -- still on the stack, so Back returns to it. Opening the root first would
  -- build it twice inside create()'s instruction budget.
  local jumpTarget = requireModule("lib/tool_target.lua").take()
  if jumpTarget then
    ensureMenuContainer().openTarget(ensureNav(), MENUS, ROOT_ENTRIES, jumpTarget, setEventHandler, setWakeupHandler, setPaintHandler, setCleanupHandler, taskGuard, function() return sessionArmed end)
  else
    ensureMenuContainer().openRoot(ensureNav(), ROOT_ENTRIES, setEventHandler, setWakeupHandler, setPaintHandler, setCleanupHandler, MENUS, taskGuard, function() return sessionArmed end)
  end
  -- Lets background-screen widgets (widgets/dashboard.lua) skip their own
  -- wakeup work while this full-screen tool owns the display -- matches
  -- master's rfsuite.tasks.appRunning gate (dashboard.lua's wakeup()).
  bus.publish("app.state", {running = true})
  return {}
end

local function wakeup(state)
  if currentWakeupHandler then
    currentWakeupHandler()
  end
  showBackgroundTaskAlert()
end

local function paint(state)
  if currentPaintHandler then
    currentPaintHandler()
  end
end

-- Forwards the physical Back/Close key to whatever screen is currently
-- open (see app/menu_container.lua's setEventHandler calls). Every screen
-- installs one, the root menu included, so this normally has a handler to
-- forward to; with none installed it still returns false rather than
-- guessing, which hands the key to Ethos.
local function event(state, category, value, x, y)
  if currentEventHandler then
    return currentEventHandler(category, value) == true
  end
  return false
end

-- Prints before/after cleanup so the "after" figure reflects a real
-- collectgarbage("collect") -- matching rotorflight-lua-ethos-suite's own
-- app.close() (which also forces a full collect right before exiting) --
-- rather than whatever incremental garbage happened to still be pending.
-- Do not call form.clear() here: on real Ethos the tool close callback can
-- run after form mutation has already been forbidden, and Ethos owns final
-- form teardown during app exit.
local function close(state)
  -- Both of these can legitimately be absent. Ethos calls close() on the tool
  -- handle it was given, and a pilot who never opened the tool has no nav
  -- stack and no memory log to print -- calling them unconditionally here
  -- would either raise on nil or, worse, load the very modules this change
  -- exists to keep off the boot floor.
  if memstats then
    memstats.print("app.close (start)")
  end
  if currentCleanupHandler then
    currentCleanupHandler()
    currentCleanupHandler = nil
  end
  if nav then
    nav.clear()
  end
  setEventHandler(nil)
  setWakeupHandler(nil)
  setPaintHandler(nil)
  bus.publish("app.state", {running = false})
  for _, key in ipairs(APP_SESSION_PACKAGE_KEYS) do
    package.loaded[key] = nil
  end
  collectgarbage("collect")
  if memstats then
    memstats.print("app.close (end)")
  end
end

local tool = {
  name = "Rotorflight",
  icon = lcd.loadMask("app/gfx/icon.png"),
  create = create,
  wakeup = wakeup,
  paint = paint,
  event = event,
  close = close,
}

local function init()
  return system.registerSystemTool(tool)
end

return {init = init}
