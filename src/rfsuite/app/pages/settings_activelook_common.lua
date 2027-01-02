-- Shared save/chrome helpers for Settings -> ActiveLook pages.

local common = {}

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")

-- Let go of when the page is left (app/page_modules.lua).
local UNLOAD_PACKAGE_KEYS = {"rfsuite.app.pages.settings_activelook_mode", "rfsuite.app.pages.settings_activelook_common"}

local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.msg_save_current_page)@"

function common.openPage(title, opts, build)
  opts = opts or {}
  local disposed = false
  local headerHandle
  local pageCleanup
  local settings = settingsStore.load()
  local original = settingsStore.clone(settings)
  settings.activelook = settings.activelook or {}

  local function isDirty()
    local current, saved = settings.activelook, original.activelook or {}
    for key, value in pairs(current) do
      if saved[key] ~= value then return true end
    end
    for key in pairs(saved) do
      if current[key] == nil then return true end
    end
    return false
  end

  local function updateSaveEnabled()
    if headerHandle then headerHandle.setSaveEnabled(isDirty()) end
  end

  local function dispose()
    if disposed then return end
    disposed = true
    if pageCleanup then pageCleanup(); pageCleanup = nil end
    bus.publish("activelook.control", {previewMode = nil})
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    settings = nil
    original = nil
  end

  local function leave(destination)
    if disposed then return end
    dispose()
    requireModule("app/page_modules.lua").releaseShared(UNLOAD_PACKAGE_KEYS)
    if destination then destination()
    elseif opts.onBack then opts.onBack() end
  end

  local function save(focusFn)
    if disposed then return end
    local published, baseline = settingsStore.commit(settings)
    if not published then
      settingsSave.reportFailure(focusFn)
      return
    end
    original = baseline
    bus.publish("settings.update", published)
    bus.publish("activelook.control", {reset = true})
    updateSaveEnabled()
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

  form.clear()
  -- Back with unsaved changes asks first (issue #2504): Save saves and keeps the page,
  -- Discard leaves it, Stay keeps it.
  local function goBack(destination, canLeave)
    if disposed then return end
    if canLeave and not canLeave() then return end
    if isDirty() then
      form.openDialog(leaveConfirm.args({
        canSave = true,
        save = function() save(nil) end,
        discard = function()
          if not canLeave or canLeave() then leave(destination) end
        end,
        focus = function()
          if headerHandle and headerHandle.focusSave then
            headerHandle.focusSave()
          end
        end,
      }))
      return
    end
    leave(destination)
  end

  headerHandle = header.build(title, {
    onBack = function() goBack() end,
    onSave = function() confirmSave(headerHandle and headerHandle.focusSave) end,
  })

  pageCleanup = build(settings, updateSaveEnabled, goBack)
  updateSaveEnabled()

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end
  if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
  if opts.setCleanupHandler then opts.setCleanupHandler(dispose) end
end

return common
