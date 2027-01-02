-- Controls -> Blackbox -> Status page.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local i18nFormat = requireModule("lib/i18n_format.lua")
local pageModules = requireModule("app/page_modules.lua")
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local progressDialog = requireModule("app/progress_dialog.lua")
local dataflashSummary = requireModule("lib/msp_dataflash_summary.lua")
-- The sdcard summary is page-owned; free it on close unless another cached page
-- already loaded it first.
local sdcardSummaryPreloaded = package.loaded["rfsuite.lib.msp_sdcard_summary"] ~= nil
local sdcardSummary = requireModule("lib/msp_sdcard_summary.lua")
local dataflashErase = requireModule("lib/msp_dataflash_erase.lua")

local UNLOAD_PACKAGE_KEYS = {}
if not sdcardSummaryPreloaded then
  UNLOAD_PACKAGE_KEYS[1] = "rfsuite.lib.msp_sdcard_summary"
end
local function unloadPageModules()
  pageModules.release(UNLOAD_PACKAGE_KEYS)
end

local PAGE_TITLE = "@i18n(app.modules.blackbox.name)@ / @i18n(app.modules.blackbox.menu_status)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"
local SDCARD_NOT_PRESENT = 0
local SDCARD_FATAL = 1
local SDCARD_CARD_INIT = 2
local SDCARD_FS_INIT = 3
local SDCARD_READY = 4

local function hasBit(mask, bit)
  return math.floor((tonumber(mask or 0) or 0) / (2 ^ bit)) % 2 >= 1
end

