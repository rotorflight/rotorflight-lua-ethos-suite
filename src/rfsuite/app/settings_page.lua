-- Shared wiring for the local settings pages (issue #2890): the page state, the dirty check,
-- Save, Back with the Save/Discard/Stay question, the header, and the handlers Ethos calls.
--
-- A page passes its title and a build function that adds its fields. The fields read and write
-- through ctx.get(), which returns nil once the page has been left, so no field keeps a stale
-- table. A field that changes a value calls ctx.changed() to refresh the Save button. A field
-- that applies at once calls ctx.commitNow(section, key, value) instead.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")

local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.msg_save_current_page)@"

local settingsPage = {}

-- opts: the handlers Ethos gave the tool (onBack, setEventHandler, setWakeupHandler,
--       setCleanupHandler).
-- page: { title = string, build = function(settings, ctx) }
function settingsPage.open(opts, page)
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
    local published, baseline = settingsStore.commit(settings)
    if not published then
      settingsSave.reportFailure(focusFn)
      return
    end
    original = baseline
    bus.publish("settings.update", published)
    updateSaveEnabled()
    if focusFn then focusFn() end
  end

  local function confirmSave(focusFn)
    if disposed then return end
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

  headerHandle = header.build(page.title, {
    onBack = goBack,
    onSave = function() confirmSave(headerHandle and headerHandle.focusSave) end,
  })

  -- Physical Back goes through goBack(), so unsaved edits get the Save/Discard/Stay question.
  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end

  -- Writes one value now, without the page's Save (issue #2898: the user level
  -- applies when it is chosen). The file as the page last saw it (original) takes
  -- the value and is written, so the page's other unsaved changes stay unsaved
  -- and the cost is that of a Save. The page's own copy takes the value too, so
  -- the dirty check does not count it and a later Save does not write the old
  -- value back. Returns true once written.
  local function commitNow(section, key, value)
    if disposed then return false end
    original[section] = original[section] or {}
    local previous = original[section][key]
    original[section][key] = value
    local published, baseline = settingsStore.commit(original)
    if not published then
      original[section][key] = previous
      settingsSave.reportFailure()
      return false
    end
    original = baseline
    settings[section] = settings[section] or {}
    settings[section][key] = value
    bus.publish("settings.update", published)
    updateSaveEnabled()
    return true
  end

  local ctx = {
    get = function() return settings end,
    changed = updateSaveEnabled,
    commitNow = commitNow,
  }
  page.build(settings, ctx)
  updateSaveEnabled()

  -- Ethos closing the tool while the page is open drops the page's state.
  if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      settings = nil
      original = nil
    end)
  end
end

return settingsPage
