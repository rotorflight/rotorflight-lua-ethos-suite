-- MSP_BUS_SERVO_CONFIG (152, read): the source of each bus servo channel.
-- The reply is one U8 per channel, channel 0 first: 0 = Mixer (the channel
-- follows the mixer output of the same number), 1 = RX. Command number as in
-- rotorflight-firmware src/main/msp/msp_protocol.h:200. The firmware answers
-- only when an SBUS or FBUS output is built in, so ask only when a bus output
-- port is set (lib/setup_wizard_heli.lua hardwareServos()).

if package.loaded["rfsuite.lib.msp_bus_servo_config"] then
  return package.loaded["rfsuite.lib.msp_bus_servo_config"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local mspcodec = requireModule("lib/mspcodec.lua")

local READ_COMMAND = 152
local CHANNELS = 18

local SIMULATOR_RESPONSE = {}
for i = 1, CHANNELS do SIMULATOR_RESPONSE[i] = 0 end

local msp_bus_servo_config = {
  READ_COMMAND = READ_COMMAND,
  CHANNELS = CHANNELS,
}

-- Returns {[channel 0-based] = source}, for every channel the reply holds.
function msp_bus_servo_config.decode(buf)
  buf.offset = 1
  local sources = {}
  for channel = 0, CHANNELS - 1 do
    sources[channel] = mspcodec.readU8(buf)
  end
  return sources
end

function msp_bus_servo_config.buildReadMessage(onData, onError)
  return {
    command = READ_COMMAND,
    processReply = function(_, buf)
      onData(msp_bus_servo_config.decode(buf))
    end,
    errorHandler = onError,
    simulatorResponse = SIMULATOR_RESPONSE,
  }
end

package.loaded["rfsuite.lib.msp_bus_servo_config"] = msp_bus_servo_config
return msp_bus_servo_config
