-- Mixer -> Trims page.
--
-- Edits MIXER_CONFIG swash trims and the tail trim/idle field. Tool
-- toggles mixer override; while enabled, settled edits are live-written
-- without EEPROM so the pilot can trim servos interactively. Save still
-- commits through the normal page_runtime EEPROM path.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local pageRuntime = requireModule("app/page_runtime.lua")
local header = requireModule("app/header.lua")
local closeKey = requireModule("app/close_key.lua")
local mixerConfig = requireModule("lib/msp_mixer_config.lua")
local mixerOverride = requireModule("lib/msp_mixer_override.lua")
local overrideKeeper = requireModule("lib/override_keeper.lua")
local pageModules = requireModule("app/page_modules.lua")

local PAGE_TITLE = "@i18n(app.modules.mixer.trims)@"
local MSG_LOADING = "@i18n(app.msg_loading)@"
local MSG_LOAD_ERROR = "@i18n(app.modules.ports.load_error_prefix)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local LIVE_SETTLE = 0.85

-- Loaded by this file at load time. The editor releases them through its page
-- runtime; the chooser in open() releases them itself when it is left before an
-- editor opened (Back while MIXER_CONFIG loads, or after the load error).
local MODULE_KEYS = {
  "rfsuite.lib.msp_mixer_config",
  "rfsuite.lib.msp_mixer_override",
  "rfsuite.lib.override_keeper",
}

local function isMotorizedMode(mode)
  return (tonumber(mode) or -1) >= 1
end

local function digest(formData)
  return table.concat({
    tostring(formData.swash_trim_0 or ""),
    tostring(formData.swash_trim_1 or ""),
    tostring(formData.swash_trim_2 or ""),
    tostring(formData.tail_center_trim or ""),
    tostring(formData.tail_motor_idle or ""),
  }, "|")
end

local function queueOverride(value, timeoutMs, onWritten, onError, validUntil)
  for i = 1, 4 do
    local last = i == 4
    bus.publish("msp.request", mixerOverride.buildWriteMessage(i, value,
      last and onWritten or nil, last and onError or nil, timeoutMs, validUntil))
  end
end

local function holdOverride(timeoutMs, onWritten, onError, validUntil)
  queueOverride(0, timeoutMs, onWritten, onError, validUntil)
end

