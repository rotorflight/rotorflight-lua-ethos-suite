-- The flight whose Tune Advisor numbers are still in the flight controller, and what the Tune
-- Advisor page is told about it. One owner for both users, of whom one at a time calls note() and
-- publish(): tasks/background.lua until `taken`, and tasks/tune_history.lua (the capture, loaded only
-- behind the first flight, #2976) from then on.
local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")

-- First firmware release that carries the Tune Advisor's commands. 4.6.0 has none. That
-- release is not out yet, so 4.7.0 is the planned minimum (issue #2579); adjust it
-- once the release that ships the commands is known.
local FIRST_FIRMWARE = {4, 7, 0}

-- The Ethos simulator answers every command from the simulatorResponse
-- fixtures, the Tune Advisor's included, while its FC_VERSION fixture (lib/msp_handshake.lua)
-- reports an older firmware: there the version says nothing.
local IS_SIM = system ~= nil and system.getVersion ~= nil and system.getVersion().simulation == true

-- true when the FC firmware version (session.fcVersion, "M.m.p") is at least
-- FIRST_FIRMWARE, false when it is older, nil while the version is not known.
-- Always true in the simulator.
local function supportFor(fcVersion)
  if IS_SIM then return true end
  if type(fcVersion) ~= "string" then return nil end
  local major, minor, patch = fcVersion:match("^(%d+)%.(%d+)%.(%d+)")
  if not major then return nil end
  local parts = {tonumber(major), tonumber(minor), tonumber(patch)}
  for i = 1, 3 do
    if parts[i] ~= FIRST_FIRMWARE[i] then return parts[i] > FIRST_FIRMWARE[i] end
  end
  return true
end

local flight = {
  supportFor = supportFor,
  taken = false,   -- the capture has taken over
  pending = false, -- a flight has ended and is not captured yet
  mcuId = nil,     -- the FC of the aircraft that flew it: where it is read
  at = 0,          -- os.clock() of its disarm
  support = nil,   -- supportFor() of the connected FC's firmware
}
local lastArmed = nil             -- last known arm state; a link loss (nil) keeps it
local linkMcuId, linkReady = nil, false -- the connected aircraft; ready: this link has asked for it
local fcVersion = nil
local published = nil             -- last "tune_history.state"

-- Takes a session snapshot. True when it ends a flight: a disarm, also one that is seen only on the
-- reconnect after a link loss.
function flight.note(snapshot)
  local armed, ended = snapshot.isArmed, false
  if armed == true then
    flight.pending = false        -- the next disarm captures this flight too
  elseif armed == false and lastArmed == true then
    ended = true
    flight.pending = true
    flight.mcuId = snapshot.mcuId or linkMcuId
    flight.at = os.clock()
  end
  if armed ~= nil then lastArmed = armed end
  linkMcuId = snapshot.mcuId
  linkReady = snapshot.handshake ~= nil and snapshot.handshake.mcuId == true
  if snapshot.fcVersion ~= fcVersion then
    flight.support = supportFor(snapshot.fcVersion)
    fcVersion = snapshot.fcVersion
  end
  return ended
end

-- Publishes "tune_history.state" when it changes; the states are described in
-- tasks/tune_history.lua. mcuId: the FC that "reading" is about. Another connected aircraft's page
-- reads its history and probes firmware instead of waiting for an aircraft that is not there.
function flight.publish(state, mcuId)
  if lastArmed ~= false or state == "reading" and linkReady and linkMcuId and mcuId and mcuId ~= linkMcuId then
    state = "idle"
  end
  if state ~= published then
    published = state
    bus.publish("tune_history.state", state)
  end
end

-- The background task is unloaded: no flight waits any more, and no page for one.
function flight.reset()
  flight.taken, flight.pending, flight.support = false, false, nil
  lastArmed, linkMcuId, linkReady, fcVersion = nil, nil, false, nil
  flight.publish("idle")
end

return flight
