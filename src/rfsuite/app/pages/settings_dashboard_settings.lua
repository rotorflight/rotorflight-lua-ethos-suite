-- Settings -> Dashboard -> Settings.
--
-- Mirrors the original suite's dashboard-settings page shape: a tile grid
-- of dashboard themes that expose a configure.lua, with each tile opening
-- that theme's own configuration form.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local tileGrid = requireModule("app/tile_grid.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")
local dashboardThemes = requireModule("lib/dashboard_themes.lua")

-- widgets/dashboard/context.lua is the ~90 kB theme/draw API. This page only
-- needs it when a theme's configure.lua runs; only loading it for that keeps a
-- visit to this grid (or Back out of it) from pulling the dashboard context
-- onto the heap for the rest of the session. This module is loadfile()'d on
-- every visit, so whether the context was already loaded is captured here.
local CONTEXT_PATH = "widgets/dashboard/context.lua"
-- requireModule() caches under its derived key; context.lua also self-registers
-- under rfsuite.dashboard.context. Both names point at the one table and both
-- have to be dropped when this page releases it.
local CONTEXT_KEYS = {
  "rfsuite." .. CONTEXT_PATH:gsub("%.lua$", ""):gsub("/", "."),
  "rfsuite.dashboard.context",
}
local contextWasLoaded = package.loaded[CONTEXT_KEYS[1]] ~= nil or package.loaded[CONTEXT_KEYS[2]] ~= nil
local loadedContextHere = false
-- Also keep the reference directly: callers such as the test loader can supply
-- the module without registering either package.loaded key.
local contextRef = nil

local function existingDashboardContext()
  return package.loaded[CONTEXT_KEYS[1]] or package.loaded[CONTEXT_KEYS[2]] or contextRef
end

local function ensureDashboardContext()
  local context = existingDashboardContext()
  if context then
    contextRef = context
    return context
  end
  if not contextWasLoaded then loadedContextHere = true end
  context = requireModule(CONTEXT_PATH)
  contextRef = context
  return context
end

-- Drops the context only when this page loaded it and the dashboard widget has
-- not taken ownership of it (widgets/dashboard.lua sets widgetOwned in
-- ensureDashboardContext(); it keeps its own reference for the session).
local function releaseDashboardContext()
  local context = existingDashboardContext()
  if not context then return end
  context.widgets.dashboard.setPreferences(nil)
  contextRef = nil
  if not loadedContextHere or context.widgetOwned then return end
  package.loaded[CONTEXT_KEYS[1]] = nil
  package.loaded[CONTEXT_KEYS[2]] = nil
  loadedContextHere = false
end

-- The icon masks are owned by this page's grid; drop them when the page closes
-- so their bitmaps are not held for the rest of the session.
local function clearThemeIcons()
  local cache = dashboardThemes.settingsCache
  if cache then cache.themeIcons = nil end
end

local function settingsCache()
  local cache = dashboardThemes.settingsCache
  if not cache then
    cache = {}
    dashboardThemes.settingsCache = cache
  end
  return cache
end

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.dashboard)@ / @i18n(app.modules.settings.dashboard_settings)@"
local NO_THEMES = "@i18n(app.modules.settings.no_themes_available_to_configure)@"
local NOT_OPENED = "@i18n(app.modules.settings.dashboard_theme_not_opened)@"
local BTN_OK = "@i18n(app.btn_ok)@"

local THEME_DEFS = {
  {label = "@i18n(app.modules.settings.dashboard_theme_bastion)@", folder = "bastion", minResolution = {x = 784, y = 294}},
  {label = "@i18n(app.modules.settings.dashboard_theme_aerc)@", folder = "aerc"},
  {label = "@i18n(app.modules.settings.dashboard_theme_aerc_n)@", folder = "aerc-n"},
  {label = "@i18n(app.modules.settings.dashboard_theme_claude)@", folder = "claude"},
  {label = "@i18n(app.modules.settings.dashboard_theme_default)@", folder = "default"},
  {label = "@i18n(app.modules.settings.dashboard_theme_gismo)@", folder = "gismo"},
  {label = "@i18n(app.modules.settings.dashboard_theme_kevd)@", folder = "kevd", minResolution = {x = 784, y = 294}},
  {label = "@i18n(app.modules.settings.dashboard_theme_kse5)@", folder = "kse5"},
  {label = "@i18n(app.modules.settings.dashboard_theme_rfstatus)@", folder = "rfstatus"},
  {label = "@i18n(app.modules.settings.dashboard_theme_rt_rc)@", folder = "rt-rc"},
  {label = "@i18n(app.modules.settings.dashboard_theme_rt_rc_n)@", folder = "rt-rc-n"},
  {label = "@i18n(app.modules.settings.dashboard_theme_srb_rc)@", folder = "srb-rc"},
}

