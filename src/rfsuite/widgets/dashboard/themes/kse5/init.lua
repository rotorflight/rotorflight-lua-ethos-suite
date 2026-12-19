--[[
  Copyright (C) 2025 Rotorflight Project
  GPLv3 — https://www.gnu.org/licenses/gpl-3.0.en.html
]] --

-- armed_badge: inflight the HEADSPEED title sits at the top centre, under the default
-- position of the dashboard's "Armed" label (widgets/dashboard.lua).
local init = {name = "KSE5", preflight = "preflight.lua", inflight = "inflight.lua", postflight = "postflight.lua", configure = "configure.lua", standalone = false, armed_badge = "left"}

return init
