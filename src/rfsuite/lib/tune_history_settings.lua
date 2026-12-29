-- The settings a Tune Advisor flight carries beside its statistics: the Cyclic
-- polarity and ring of the rate profile (MSP_RC_TUNING, index 1, issues #2639,
-- #2640, #2642), the I-term relax type, PID mode and master gains of the PID
-- profile (MSP_PID_PROFILE, index 2), and the I, D and O gains (MSP_PID_TUNING,
-- index 3). The rate expo is in index 1. The gains, expo, PID mode and master
-- gains are the ones the FC restarts its statistics on (issue #2832).
-- tasks/tune_history.lua reads them at each capture.
-- Loaded on that first read, not at boot: the boot-resident task does not hold
-- the codecs before a flight is captured. The codecs are looked up on each
-- request rather than kept here: the Tune Advisor page releases them from
-- package.loaded when it closes, and a cached module table would leave an old
-- copy alive beside the one the task loads next.
if package.loaded["rfsuite.lib.tune_history_settings"] then
  return package.loaded["rfsuite.lib.tune_history_settings"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")

local settings = {}
local CODEC_PATHS = {"lib/msp_rc_tuning.lua", "lib/msp_pid_profile.lua", "lib/msp_pid_tuning.lua"}
-- minBytes per index: the reply must hold every field, or the codec reads the
-- missing bytes as 0 and the flight would carry a tune of zeros. The sizes are
-- plain numbers and safe to keep; the codec modules themselves are not.
local MIN_BYTES = {}

-- Asks the FC for setting `index`. onData(data) gets the decoded reply;
-- onError(reason, refused) is the caller's error handler. A reply too short for
-- every field is refused: the layout is one this suite does not know.
function settings.request(index, onData, onError)
  local codec = requireModule(CODEC_PATHS[index])
  local minBytes = MIN_BYTES[index]
  if not minBytes then
    minBytes = #codec.encode({})
    MIN_BYTES[index] = minBytes
  end
  local msg = codec.buildReadMessage(onData, onError)
  local decode = msg.processReply
  msg.processReply = function(self, buf)
    if type(buf) ~= "table" or #buf < minBytes then
      onError("settings reply too short", true)
      return
    end
    decode(self, buf)
  end
  bus.publish("msp.request", msg)
end

package.loaded["rfsuite.lib.tune_history_settings"] = settings
return settings
