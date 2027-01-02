-- Tools -> Select Profile page.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local pageModules = requireModule("app/page_modules.lua")
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local progressDialog = requireModule("app/progress_dialog.lua")
local statusMsp = requireModule("lib/msp_status.lua")
local selectProfile = requireModule("lib/msp_select_profile.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")

-- Codec only this page uses; freed when the page closes.
local UNLOAD_PACKAGE_KEYS = {"rfsuite.lib.msp_select_profile"}
local function unloadPageModules()
  pageModules.release(UNLOAD_PACKAGE_KEYS)
end

local PAGE_TITLE = "@i18n(app.modules.profile_select.name)@"
local BTN_OK = "@i18n(app.btn_ok_long)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local MSG_LOADING_TITLE = "@i18n(app.msg_loading)@"
local MSG_LOADING_BODY = "@i18n(app.msg_loading_from_fbl)@"
local MSG_SAVING_TITLE = "@i18n(app.msg_saving)@"
local MSG_SAVING_BODY = "@i18n(app.msg_saving_settings)@"
local MSG_SAVE_TITLE = "@i18n(app.msg_save_settings)@"
local MSG_SAVE_BODY = "@i18n(app.msg_save_current_page)@"
local MSG_SAVE_FAILED_TITLE = "@i18n(app.msg_save_failed_title)@"
local MSG_SAVE_FAILED_BODY = "@i18n(app.msg_save_failed_body)@"
local BTN_OK_SHORT = "@i18n(app.btn_ok)@"

local MAX_PROFILE_COUNT = 6

