--[[
  Copyright (C) 2025 Rotorflight Project
  GPLv3 — https://www.gnu.org/licenses/gpl-3.0.en.html
]] --

return {
    name = "DanielRC",
    preflight = "preflight.lua",
    inflight = "inflight.lua",
    postflight = "postflight.lua",
    standalone = false,
    -- The HEADSPEED title sits at the top centre, under the default position of the
    -- dashboard's "Armed" label (widgets/dashboard.lua); POWER is at the left.
    armed_badge = "right"
}
