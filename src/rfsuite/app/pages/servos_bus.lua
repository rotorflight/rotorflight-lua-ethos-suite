-- Servos -> BUS Output.
--
-- BUS servos look almost identical to PWM in the UI, but the firmware
-- indexes them differently. The original suite uses:
--   read/center/override index = UI index + 8
--   config write index         = UI index + (servo_count - 18)
-- Keep those translations local and explicit here.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local fieldLayout = requireModule("app/field_layout.lua")
local header = requireModule("app/header.lua")
local pageRuntime = requireModule("app/page_runtime.lua")
local pageModules = requireModule("app/page_modules.lua")
local tileGrid = requireModule("app/tile_grid.lua")
local progressDialog = requireModule("app/progress_dialog.lua")
local eeprom = requireModule("lib/msp_eeprom.lua")
local mixerConfig = requireModule("lib/msp_mixer_config.lua")
local servoCenter = requireModule("lib/msp_servo_center.lua")
local servoConfig = requireModule("lib/msp_servo_config.lua")
local servoOverride = requireModule("lib/msp_servo_override.lua")
local overrideKeeper = requireModule("lib/override_keeper.lua")
local status = requireModule("lib/msp_status.lua")

local PAGE_TITLE = "@i18n(app.modules.servos.bus)@"
local MSG_LOADING_TITLE = "@i18n(app.msg_loading)@"
local MSG_LOADING_BODY = "@i18n(app.msg_loading_from_fbl)@"
local MSG_LOAD_ERROR = "@i18n(app.modules.ports.load_error_prefix)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local BUS_OUTPUT_COUNT = 16
local BUS_CONFIG_OFFSET = 18
local BUS_READ_BASE_INDEX = 8
local LIVE_SETTLE = 0.05

-- Loaded by this file at load time, so the list page owns them and lets go of them
-- when the list is left (leaveList, goBack in open), as app/pages/servos_pwm.lua
-- does, not only after an editor was opened (app/page_modules.lua).
local LIST_MODULE_KEYS = {
  "rfsuite.lib.msp_servo_center",
  "rfsuite.lib.msp_servo_config",
  "rfsuite.lib.msp_servo_override",
  "rfsuite.lib.msp_mixer_config",
  "rfsuite.lib.override_keeper",
}

local function releaseListModules()
  pageModules.release(LIST_MODULE_KEYS)
end

local YES_NO = {
  {"@i18n(app.modules.servos.tbl_no)@", 0},
  {"@i18n(app.modules.servos.tbl_yes)@", 1},
}

local BUS_FIELD_META = {
  mid = {min = 1000, max = 2000, default = 1500},
  min = {min = -500, max = -1, default = -500},
  max = {min = 1, max = 500, default = 500},
  rneg = {min = 100, max = 1000, default = 500},
  rpos = {min = 100, max = 1000, default = 500},
  speed = {min = 0, max = 60000, default = 0, suffix = "ms"},
}

local function servoTitle(index)
  return "@i18n(app.modules.servos.servo_prefix)@" .. index
end

local function readIndex(uiIndex)
  return (uiIndex or 0) + BUS_READ_BASE_INDEX
end

local function configWriteIndex(uiIndex, servoCount)
  local offset = (tonumber(servoCount) or BUS_CONFIG_OFFSET) - BUS_CONFIG_OFFSET
  local value = (uiIndex or 0) + offset
  if value < 0 then return 0 end
  return value
end

local function applyMixerNames(rows, swashMode, tailMode)
  if swashMode == 2 or swashMode == 3 or swashMode == 4 then
    if rows[1] then rows[1].title = "@i18n(app.modules.servos.cyc_pitch)@"; rows[1].icon = "servos_cpitch.png" end
    if rows[2] then rows[2].title = "@i18n(app.modules.servos.cyc_left)@"; rows[2].icon = "servos_cleft.png" end
    if rows[3] then rows[3].title = "@i18n(app.modules.servos.cyc_right)@"; rows[3].icon = "servos_cright.png" end
  end
  if tailMode == 0 and rows[4] then
    rows[4].title = "@i18n(app.modules.servos.tail)@"
    rows[4].icon = "servos_tail.png"
  end
