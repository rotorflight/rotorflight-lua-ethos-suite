-- Settings -> Dashboard -> Toolbar.
--
-- Which target each of the five toolbar slots of the dashboard widget opens
-- (lib/toolbar_targets.lua). One choice per slot. The choice values are the
-- positions in toolbarTargets.ORDER, because Ethos choice fields hold numbers;
-- the saved value is the target id.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local header = requireModule("app/header.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")
local closeKey = requireModule("app/close_key.lua")
local toolbarTargets = requireModule("lib/toolbar_targets.lua")

local PAGE_TITLE = "@i18n(app.modules.settings.name)@ / @i18n(app.modules.settings.dashboard)@ / @i18n(app.modules.settings.dashboard_toolbar)@"

local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.msg_save_current_page)@"

-- Position of each target id in the offered order, and the choice list for the fields.
local POSITION = {}
local CHOICES = {}
for i, id in ipairs(toolbarTargets.ORDER) do
  POSITION[id] = i
  local def = toolbarTargets.TARGETS[id]
  CHOICES[i] = { def.choice or def.title, i }
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle
  local settings = settingsStore.load()
  local original = settingsStore.clone(settings)

  local function isDirty()
    return not settingsStore.same(settings, original)
  end

  local function updateSaveEnabled()
    if headerHandle then headerHandle.setSaveEnabled(isDirty()) end
  end

  local function leave()
    if disposed then return end
    disposed = true
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    settings = nil
    original = nil
    if opts.onBack then opts.onBack() end
  end

  local function save(focusFn)
    if disposed then return end
    if not settingsStore.save(settings) then
      settingsSave.reportFailure(focusFn)
      return
    end
    original = settingsStore.clone(settings)
    bus.publish("settings.update", settingsStore.clone(settings))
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
        { label = BTN_OK, action = function() save(focusFn); return true end },
        { label = BTN_CANCEL, action = function() if focusFn then focusFn() end; return true end },
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  form.clear()

  -- Back with unsaved changes asks first, as on the other settings pages.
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

  -- Physical Back goes through goBack(), so unsaved edits get the Save/Discard/Stay dialog.
  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end

  settings.dashboard = settings.dashboard or {}

  for slot = 1, toolbarTargets.SLOT_COUNT do
    local key = toolbarTargets.slotKey(slot)
    form.addChoiceField(form.addLine("@i18n(app.modules.settings.toolbar_position)@ " .. slot), nil, CHOICES,
      function()
        -- The slots live in the dashboard section; the setter below writes there too.
        local id = toolbarTargets.slotTarget(settings and settings.dashboard, slot)
        return POSITION[id]
      end,
      function(value)
        if not settings then return end
        local id = toolbarTargets.ORDER[tonumber(value)]
        if not id then return end
        settings.dashboard = settings.dashboard or {}
        settings.dashboard[key] = id
        updateSaveEnabled()
      end)
  end

  -- Ethos closing the tool while this page is open drops the page's state, as on
  -- the other settings pages (settings_general.lua does the same).
  if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      settings = nil
      original = nil
    end)
  end
end

return {open = open}