local function formatSize(bytes)
  bytes = tonumber(bytes or 0) or 0
  if bytes <= 0 then return "0 B" end
  if bytes < 1024 then return string.format("%d B", bytes) end
  local kb = bytes / 1024
  if kb < 1024 then return string.format("%.1f kB", kb) end
  local mb = kb / 1024
  if mb < 1024 then return string.format("%.1f MB", mb) end
  return string.format("%.2f GB", mb / 1024)
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle = nil
  local dataflashField = nil
  local sdcardField = nil
  local dialog = nil
  local pending = 0
  local lastPoll = 0
  -- #2495: each read gets a sequence number. The erase is finished only by a read
  -- requested after the erase command completed (eraseDoneSeq), and a read asked
  -- for while another is in flight is queued, not dropped (pollQueued).
  local pollSeq = 0
  local eraseDoneSeq = nil
  -- Only a read requested from this sequence on may update the flash state (see erase).
  local stateSeq = 0
  local pollQueued = false
  local eraseInProgress = false
  local dataflash = {ready = false, supported = false, total = 0, used = 0}
  local sdcard = {supported = false, state = 0, filesystemLastError = 0, freeSizeKB = 0, totalSizeKB = 0}

  local function dataflashText()
    if not dataflash.supported then return "@i18n(app.modules.blackbox.not_supported)@" end
    if eraseInProgress or not dataflash.ready then return "@i18n(app.modules.blackbox.erasing_busy)@" end
    return i18nFormat.format("@i18n(app.modules.blackbox.used_fmt)@", formatSize(dataflash.used), formatSize(dataflash.total))
  end

  local function sdcardText()
    if not sdcard.supported then return "@i18n(app.modules.blackbox.not_supported)@" end
    if sdcard.state == SDCARD_NOT_PRESENT then return "@i18n(app.modules.blackbox.no_card)@" end
    if sdcard.state == SDCARD_FATAL then
      return string.format("@i18n(app.modules.blackbox.error_code_fmt)@", sdcard.filesystemLastError or 0)
    end
    if sdcard.state == SDCARD_CARD_INIT then return "@i18n(app.modules.blackbox.initializing_card)@" end
    if sdcard.state == SDCARD_FS_INIT then return "@i18n(app.modules.blackbox.initializing_filesystem)@" end
    if sdcard.state == SDCARD_READY then
      local totalKB = sdcard.totalSizeKB or 0
      local usedKB = math.max(totalKB - (sdcard.freeSizeKB or 0), 0)
      return i18nFormat.format("@i18n(app.modules.blackbox.used_fmt)@", formatSize(usedKB * 1024), formatSize(totalKB * 1024))
    end
    return string.format("@i18n(app.modules.blackbox.unknown_state_fmt)@", sdcard.state or 0)
  end

  local function updateFields()
    if disposed then return end
    if dataflashField and dataflashField.value then dataflashField:value(dataflashText()) end
    if sdcardField and sdcardField.value then sdcardField:value(sdcardText()) end
    if headerHandle then headerHandle.setReloadEnabled(pending == 0) end
    if headerHandle and headerHandle.setToolEnabled then
      headerHandle.setToolEnabled(dataflash.supported and dataflash.ready and not eraseInProgress)
    end
  end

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

  local function showProgress(message)
    dialog = progressDialog.open({
      title = "@i18n(app.modules.blackbox.name)@",
      message = message,
    })
  end

  local poll

  local function finishRead(seq)
    if disposed then return end
    pending = pending - 1
    if pending < 0 then pending = 0 end
    -- The wait ends on a read taken after the erase that answered: the flash is ready,
    -- or the board reports no dataflash. A failed read answers nothing, so the wait goes
    -- on until a later read does (#2495 follow-up).
    local answered = eraseInProgress and eraseDoneSeq and seq and seq >= eraseDoneSeq and pending == 0
    local finished = answered and (dataflash.ready or not dataflash.supported)
    if finished then
      eraseInProgress = false
      eraseDoneSeq = nil
    end
    updateFields()
    if finished then closeDialog(headerHandle and headerHandle.focusTool) end
    if pending == 0 and pollQueued then poll() end
  end

  poll = function()
    if disposed then return end
    if pending > 0 then
      pollQueued = true
      return
    end
    pollQueued = false
    pollSeq = pollSeq + 1
    local seq = pollSeq
    pending = 2
    updateFields()
    bus.publish("msp.request", dataflashSummary.buildReadMessage(function(data)
      if disposed then return end
      -- A read requested before the last erase completed or failed describes the old flash state.
      if seq >= stateSeq then
        dataflash.ready = hasBit(data.flags, 0)
        dataflash.supported = hasBit(data.flags, 1)
        dataflash.total = data.total or 0
        dataflash.used = data.used or 0
      end
      finishRead(seq)
    end, function() finishRead(seq) end))
    bus.publish("msp.request", sdcardSummary.buildReadMessage(function(data)
      if disposed then return end
      sdcard.supported = hasBit(data.flags, 0)
      sdcard.state = data.state or 0
      sdcard.filesystemLastError = data.filesystemLastError or 0
      sdcard.freeSizeKB = data.freeSizeKB or 0
      sdcard.totalSizeKB = data.totalSizeKB or 0
      finishRead(seq)
    end, function() finishRead(seq) end))
  end

  local function goBack()
    disposed = true
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    closeDialog()
    unloadPageModules()
    if opts.onBack then opts.onBack() end
  end

  local function erase(focusFn)
    if disposed or eraseInProgress then return end
    eraseInProgress = true
    showProgress("@i18n(app.modules.blackbox.erasing_dataflash)@")
    bus.publish("msp.request", dataflashErase.buildWriteMessage(function()
      if disposed then return end
      -- Only a read requested from here on can end the wait (#2495).
      -- The flash is not known to be ready again until a read taken after the erase says so,
      -- and reads still in flight from before the erase must not say otherwise.
      dataflash.ready = false
      stateSeq = pollSeq + 1
      eraseDoneSeq = pollSeq + 1
      poll()
    end, function()
      if disposed then return end
      eraseInProgress = false
      eraseDoneSeq = nil
      -- The erase may or may not have run: the flash is not known to be ready until a read says so.
      dataflash.ready = false
      stateSeq = pollSeq + 1
      closeDialog(focusFn)
      poll()
    end))
    updateFields()
  end

  local function confirmErase(focusFn)
    if disposed or eraseInProgress or not dataflash.supported then return end
    form.openDialog({
      title = "@i18n(app.modules.blackbox.name)@",
      message = "@i18n(app.modules.blackbox.erase_prompt)@",
      buttons = {
        {label = BTN_OK, action = function() erase(focusFn); return true end},
        {label = BTN_CANCEL, action = function() return true end},
      },
      wakeup = function() end,
      paint = function() end,
    })
  end

  form.clear()
  headerHandle = header.build(PAGE_TITLE, {
    onBack = goBack,
    onReload = function()
      poll()
      if headerHandle then headerHandle.focusReload() end
    end,
    toolIcon = "app/gfx/nav/erase.png",
    onTool = function() confirmErase(headerHandle and headerHandle.focusTool) end,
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
      closeDialog()
      unloadPageModules()
    end)
  end
  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      local now = os.clock()
      if pending == 0 and now - lastPoll >= 2 then
        lastPoll = now
        poll()
      end
    end)
  end

  local line = form.addLine("@i18n(app.modules.blackbox.dataflash)@")
  dataflashField = form.addStaticText(line, nil, "-")
  line = form.addLine("@i18n(app.modules.blackbox.sdcard)@")
  sdcardField = form.addStaticText(line, nil, "-")
  updateFields()
  poll()
end

return {open = open}
