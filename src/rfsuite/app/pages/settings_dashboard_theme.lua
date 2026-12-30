-- Settings -> Dashboard -> Themes.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local modelPreferences = requireModule("lib/model_preferences.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")
local tableClone = requireModule("lib/table_clone.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")
local dashboardThemes = requireModule("lib/dashboard_themes.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.dashboard)@ / @i18n(app.modules.settings.dashboard_theme)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.msg_save_current_page)@"

local MODEL_DISABLED = "@i18n(app.modules.settings.dashboard_theme_panel_model_disabled)@"
local NOT_INSTALLED_FMT = "@i18n(app.modules.settings.dashboard_theme_not_installed_fmt)@"
local DEFAULT_THEME = "system/default"

local THEME_DEFS = {
  {label = "@i18n(app.modules.settings.dashboard_theme_bastion)@", path = "system/bastion", minResolution = {x = 784, y = 294}},
  {label = "@i18n(app.modules.settings.dashboard_theme_aerc)@", path = "system/aerc"},
  {label = "@i18n(app.modules.settings.dashboard_theme_aerc_n)@", path = "system/aerc-n"},
  {label = "@i18n(app.modules.settings.dashboard_theme_timer)@", path = "system/timer"},
  {label = "@i18n(app.modules.settings.dashboard_theme_claude)@", path = "system/claude"},
  {label = "@i18n(app.modules.settings.dashboard_theme_danielrc)@", path = "system/danielrc"},
  {label = "@i18n(app.modules.settings.dashboard_theme_default)@", path = "system/default"},
  {label = "@i18n(app.modules.settings.dashboard_theme_gismo)@", path = "system/gismo"},
  {label = "@i18n(app.modules.settings.dashboard_theme_helihud)@", path = "system/helihud"},
  {label = "@i18n(app.modules.settings.dashboard_theme_kevd)@", path = "system/kevd", minResolution = {x = 784, y = 294}},
  {label = "@i18n(app.modules.settings.dashboard_theme_kse4)@", path = "system/kse4"},
  {label = "@i18n(app.modules.settings.dashboard_theme_kse5)@", path = "system/kse5"},
  {label = "@i18n(app.modules.settings.dashboard_theme_rfstatus)@", path = "system/rfstatus"},
  {label = "@i18n(app.modules.settings.dashboard_theme_rt_rc)@", path = "system/rt-rc"},
  {label = "@i18n(app.modules.settings.dashboard_theme_rt_rc_n)@", path = "system/rt-rc-n"},
  {label = "@i18n(app.modules.settings.dashboard_theme_srb_rc)@", path = "system/srb-rc"},
}

local function coerceBool(value, default)
  if value == nil then return default end
  if value == true or value == "true" or value == 1 or value == "1" then return true end
  if value == false or value == "false" or value == 0 or value == "0" then return false end
  return default
end

local function themeKey(path)
  return dashboardThemes.key(path)
end

local function themeVisible(theme)
  local minRes = theme and theme.minResolution
  if type(minRes) ~= "table" then return true end
  local w, h = lcd.getWindowSize()
  return not (w and h and (w < (minRes.x or 0) or h < (minRes.y or 0)))
end

-- Shipped themes first, then the pilot's own from SCRIPTS:/rfsuite.user/dashboard/.
-- One dropdown's rows with the maps that turn a row id into a theme path and back.
-- nextId is the next free row id, so a row added later cannot clash with these.
local function buildThemeList(userThemes)
  local list = {choices = {}, pathById = {}, idByPath = {}, fallbackId = 1}

  local function add(label, path)
    local id = #list.choices + 1
    list.choices[id] = {label, id}
    list.pathById[id] = path
    list.idByPath[path] = id
    list.idByPath[themeKey(path)] = id
    if path == DEFAULT_THEME then list.fallbackId = id end
  end

  for _, theme in ipairs(THEME_DEFS) do
    if themeVisible(theme) then add(theme.label, theme.path) end
  end
  for _, theme in ipairs(userThemes) do
    add(theme.label, theme.path)
  end

  list.nextId = #list.choices + 1
  return list
end

-- An independent copy, so adding a row to one list never changes another.
local function copyThemeList(list)
  local copy = {choices = {}, pathById = {}, idByPath = {}, fallbackId = list.fallbackId, nextId = list.nextId}
  for i, row in ipairs(list.choices) do copy.choices[i] = row end
  for id, path in pairs(list.pathById) do copy.pathById[id] = path end
  for key, id in pairs(list.idByPath) do copy.idByPath[key] = id end
  return copy
end

-- The X18 choice field is 200px wide at FONT_STD. " (not installed)" takes about
-- 107px and "..." 12px, so a folder name is cut to 5 characters at most: even
-- five of the widest glyph (16px) fit. Characters are cut whole, never mid-sequence.
local MISSING_NAME_CHARS = 5

local function shortFolderName(folder)
  local chars = {}
  for ch in folder:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    chars[#chars + 1] = ch
  end
  if #chars <= MISSING_NAME_CHARS then return folder end
  return table.concat(chars, "", 1, MISSING_NAME_CHARS) .. "..."
end

-- A stored user theme whose folder is gone gets a row of its own, labelled
-- "not installed", so the page does not show it as Default. The row goes only into
-- the list it is given. Choosing it keeps the stored path, and copyPreflightToAll
-- keeps it too. The widget still draws Default until the pilot picks another theme
-- or puts the folder back.
local function addMissingChoices(dashboard, list)
  if type(dashboard) ~= "table" then return end
  for _, key in ipairs({"theme_preflight", "theme_inflight", "theme_postflight"}) do
    local path = dashboard[key]
    if path and not list.idByPath[path] then
      local source, folder = dashboardThemes.parse(path)
      if source == "user" then
        local id = list.nextId
        list.nextId = id + 1
        list.choices[#list.choices + 1] = {string.format(NOT_INSTALLED_FMT, shortFolderName(folder)), id}
        list.pathById[id] = path
        list.idByPath[path] = id
        list.idByPath[themeKey(path)] = id
      end
    end
  end
end

-- The model dropdowns: the disabled row, then the same themes as the global list.
-- dashboard is the connected model's dashboard, or nil when no model is connected.
local function modelListFor(themeList, dashboard)
  local model = copyThemeList(themeList)
  table.insert(model.choices, 1, {MODEL_DISABLED, 0})
  addMissingChoices(dashboard, model)
  return model
end

local function normalizeThemePath(path, allowDisabled, defaultPath)
  if allowDisabled and (path == nil or path == "" or path == "nil" or path == 0 or path == "0") then
    return "nil"
  end

  return dashboardThemes.path(path or defaultPath) or defaultPath or DEFAULT_THEME
end

local function normalizeDashboard(dashboard, allowDisabled)
  dashboard = tableClone.shallow(dashboard)
  local defaultPath = allowDisabled and "nil" or DEFAULT_THEME
  dashboard.use_same_theme = coerceBool(dashboard.use_same_theme, true)
  dashboard.theme_preflight = normalizeThemePath(dashboard.theme_preflight or dashboard.theme, allowDisabled, defaultPath)
  dashboard.theme_inflight = normalizeThemePath(dashboard.theme_inflight or dashboard.theme_preflight or dashboard.theme, allowDisabled, dashboard.theme_preflight)
  dashboard.theme_postflight = normalizeThemePath(dashboard.theme_postflight or dashboard.theme_preflight or dashboard.theme, allowDisabled, dashboard.theme_preflight)

  if dashboard.use_same_theme then
    dashboard.theme_inflight = dashboard.theme_preflight
    dashboard.theme_postflight = dashboard.theme_preflight
  end

  dashboard.theme = themeKey(dashboard.theme_preflight) or themeKey(DEFAULT_THEME)
  return dashboard
end

local function sameSection(a, b)
  a = a or {}
  b = b or {}
  for key, value in pairs(a) do
    if b[key] ~= value then return false end
  end
  for key in pairs(b) do
    if a[key] == nil then return false end
  end
  return true
end

local function choiceForPath(path, idByPath, fallbackId, allowDisabled)
  if allowDisabled and (path == nil or path == "nil" or path == "") then return 0 end
  local id = idByPath[normalizeThemePath(path, allowDisabled, allowDisabled and "nil" or DEFAULT_THEME)]
  return id or fallbackId
end

local function pathForChoice(value, pathById, allowDisabled)
  value = tonumber(value) or 0
  if allowDisabled and value == 0 then return "nil" end
  return pathById[value] or DEFAULT_THEME
end

local function copyPreflightToAll(dashboard, allowDisabled, pathById, idByPath, fallbackId)
  if type(dashboard) ~= "table" then return end
  local id = choiceForPath(dashboard.theme_preflight, idByPath, fallbackId, allowDisabled)
  local path = pathForChoice(id, pathById, allowDisabled)
  dashboard.theme_preflight = path
  dashboard.theme_inflight = path
  dashboard.theme_postflight = path
end

local function hasModelDashboardOverride(dashboard)
  dashboard = normalizeDashboard(dashboard, true)
  return dashboard.theme_preflight ~= "nil"
    or dashboard.theme_inflight ~= "nil"
    or dashboard.theme_postflight ~= "nil"
end

-- A theme that is written for a later contract than this suite has can be chosen, and the pilot is told.
local function tellLaterContract(path)
  local dir, isUser = dashboardThemes.dir(path)
  local declared = isUser and assert(loadfile("app/declared_contract.lua"))()(dir)
  if not declared or not assert(loadfile("widgets/dashboard/theme_contract.lua"))().isLater(declared) then return end
  form.openDialog({
    title = "@i18n(app.modules.settings.dashboard_theme)@",
    message = "@i18n(widgets.dashboard.theme_later_contract)@",
    buttons = {{label = BTN_OK, action = function() return true end}},
    wakeup = function() end,
    paint = function() end,
    options = TEXT_LEFT,
  })
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle
  local settings = settingsStore.load()
  local originalDashboard
  local modelPrefs
  local modelPath
  local modelDashboard = normalizeDashboard(nil, true)
  local originalModelDashboard = normalizeDashboard(nil, true)
  local session = {}
  local pendingSession
  local sessionHandler
  local fields = {}

  local baseList = buildThemeList(dashboardThemes.listUser(true))
  local globalList = copyThemeList(baseList)
  settings.dashboard = normalizeDashboard(settings.dashboard, false)
  addMissingChoices(settings.dashboard, globalList)
  local choices, pathById, idByPath, fallbackId = globalList.choices, globalList.pathById, globalList.idByPath, globalList.fallbackId
  originalDashboard = tableClone.shallow(settings.dashboard)

  -- The model dropdowns hold this one table for the page's life. On connect it is
  -- refilled in place with the connected model's rows; modelMaps are the matching maps.
  local modelChoices = {}
  local modelMaps
  local function useModelList(model)
    for i = #modelChoices, 1, -1 do modelChoices[i] = nil end
    for i, row in ipairs(model.choices) do modelChoices[i] = row end
    modelMaps = model
  end
  useModelList(modelListFor(baseList, nil))

  local function modelEnabled()
    return session.connected == true and session.mcuId ~= nil and session.mcuId ~= ""
  end

  local function isDirty()
    local globalDirty = not sameSection(normalizeDashboard(settings and settings.dashboard, false), originalDashboard)
    local modelDirty = modelEnabled() and not sameSection(normalizeDashboard(modelDashboard, true), normalizeDashboard(originalModelDashboard, true))
    return globalDirty or modelDirty
  end

  local function updateSaveEnabled()
    if headerHandle then headerHandle.setSaveEnabled(isDirty()) end
  end

  local function setEnabled(field, enabled)
    if field and field.enable then field:enable(enabled == true) end
  end

  local function globalUseSame()
    return settings and settings.dashboard and settings.dashboard.use_same_theme == true
  end

  local function modelUseSame()
    return modelDashboard and modelDashboard.use_same_theme == true
  end

  local function updateGlobalFields()
    setEnabled(fields.global_inflight, not globalUseSame())
    setEnabled(fields.global_postflight, not globalUseSame())
    updateSaveEnabled()
  end

  local function updateModelFields()
    local enabled = modelEnabled()
    local useSame = modelUseSame()
    setEnabled(fields.model_use_same, enabled)
    setEnabled(fields.model_preflight, enabled)
    setEnabled(fields.model_inflight, enabled and not useSame)
    setEnabled(fields.model_postflight, enabled and not useSame)
    updateSaveEnabled()
  end

  local function loadModelDashboard()
    if not modelEnabled() then
      modelPrefs = nil
      modelPath = nil
      modelDashboard = normalizeDashboard(nil, true)
      originalModelDashboard = normalizeDashboard(nil, true)
      useModelList(modelListFor(baseList, nil))
      return
    end

    modelPrefs, modelPath = modelPreferences.load(session.mcuId)
    modelPrefs.dashboard = normalizeDashboard(modelPrefs.dashboard, true)
    -- The user themes are read again on connect, so one copied in while the page was open is listed.
    useModelList(modelListFor(buildThemeList(dashboardThemes.listUser(true)), modelPrefs.dashboard))
    modelDashboard = modelPrefs.dashboard
    originalModelDashboard = tableClone.shallow(modelDashboard)
  end

  local function applySession(snapshot)
    snapshot = snapshot or {}
    local previousMcuId = session.mcuId
    local previousConnected = session.connected
    session.connected = snapshot.connected == true
    session.mcuId = snapshot.mcuId

    if session.connected ~= previousConnected or session.mcuId ~= previousMcuId then
      loadModelDashboard()
      updateModelFields()
      lcd.invalidate()
    end
  end

  local function appWakeup()
    if pendingSession then
      local snapshot = pendingSession
      pendingSession = nil
      applySession(snapshot)
    end
  end

  local function leave()
    if disposed then return end
    disposed = true
    if sessionHandler then bus.unsubscribe("session.update", sessionHandler); sessionHandler = nil end
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    settings = nil
    originalDashboard = nil
    modelPrefs = nil
    modelDashboard = nil
    originalModelDashboard = nil
    fields = nil
    if opts.onBack then opts.onBack() end
  end

  local function save(focusFn)
    if disposed then return end
    settings.dashboard = normalizeDashboard(settings.dashboard, false)
    if settings.dashboard.use_same_theme then copyPreflightToAll(settings.dashboard, false, pathById, idByPath, fallbackId) end
    local published = settingsStore.commit(settings)
    if not published then
      settingsSave.reportFailure(focusFn)
      return
    end
    originalDashboard = tableClone.shallow(settings.dashboard)

    local modelFailed = false

    if modelEnabled() and modelPrefs and modelPath then
      modelDashboard = normalizeDashboard(modelDashboard, true)
      if modelDashboard.use_same_theme then copyPreflightToAll(modelDashboard, true, modelMaps.pathById, modelMaps.idByPath, modelMaps.fallbackId) end
      if hasModelDashboardOverride(modelDashboard) then
        modelPrefs.dashboard = modelDashboard
      else
        modelDashboard = normalizeDashboard(nil, true)
        modelPrefs.dashboard = nil
      end
      if modelPreferences.save(modelPath, modelPrefs) then
        originalModelDashboard = tableClone.shallow(modelDashboard)
      else
        modelFailed = true
      end
    end

    bus.publish("settings.update", published)
    updateSaveEnabled()
    if modelFailed then
      settingsSave.reportFailure(focusFn)
      return
    end
    if focusFn then focusFn() end
  end

  local function confirmSave(focusFn)
    if not isDirty() then
      if focusFn then focusFn() end
      return
    end
    form.openDialog({
      title = MSG_SAVE_TITLE,
      message = MSG_SAVE_BODY,
      buttons = {
        {label = BTN_OK, action = function() save(focusFn); return true end},
        {label = BTN_CANCEL, action = function() if focusFn then focusFn() end; return true end},
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  local function setTheme(target, key, value, allowDisabled, paths)
    target[key] = pathForChoice(value, paths, allowDisabled)
  end

  form.clear()
  -- Back with unsaved changes asks first (issue #2504): Save saves and keeps the page,
  -- Discard leaves it, Stay keeps it.
  local function goBack()
    if disposed then return end
    if isDirty() then
      form.openDialog(leaveConfirm.args({
        canSave = true,
        save = function() save(nil) end,
        discard = function() leave() end,
        focus = function()
          if headerHandle and headerHandle.focusSave then
            headerHandle.focusSave()
          end
        end,
      }))
      return
    end
    leave()
  end

  headerHandle = header.build(PAGE_TITLE, {
    onBack = goBack,
    onSave = function() confirmSave(headerHandle and headerHandle.focusSave) end,
  })

  local globalPanel = form.addExpansionPanel("@i18n(app.modules.settings.dashboard_theme_panel_global)@")
  globalPanel:open(false)

  fields.global_use_same = form.addBooleanField(globalPanel:addLine("@i18n(app.modules.settings.dashboard_theme_use_same)@"), nil,
    function()
      return globalUseSame()
    end,
    function(value)
      settings.dashboard.use_same_theme = value == true
      if settings.dashboard.use_same_theme then copyPreflightToAll(settings.dashboard, false, pathById, idByPath, fallbackId) end
      updateGlobalFields()
    end)

  fields.global_preflight = form.addChoiceField(globalPanel:addLine("@i18n(app.modules.settings.dashboard_theme_preflight)@"), nil, choices,
    function()
      return choiceForPath(settings and settings.dashboard and settings.dashboard.theme_preflight, idByPath, fallbackId, false)
    end,
    function(value)
      if not settings then return end
      setTheme(settings.dashboard, "theme_preflight", value, false, pathById)
      if globalUseSame() then copyPreflightToAll(settings.dashboard, false, pathById, idByPath, fallbackId) end
      updateSaveEnabled()
      tellLaterContract(settings.dashboard.theme_preflight)
    end)

  fields.global_inflight = form.addChoiceField(globalPanel:addLine("@i18n(app.modules.settings.dashboard_theme_inflight)@"), nil, choices,
    function()
      return choiceForPath(settings and settings.dashboard and settings.dashboard.theme_inflight, idByPath, fallbackId, false)
    end,
    function(value)
      if not settings then return end
      setTheme(settings.dashboard, "theme_inflight", value, false, pathById)
      updateSaveEnabled()
      tellLaterContract(settings.dashboard.theme_inflight)
    end)

  fields.global_postflight = form.addChoiceField(globalPanel:addLine("@i18n(app.modules.settings.dashboard_theme_postflight)@"), nil, choices,
    function()
      return choiceForPath(settings and settings.dashboard and settings.dashboard.theme_postflight, idByPath, fallbackId, false)
    end,
    function(value)
      if not settings then return end
      setTheme(settings.dashboard, "theme_postflight", value, false, pathById)
      updateSaveEnabled()
      tellLaterContract(settings.dashboard.theme_postflight)
    end)

  local modelPanel = form.addExpansionPanel("@i18n(app.modules.settings.dashboard_theme_panel_model)@")
  modelPanel:open(false)

  fields.model_use_same = form.addBooleanField(modelPanel:addLine("@i18n(app.modules.settings.dashboard_theme_use_same)@"), nil,
    function()
      return modelUseSame()
    end,
    function(value)
      modelDashboard.use_same_theme = value == true
      if modelDashboard.use_same_theme then copyPreflightToAll(modelDashboard, true, modelMaps.pathById, modelMaps.idByPath, modelMaps.fallbackId) end
      updateModelFields()
    end)

  fields.model_preflight = form.addChoiceField(modelPanel:addLine("@i18n(app.modules.settings.dashboard_theme_preflight)@"), nil, modelChoices,
    function()
      return choiceForPath(modelDashboard and modelDashboard.theme_preflight, modelMaps.idByPath, modelMaps.fallbackId, true)
    end,
    function(value)
      if not modelDashboard then return end
      setTheme(modelDashboard, "theme_preflight", value, true, modelMaps.pathById)
      if modelUseSame() then copyPreflightToAll(modelDashboard, true, modelMaps.pathById, modelMaps.idByPath, modelMaps.fallbackId) end
      updateSaveEnabled()
      tellLaterContract(modelDashboard.theme_preflight)
    end)

  fields.model_inflight = form.addChoiceField(modelPanel:addLine("@i18n(app.modules.settings.dashboard_theme_inflight)@"), nil, modelChoices,
    function()
      return choiceForPath(modelDashboard and modelDashboard.theme_inflight, modelMaps.idByPath, modelMaps.fallbackId, true)
    end,
    function(value)
      if not modelDashboard then return end
      setTheme(modelDashboard, "theme_inflight", value, true, modelMaps.pathById)
      updateSaveEnabled()
      tellLaterContract(modelDashboard.theme_inflight)
    end)

  fields.model_postflight = form.addChoiceField(modelPanel:addLine("@i18n(app.modules.settings.dashboard_theme_postflight)@"), nil, modelChoices,
    function()
      return choiceForPath(modelDashboard and modelDashboard.theme_postflight, modelMaps.idByPath, modelMaps.fallbackId, true)
    end,
    function(value)
      if not modelDashboard then return end
      setTheme(modelDashboard, "theme_postflight", value, true, modelMaps.pathById)
      updateSaveEnabled()
      tellLaterContract(modelDashboard.theme_postflight)
    end)

  updateGlobalFields()
  updateModelFields()

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end

  sessionHandler = function(snapshot)
    pendingSession = snapshot or {}
  end
  bus.subscribe("session.update", sessionHandler)
  appWakeup()

  if opts.setWakeupHandler then opts.setWakeupHandler(appWakeup) end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      if sessionHandler then bus.unsubscribe("session.update", sessionHandler); sessionHandler = nil end
      settings = nil
      originalDashboard = nil
      modelPrefs = nil
      modelDashboard = nil
      originalModelDashboard = nil
      fields = nil
    end)
  end
end

return {open = open}