end

local function buildRows(mixer)
  local rows = {}
  for i = 1, BUS_OUTPUT_COUNT do
    rows[i] = {uiIndex = i - 1, title = servoTitle(i), icon = "servo" .. i .. ".png"}
  end
  applyMixerNames(rows, mixer and mixer.swash_type or 0, mixer and mixer.tail_rotor_mode or 0)
  return rows
end

local function flagsFor(reverse, geometry)
  if reverse == 1 and geometry == 1 then return 3 end
  if geometry == 1 then return 2 end
  if reverse == 1 then return 1 end
  return 0
end

local function unpackFlags(data)
  local flags = data.flags or 0
  data.reverse = (flags == 1 or flags == 3) and 1 or 0
  data.geometry = (flags == 2 or flags == 3) and 1 or 0
end

local function publishOverrideAll(value, timeoutMs, onWritten, onError, validUntil)
  bus.publish("msp.request", servoOverride.buildWriteAllMessage(value, onWritten, onError, timeoutMs, validUntil))
end

local function publishOverride(index, value, timeoutMs, onWritten, onError, validUntil)
  bus.publish("msp.request", servoOverride.buildWriteMessage(index, value, onWritten, onError, timeoutMs, validUntil))
end

-- Keeps the override of every servo, switched on from the list. The editor opened from the list
-- goes on ticking it.
local function holdAll(timeoutMs, onWritten, onError, validUntil)
  publishOverrideAll(servoOverride.OVERRIDE_CENTER, timeoutMs, onWritten, onError, validUntil)
end

local openList

-- The editor's page runtime replaces the cleanup slot with its own dispose, which
-- drops the list's cleanup. That cleanup switches the list's override off when the
-- tool closes, so it runs here after the editor's dispose (#3008). A nil argument
-- (the runtime clearing the slot) is passed on unchanged.
local function listCleanupKeeper(opts, listState)
  return function(fn)
    if not opts.setCleanupHandler then return end
    if fn == nil then
      opts.setCleanupHandler(nil)
      return
    end
    opts.setCleanupHandler(function()
      fn()
      if listState.inOverride then
        listState.keeper:stop()
        publishOverrideAll(servoOverride.OVERRIDE_OFF)
        listState.inOverride = false
      end
    end)
  end
end

