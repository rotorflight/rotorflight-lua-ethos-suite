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
-- Everything here is kept per link and per flight controller. The link key is the
-- protocol, the RF module bay and the MCU id of the board that took the block. A model
-- switch on the same link has another MCU id, so the release for the old controller is
-- not sent to the new one (#2949). A release is sent only on the link that holds
-- the bit: a release sent on another link would clear that link's bit, not ours.
-- Three things follow:
--  * hold() takes the bit for one save. Saves on the same link share the bit, so the
--    release goes out only when the last of them is over (#2949). A save whose page
--    was closed still counts until its writes are answered.
--  * A release the link refuses, or one due while its link is not the session's
--    link, stays owed on that link. The owed release is kept here, not in the page,
--    and M.retryOwed resends it on its own link, so it goes out after the page closes.
--  * A new block clears only the debt of its own link. A block on another link leaves
--    the debt of the first link in place until the session is back on that link.
-- The session task calls M.setLink on every wakeup. The background task also calls it
-- before it clears the queue on a transport change, so the callbacks that run in that
-- clear see the new link and never queue a release for it (#2949).

if package.loaded["rfsuite.lib.msp_arming_disabled"] then
  return package.loaded["rfsuite.lib.msp_arming_disabled"]
end

local WRITE_COMMAND = 99
local RETRY_SECONDS = 1.0

local M = {WRITE_COMMAND = WRITE_COMMAND, RETRY_SECONDS = RETRY_SECONDS}

-- The link the session is on now (protocol, RF module bay, and the MCU id of the board
-- answering, nil until this connection has read it). Set through M.setLink.
local curProtocol, curModule, curBoard = nil, nil, nil

-- Per link key, as linkKey() makes it:
--   holders[key] is the number of saves holding the bit (absent when none);
--   owed[key] is true while a release for that link is due and not yet accepted;
--   epochs[key] counts the blocks sent on that link. A refused release sent before the
--   newest block on its link must not reopen arming under that block.
local holders, owed, epochs = {}, {}, {}
-- When the last release was sent. Retries are at most RETRY_SECONDS apart.
local sentAt = 0

local function linkKey(protocol, moduleNumber, mcuId)
  return tostring(protocol) .. "/" .. tostring(moduleNumber) .. "/" .. tostring(mcuId)
end

-- Called by the session task on every wakeup: three assignments, no allocation. mcuId is
-- nil while the board is not identified on this connection, and then no release is sent.
function M.setLink(protocol, moduleNumber, mcuId)
  curProtocol, curModule, curBoard = protocol, moduleNumber, mcuId
end

local function onLink(key)
  return curProtocol ~= nil and curBoard ~= nil and key == linkKey(curProtocol, curModule, curBoard)
end

-- disabled: true blocks arming on the current link, false releases it (the Setup Wizard
-- sends both). A block supersedes the release owed on that link, and no other link's.
function M.buildWriteMessage(disabled, onWritten, onError)
  local key = linkKey(curProtocol, curModule, curBoard)
  if disabled then
    epochs[key] = (epochs[key] or 0) + 1
    owed[key] = nil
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

-- Takes the block on the current link for one save. Returns the write and the link key;
-- the save hands the key back to M.release when it is over.
function M.hold(onWritten, onError)
  local key = linkKey(curProtocol, curModule, curBoard)
  holders[key] = (holders[key] or 0) + 1
  return M.buildWriteMessage(true, onWritten, onError), key
end

-- Sends a release for key through publish(message). Only called on the link of key.
local function sendRelease(publish, key)
  local myEpoch = epochs[key] or 0
  owed[key] = nil
  sentAt = os.clock()
  publish(M.buildWriteMessage(false, nil, function()
    -- A block sent on this link since then holds the bit now: do not reopen arming under it.
    if (epochs[key] or 0) == myEpoch then owed[key] = true end
  end))
end

-- Ends one save's hold on key. The bit is released when the last holder is done. On any
-- other link the release is owed until that link is the session's link again.
function M.release(publish, key)
  local n = (holders[key] or 0) - 1
  if n > 0 then
    holders[key] = n
    return
  end
  holders[key] = nil
  if onLink(key) then
    sendRelease(publish, key)
  else
    owed[key] = true
  end
end

-- Resends the release owed on the session's link, at most once RETRY_SECONDS apart. The
-- session task calls it on every wakeup. With nothing owed it costs one table test.
function M.retryOwed(publish)
  if next(owed) == nil or os.clock() - sentAt < RETRY_SECONDS then return end
  if curProtocol == nil or curBoard == nil then return end
  local key = linkKey(curProtocol, curModule, curBoard)
  if owed[key] then sendRelease(publish, key) end
end

package.loaded["rfsuite.lib.msp_arming_disabled"] = M
return M
