-- MSP2_GET_COLLECTIVE_CURVE helper (0x5F18 read / 0x5F19 write): the collective
-- curve of the active rate profile, firmware pg/rates.h collective_curve.
--
-- Nine S8 points, -100..100 %, evenly spaced from full negative to full positive
-- stick, both ways. The firmware refuses a write of any other length, and
-- firmware without the message answers with an error.

if package.loaded["rfsuite.lib.msp_collective_curve"] then
  return package.loaded["rfsuite.lib.msp_collective_curve"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local mspcodec = requireModule("lib/mspcodec.lua")

local READ_COMMAND = 0x5F18
local WRITE_COMMAND = 0x5F19
local POINT_COUNT = 9

-- The firmware default, a straight line: -100, -75, -50, -25, 0, 25, 50, 75, 100.
local SIMULATOR_RESPONSE = {156, 181, 206, 231, 0, 25, 50, 75, 100}

local msp_collective_curve = {
  READ_COMMAND = READ_COMMAND,
  WRITE_COMMAND = WRITE_COMMAND,
  POINT_COUNT = POINT_COUNT,
}

-- Fields are point_1..point_9. Returns nil and a reason for a reply of another
-- length: the page writes back what it read.
function msp_collective_curve.decode(buf)
  if #buf ~= POINT_COUNT then
    return nil, "collective curve reply is " .. #buf .. " bytes, expected " .. POINT_COUNT
  end
  buf.offset = 1
  local data = {}
  for i = 1, POINT_COUNT do
    data["point_" .. i] = mspcodec.readS8(buf)
  end
  return data
end

function msp_collective_curve.encode(data)
  local payload = {}
  for i = 1, POINT_COUNT do
    mspcodec.writeS8(payload, data["point_" .. i])
  end
  return payload
end

function msp_collective_curve.buildReadMessage(onData, onError)
  return {
    command = READ_COMMAND,
    processReply = function(_, buf)
      local data, reason = msp_collective_curve.decode(buf)
      if not data then
        if onError then onError(reason) end
        return
      end
      onData(data)
    end,
    errorHandler = onError,
    simulatorResponse = SIMULATOR_RESPONSE,
  }
end

function msp_collective_curve.buildWriteMessage(data, onWritten, onError)
  return {
    command = WRITE_COMMAND,
    payload = msp_collective_curve.encode(data),
    isWrite = true,
    processReply = function()
      if onWritten then onWritten() end
    end,
    errorHandler = onError,
    simulatorResponse = {},
  }
end

package.loaded["rfsuite.lib.msp_collective_curve"] = msp_collective_curve
return msp_collective_curve