local function openEditor(opts, listState, row)
  local inheritedOverride = listState.inOverride == true
  local inOverride = inheritedOverride
  local lastCenter = nil
  local keeper = overrideKeeper.new(function(timeoutMs, onWritten, onError, validUntil)
    publishOverride(readIndex(row.uiIndex), servoOverride.OVERRIDE_CENTER, timeoutMs, onWritten, onError, validUntil)
  end)
  local lastChangeAt = 0
  local uiIndex = row.uiIndex
  local rwIndex = readIndex(uiIndex)
  local writeIndex = configWriteIndex(uiIndex, listState.servoCount)

  local pageMsp = {
    FIELD_META = BUS_FIELD_META,
    buildReadMessage = function(onData, onError)
      return servoConfig.buildReadMessage(rwIndex, onData, onError)
    end,
    buildWriteMessage = function(data, onWritten, onError)
      return servoConfig.buildWriteMessage(writeIndex, data, onWritten, onError)
    end,
  }

  local function disableOverride()
    if listState.inOverride then
      listState.keeper:stop()
      publishOverrideAll(servoOverride.OVERRIDE_OFF)
      listState.inOverride = false
    else
      keeper:stop()
      publishOverride(rwIndex, servoOverride.OVERRIDE_OFF)
    end
    inOverride = false
  end

  local runtime
  runtime = pageRuntime.new({
    -- Edits are saved with the page's Save; liveWrite would skip Back's unsaved-changes question.
    liveWrite = false,
    pageTitle = PAGE_TITLE .. " / " .. row.title,
    logTag = "servos_bus_editor",
    mspModule = pageMsp,
    opts = {
      onBack = function()
        if inOverride and not inheritedOverride then disableOverride() end
        openList(opts, listState)
      end,
      setEventHandler = opts.setEventHandler,
      setWakeupHandler = opts.setWakeupHandler,
      setPaintHandler = opts.setPaintHandler,
      setCleanupHandler = listCleanupKeeper(opts, listState),
    },
    profileField = "none",
    onLoaded = function()
      unpackFlags(runtime.data)
      lastCenter = runtime.data.mid
      if inOverride then
        for key, field in pairs(runtime.fields) do
          if key ~= "mid" then field:enable(false) end
        end
      end
      if form.invalidate then form.invalidate() end
    end,
    beforeSave = function(rt)
      rt.data.flags = flagsFor(rt.data.reverse, rt.data.geometry)
    end,
    toolIcon = "app/gfx/nav/override.png",
    onTool = function(focusFn)
      form.openDialog({
        title = inOverride and "@i18n(app.modules.servos.disable_servo_override)@"
          or "@i18n(app.modules.servos.enable_servo_override)@",
        message = inOverride and "@i18n(app.modules.servos.disable_servo_override_msg)@"
          or "@i18n(app.modules.servos.enable_servo_override_msg)@",
        buttons = {
          {label = BTN_OK, action = function()
            if inOverride then
              disableOverride()
              inheritedOverride = false
              for key, field in pairs(runtime.fields) do
                if key ~= "mid" then field:enable(runtime.loaded) end
              end
            else
              -- The live write below waits for the read; so must the override.
              -- focusFn() runs on this path too: the form loses its focus when a
              -- dialog closes (app/page_runtime.lua's own note on closeDialog),
              -- so every outcome of this dialog has to hand focus back.
              if not runtime.loaded then
                if focusFn then focusFn() end
                return true
              end
              keeper:start()
              inOverride = true
              inheritedOverride = false
              lastCenter = runtime.data.mid
              lastChangeAt = os.clock()
              for key, field in pairs(runtime.fields) do
                if key ~= "mid" then field:enable(false) end
              end
            end
            if focusFn then focusFn() end
            return true
          end},
          {label = BTN_CANCEL, action = function()
            if focusFn then focusFn() end
            return true
          end},
        },
        wakeup = function() end,
        paint = function() end,
        options = TEXT_LEFT,
      })
    end,
    onWakeup = function(rt)
      if inOverride then
        local shared = listState.inOverride
        if not (shared and listState.keeper or keeper):tick() then
          -- The FC dropped the override: the page must not go on as if it held.
          inOverride = false
          inheritedOverride = false
          if shared then listState.inOverride = false end
          for key, field in pairs(rt.fields) do
            if key ~= "mid" then field:enable(rt.loaded) end
          end
        end
      end
      if not inOverride or not rt.loaded or rt.activeDialog then return end
      local now = os.clock()
      local current = rt.data.mid
      if current ~= lastCenter and (now - lastChangeAt) >= LIVE_SETTLE then
        bus.publish("msp.request", servoCenter.buildWriteMessage(rwIndex, current))
        lastCenter = current
        lastChangeAt = now
      end
    end,
    onDispose = function()
      if inOverride and not inheritedOverride then disableOverride() end
    end,
  })

  form.clear()
  runtime:buildChrome()
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.center)@", {key = "mid"})
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.minimum)@", {key = "min"})
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.maximum)@", {key = "max"})
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.scale_negative)@", {key = "rneg"})
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.scale_positive)@", {key = "rpos"})
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.speed)@", {key = "speed"})
  fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.reverse)@", {key = "reverse", choices = YES_NO})
  if uiIndex <= 7 then
    fieldLayout.buildSingle(runtime, "@i18n(app.modules.servos.geometry)@", {key = "geometry", choices = YES_NO})
  end
  runtime:loadInitial()
end

