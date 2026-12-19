-- Registers "Rotorflight" as a model type in the radio's Create model wizard
-- (system.registerWizard, Ethos 26.2 and later).
--
-- Only these thin callbacks stay in memory. app/model_wizard.lua has the pages and
-- the pilot's choices; it is loaded when the wizard opens, so each run starts from
-- the defaults.
local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()

local WIZARD_PATH = "app/model_wizard.lua"
local WIZARD_KEY = "rfsuite.app.model_wizard"

local function wizard()
  return requireModule(WIZARD_PATH)
end

local function reset()
  package.loaded[WIZARD_KEY] = nil
end

local function register()
  -- The model type tiles are smaller on screens narrower than 800 px.
  local version = system.getVersion() or {}
  local small = (tonumber(version.lcdWidth) or 800) < 800
  local icon = lcd.loadMask(small and "app/gfx/model_wizard_small.png" or "app/gfx/model_wizard.png")
  system.registerWizard("Rotorflight", icon, {
    {
      init = reset,
      build = function() wizard().buildSwitches() end,
      wakeup = function() wizard().wakeup() end,
      run = function() wizard().typePicked() end,
    },
    {
      build = function()
        wizard().createMixes()
        wizard().buildNextSteps()
      end,
    },
  })
end

return {register = register}
