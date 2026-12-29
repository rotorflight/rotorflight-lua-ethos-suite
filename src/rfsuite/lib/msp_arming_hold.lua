-- The pages' half of lib/msp_arming_disabled.lua (#2949): a save on Controls > Modes and the
-- Setup Wizard take the arming block through hold() and give it back through release().
-- Everything else (the state, setLink, the attribution and the retry of an owed release) is in
-- lib/msp_arming_disabled.lua, which the background task keeps loaded. The state is kept there,
-- so this module holds nothing of its own and may be unloaded with the page that loaded it.
--
-- The functions of lib/msp_arming_disabled.lua are reached through this module as well
-- (buildWriteMessage, setLink, retryOwed), so a page needs this one module only.

if package.loaded["rfsuite.lib.msp_arming_hold"] then
  return package.loaded["rfsuite.lib.msp_arming_hold"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local core = requireModule("lib/msp_arming_disabled.lua")
local I = core.internal

local M = setmetatable({}, {__index = core})

-- True when the last answered block write set the bit (no link is taken into account).
function M.blockAcknowledged()
  return I.acknowledged()
end

local function removeHold(token)
  local p = I.pending[token.link]
  if p == nil then return end
  for i, t in ipairs(p.holds) do
    if t == token then
      table.remove(p.holds, i)
      return
    end
  end
end

-- True while the session has identified the controller on the current link. A save needs it:
-- without it a block would go to whichever board answers, not to the one the page loaded.
function M.identified()
  local _, _, board = I.current()
  return board ~= nil
end

-- Takes the block on the current link for one save or for the Setup Wizard. Returns the
-- write and a hold token; the holder hands the token back to M.release when it is over.
function M.hold(onWritten, onError)
  local protocol, moduleNumber, board = I.current()
  local key = I.linkKey(protocol, moduleNumber, board)
  local link = I.linkOf(protocol, moduleNumber)
  local token = {key = key, link = link}
  I.holders[key] = (I.holders[key] or 0) + 1
  if board == nil and protocol ~= nil then
    table.insert(I.markPending(link).holds, token)
  end
  return core.buildWriteMessage(true, onWritten, onError), token
end

-- Ends one hold (a save's or the wizard's). The bit is released when the last holder is
-- done. On any other link the release is owed until that link is the session's link again.
function M.release(publish, token)
  if token.released then return end
  token.released = true
  removeHold(token)
  local key = token.key
  local n = (I.holders[key] or 0) - 1
  if n > 0 then
    I.holders[key] = n
    return
  end
  I.holders[key] = nil
  if I.onLink(key) then
    I.sendRelease(publish, key)
  else
    I.owed[key] = I.nextSeq()
  end
end

-- Sends the block again for a hold the caller still has: the Setup Wizard, after a reconnect.
-- While the controller on the link is the one the hold was taken on, the same hold stands. Once
-- it is another controller (or none identified yet), the old hold is given back, its release
-- stays owed on its own controller, and a new hold is taken on the current one. Without that,
-- the release of the hold would go to the controller it was taken on and never to this one.
function M.reblock(token, onWritten, onError)
  if token == nil or token.key == I.linkKey(I.current()) then
    return core.buildWriteMessage(true, onWritten, onError), token
  end
  M.release(function() end, token)
  return M.hold(onWritten, onError)
end

package.loaded["rfsuite.lib.msp_arming_hold"] = M
return M
