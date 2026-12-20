-- The board a page's data belongs to (#2869).
--
-- A page left open over a lost link must not save the values it read from one
-- flight controller to another one that answers later. Such a page keeps the MCU
-- id of the board it read from and saves only while that same board answers.
-- app/page_runtime.lua does this for the pages built on it; the pages that keep
-- their own save state (ports, modes, failsafe, beepers, blackbox, adjustments)
-- use these two helpers.

if package.loaded["rfsuite.lib.board_id"] then
  return package.loaded["rfsuite.lib.board_id"]
end

local board_id = {}

-- The MCU id of the board answering now, from a "session.update" snapshot, or nil.
-- Only an id this connection's handshake has read counts: the snapshot's mcuId can
-- still be the one from before a reconnect (tasks/session.lua).
function board_id.confirmed(update)
  if type(update) ~= "table" then return nil end
  local handshake = update.handshake
  if type(handshake) == "table" and handshake.mcuId == true then
    return update.mcuId
  end
  return nil
end

-- True when data read from board `loaded` may be saved to board `current`: both
-- are known and the same. Data read before any board was identified (nil) waits
-- for a Reload, and no board answering (nil) waits for one.
function board_id.same(loaded, current)
  return loaded ~= nil and loaded == current
end

package.loaded["rfsuite.lib.board_id"] = board_id
return board_id
