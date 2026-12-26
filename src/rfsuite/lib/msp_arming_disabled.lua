-- MSP_SET_ARMING_DISABLED (cmd 99, write-only): blocks arming while a setup
-- tool holds the flight controller, as the Configurator does on every tab
-- (mspHelper.setArmingEnabled(false)).
--
-- rotorflight-firmware src/main/msp/msp.c (MSP_SET_ARMING_DISABLED): one U8,
-- non-zero to block. Each MSP link has its own bit (mspArmingDisableByDescriptor),
-- and a release clears only the bit of the link it arrives on. Arming is allowed
-- again once every link that blocked it has released it, so the Setup Wizard must
-- always send the release when it closes.
--
-- A release is therefore sent only on the link that took the block. A release
-- sent on another link would clear that link's bit, not ours. A release the link
-- refuses, or one due while the owner link is not up, stays owed. The owed
-- release is kept here, not in the page that sent it, and the session task
-- resends it through M.retryOwed, so it still goes out after the page closes (#2949).

if package.loaded["rfsuite.lib.msp_arming_disabled"] then
  return package.loaded["rfsuite.lib.msp_arming_disabled"]
end

local WRITE_COMMAND = 99
local RETRY_SECONDS = 1.0

local M = {WRITE_COMMAND = WRITE_COMMAND, RETRY_SECONDS = RETRY_SECONDS}

-- The link the session is on now (protocol and RF module bay), and the link the newest
-- block was taken on. Set by the session task through M.setLink.
local curProtocol, curModule = nil, nil
local ownProtocol, ownModule = nil, nil
-- A release is due and not yet accepted. sentAt is when the last release was sent.
local owed = false
local sentAt = 0
-- epoch counts the blocks sent. A block supersedes an owed release, and a release
-- refused after a newer block was sent must not reopen arming under that block.
local epoch = 0

-- Called by the session task on every wakeup: two assignments, no allocation.
function M.setLink(protocol, moduleNumber)
  curProtocol, curModule = protocol, moduleNumber
end

local function onOwnLink()
  return curProtocol ~= nil and curProtocol == ownProtocol and curModule == ownModule
end

-- disabled: true blocks arming, false releases the block. A block records the link
-- it is sent on, and supersedes any owed release.
function M.buildWriteMessage(disabled, onWritten, onError)
  if disabled then
    epoch = epoch + 1
    owed = false
    ownProtocol, ownModule = curProtocol, curModule
  end
  return {
    command = WRITE_COMMAND,
    payload = {disabled and 1 or 0},
    isWrite = true,
    processReply = function()
      if onWritten then onWritten() end
    end,
    errorHandler = onError,
    simulatorResponse = {},
  }
end

-- Releases the block through publish(message). Off the owner link nothing is sent: the
-- release stays owed until the owner link is up again.
function M.release(publish)
  if not onOwnLink() then
    owed = true
    return
  end
  local myEpoch = epoch
  owed = false
  sentAt = os.clock()
  publish(M.buildWriteMessage(false, nil, function()
    if myEpoch == epoch then owed = true end
  end))
end

-- Resends an owed release, once RETRY_SECONDS at most, and only on the owner link. The
-- session task calls it on every wakeup, so with nothing owed it costs one flag test.
function M.retryOwed(publish)
  if not owed or not onOwnLink() or os.clock() - sentAt < RETRY_SECONDS then return end
  M.release(publish)
end

package.loaded["rfsuite.lib.msp_arming_disabled"] = M
return M
