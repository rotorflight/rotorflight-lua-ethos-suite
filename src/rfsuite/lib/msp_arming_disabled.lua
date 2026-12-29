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
--  * A block or hold taken before the flight controller has told its MCU id (the Setup
--    Wizard, right after a reconnect) is kept under the link alone. The first id read on
--    that link is the controller it went to: the block clears the debt owed on that
--    controller, and the holds move to its key (attribute). A release of a hold taken
--    while no id was known is owed like any other.
--  * The Setup Wizard holds the bit the same way a save does (hold/release), so a save
--    that ends while the wizard is open does not release the wizard's block.
-- The session task calls M.setLink on every wakeup. The background task also calls it
-- before it clears the queue on a transport change, so the callbacks that run in that
-- clear see the new link and never queue a release for it (#2949).
--
-- This file is the half the background task needs: the state, setLink, the attribution
-- and the retry. hold(), release(), reblock() and identified() are in
-- lib/msp_arming_hold.lua, which the pages load (Modes, Setup Wizard).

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
-- Per link key: when the release for it was last handed to the queue, while no answer or error has
-- come back. The queue does not deduplicate, and an unanswered request holds its place for about
-- six reply windows, so a release is handed over again only after that (CodeRabbit, #2967).
local RELEASE_IN_FLIGHT_SECONDS = 6.0
local inFlightAt = {}
-- Per link (protocol and RF module bay, no MCU id), while no board id has been read on it:
--   pending[link].blocked is true when a block went out; pending[link].holds lists the
--   holds taken then. attribute() moves both to the key of the id read next.
local pending = {}
-- Order of the events the attribution needs: every block and every owed release takes the next
-- number. owed[key] is that number for a debt (a truthy value), so a debt owed after the block a
-- pending attribution is about is not superseded by it.
local seq = 0
local function nextSeq()
  seq = seq + 1
  return seq
end

-- Whether the last block or release the link answered was a block. The Ethos simulator answers
-- a read-back of the flags from this (app/pages/modes.lua).
local blockAcknowledged = false

local function linkKey(protocol, moduleNumber, mcuId)
  return tostring(protocol) .. "/" .. tostring(moduleNumber) .. "/" .. tostring(mcuId)
end

local function linkOf(protocol, moduleNumber)
  return tostring(protocol) .. "/" .. tostring(moduleNumber)
end

local function markPending(link)
  local p = pending[link]
  if p == nil then
    p = {blocked = false, holds = {}}
    pending[link] = p
  end
  return p
end

-- The first MCU id read on a link is the controller that took a block sent while no id was
-- known. That block supersedes the release owed on the controller, and the holds and debts
-- kept under the nil id move to its key.
local function attribute(link, id)
  local p = pending[link]
  if p == nil then return end
  pending[link] = nil
  local from, to = link .. "/nil", link .. "/" .. tostring(id)
  if p.blocked then
    -- Only a debt from before that block is superseded by it: one owed after it stands.
    if (owed[to] or 0) < p.blockSeq then owed[to] = nil end
    epochs[to] = (epochs[to] or 0) + 1
  end
  if owed[from] then
    owed[to] = owed[from]
    owed[from] = nil
  end
  if holders[from] then
    holders[to] = (holders[to] or 0) + holders[from]
    holders[from] = nil
  end
  for _, token in ipairs(p.holds) do token.key = to end
end

-- Called by the session task on every wakeup: three assignments, no allocation while no
-- block is waiting for an id. mcuId is nil while the board is not identified on this
-- connection, and then no release is sent.
function M.setLink(protocol, moduleNumber, mcuId)
  curProtocol, curModule, curBoard = protocol, moduleNumber, mcuId
  if mcuId ~= nil and next(pending) ~= nil then attribute(linkOf(protocol, moduleNumber), mcuId) end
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
    if curBoard == nil and curProtocol ~= nil then
      local p = markPending(linkOf(curProtocol, curModule))
      p.blocked, p.blockSeq = true, nextSeq()
    end
  end
  return {
    command = WRITE_COMMAND,
    payload = {disabled and 1 or 0},
    isWrite = true,
    processReply = function()
      blockAcknowledged = disabled == true
      if onWritten then onWritten() end
    end,
    errorHandler = onError,
    simulatorResponse = {},
  }
end

-- Sends a release for key through publish(message). Only called on the link of key.
local function sendRelease(publish, key)
  local myEpoch = epochs[key] or 0
  sentAt = os.clock()
  owed[key] = nextSeq()
  inFlightAt[key] = sentAt
  -- The debt stays until the release is answered. Cleared before the send, a late answer to an
  -- earlier request could confirm this release, which then never took effect, and nothing would
  -- send it again (CodeRabbit, #2967). A block sent on this link since then holds the bit now, so
  -- neither answer touches the debt of that block.
  publish(M.buildWriteMessage(false, function()
    inFlightAt[key] = nil
    if (epochs[key] or 0) == myEpoch then owed[key] = nil end
  end, function()
    inFlightAt[key] = nil
    if (epochs[key] or 0) == myEpoch then owed[key] = nextSeq() end
  end))
end

-- Resends the release owed on the session's link, at most once RETRY_SECONDS apart. The
-- session task calls it on every wakeup. With nothing owed it costs one table test.
function M.retryOwed(publish)
  if next(owed) == nil or os.clock() - sentAt < RETRY_SECONDS then return end
  if curProtocol == nil or curBoard == nil then return end
  local key = linkKey(curProtocol, curModule, curBoard)
  if not owed[key] then return end
  local since = inFlightAt[key]
  if since ~= nil and os.clock() - since < RELEASE_IN_FLIGHT_SECONDS then return end
  sendRelease(publish, key)
end

-- What lib/msp_arming_hold.lua needs of the state kept here. The pages' half (hold, release,
-- reblock) lives there, so the background task loads only what it calls itself: setLink, the
-- attribution and the retry (#2967, CI heap budget). The state stays here, in the module the
-- background task keeps loaded, so a page module that is unloaded loses nothing.
M.internal = {
  holders = holders, owed = owed, pending = pending,
  linkKey = linkKey, linkOf = linkOf, markPending = markPending, onLink = onLink,
  sendRelease = sendRelease, nextSeq = nextSeq,
  current = function() return curProtocol, curModule, curBoard end,
  acknowledged = function() return blockAcknowledged end,
}

package.loaded["rfsuite.lib.msp_arming_disabled"] = M
return M
