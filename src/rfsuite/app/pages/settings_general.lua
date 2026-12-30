-- Settings -> General.
-- The page wiring (state, Save, Back, handlers) is in app/settings_page.lua.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local settingsPage = requireModule("app/settings_page.lua")
local settingsStore = requireModule("lib/settings_store.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.txt_general)@"

-- Values are indexes into settingsStore.USER_LEVELS; app/pages/info.lua offers the same list.
local USER_LEVEL_CHOICES = {
  {"@i18n(app.modules.settings.user_level_beginner)@", 1},
  {"@i18n(app.modules.settings.user_level_intermediate)@", 2},
  {"@i18n(app.modules.settings.user_level_advanced)@", 3},
}

local TXBATT_CHOICES = {
  {"@i18n(app.modules.settings.tx_battery_default)@", 0},
  {"@i18n(app.modules.settings.tx_battery_text)@", 1},
  {"@i18n(app.modules.settings.tx_battery_digital)@", 2},
}

local TEMPERATURE_UNIT_CHOICES = {
  {"Celsius", 0},
  {"Fahrenheit", 1},
}

local function build(settings, ctx)
  settings.general = settings.general or {}

  -- How much of the menu shows (issue #2898). Saved with the page, like every
  -- other field; the menu follows on settings.update.
  form.addChoiceField(form.addLine("@i18n(app.modules.settings.user_level)@"), nil, USER_LEVEL_CHOICES,
    function()
      return settingsStore.userLevelRank(ctx.get())
    end,
    function(value)
      local s = ctx.get()
      value = tonumber(value)
      local name = value and settingsStore.USER_LEVELS[value]
      if not s or not name then return end
      s.general = s.general or {}
      s.general.user_level = name
      ctx.changed()
    end)

  local displayPanel = form.addExpansionPanel("@i18n(app.modules.settings.dashboard_display_panel)@")
  displayPanel:open(true)

  form.addChoiceField(displayPanel:addLine("@i18n(app.modules.settings.tx_battery_options)@"), nil, TXBATT_CHOICES,
    function()
      local s = ctx.get()
      return s and s.general and s.general.txbatt_type or 0
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.txbatt_type = tonumber(value) or 0
      ctx.changed()
    end)

  form.addChoiceField(displayPanel:addLine("@i18n(app.modules.settings.temperature_unit)@"), nil, TEMPERATURE_UNIT_CHOICES,
    function()
      local s = ctx.get()
      return s and s.general and s.general.temperature_unit or 0
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.temperature_unit = tonumber(value) or 0
      ctx.changed()
    end)

  -- Red "Armed" bar on the dashboard while armed (#2352). Default on.
  form.addBooleanField(displayPanel:addLine("@i18n(app.modules.settings.armed_warning)@"), nil,
    function()
      local s = ctx.get()
      return s and s.general and s.general.armed_warning ~= false
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.armed_warning = value == true
      ctx.changed()
    end)

  local developmentPanel = form.addExpansionPanel("@i18n(app.modules.settings.txt_developer)@")
  developmentPanel:open(false)

  settings.developer = settings.developer or {}

  form.addBooleanField(developmentPanel:addLine("@i18n(app.modules.settings.developer_mode)@"), nil,
    function()
      local s = ctx.get()
      return s and s.developer and s.developer.developer_mode == true
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.developer = s.developer or {}
      s.developer.developer_mode = value == true
      ctx.changed()
    end)

  local safetyPanel = form.addExpansionPanel("@i18n(app.modules.settings.panel_safety_prompts)@")
  safetyPanel:open(false)

  form.addBooleanField(safetyPanel:addLine("@i18n(app.modules.settings.txt_save_confirm)@"), nil,
    function()
      local s = ctx.get()
      return s and s.general and s.general.save_confirm ~= false
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.save_confirm = value == true
      ctx.changed()
    end)

  form.addBooleanField(safetyPanel:addLine("@i18n(app.modules.settings.txt_reload_confirm)@"), nil,
    function()
      local s = ctx.get()
      return s and s.general and s.general.reload_confirm ~= false
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.reload_confirm = value == true
      ctx.changed()
    end)

  local integrationPanel = form.addExpansionPanel("@i18n(app.modules.settings.panel_integration)@")
  integrationPanel:open(false)

  -- On by default: the telemetry log (CSV, LOGS:/rfsuite/telemetry) is written unless the pilot
  -- switches it off (#2976). Not Tools > Flight Log, which has its own switch.
  form.addBooleanField(integrationPanel:addLine("@i18n(app.modules.settings.txt_telemetry_logging)@"), nil,
    function()
      local s = ctx.get()
      return s and s.general and s.general.telemetry_logging ~= false
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.telemetry_logging = value == true
      ctx.changed()
    end)

  form.addBooleanField(integrationPanel:addLine("@i18n(app.modules.settings.txt_syncname)@"), nil,
    function()
      local s = ctx.get()
      return s and s.general and s.general.syncname == true
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.syncname = value == true
      ctx.changed()
    end)

  form.addBooleanField(integrationPanel:addLine("@i18n(app.modules.settings.txt_show_battery_profile_connect)@"), nil,
    function()
      local s = ctx.get()
      return s and s.general and s.general.battery_profile_startup ~= false
    end,
    function(value)
      local s = ctx.get()
      if not s then return end
      s.general = s.general or {}
      s.general.battery_profile_startup = value == true
      ctx.changed()
    end)
end

local function open(opts)
  settingsPage.open(opts, {title = PAGE_TITLE, build = build})
end

return {open = open}
