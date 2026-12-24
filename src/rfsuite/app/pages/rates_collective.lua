-- Flight Tuning -> Rate Options -> Collective Curve page: nine points from full
-- negative to full positive stick, in percent of full stick. The firmware applies
-- the curve to the stick before the collective rate and expo, so 100 % is the
-- maximum collective set on the Rates page. Laid out as the governor's Bypass
-- Curve page (app/pages/setup_governor_curves.lua).

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local pageRuntime = requireModule("app/page_runtime.lua")
local collectiveCurve = requireModule("lib/msp_collective_curve.lua")

local PAGE_TITLE = "@i18n(app.modules.rates_advanced.collective_curve)@"
local FIELD_COUNT = collectiveCurve.POINT_COUNT
local CENTER = (FIELD_COUNT + 1) / 2
local LIMIT = 100
local FIELD_GAP = 5
local MARGIN = 34

local KEYS = {}
for i = 1, FIELD_COUNT do KEYS[i] = "point_" .. i end

local function clampPercent(value)
  value = tonumber(value) or 0
  if value < -LIMIT then return -LIMIT end
  if value > LIMIT then return LIMIT end
  return math.floor(value + 0.5)
end

-- Straight lines from both ends to the centre point, which all three keep.
local function straighten(data)
  local low, center, high = data[KEYS[1]], data[KEYS[CENTER]], data[KEYS[FIELD_COUNT]]
  if not (low and center and high) then return false end
  local bins = CENTER - 1
  for i = 1, bins - 1 do
    data[KEYS[1 + i]] = clampPercent(low + (center - low) * i / bins)
    data[KEYS[CENTER + i]] = clampPercent(center + (high - center) * i / bins)
  end
  return true
end

local function requestRepaint()
  if lcd and lcd.invalidate then
    lcd.invalidate()
  elseif form and form.invalidate then
    form.invalidate()
  end
end

local function windowSize()
  local w, h = 800, 480
  if lcd and lcd.getWindowSize then
    local gotW, gotH = lcd.getWindowSize()
    if type(gotW) == "number" and gotW > 0 then w = gotW end
    if type(gotH) == "number" and gotH > 0 then h = gotH end
  else
    local version = system.getVersion()
    w = version.lcdWidth or w
    h = version.lcdHeight or h
  end
  return w, h
end

local function paintCurve(data, activeIndex)
  if not lcd or not lcd.drawLine then return end
  local w, h = windowSize()
  local gx, gy = MARGIN, 62
  local gw = w - MARGIN * 2
  local gh = h - 76 - gy - 12
  if gw < 100 or gh < 40 then return end

  if lcd.color and lcd.GREY then lcd.color(lcd.GREY(90)) end
  for i = 0, 4 do
    local y = gy + math.floor(gh * i / 4 + 0.5)
    lcd.drawLine(gx, y, gx + gw, y)
  end
  for i = 0, FIELD_COUNT - 1 do
    local x = gx + math.floor(gw * i / (FIELD_COUNT - 1) + 0.5)
    lcd.drawLine(x, gy, x, gy + gh)
  end

  if data[KEYS[1]] == nil then return end   -- not read yet
  local lastX, lastY
  if lcd.color and lcd.RGB then lcd.color(lcd.RGB(255, 255, 255)) end
  for i = 1, FIELD_COUNT do
    local x = gx + math.floor(gw * (i - 1) / (FIELD_COUNT - 1) + 0.5)
    local y = gy + math.floor(gh * (LIMIT - clampPercent(data[KEYS[i]])) / (2 * LIMIT) + 0.5)
    if lastX then lcd.drawLine(lastX, lastY, x, y) end
    if lcd.drawFilledCircle then
      if lcd.color and lcd.RGB and activeIndex == i then lcd.color(lcd.RGB(255, 190, 0)) end
      lcd.drawFilledCircle(x, y, activeIndex == i and 4 or 3)
      if lcd.color and lcd.RGB then lcd.color(lcd.RGB(255, 255, 255)) end
    end
    lastX, lastY = x, y
  end
end

local function open(opts)
  local activeIndex = nil

  local runtime
  runtime = pageRuntime.new({
    pageTitle = PAGE_TITLE,
    logTag = "ratescoll",
    mspModule = collectiveCurve,
    opts = opts,
    -- The curve belongs to the active rate profile, as app/pages/rates.lua.
    profileField = "rateProfile",
    unloadPackageKeys = {"rfsuite.lib.msp_collective_curve"},
    onLoaded = requestRepaint,
    -- Header Tool button: set low, center and high, then straighten the rest.
    onTool = function()
      if straighten(runtime.data) then
        runtime:markDirty()
        requestRepaint()
      end
    end,
    onPaint = function() paintCurve(runtime.data, activeIndex) end,
  })

  form.clear()
  runtime:buildChrome()
  -- Small tables instead of `runtime` in the field closures, which Ethos can
  -- keep past this page (see app/pages/pids.lua).
  local dataRef = runtime.dataRef
  local controlRef = runtime.controlRef

  local w, h = windowSize()
  local fieldW = math.floor((w - MARGIN * 2 - FIELD_GAP * (FIELD_COUNT - 1)) / FIELD_COUNT)

  for index = 1, FIELD_COUNT do
    local key = KEYS[index]
    local rect = {x = MARGIN + (index - 1) * (fieldW + FIELD_GAP), y = h - 76, w = fieldW, h = 42}
    local field = form.addNumberField(nil, rect, -LIMIT, LIMIT,
      function() return dataRef.data and dataRef.data[key] end,
      function(value)
        local rt = controlRef.runtime
        if not rt or not dataRef.data then return end
        rt:markDirty()
        dataRef.data[key] = clampPercent(value)
        requestRepaint()
      end)
    -- No suffix: "-100%" does not fit nine fields across a 480 px screen.
    field:default((index - CENTER) * LIMIT / (CENTER - 1))
    if field.onFocus then
      field:onFocus(function(state)
        if state then
          activeIndex = index
        elseif activeIndex == index then
          activeIndex = nil
        end
        requestRepaint()
      end)
    end
    runtime:registerField(key, field)
  end

  runtime:loadInitial()
end

return {open = open}