-- Seconds after a write is accepted in which the session may still report the profile from before
-- it (its telemetry lags). Within this window such a value does not move the page back (#3058).
local SYNC_WINDOW = 10

local function clampCount(value)
  value = tonumber(value or MAX_PROFILE_COUNT) or MAX_PROFILE_COUNT
  if value < 1 then return 1 end
  if value > MAX_PROFILE_COUNT then return MAX_PROFILE_COUNT end
  return math.floor(value)
end

local function clampIndex(value, count)
  count = clampCount(count)
  value = tonumber(value or 0) or 0
  value = math.floor(value)
  if value < 0 then return 0 end
  if value >= count then return count - 1 end
  return value
end

local function profileChoices(count)
  local choices = {}
  for i = 1, clampCount(count) do
    choices[#choices + 1] = {tostring(i), i - 1}
  end
  return choices
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle = nil
  local dialog = nil
  local loaded = false
  local busy = false
  local needsRender = false
  local status = {pid_profile_count = 6, control_rate_profile_count = 6}
  local current = {pid = 0, rate = 0}
  local original = {pid = 0, rate = 0}
  local fields = {}
  local isArmed = nil
  local sessionHandler = nil
  -- The session's latest profile numbers (0-based), kept while the page is busy, and for each
  -- profile a saved value the session may still report from before the save.
  local seen = {}
  local lagging = {}

  local function closeDialog(focusFn)
    if not dialog then return end
    dialog:value(100)
    dialog:close()
    dialog = nil
    if focusFn then
      focusFn()
    elseif headerHandle then
      headerHandle.focusMenu()
    end
  end

  local function showProgress(title, message)
    dialog = progressDialog.open({
      title = title,
      message = message,
    })
  end

  local function isDirty()
    return current.pid ~= original.pid or current.rate ~= original.rate
  end

  -- Takes a value the session reports for a profile the pilot has not changed: the page follows
  -- the transmitter (#3058). Returns true when the page moved.
  local function follow(field, value)
    if value == nil then return false end
    local lag = lagging[field]
    if lag then
      if value == lag.value then
        lagging[field] = nil
      elseif os.clock() < lag.untilClock then
        return false
      else
        lagging[field] = nil
      end
    end
    local count = field == "pid" and status.pid_profile_count or status.control_rate_profile_count
    local clamped = clampIndex(value, count)
    -- The session's value is the flight controller's, so it is the page's baseline at once. A
    -- pilot's pending edit stays his choice, measured against that baseline: a selection that
    -- returns to the old opening value is still a change (#3077 review).
    local pending = current[field] ~= original[field]
    original[field] = clamped
    if pending or clamped == current[field] then return false end
    current[field] = clamped
    needsRender = true
    return true
  end

  local function followSeen()
    local moved = follow("pid", seen.pid)
    return follow("rate", seen.rate) or moved
  end

  local function updateEnabled()
    for _, field in ipairs(fields) do
      field:enable(loaded and not busy)
    end
    if headerHandle then
      headerHandle.setSaveEnabled(loaded and not busy and isDirty())
      headerHandle.setReloadEnabled(false)
    end
  end

  local renderPage

  local function leave()
    if disposed then return end
    disposed = true
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    if sessionHandler then bus.unsubscribe("session.update", sessionHandler) end
    closeDialog()
    unloadPageModules()
    if opts.onBack then opts.onBack() end
  end

  local function loadData(focusFn)
    if disposed then return end
    loaded = false
    busy = true
    fields = {}
    updateEnabled()
    showProgress(MSG_LOADING_TITLE, MSG_LOADING_BODY)
    bus.publish("msp.request", statusMsp.buildReadMessage(function(data)
      if disposed then return end
      status = data or status
      current.pid = clampIndex(status.current_pid_profile_index, status.pid_profile_count)
      current.rate = clampIndex(status.current_control_rate_profile_index, status.control_rate_profile_count)
      original.pid = current.pid
      original.rate = current.rate
      loaded = true
      busy = false
      needsRender = true
      closeDialog(focusFn)
    end, function()
      if disposed then return end
      busy = false
      closeDialog(focusFn)
      updateEnabled()
    end))
  end

  -- A refused profile write is reported, as the FC pages do (#2498). The page's
  -- state does not move to the board's answer, so the Save button stays lit and
  -- a second attempt is possible.
  local function showSaveFailed(focusFn)
    if disposed or not form or type(form.openDialog) ~= "function" then return end
    form.openDialog({
      title = MSG_SAVE_FAILED_TITLE,
      message = MSG_SAVE_FAILED_BODY,
      buttons = {
        {
          label = BTN_OK_SHORT,
          action = function()
            if focusFn then focusFn() end
            return true
          end,
        },
      },
      wakeup = function() end,
      paint = function() end,
    })
  end

  local function saveData(focusFn)
    if disposed or not loaded or not isDirty() then return end
    busy = true
    updateEnabled()
    showProgress(MSG_SAVING_TITLE, MSG_SAVING_BODY)
    -- Only the profile the pilot changed is written. The other one may have been switched on the
    -- transmitter meanwhile, and writing it back would switch it again (#3058).
    local changed = {}
    if current.rate ~= original.rate then changed[#changed + 1] = {field = "rate", value = current.rate + 128} end
    if current.pid ~= original.pid then changed[#changed + 1] = {field = "pid", value = current.pid} end
    local function fail()
      if disposed then return end
      busy = false
      closeDialog()
      followSeen()
      updateEnabled()
      showSaveFailed(focusFn)
    end
    local function writeAt(i)
      if disposed then return end
      local step = changed[i]
      if not step then
        busy = false
        closeDialog(focusFn)
        followSeen()
        updateEnabled()
        return
      end
      bus.publish("msp.request", selectProfile.buildWriteMessage(step.value, function()
        -- Recorded as the flight controller's at once: a refusal of the next write does not
        -- leave this one to be written again (#3077).
        original[step.field] = current[step.field]
        lagging[step.field] = {value = current[step.field], untilClock = os.clock() + SYNC_WINDOW}
        writeAt(i + 1)
      end, fail))
    end
    writeAt(1)
  end

  local function confirmSave(focusFn)
    form.openDialog({
      title = MSG_SAVE_TITLE,
      message = MSG_SAVE_BODY,
      buttons = {
        {label = BTN_OK, action = function() saveData(focusFn); return true end},
        {label = BTN_CANCEL, action = function() return true end},
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  -- Back with unsaved changes asks first (issue #2504): Save saves and keeps the page,
  -- Discard leaves it, Stay keeps it.
  local function hasUnsavedChanges()
    return not disposed and loaded == true and isDirty()
  end

  local function canSaveNow()
    return hasUnsavedChanges() and not busy and dialog == nil and isArmed ~= true
  end

  local function goBack()
    if busy or dialog ~= nil then return end
    if not hasUnsavedChanges() then
      leave()
      return
    end
    dialog = leaveConfirm.open(leaveConfirm.args({
      canSave = canSaveNow(),
      armed = isArmed == true,
      save = function()
        saveData(headerHandle and headerHandle.focusSave)
      end,
      discard = function()
        leave()
      end,
      focus = function()
        if headerHandle and headerHandle.focusSave then
          headerHandle.focusSave()
        end
      end,
    }), function() dialog = nil end)
  end

  renderPage = function(focusFn)
    if disposed then return end
    form.clear()
    fields = {}
    headerHandle = header.build(PAGE_TITLE, {
      onBack = goBack,
      onSave = function() confirmSave(headerHandle and headerHandle.focusSave) end,
    })

    local line = form.addLine("@i18n(app.modules.profile_select.pid_profile)@")
    local pidField = form.addChoiceField(line, nil, profileChoices(status.pid_profile_count),
      function() return current.pid end,
      function(value)
        current.pid = clampIndex(value, status.pid_profile_count)
        updateEnabled()
      end)
    fields[#fields + 1] = pidField

    line = form.addLine("@i18n(app.modules.profile_select.rate_profile)@")
    local rateField = form.addChoiceField(line, nil, profileChoices(status.control_rate_profile_count),
      function() return current.rate end,
      function(value)
        current.rate = clampIndex(value, status.control_rate_profile_count)
        updateEnabled()
      end)
    fields[#fields + 1] = rateField

    updateEnabled()
    if focusFn then focusFn() end
  end

  form.clear()
  headerHandle = header.build(PAGE_TITLE, {
    onBack = goBack,
    onSave = function() confirmSave(headerHandle and headerHandle.focusSave) end,
  })
  updateEnabled()

  sessionHandler = function(update)
    if disposed then return end
    isArmed = update and update.isArmed
    -- The session's profile numbers are 1-based, the page's are 0-based. The latest values are
    -- kept while the page is busy, so a switch made during a save is followed once it is done.
    if update then
      local pid = tonumber(update.pidProfile)
      if pid then seen.pid = pid - 1 end
      local rate = tonumber(update.rateProfile)
      if rate then seen.rate = rate - 1 end
    end
    if update and loaded and not busy then
      -- The baseline may have moved under a pending edit, so Save is recomputed either way.
      followSeen()
      updateEnabled()
    end
  end
  bus.subscribe("session.update", sessionHandler)

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      -- A page with a dialog open (the leave question, a save in progress) renders once it closes.
      if needsRender and dialog == nil then
        needsRender = false
        renderPage()
      else
        updateEnabled()
      end
    end)
  end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      if sessionHandler then bus.unsubscribe("session.update", sessionHandler) end
      closeDialog()
      unloadPageModules()
    end)
  end

  loadData()
end

return {open = open}
