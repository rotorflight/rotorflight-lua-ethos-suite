--[[
  Copyright (C) 2026 Rotorflight Project
  GPLv3 -- https://www.gnu.org/licenses/gpl-3.0.en.html
]] --

-- The splash while the dashboard (re)builds (#2973): the Rotorflight logo in the
-- middle, and a thin bar along the bottom that fills with the share of the rebuild
-- done. widgets/dashboard.lua loads this module only while the splash shows, and
-- drops it, with the logo, after the first frame and when a tool opens.

local LOGO_DARK = "widgets/dashboard/gfx/logo-dark.png"
local LOGO_LIGHT = "widgets/dashboard/gfx/logo-light.png"
local LOGO_W, LOGO_H = 400, 69
local BAR_H = 6
local BAR_BG = lcd.RGB(60, 60, 60, 1)
-- The fill of the Lua pass progress banner in widgets/dashboard.lua.
local BAR_FILL = lcd.RGB(200, 120, 0, 1)
local BG_DARK = lcd.RGB(20, 20, 20, 1)
local BG_LIGHT = lcd.RGB(245, 245, 245, 1)

local splash = {}

local function darkMode()
  return type(lcd.darkMode) == "function" and lcd.darkMode() == true
end

-- The light logo on a dark screen, the dark one on a light screen, as context.lua
-- picks its fallback. Loaded again when Ethos switches between light and dark.
local function logo(widget, dark)
  if widget.loadingLogo == nil or widget.loadingLogoDark ~= dark then
    local path = dark and LOGO_LIGHT or LOGO_DARK
    local picture = (lcd.loadBitmap and lcd.loadBitmap(path)) or nil
    -- A picture of width 0 is the simulator's full store, not a logo (#3065).
    if picture and picture:width() == 0 then picture = nil end
    widget.loadingLogo = picture or false
    widget.loadingLogoDark = dark
  end
  return widget.loadingLogo or nil
end

function splash.draw(widget, w, h, fraction)
  fraction = math.max(0, math.min(1, fraction or 0))
  local dark = darkMode()
  lcd.color(dark and BG_DARK or BG_LIGHT)
  lcd.drawFilledRectangle(0, 0, w, h)
  local barY = h - BAR_H
  local bitmap = logo(widget, dark)
  if bitmap and lcd.drawBitmap then
    local dw = math.min(LOGO_W, math.floor(w * 0.8))
    local dh = math.floor(dw * LOGO_H / LOGO_W)
    lcd.drawBitmap(math.floor((w - dw) / 2), math.floor((barY - dh) / 2), bitmap, dw, dh)
  end
  lcd.color(BAR_BG)
  lcd.drawFilledRectangle(0, barY, w, BAR_H)
  lcd.color(BAR_FILL)
  lcd.drawFilledRectangle(0, barY, math.floor(w * fraction), BAR_H)
end

return splash