local function openEditor(opts, initialMode)
  local formData = {}
  local inOverride = false
  local keeper = overrideKeeper.new(holdOverride)
  local lastLiveDigest = nil
  local lastChangeAt = 0
  local motorized = isMotorizedMode(initialMode)

  local runtime
  runtime = pageRuntime.new({
    -- Writes every change to the flight controller as it is made: nothing to save on Back (#2504).
    liveWrite = true,
    pageTitle = PAGE_TITLE,
    logTag = "mixer_trims",
    mspModule = mixerConfig,
    opts = opts,
    profileField = "none",
    unloadPackageKeys = MODULE_KEYS,
    onLoaded = function()
      local data = runtime.data or {}
      formData.swash_trim_0 = data.swash_trim_0 or 0
      formData.swash_trim_1 = data.swash_trim_1 or 0
      formData.swash_trim_2 = data.swash_trim_2 or 0
      formData.tail_rotor_mode = data.tail_rotor_mode or 0
      formData.tail_center_trim = data.tail_center_trim or 0
      formData.tail_motor_idle = data.tail_motor_idle or 0
      lastLiveDigest = digest(formData)
      if form.invalidate then form.invalidate() end
    end,
    beforeSave = function(rt)
      local data = rt.data
      if not data then return end
      data.swash_trim_0 = formData.swash_trim_0 or 0
      data.swash_trim_1 = formData.swash_trim_1 or 0
      data.swash_trim_2 = formData.swash_trim_2 or 0
      if isMotorizedMode(formData.tail_rotor_mode) then
        data.tail_motor_idle = formData.tail_motor_idle or 0
      else
        data.tail_center_trim = formData.tail_center_trim or 0
      end
    end,
    toolIcon = "app/gfx/nav/override.png",
    onTool = function(focusFn)
      local wantDisable = inOverride == true
      form.openDialog({
        title = inOverride and "@i18n(app.modules.trim.disable_mixer_override)@"
          or "@i18n(app.modules.trim.enable_mixer_override)@",
        message = inOverride and "@i18n(app.modules.trim.disable_mixer_message)@"
          or "@i18n(app.modules.trim.enable_mixer_message)@",
        buttons = {
          {label = BTN_OK, action = function()
            -- Acts only while the override is still in the state the question asked for (#2934).
            if wantDisable == (inOverride == true) then
              if wantDisable then
                keeper:stop()
                queueOverride(mixerOverride.OVERRIDE_OFF)
                inOverride = false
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
                lastLiveDigest = digest(formData)
                lastChangeAt = os.clock()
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
      if inOverride and not keeper:tick() then inOverride = false end
      if not inOverride or not rt.loaded or rt.activeDialog then return end
      local now = os.clock()
      local current = digest(formData)
      if current ~= lastLiveDigest and (now - lastChangeAt) >= LIVE_SETTLE then
        rt.beforeSave(rt)
        bus.publish("msp.request", mixerConfig.buildWriteMessage(rt.data))
        lastLiveDigest = current
        lastChangeAt = now
      end
    end,
    onDispose = function()
      if inOverride then
        keeper:stop()
        queueOverride(mixerOverride.OVERRIDE_OFF)
        inOverride = false
      end
    end,
  })

  -- Captured instead of closing over `runtime` directly in the field
  -- setter below -- matching app/pages/pids.lua's own dataRef convention
  -- (see its comment): Ethos retains some form callback closures past
  -- this page's own lifetime, and controlRef.runtime gets nilled on
  -- dispose (app/page_runtime.lua's own PageRuntime:dispose()), so
  -- whatever gets retained here stays small instead of pinning the whole
  -- disposed PageRuntime.
  local controlRef = runtime.controlRef
  local function markDirty()
    local rt = controlRef.runtime
    if rt then rt:markDirty() end
  end

  local function addNumber(label, key, min, max, suffix, decimals)
    local line = form.addLine(label)
    local field = form.addNumberField(line, nil, min, max,
      function() return formData[key] or 0 end,
      function(value)
        markDirty()
        formData[key] = value
        lastChangeAt = os.clock()
      end)
    if suffix then field:suffix(suffix) end
    if decimals then field:decimals(decimals) end
    field:default(0)
    if field.enableInstantChange then field:enableInstantChange(true) end
    runtime:registerField(key, field)
  end

  form.clear()
  runtime:buildChrome()
  addNumber("@i18n(app.modules.trim.roll_trim)@", "swash_trim_0", -1000, 1000, "%", 1)
  addNumber("@i18n(app.modules.trim.pitch_trim)@", "swash_trim_1", -1000, 1000, "%", 1)
  addNumber("@i18n(app.modules.trim.collective_trim)@", "swash_trim_2", -1000, 1000, "%", 1)
  if motorized then
    addNumber("@i18n(app.modules.trim.tail_motor_idle)@", "tail_motor_idle", 0, 250, "%", 1)
  else
    addNumber("@i18n(app.modules.trim.yaw_trim)@", "tail_center_trim", -500, 500, "%", 1)
  end
  runtime:loadInitial()
end

local function open(opts)
  local disposed = false
  local pendingMode = nil
  local pendingError = nil

  form.clear()
  local function goBack()
    disposed = true
    pageModules.release(MODULE_KEYS)
    if opts.onBack then opts.onBack() end
  end
  header.build(PAGE_TITLE, {onBack = goBack})
  form.addLine(MSG_LOADING)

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
      pageModules.release(MODULE_KEYS)
    end)
  end
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      if disposed then return end
      if pendingMode ~= nil then
        local mode = pendingMode
        pendingMode = nil
        openEditor(opts, mode)
        return
      end
      if pendingError then
        pendingError = nil
        form.clear()
        header.build(PAGE_TITLE, {onBack = goBack})
        form.addLine(MSG_LOAD_ERROR .. " MIXER_CONFIG")
      end
    end)
  end

  bus.publish("msp.request", mixerConfig.buildReadMessage(function(data)
    if disposed then return end
    pendingMode = data and data.tail_rotor_mode or 0
  end, function()
    if disposed then return end
    pendingError = true
  end))
end

return {open = open}