openList = function(opts, listState)
  local rows = listState.rows or {}
  local selected = listState.selected or 1

  local function leaveList()
    if listState.inOverride then
      listState.keeper:stop()
      publishOverrideAll(servoOverride.OVERRIDE_OFF)
      listState.inOverride = false
      bus.publish("msp.request", eeprom.buildWriteMessage())
    end
    releaseListModules()
    if opts.onBack then opts.onBack() end
  end

  form.clear()
  local headerHandle = header.build(PAGE_TITLE, {
    onBack = leaveList,
    toolIcon = "app/gfx/nav/override.png",
    onTool = function(focusFn)
      form.openDialog({
        title = listState.inOverride and "@i18n(app.modules.servos.disable_servo_override)@"
          or "@i18n(app.modules.servos.enable_servo_override)@",
        message = listState.inOverride and "@i18n(app.modules.servos.disable_servo_override_msg)@"
          or "@i18n(app.modules.servos.enable_servo_override_msg)@",
        buttons = {
          {label = BTN_OK, action = function()
            if listState.inOverride then
              listState.keeper:stop()
              publishOverrideAll(servoOverride.OVERRIDE_OFF)
              listState.inOverride = false
              bus.publish("msp.request", eeprom.buildWriteMessage())
            else
              listState.keeper:start()
              listState.inOverride = true
            end
            if focusFn then focusFn() end
            return true
          end},
          {label = BTN_CANCEL, action = function()
            if focusFn then focusFn() end
            return true
          end},
        },
        wakeup = function() end,
        paint = function() end,
        options = TEXT_LEFT,
      })
    end,
  })

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        leaveList()
        return true
      end
      return false
    end)
  end
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      if listState.inOverride and not listState.keeper:tick() then listState.inOverride = false end
    end)
  end
  if opts.setPaintHandler then opts.setPaintHandler(nil) end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      if listState.inOverride then
        listState.keeper:stop()
        publishOverrideAll(servoOverride.OVERRIDE_OFF)
        listState.inOverride = false
      end
    end)
  end

  local windowWidth, windowHeight = lcd.getWindowSize()
  local numPerRow, tileW, tileH, tilePadding, tileFont = tileGrid.metrics(windowWidth, windowHeight)
  local x, y = 0, form.height() + tilePadding
  local col = 0
  local buttons = {}

  for i, row in ipairs(rows) do
    local label = tileGrid.fitLabel(row.title, tileW, tileFont)
    buttons[i] = form.addButton(nil, {x = x, y = y, w = tileW, h = tileH}, {
      text = label,
      icon = lcd.loadMask("app/gfx/" .. row.icon),
      options = tileFont,
      press = function()
        listState.selected = i
        openEditor(opts, listState, row)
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

  if buttons[selected] then
    buttons[selected]:focus()
  else
    headerHandle.focusMenu()
  end
end

local function open(opts)
  local disposed = false
  local pendingStatus = nil
  local pendingMixer = nil
  local pendingError = nil
  local dialog = nil
  local listState = {inOverride = false, keeper = overrideKeeper.new(holdAll)}

  local function closeDialog(force)
    if not dialog then return end
    local d = dialog
    dialog = nil
    pcall(function() d:value(100) end)
    pcall(function() d:close(force == true) end)
  end

  local function goBack()
    disposed = true
    closeDialog(true)
    releaseListModules()
    if opts.onBack then opts.onBack() end
  end

  form.clear()
  header.build(PAGE_TITLE, {onBack = goBack})
  form.addLine(MSG_LOADING_TITLE)
  dialog = progressDialog.open({
    title = MSG_LOADING_TITLE,
    message = MSG_LOADING_BODY,
  })

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end
  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      closeDialog(true)
    end)
  end
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      if disposed then return end
      if pendingError then
        pendingError = nil
        closeDialog()
        form.clear()
        header.build(PAGE_TITLE, {onBack = goBack})
        form.addLine(MSG_LOAD_ERROR .. " STATUS/MIXER_CONFIG")
        return
      end
      if pendingStatus and pendingMixer then
        listState.servoCount = pendingStatus.servo_count
        listState.rows = buildRows(pendingMixer)
        closeDialog()
        opts.setWakeupHandler(nil)
        openList(opts, listState)
      end
    end)
  end

  bus.publish("msp.request", status.buildReadMessage(function(data)
    if disposed then return end
    pendingStatus = data
  end, function()
    if disposed then return end
    pendingError = true
  end))
  bus.publish("msp.request", mixerConfig.buildReadMessage(function(data)
    if disposed then return end
    pendingMixer = data
  end, function()
    if disposed then return end
    pendingError = true
  end))
end

return {open = open}
