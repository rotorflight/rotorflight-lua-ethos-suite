--[[
  Copyright (C) 2025 Rotorflight Project
  GPLv3 — https://www.gnu.org/licenses/gpl-3.0.en.html
]] --

--[[
    wakeupinterval      : number                    -- Optional wakeup interval in seconds (set in wrapper)
Title & Layout
    title               : string                    -- (Optional) Title text
    titlepos            : string                    -- (Optional) Title position ("top" or "bottom")
    titlealign          : string                    -- (Optional) Title alignment ("center", "left", "right")
    titlefont           : font                      -- (Optional) Title font (e.g., FONT_L, FONT_XL)
    titlespacing        : number                    -- (Optional) Vertical gap between title and value
    titlecolor          : color                     -- (Optional) Title text color (theme fallback if nil)
    titlepadding        : number                    -- (Optional) Padding for title (all sides unless overridden)
    titlepaddingleft    : number                    -- (Optional) Left padding for title
    titlepaddingright   : number                    -- (Optional) Right padding for title
    titlepaddingtop     : number                    -- (Optional) Top padding for title
    titlepaddingbottom  : number                    -- (Optional) Bottom padding for title
Stat Source & Value
    source              : string                    -- (Required for stat mode) Telemetry sensor name used to fetch stats (e.g., "rpm", "current")
    stattype            : string                    -- (Optional) Which stat to show ("max", "min", "avg", etc; default: "max")
                                                    --   Voltage only, from the landing: "last", "lastcell", "mincell" (#2663)
    value               : any                       -- (Optional, advanced) Static value. If omitted, widget shows the selected stat for 'source'
Value Display
    unit                : string                    -- (Optional) Dynamic localized unit displayed by default, you can use override this or "" to hide unit
    font                : font                      -- (Optional) Value font (e.g., FONT_L, FONT_XL)
    valuealign          : string                    -- (Optional) Value alignment ("center", "left", "right")
    textcolor           : color                     -- (Optional) Value text color (theme fallback if nil)
    valuepadding        : number                    -- (Optional) Padding for value (all sides unless overridden)
    valuepaddingleft    : number                    -- (Optional) Left padding for value
    valuepaddingright   : number                    -- (Optional) Right padding for value
    valuepaddingtop     : number                    -- (Optional) Top padding for value
    valuepaddingbottom  : number                    -- (Optional) Bottom padding for value
General
    bgcolor             : color                     -- (Optional) Widget background color (theme fallback if nil)
    transform           : string|function|number    -- (Optional) Value transformation ("floor", "ceil", "round", multiplier, or custom function)
    decimals            : number                    -- (Optional) Number of decimal places for numeric display
    thresholds          : table                     -- (Optional) List of threshold tables: {value=..., textcolor=...}
    novalue             : string                    -- (Optional) Text shown if value is missing (default: "-")

    Notes:
The widget only displays stat values (not live telemetry). "source" and "stattype" select which telemetry stat to show.
"unit" always overrides; if not set, unit is resolved from telemetry.sensorTable[source] if available.
To display min stats, set stattype = "min"; for max, omit or set stattype = "max".
]]

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local rfsuite = requireModule("widgets/dashboard/context.lua")

local render = {}

local utils = rfsuite.widgets.dashboard.utils
local getParam = utils.getParam
local resolveThemeColor = utils.resolveThemeColor
local getPulsingDots = utils.getPulsingDots
local compileTransform = utils.compileTransform
local prepareTextLayout = utils.prepareTextLayout
local paintTextLayout = utils.paintTextLayout
local lastDisplayValue = nil

-- Post-flight voltage stats, taken from the landing (lib/flight_stats.lua's land()),
-- not from the live sensor (#2663):
--   last      the voltage at the disarm
--   lastcell  that voltage per cell of the pack that was flown
--   mincell   the lowest voltage of the flight per cell of that pack
-- Per-cell values are rounded to two decimals, as the tiles showed them before.
local LANDING_STAT_TYPES = {last = true, lastcell = true, mincell = true}

local function roundCell(v)
  return math.floor(v * 100 + 0.5) / 100
end

local function landingValue(telemetry, statType)
  local landing = telemetry.getLanding and telemetry.getLanding()
  if not landing then return nil end
  if statType == "last" then return landing.voltage end
  local cells = landing.cells
  if not cells or cells <= 0 then return nil end
  if statType == "lastcell" then
    return landing.voltage and roundCell(landing.voltage / cells) or nil
  end
  local voltage = telemetry.getSensorStats and telemetry.getSensorStats("voltage")
  if not voltage or voltage.min == nil then return nil end
  return roundCell(voltage.min / cells)
end

function render.dirty(box)
    return utils.dirtyOnDisplayValueChange(box)
end

function render.wakeup(box)

    local telemetry = rfsuite.tasks.telemetry

    local c = box._cache or {}
    box._cache = c

    local cfg = box._cfg
    if not cfg then
        cfg = {}
        cfg.title = getParam(box, "title")
        cfg.titlepos = getParam(box, "titlepos")
        cfg.titlealign = getParam(box, "titlealign")
        cfg.titlefont = getParam(box, "titlefont")
        cfg.titlespacing = getParam(box, "titlespacing")
        cfg.titlepadding = getParam(box, "titlepadding")
        cfg.titlepaddingleft = getParam(box, "titlepaddingleft")
        cfg.titlepaddingright = getParam(box, "titlepaddingright")
        cfg.titlepaddingtop = getParam(box, "titlepaddingtop")
        cfg.titlepaddingbottom = getParam(box, "titlepaddingbottom")
        cfg.titlecolor = resolveThemeColor("titlecolor", getParam(box, "titlecolor"))
        cfg.font = getParam(box, "font")
        cfg.valuealign = getParam(box, "valuealign")
        cfg.valuepadding = getParam(box, "valuepadding")
        cfg.valuepaddingleft = getParam(box, "valuepaddingleft")
        cfg.valuepaddingright = getParam(box, "valuepaddingright")
        cfg.valuepaddingtop = getParam(box, "valuepaddingtop")
        cfg.valuepaddingbottom = getParam(box, "valuepaddingbottom")
        cfg.bgcolor = resolveThemeColor("bgcolor", getParam(box, "bgcolor"))
        cfg.source = getParam(box, "source")
        cfg.stattype = getParam(box, "stattype") or "max"
        cfg.manualUnit = getParam(box, "unit")
        cfg.decimals = getParam(box, "decimals")
        if (cfg.stattype == "lastcell" or cfg.stattype == "mincell") and cfg.decimals == nil then
            cfg.decimals = 2
        end
        cfg.transform = getParam(box, "transform")
        cfg.transformFn = compileTransform(cfg.transform, cfg.decimals)

        box._cfg = cfg
    end

    local source = cfg.source
    local statType = cfg.stattype
    local value, unit

    local telemetryActive = rfsuite.session and rfsuite.session.isConnected

    local sensorSource = source
    if sensorSource == nil and LANDING_STAT_TYPES[statType] then
        sensorSource = "voltage"
    end

    if (source == "voltage" or source == nil) and LANDING_STAT_TYPES[statType] and telemetry then
        value = landingValue(telemetry, statType)
    elseif source and telemetry and telemetry.getSensorStats then
        local stats = telemetry.getSensorStats(source)
        if stats and stats[statType] then value = stats[statType] end
    end

    if sensorSource and telemetry and telemetry.sensorTable and not cfg.manualUnit then
        local sensorDef = telemetry.sensorTable[sensorSource]
        local localize = sensorDef and sensorDef.localizations

        if sensorDef and sensorDef.unit_string then unit = sensorDef.unit_string end

        if localize and type(localize) == "function" and value ~= nil then
            local _, _, localizedUnit = localize(value)
            if localizedUnit ~= nil then unit = localizedUnit end
        end
    end

    local overrideUnit = cfg.manualUnit
    if overrideUnit ~= nil then unit = overrideUnit end

    local fallbackText = getParam(box, "novalue") or "-"
    local displayValue

    if value == nil then

        if box._lastValidDisplayValue ~= nil then
            displayValue = box._lastValidDisplayValue
            unit = box._lastValidUnit
        else
            displayValue = getPulsingDots(box)
        end
    else
        displayValue = cfg.transformFn(value)
        if displayValue == nil then
            -- A transform with no figure to show (#3011). In flight the figure of the last flight is
            -- dropped, so that a second model without a cell count does not show the first one's
            -- figure. After the flight it is kept: the page stays on screen, and the pack may be gone.
            if telemetryActive then
                box._lastValidDisplayValue = nil
                box._lastValidUnit = nil
            end
            displayValue = box._lastValidDisplayValue or getPulsingDots(box)
            unit = box._lastValidUnit or unit
        elseif telemetryActive then
            -- Keep the rendered post-flight value stable even if telemetry or battery config
            -- has already been torn down and transform dependencies (for example cell count)
            -- are no longer available.
            box._lastValidDisplayValue = displayValue
            box._lastValidUnit = unit
        end
    end

    if type(displayValue) == "string" and displayValue:match("^%.+$") then unit = nil end

    box._currentDisplayValue = displayValue

    local textcolor = utils.resolveThresholdColor(value, box, "textcolor", "textcolor")

    c.displayValue = displayValue
    c.unit = unit
    c.textcolor = textcolor
    c.title = cfg.title
    c.titlepos = cfg.titlepos
    c.titlealign = cfg.titlealign
    c.titlefont = cfg.titlefont
    c.titlespacing = cfg.titlespacing
    c.titlepadding = cfg.titlepadding
    c.titlepaddingleft = cfg.titlepaddingleft
    c.titlepaddingright = cfg.titlepaddingright
    c.titlepaddingtop = cfg.titlepaddingtop
    c.titlepaddingbottom = cfg.titlepaddingbottom
    c.titlecolor = cfg.titlecolor
    c.font = cfg.font
    c.valuealign = cfg.valuealign
    c.valuepadding = cfg.valuepadding
    c.valuepaddingleft = cfg.valuepaddingleft
    c.valuepaddingright = cfg.valuepaddingright
    c.valuepaddingtop = cfg.valuepaddingtop
    c.valuepaddingbottom = cfg.valuepaddingbottom
    c.bgcolor = cfg.bgcolor

    if box._dashboardRectW and box._dashboardRectH then
        local px, py = utils.applyOffset(box._dashboardRectX or 0, box._dashboardRectY or 0, box)
        local pw, ph
        px, py, pw, ph = utils.boxContentRect(px, py, box._dashboardRectW, box._dashboardRectH, c.bgcolor)
        prepareTextLayout(box, px, py, pw, ph, c.title, c.titlepos, c.titlealign, c.titlefont, c.titlespacing, c.titlepadding, c.titlepaddingleft, c.titlepaddingright, c.titlepaddingtop, c.titlepaddingbottom, c.displayValue, c.unit, c.font, c.valuealign, c.valuepadding, c.valuepaddingleft, c.valuepaddingright, c.valuepaddingtop, c.valuepaddingbottom)
    end
end

function render.paint(x, y, w, h, box)
    x, y = utils.applyOffset(x, y, box)
    local c = box._cache or {}

    x, y, w, h = utils.drawBoxBackground(x, y, w, h, c.bgcolor)
    local layout = prepareTextLayout(box, x, y, w, h, c.title, c.titlepos, c.titlealign, c.titlefont, c.titlespacing, c.titlepadding, c.titlepaddingleft, c.titlepaddingright, c.titlepaddingtop, c.titlepaddingbottom, c.displayValue, c.unit, c.font, c.valuealign, c.valuepadding, c.valuepaddingleft, c.valuepaddingright, c.valuepaddingtop, c.valuepaddingbottom)
    paintTextLayout(layout, c.textcolor, c.titlecolor)
end

return render