local lastSelected

local function themeDir(folder)
  return "widgets/dashboard/themes/" .. folder
end

local function themeVisible(theme)
  local minRes = theme and theme.minResolution
  if type(minRes) ~= "table" then return true end
  local w, h = lcd.getWindowSize()
  return not (w and h and (w < (minRes.x or 0) or h < (minRes.y or 0)))
end

local function fileExists(path)
  local f = io.open(path, "rb")
  if f then
    f:close()
    return true
  end
  if readSource then
    return readSource(path) ~= nil
  end
  return false
end

-- Session-cached (mirrors objects/dial/image.lua's rfsuite.session.dialImageCache):
-- this page module is loadfile()'d fresh on every visit (no require()-style
-- caching -- see docs/memory-and-module-lifecycle.md), so a plain local
-- wouldn't survive a second open(). Which themes ship a configure.lua and
-- which are hidden by minResolution can't change while the script is
-- running, so probing that via file presence rather than loadfile() avoids
-- compiling each theme's configure.lua chunk into memory, eliminating an
-- acute allocation spike on radios near the Lua heap ceiling (#2295, #2530).
local function configuredThemes()
  local cache = settingsCache()
  local cached = cache.configuredThemes
  if cached then return cached end

  local themes = {}
  for _, theme in ipairs(THEME_DEFS) do
    if themeVisible(theme) then
      local dir = themeDir(theme.folder)
      if fileExists(dir .. "/configure.lua") then
        themes[#themes + 1] = {
          label = theme.label,
          key = theme.folder,
          configure = dir .. "/configure.lua",
          icon = dir .. "/icon.png",
        }
      end
    end
  end
  cache.configuredThemes = themes
  return themes
end

-- The shipped list above, then the user themes in SCRIPTS:/rfsuite.user/dashboard/
-- that have a configure.lua. The user folder is read again on every visit (a
-- theme can be copied in over USB while the script runs), so this list is
-- rebuilt here rather than kept in the session cache.
local function themeTiles()
  local shipped = configuredThemes()
  local userThemes = dashboardThemes.listUser(true)
  if #userThemes == 0 then return shipped end
  local tiles = {}
  for i = 1, #shipped do tiles[i] = shipped[i] end
  for _, theme in ipairs(userThemes) do
    local configure = theme.dir .. "/configure.lua"
    if fileExists(configure) then
      tiles[#tiles + 1] = {
        label = theme.label,
        key = theme.key,
        configure = configure,
        icon = theme.dir .. "/icon.png",
      }
    end
  end
  return tiles
end

-- `declared`: the theme has a contract. Its write() is then the theme's own code, like its configure(): an
-- error in it saves nothing, takes back what it had set, and the pilot is told.
local function saveThemePrefs(settings, themeModule, key, declared)
  if themeModule and themeModule.write then
    if declared then
      local ok, err = pcall(themeModule.write)
      if not ok then
        print("[settings] theme " .. key .. " not saved: " .. tostring(err))
        ensureDashboardContext().widgets.dashboard.setPreferences(settingsStore.dashboardTheme(settings, key))
        settingsSave.reportFailure()
        return
      end
    else
      themeModule.write()
    end
  end
  settingsStore.setDashboardTheme(settings, key, ensureDashboardContext().widgets.dashboard.preferences())
  local published = settingsStore.commit(settings)
  if not published then
    settingsSave.reportFailure()
    return
  end
  bus.publish("settings.update", published)
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local settings = settingsStore.load()
  local headerHandle
  -- True while the form is a theme's page, not the grid.
  local themeShown = false

  local function clearHandlers()
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setPaintHandler then opts.setPaintHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
  end

  local function goBack()
    if disposed then return end
    disposed = true
    clearHandlers()
    releaseDashboardContext()
    clearThemeIcons()
    if opts.onBack then opts.onBack() end
  end

  local function openTheme(theme)
    -- Ensure first: the theme's configure.lua requires the same module, and
    -- loading it through the helper is what records that this page owns it.
    local dashboardContext = ensureDashboardContext()
    local themeModule
    local dir = theme.configure:match("^(.*)/")
    local declared = assert(loadfile("app/declared_contract.lua"))()(dir)
    if declared then
      -- A theme with a contract takes `suite` from its first line (docs/dashboard-theme-contract.md).
      local themeContract = assert(loadfile("widgets/dashboard/theme_contract.lua"))()
      local suite = themeContract.create(dashboardContext, dashboardThemes.path(theme.key), dir, true)
      dashboardContext.widgets.dashboard.setPreferences(settingsStore.dashboardTheme(settings, theme.key))
      themeContract.refresh({settingsSnapshot = settings})
      local ok, result = pcall(function() return assert(loadfile(theme.configure))(suite) end)
      if not ok or type(result) ~= "table" then
        print("[settings] theme " .. theme.key .. " not opened: " .. tostring(ok and "no table" or result))
        -- A Reload of the page would leave the last form and its Save behind: back to the themes.
        -- The header goes with it: onReload would give the focus to a button that is gone.
        if themeShown then
          headerHandle = nil
          open(opts)
        end
        form.openDialog({
          title = theme.label,
          message = NOT_OPENED,
          buttons = {{label = BTN_OK, action = function() return true end}},
          wakeup = function() end,
          paint = function() end,
          options = TEXT_LEFT,
        })
        return
      end
      themeModule = result
    else
      themeModule = assert(loadfile(theme.configure))()
    end

    form.clear()
    themeShown = true
    dashboardContext.widgets.dashboard.setPreferences(settingsStore.dashboardTheme(settings, theme.key))

    headerHandle = header.build(theme.label, {
      onBack = function()
        open(opts)
      end,
      onSave = function()
        saveThemePrefs(settings, themeModule, theme.key, declared)
        if headerHandle then headerHandle.focusSave() end
      end,
      onReload = function()
        openTheme(theme)
        if headerHandle then headerHandle.focusReload() end
      end,
      -- Back returns to the theme list, inside the page (app/header.lua).
      info = false,
    })

    if opts.setEventHandler then
      opts.setEventHandler(function(category, value)
        if not closeKey.shouldHandleClose(category, value) then return false end
        open(opts)
        return true
      end)
    end
    clearHandlers()
    if opts.setCleanupHandler then
      opts.setCleanupHandler(function()
        releaseDashboardContext()
        clearThemeIcons()
      end)
    end

    local complete = true
    if themeModule.configure then
      if declared then
        -- A page that ends in the middle is not saved: its write() would find half of the values. Before the
        -- call, because Ethos can stop it for good.
        if headerHandle then headerHandle.setSaveEnabled(false) end
        local err
        complete, err = pcall(themeModule.configure)
        if not complete then print("[settings] theme " .. theme.key .. " ends early: " .. tostring(err)) end
      else
        themeModule.configure()
      end
    end
    if headerHandle then
      headerHandle.setSaveEnabled(complete)
      headerHandle.setReloadEnabled(true)
      headerHandle.focusMenu()
    end
  end

  local function openThemeGrid()
    form.clear()
    themeShown = false
    clearHandlers()
    releaseDashboardContext()

    if opts.setEventHandler then
      opts.setEventHandler(function(category, value)
        if not closeKey.shouldHandleClose(category, value) then return false end
        goBack()
        return true
      end)
    end
    if opts.setCleanupHandler then opts.setCleanupHandler(goBack) end

    local gridHeader = header.build(PAGE_TITLE, {onBack = goBack})
    local themes = themeTiles()
    local windowWidth, windowHeight = lcd.getWindowSize()
    local numPerRow, tileW, tileH, tilePadding, tileFont = tileGrid.metrics(windowWidth, windowHeight)
    local x, y = 0, form.height() + tilePadding
    local col = 0
    local buttons = {}

    local cache = settingsCache()
    local iconCache = cache.themeIcons
    if not iconCache then
      iconCache = {}
      cache.themeIcons = iconCache
    end

    for i, theme in ipairs(themes) do
      local icon = iconCache[theme.icon]
      if icon == nil then
        icon = lcd.loadMask(theme.icon) or false
        iconCache[theme.icon] = icon
      end
      local label = tileGrid.fitLabel(theme.label, tileW, tileFont)
      buttons[i] = form.addButton(nil, {x = x, y = y, w = tileW, h = tileH}, {
        text = label,
        icon = icon or nil,
        options = tileFont,
        press = function()
          lastSelected = i
          openTheme(theme)
        end,
      })

      col = col + 1
      if col >= numPerRow then
        col = 0
        x = 0
        y = y + tileH + tilePadding
      else
        x = x + tileW + tilePadding
      end
    end

    if #themes == 0 then
      form.addStaticText(nil, {x = tilePadding, y = form.height() + tilePadding, w = windowWidth - (2 * tilePadding), h = 32}, NO_THEMES, CENTERED)
      gridHeader.focusMenu()
      return
    end

    local selected = lastSelected and buttons[lastSelected]
    if selected then selected:focus() else gridHeader.focusMenu() end
  end

  openThemeGrid()
end

return {open = open}
