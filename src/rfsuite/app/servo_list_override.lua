-- The list's servo override, switched off again when the list lets go of it.
-- Shared by the PWM and bus servo pages and by the editors they open (#3008).
--
-- The page passes in its servo-override module, so this file keeps no MSP module
-- loaded on its own: lib/msp_servo_override.lua is released by the setup wizard.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")

local servo_list_override = {}

-- Returns the release and cleanup helpers for the page that passes servoOverride
-- (lib/msp_servo_override.lua).
function servo_list_override.new(servoOverride)
  local helpers = {}

  -- Switches the override of every servo off, if the list holds it. listState is the
  -- list's {inOverride = bool, keeper = overrideKeeper}.
  function helpers.release(listState)
    if not listState.inOverride then return end
    listState.keeper:stop()
    bus.publish("msp.request", servoOverride.buildWriteAllMessage(servoOverride.OVERRIDE_OFF))
    listState.inOverride = false
  end

  -- Wraps the cleanup slot that the editor's page runtime takes over. The release runs
  -- before the editor's own dispose, so the OFF write goes out even if that dispose
  -- raises. A nil argument (the runtime clearing the slot) is passed on unchanged.
  function helpers.keepCleanup(opts, listState)
    return function(fn)
      if not opts.setCleanupHandler then return end
      opts.setCleanupHandler(fn and function()
        helpers.release(listState)
        fn()
      end or nil)
    end
  end

  return helpers
end

package.loaded["rfsuite.app.servo_list_override"] = servo_list_override
return servo_list_override
