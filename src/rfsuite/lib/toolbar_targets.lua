-- The dashboard toolbar's five slots and what each one can do.
--
-- A slot holds one target id from TARGETS. A target is either an action the
-- widget performs itself (reset, erase, battery profile, info panel) or a jump
-- into the suite: the whole tool (main_menu), or one page of it. Pure data and
-- small functions, no Ethos calls, so the harness can load it on a desktop.
--
-- Fields of a target:
--   title          label on the tile
--   icon           image for the tile (widget or app graphics)
--   action         "reset_flight", "erase_blackbox", "battery_profile",
--                  "info_panel", "launch_app" (the whole tool) or "open_target"
--   target         for "open_target": { script = "app/pages/..." } or { menuId = "..." }
--   isConnected, blockedWhileArmed, requiresBatteryProfiles, requiresOpenPage
--                  the same gates the widget applies to every item
--
-- Pages that write to the flight controller are locked while armed, as they are
-- in the menu (lockedWhileArmed in app/tool.lua).

local M = {}

M.SLOT_COUNT = 5

M.TARGETS = {
  reset_flight = {
    title = "@i18n(app.modules.settings.toolbar_reset)@", icon = "widgets/dashboard/gfx/toolbar_reset.png", action = "reset_flight",
  },
  erase_blackbox = {
    title = "@i18n(app.modules.settings.toolbar_erase)@", icon = "widgets/dashboard/gfx/toolbar_erase.png", action = "erase_blackbox",
    isConnected = true, blockedWhileArmed = true,
  },
  battery_profile = {
    title = "@i18n(app.modules.settings.toolbar_battery)@", icon = "widgets/dashboard/gfx/toolbar_battery.png", action = "battery_profile",
    choice = "@i18n(app.modules.settings.toolbar_choice_battery_profile)@",
    isConnected = true, requiresBatteryProfiles = true, blockedWhileArmed = true,
  },
  info_panel = {
    title = "@i18n(app.modules.settings.toolbar_info)@", icon = "widgets/dashboard/gfx/toolbar_info.png", action = "info_panel",
  },
  main_menu = {
    title = "@i18n(app.modules.settings.toolbar_setup)@", icon = "widgets/dashboard/gfx/toolbar_app.png", action = "launch_app",
    choice = "@i18n(app.modules.settings.toolbar_choice_main_menu)@",
    requiresOpenPage = true,
  },
  -- Page tiles: every menu entry these jump to needs a connected flight controller
  -- (only the settings subtree is offline), so the tile is greyed out without one,
  -- the same as the entry in the menu.
  pids = {
    title = "@i18n(app.modules.pids.name)@", icon = "widgets/dashboard/gfx/toolbar_pids.png", action = "open_target",
    target = { script = "app/pages/pids.lua" }, isConnected = true, blockedWhileArmed = true,
  },
  rates = {
    title = "@i18n(app.modules.rates.name)@", icon = "widgets/dashboard/gfx/toolbar_rates.png", action = "open_target",
    target = { script = "app/pages/rates.lua" }, isConnected = true, blockedWhileArmed = true,
  },
  tune_advisor = {
    title = "@i18n(app.modules.tune_advisor.name)@", icon = "widgets/dashboard/gfx/toolbar_tune_advisor.png", action = "open_target",
    target = { script = "app/pages/tune_advisor.lua" }, isConnected = true, blockedWhileArmed = true,
  },
  governor = {
    title = "@i18n(app.modules.governor.name)@", icon = "widgets/dashboard/gfx/toolbar_governor.png", action = "open_target",
    target = { menuId = "governor_menu" }, isConnected = true, blockedWhileArmed = true,
  },
  modes = {
    title = "@i18n(app.modules.modes.name)@", icon = "widgets/dashboard/gfx/toolbar_modes.png", action = "open_target",
    target = { script = "app/pages/modes.lua" }, isConnected = true, blockedWhileArmed = true,
  },
  adjustments = {
    title = "@i18n(app.modules.adjustments.name)@", icon = "widgets/dashboard/gfx/toolbar_adjustments.png", action = "open_target",
    target = { script = "app/pages/adjustments.lua" }, isConnected = true, blockedWhileArmed = true,
  },
  -- Its tile says "Battery settings", so it does not read as the "Battery" profile tile.
  battery_page = {
    title = "@i18n(app.modules.settings.toolbar_choice_battery_page)@", icon = "widgets/dashboard/gfx/toolbar_battery_page.png", action = "open_target",
    choice = "@i18n(app.modules.settings.toolbar_choice_battery_page)@",
    target = { script = "app/pages/power_battery.lua" }, isConnected = true, blockedWhileArmed = true,
  },
  blackbox_status = {
    title = "@i18n(app.modules.blackbox.menu_status)@", icon = "widgets/dashboard/gfx/toolbar_blackbox_status.png", action = "open_target",
    target = { script = "app/pages/blackbox_status.lua" }, isConnected = true, blockedWhileArmed = true,
  },
}

-- The order in which the targets are offered, and the default layout: the five
-- tiles the toolbar has always shown.
M.ORDER = {
  "reset_flight", "erase_blackbox", "battery_profile", "info_panel", "main_menu",
  "pids", "rates", "tune_advisor", "governor", "modes", "adjustments",
  "battery_page", "blackbox_status",
}

M.DEFAULT_SLOTS = { "reset_flight", "erase_blackbox", "battery_profile", "info_panel", "main_menu" }

-- Setting key of each slot in the dashboard settings: toolbar_slot_1 .. toolbar_slot_5.
function M.slotKey(index)
  return "toolbar_slot_" .. tostring(index)
end

-- Which target id a slot holds. An unknown or missing id falls back to the
-- default for that slot, so a stale or hand-edited settings file never leaves
-- a tile blank.
function M.slotTarget(settings, index)
  local id = settings and settings[M.slotKey(index)]
  if type(id) == "string" and M.TARGETS[id] then return id end
  return M.DEFAULT_SLOTS[index]
end

-- The five toolbar items for these settings, in slot order. Each item is a
-- fresh table, so the widget can keep the list between paints.
function M.resolve(settings)
  local items = {}
  for i = 1, M.SLOT_COUNT do
    local id = M.slotTarget(settings, i)
    local def = M.TARGETS[id]
    local item = { id = id, name = def.title, icon = def.icon, action = def.action, target = def.target }
    item.isConnected = def.isConnected
    item.blockedWhileArmed = def.blockedWhileArmed
    item.requiresBatteryProfiles = def.requiresBatteryProfiles
    -- A jump needs the system tool to open, the same as the Setup tile.
    item.requiresOpenPage = def.requiresOpenPage or def.action == "open_target"
    items[i] = item
  end
  return items
end

return M
