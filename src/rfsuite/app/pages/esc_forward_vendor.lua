-- Shared one-page ESC forward-programming editor.

if package.loaded["rfsuite.app.pages.esc_forward_vendor"] then
  return package.loaded["rfsuite.app.pages.esc_forward_vendor"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local pageRuntime = requireModule("app/page_runtime.lua")
local fieldLayout = requireModule("app/field_layout.lua")
local fourWay = requireModule("lib/msp_4wif_esc_fwd_prog.lua")
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local escError = requireModule("app/esc_error.lua")
local progressDialog = requireModule("app/progress_dialog.lua")
local boardId = requireModule("lib/board_id.lua")
local pageModules = requireModule("app/page_modules.lua")

local esc_forward_vendor = {}

-- What the ESC pages load together, the page files in front of what they hold
-- (app/page_modules.lua).
local UNLOAD_PACKAGE_KEYS = {
  "rfsuite.app.pages.esc_forward_am32", "rfsuite.app.pages.esc_forward_4way", "rfsuite.app.pages.esc_forward_vendor",
  "rfsuite.app.esc_error", "rfsuite.lib.msp_4wif_esc_fwd_prog", "rfsuite.lib.msp_motor_config",
  "rfsuite.lib.msp_esc_parameters_am32", "rfsuite.lib.msp_esc_parameters_blheli_s", "rfsuite.lib.msp_esc_parameters_bluejay",
}

-- When an ESC page is left: from the editor here, and with Back from the ESC selection (esc_forward_4way.lua).
local function releaseFiles()
  pageModules.releaseShared(UNLOAD_PACKAGE_KEYS)
end
esc_forward_vendor.release = releaseFiles

local MSG_LOADING_TITLE = "@i18n(app.msg_loading)@"
local MSG_LOADING_BODY = "@i18n(app.msg_loading_from_fbl)@"
local RESET_TARGET = 100
-- How long the editor waits for the board to confirm its UID before its read (#2869).
-- The handshake reads the UID right after the API version and the FC variant
-- (tasks/session.lua); this bound only ends a wait that cannot succeed.
local BOARD_WAIT_SECONDS = 10

-- A field entry may carry a plain value or a function of `data` for anything
-- that depends on which ESC answered -- `fieldLabel` below already resolves its
-- label that way, and `min`/`max` are resolved the same way here for the same
-- reason: a field's legal range is a property of the model, not of the field.
-- app/field_layout.lua's buildField() has always honoured spec.min/spec.max
-- (it falls back to the codec's FIELD_META only when the spec has none), so
-- nothing there needed changing -- these two keys were simply dropped on the
-- floor between the page and that call.
local function specBound(field, name, data)
  local value = field[name]
  if type(value) == "function" then return value(data) end
  return value
end

local function fieldSpec(mspModule, data, field)
  local key = field.key
  local meta = mspModule.FIELD_META and mspModule.FIELD_META[key] or {}
  return {
    key = key,
    bit = field.bit,
    choices = field.choices or (mspModule.choicesFor and mspModule.choicesFor(data, key)) or meta.choices,
    min = specBound(field, "min", data) or meta.min,
    max = specBound(field, "max", data) or meta.max,
    default = meta.default,
    suffix = meta.suffix,
    decimals = meta.decimals,
    scale = meta.scale,
    step = field.step or meta.step,
  }
end

local function fieldLabel(field, data)
  if type(field.label) == "function" then
    return field.label(data)
  end
  return field.label
end

local function fieldEnabled(field, data)
  if field.enabledWhen then
    return field.enabledWhen(data) == true
  end
  return true
end

local function visibleFields(fields, data)
  local visible = {}
  local pendingGroup = nil
  for i = 1, #fields do
    local field = fields[i]
    if field.group then
      pendingGroup = field
    elseif field.key and fieldEnabled(field, data) then
      if pendingGroup then
        visible[#visible + 1] = pendingGroup
        pendingGroup = nil
      end
      visible[#visible + 1] = field
    end
  end
  return visible
end

function esc_forward_vendor.open(opts, config)
  local mspModule = assert(config.mspModule)
  local fields = assert(config.fields)
  local pageTitle = assert(config.pageTitle)
  local unloadPackageKeys = config.unloadPackageKeys
  local runtime = nil
  local disposed = false
  local wrapperDisposed = false
  local pendingData = nil
  local pendingError = nil
  -- The board the read was issued for (#2869), see the read at the end of open().
  local readMcuId = nil
  -- The session subscription that waits for that board's UID; see open().
  local trackSession = nil
  -- Whether the read went out, and since when the page has waited for a board to
  -- confirm its UID (os.clock(); nil once the wait is over). The wakeup gives up after
  -- BOARD_WAIT_SECONDS, because the loading dialog cannot be closed by the pilot.
  local readSent = false
  local boardWaitStartedAt = nil
  local dialog = nil
  local goBack

  local function stopWaitingForBoard()
    if trackSession then
      bus.unsubscribe("session.update", trackSession)
      trackSession = nil
    end
  end

  local function releaseFblControl()
    if not (config and config.release4WayOnExit == true) then return end
    local message = fourWay.buildWriteMessage(RESET_TARGET)
    message.clearQueue = true
    bus.publish("msp.request", message)
  end

  local function closeDialog(force)
    if not dialog then return end
    local d = dialog
    dialog = nil
    pcall(function() d:value(100) end)
    pcall(function() d:close() end)
  end

  local function showProgress()
    closeDialog(true)
    dialog = progressDialog.open({
      title = MSG_LOADING_TITLE,
      message = MSG_LOADING_BODY,
      close = function() closeDialog(true) end,
      speed = config.release4WayOnExit and progressDialog.SPEED.SLOW or progressDialog.SPEED.DEFAULT,
    })
  end

  local function disposePreload()
    if wrapperDisposed then return end
    wrapperDisposed = true
    disposed = true
    stopWaitingForBoard()
    releaseFblControl()
    closeDialog(true)
    pendingData = nil
    pendingError = nil
    local runtimeToDispose = runtime
    runtime = nil
    if runtimeToDispose then
      runtimeToDispose:dispose()
    end
    if opts then
      if opts.setEventHandler then opts.setEventHandler(nil) end
      if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
      if opts.setPaintHandler then opts.setPaintHandler(nil) end
      if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    end
    releaseFiles()
    if unloadPackageKeys then
      pageModules.release(unloadPackageKeys)
      unloadPackageKeys = nil
    end
    mspModule = nil
    fields = nil
    config = nil
    opts = nil
    pageTitle = nil
    goBack = nil
    collectgarbage()
  end

  local function releaseWrapperRefs()
    if wrapperDisposed then return end
    wrapperDisposed = true
    disposed = true
    stopWaitingForBoard()
    releaseFblControl()
    closeDialog(true)
    pendingData = nil
    pendingError = nil
    runtime = nil
    if opts then
      if opts.setEventHandler then opts.setEventHandler(nil) end
      if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
      if opts.setPaintHandler then opts.setPaintHandler(nil) end
      if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    end
    releaseFiles()
    if unloadPackageKeys then
      pageModules.release(unloadPackageKeys)
      unloadPackageKeys = nil
    end
    mspModule = nil
    fields = nil
    config = nil
    opts = nil
    pageTitle = nil
    goBack = nil
    collectgarbage()
  end

  goBack = function()
    if runtime then
      runtime:goBack()
      return
    end
    local onBack = opts and opts.onBack
    disposePreload()
    if onBack then onBack() end
  end

  -- The codec's signature check. The first read uses it below, and every later
  -- read of the same page (Reload, profile switch) uses it through validateRead,
  -- so no read can build the editor from another ESC's parameter block.
  local function isCompatibleEsc(data)
    if mspModule.isCompatible and not mspModule.isCompatible(data) then
      return false
    end

    local expected = mspModule.EXPECTED_SIGNATURE
    if expected == nil then return true end
    return tonumber(data and data.esc_signature) == tonumber(expected)
  end

  local function buildEditor(data)
    if disposed then return end
    closeDialog(false)
    local pageFields = visibleFields(fields, data)

    runtime = pageRuntime.new({
      pageTitle = pageTitle,
      logTag = config.logTag or pageTitle,
      mspModule = mspModule,
      validateRead = function(data)
        if isCompatibleEsc(data) then return true end
        return false, "ESC signature does not match the page"
      end,
      opts = opts,
      profileField = "none",
      beforeSave = config.beforeSave,
      extraSaveMessage = config.extraSaveMessage,
      eepromWrite = config.eepromWrite,
      rebootAfterSave = config.rebootAfterSave or false,
      unloadPackageKeys = config.unloadPackageKeys,
      initialData = data,
      initialMcuId = readMcuId,
      onLoaded = function()
        if config.onLoaded then config.onLoaded(runtime) end
      end,
      onWakeup = config.onWakeup,
      onDispose = releaseWrapperRefs,
    })

    form.clear()
    runtime:buildChrome()
    if mspModule.summaryFor then
      local summary = mspModule.summaryFor(data, pageTitle)
      if summary and summary ~= "" then
        escError.addTextLine(summary)
      end
    end

    local panel = nil
    for i = 1, #pageFields do
      local field = pageFields[i]
      if field.group then
        panel = form.addExpansionPanel(field.group)
        panel:open(false)
      else
        fieldLayout.buildSingle(runtime, fieldLabel(field, data), fieldSpec(mspModule, data, field), panel)
      end
    end

    runtime:loadInitial()
  end

  form.clear()
  header.build(pageTitle, {onBack = goBack})
  form.addLine("@i18n(app.msg_loading_from_fbl)@")
  showProgress()

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if not closeKey.shouldHandleClose(category, value) then return false end
      goBack()
      return true
    end)
  end

  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      if disposed then return end
      if pendingData then
        local data = pendingData
        pendingData = nil
        buildEditor(data)
      elseif pendingError then
        local err = pendingError
        pendingError = nil
        closeDialog(false)
        form.clear()
        header.build(pageTitle, {onBack = goBack})
        escError.addLines(err)
      elseif not readSent and boardWaitStartedAt
          and (os.clock() - boardWaitStartedAt) >= BOARD_WAIT_SECONDS then
        -- No board confirmed its UID in time (link down, UID read failing): end the wait
        -- like an unanswered read, so the error screen and its Back replace the dialog.
        stopWaitingForBoard()
        boardWaitStartedAt = nil
        pendingError = "timeout"
      end
    end)
  end

  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      if runtime then
        local runtimeToDispose = runtime
        runtime = nil
        runtimeToDispose:dispose()
      else
        disposePreload()
      end
    end)
  end

  -- The editor is bound to the board that answers its read (#2869), so the read goes out
  -- only once a board has confirmed its UID. bus.subscribe() replays the last
  -- session.update at once: a board confirmed already starts the read straight away.
  -- Otherwise the read waits for the first confirmed session update, and the editor
  -- then keeps that board's id. The wait is bounded (BOARD_WAIT_SECONDS, see the wakeup).
  local function sendRead()
    readSent = true
    boardWaitStartedAt = nil
    stopWaitingForBoard()
    bus.publish("msp.request", mspModule.buildReadMessage(function(data)
      if disposed then return end
      if not isCompatibleEsc(data) then
        pendingError = {
          kind = "signature",
          expected = mspModule.EXPECTED_SIGNATURE,
          actual = data and data.esc_signature,
        }
        return
      end
      pendingData = data
    end, function(reason)
      if disposed then return end
      pendingError = reason or true
    end))
  end

  trackSession = function(update)
    if readSent or disposed then return end
    local board = boardId.confirmed(update)
    if board == nil then return end
    readMcuId = board
    sendRead()
  end
  boardWaitStartedAt = os.clock()
  bus.subscribe("session.update", trackSession)
end

package.loaded["rfsuite.app.pages.esc_forward_vendor"] = esc_forward_vendor
return esc_forward_vendor
