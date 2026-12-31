-- Whether the FC's firmware has the Tune Advisor (issue #2579). A file of its own, so that
-- tasks/background.lua can ask before it loads tasks/tune_history.lua, without the codec
-- (lib/msp_tune_advisor.lua, which hands the same function to its users).

-- First firmware release that carries the Tune Advisor's commands. 4.6.0 has none. That
-- release is not out yet, so 4.7.0 is the planned minimum (issue #2579); adjust it
-- once the release that ships the commands is known.
local FIRST_FIRMWARE = {4, 7, 0}

-- The Ethos simulator answers every command from the simulatorResponse
-- fixtures, the Tune Advisor's included, while its FC_VERSION fixture (lib/msp_handshake.lua)
-- reports an older firmware: there the version says nothing.
local IS_SIM = system ~= nil and system.getVersion ~= nil and system.getVersion().simulation == true

local support = {}

-- true when the FC firmware version (session.fcVersion, "M.m.p") is at least
-- FIRST_FIRMWARE, false when it is older, nil while the version is not known.
-- Always true in the simulator.
function support.supportFor(fcVersion)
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

return support
