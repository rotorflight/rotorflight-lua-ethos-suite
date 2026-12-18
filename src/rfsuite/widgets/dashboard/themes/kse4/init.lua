--[[
  Copyright (C) 2025 Rotorflight Project
  GPLv3 — https://www.gnu.org/licenses/gpl-3.0.en.html
]] --

-- armed_badge: inflight the TIMER title starts at the top centre, under the default
-- position of the dashboard's "Armed" label (widgets/dashboard.lua); HEADSPEED is at the left.
local init = {name = "KSE4", preflight = "preflight.lua", inflight = "inflight.lua", postflight = "postflight.lua", standalone = false, armed_badge = "right"}

return init
