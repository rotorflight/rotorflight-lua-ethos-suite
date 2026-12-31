-- What the suite hands a dashboard theme that says `contract = 1` in its init.lua: `suite`, the
-- argument each of its other files is run with (`local suite = ...`). docs/dashboard-theme-contract.md
-- promises what is in it; a name leaves it only after a release that announced so.
--
-- One `suite` belongs to one loaded theme and hangs on the theme's definition. What load() keeps
-- and the pictures hang on it, so they go when the dashboard drops the definition.
--
-- Loaded with the first theme that declares a contract, so it costs nothing without one.

-- The version of the contract, on a line of its own: the themes repository reads it from here.
local CONTRACT = 1

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
-- In the boot closure already (tasks/session.lua), so this loads no code.
local batteryProfileIndex = requireModule("lib/battery_profile_index.lua")

local clock = os.clock

-- The travel of a sideways swipe, and how far a finger may move in a tap.
local SWIPE_MIN_DX = 50
local TAP_MAX_TRAVEL = 16
-- The dashboard's own swipes: GESTURE_MIN_DY and GESTURE_MAX_DX in widgets/dashboard.lua.
local UPDOWN_MIN_DY = 20
local UPDOWN_MAX_DX = 40
-- A finger on the glass sends an event every 16 ms once it has moved.
local TOUCH_GAP = 0.3
-- A paint that Ethos stops at the same box this often in a row is given up.
local PAINT_ATTEMPTS = 3
-- Seconds before a picture that found no room twice is tried again.
local PICTURE_RETRY = 5
-- Seconds the pilot is told that a theme is written for a later contract.
local NOTICE_SECONDS = 10

local DRAWING = {
  "themeColors", "resolveThemeColor", "resolveFont", "isFullScreen", "drawBoxBackground", "drawArc",
  "standardHeaderLayout",
}

local contract = {}

-- What the dashboard keeps of the helicopter that was connected last. It says whether the link comes in percent.
local lastHelicopter = nil
-- The dashboard's isFullScreen(), known with the first theme.
local isFullScreen = nil

-- What a widget remembers of a touch names a layout and does not keep it.
local WEAK = {__mode = "v"}
-- Which dashboards asked for a picture: a dashboard that goes is not kept by it.
local WEAK_KEYS = {__mode = "k"}
-- Read in the place of a table the session has not sent yet. Never written.
local EMPTY = {}

-- There is one flight controller, so every theme and every dashboard reads the same table.
local state = {units = {}, fuelLevels = {low = 30, critical = 15}}

-- The settings of each theme as the dashboard read them last, by the key of the theme.
local preferences = {}

--- Brings suite.state up to date. The dashboard calls it before it calls a theme with a contract. `last` is what it
--- keeps of the helicopter that was connected last, for the time without a link. The settings page has none.
function contract.refresh(widget, last)
  lastHelicopter = last
  if widget.connected == true or not last then last = widget end
  if widget.dashboardPrefsTheme then preferences[widget.dashboardPrefsTheme] = widget.dashboardPrefsValues end
  local general = widget.settingsSnapshot and widget.settingsSnapshot.general or EMPTY
  local stats = last.modelStats or EMPTY
  -- isArmed is nil while nothing was read and over a lost link. The session remembers whether the
  -- last answer was "armed" (sessionArmed), also for a dashboard that is opened later.
  local armed = widget.isArmed == true or (widget.isArmed == nil and widget.sessionArmed == true)
  local mode = widget.flightmodeState or "preflight"
  -- The session calls every flight without a link "offline", and "postflight" or "preflight" when the
  -- link is back until the arm state is read. One that was not landed goes on.
  if armed and widget.isArmed == nil then mode = "inflight" end
  state.flightMode = mode
  state.rfConnected = widget.connected == true
  state.armed = armed
  state.armedSeen = armed or widget.isArmed ~= nil
  state.flightSeconds = last.timerLive or 0
  state.lastFlightSeconds = stats.lastflighttime or 0
  state.totalFlightSeconds = stats.totalflighttime or 0
  state.flights = stats.flightcount or 0
  state.craftName = last.craftName
  state.mcuId = last.mcuId
  -- The capacity SmartFuel uses (tasks/session.lua): the active profile's once the profile is known.
  state.batteryCapacity = batteryProfileIndex.capacity(widget.batteryConfig, widget.batteryProfile)
  -- The counted cells where 0 is configured, the rule of lib/live_sensors.lua, flight_stats.lua and the
  -- dashboard context. Not shared: a helper in the boot closure would cost every radio its heap.
  local cells = widget.batteryConfig and tonumber(widget.batteryConfig.cellCount)
  if cells == nil or cells <= 0 then cells = tonumber(widget.telemetryCellCount) end
  state.batteryCellCount = cells
  state.scheme = lcd.darkMode and lcd.darkMode() and "dark" or "light"
  state.units.temperature = tonumber(general.temperature_unit) == 1 and "F" or "C"
end

-- Ethos answers a file that is missing and a store without room alike, with a picture of width 0.
-- The store takes a dropped picture back only when Lua collects, and Ethos does not start that. So
-- a picture that found no room asks for room and is tried a second time.
local shelves = setmetatable({}, {__mode = "k"})
local roomWanted = false
-- Counts the times room was made, so that every dashboard is painted again behind it.
local rooms = 0
-- Counts the paints of all dashboards. Each dashboard keeps the count at which its frame on the screen
-- began (widget.themeFrame): a paint that goes on behind a stop belongs to the frame it goes on with.
local paints = 0
-- The dashboard whose paint is running, for the pictures it asks for. Weak: it does not keep one that goes.
local painting = setmetatable({}, WEAK)

-- Whether a picture is on a screen: asked for since the last paint began, or by the frame some dashboard
-- shows. A dashboard that shows another theme or a theme without a contract has no frame here.
local function shown(entry)
  if entry.paint == paints then return true end
  for widget, at in pairs(entry.seen) do
    if widget.themeFrame and at >= widget.themeFrame then return true end
  end
  return false
end

--- Makes room for a picture that found none: every picture that no dashboard's frame asked for is let go,
--- and Lua collects. True when the widget was not painted since. Called from wakeup(), not from paint().
function contract.makeRoom(widget)
  if roomWanted then
    for pictures in pairs(shelves) do
      for file, entry in pairs(pictures) do
        if not shown(entry) then pictures[file] = nil end
      end
    end
    collectgarbage("collect")
    -- Not before: Ethos can pause this wakeup() and paint, and image() waits for the room meanwhile.
    roomWanted = false
    rooms = rooms + 1
  end
  local made = rooms ~= (widget.themeRooms or 0)
  widget.themeRooms = rooms
  return made
end

--- True for a theme that is written for a later contract than this suite has. It is handed the `suite`
--- there is, and the pilot is told that some of it may not work.
function contract.isLater(declared) return type(declared) == "number" and declared > CONTRACT end

--- Notes such a theme, once for each start of the radio. `told` is the dashboard's, because this module
--- goes while a tool is open.
function contract.note(told, theme, declared)
  if told[theme] or not contract.isLater(declared) then return end
  told[theme], told.due, told.till = true, true, nil
  print("[dashboard] theme " .. theme .. " is written for version " .. declared .. " of the theme contract, this suite has " .. CONTRACT)
end

--- Whether the pilot is to be told now: on a dashboard that has painted such a theme, on the ground alone,
--- so only while the arm state is read as disarmed, and not beside a warning or what the pilot has opened.
function contract.noticeDue(told, widget, alert)
  if told.till and clock() >= told.till then told.due, told.till = nil, nil end
  return told.due == true and widget.themeLaterShown == true and widget.isArmed == false and widget.flightmodeState ~= "inflight" and alert == nil
    and not (widget.luacNotice and widget.luacNotice.notice)
    and not (widget.toolbarVisible or widget.infoPanelVisible or widget.batteryPicker or widget.dashboardShowLoading)
end

--- The words for a dashboard `w` wide. Their time begins with the first paint that shows them.
function contract.notice(told, w)
  told.till = told.till or clock() + NOTICE_SECONDS
  local text = "@i18n(widgets.dashboard.theme_later_contract)@"
  -- The font of drawFooterBanner() in widgets/dashboard.lua.
  lcd.font(w <= 640 and FONT_XS or FONT_S)
  if lcd.getTextSize(text) > w then text = "@i18n(widgets.dashboard.theme_later_contract_short)@" end
  return text
end

--- Puts the Default theme's layout in the place of one that failed. True when it did. The layout is named,
--- because the phase, the settings or the entry itself can be others by now, and behind the load in it.
function contract.replace(layouts, owners, key, layout, default, load)
  if layouts[key] ~= layout then return false end
  local other = load(default, key:match("[^:]*$"))
  if layouts[key] ~= layout then return false end
  layouts[key], owners[key] = other, default
  return true
end

--- The `suite` of the theme `path` ("user/mine") in the folder `dir`. `settings` is true for the theme's
--- settings page, the one place where a theme's settings are written.
function contract.create(context, path, dir, settings)
  local dashboard = context.widgets.dashboard
  local telemetry = context.tasks.telemetry
  local utils = dashboard.utils
  local modules, pictures, asked, retryAt = {}, {}, {}, {}
  shelves[pictures] = true
  isFullScreen = utils.isFullScreen
  dir = dir .. "/"

  local suite = {
    contract = CONTRACT,
    path = path,
    dir = dir,
    state = state,
    getSensorStats = telemetry.getSensorStats,
    getLanding = telemetry.getLanding,
    getPreference = dashboard.getPreference,
    savePreference = settings and dashboard.savePreference or nil,
  }
  for i = 1, #DRAWING do suite[DRAWING[i]] = utils[DRAWING[i]] end

  -- Both raise where the file cannot be read or fails.
  function suite.run(file, ...)
    return assert(loadfile(dir .. file))(suite, ...)
  end

  -- Ethos can pause a load and run another callback, so the first result stands.
  function suite.load(file)
    if modules[file] == nil then
      local module = suite.run(file)
      if modules[file] == nil then modules[file] = module end
    end
    return modules[file]
  end

  function suite.getSensor(name)
    local value, _, unit = telemetry.getSensor(name)
    if name == "link" and lastHelicopter and lastHelicopter.linkQualityIsPercent then unit = "%" end
    -- From 1, as the pilot is shown it and as the other two profiles are.
    if name == "battery_profile" then value = batteryProfileIndex.label(value) end
    return value, unit
  end

  function suite.logo(scheme)
    return "SCRIPTS:/" .. context.config.baseDir .. "/widgets/dashboard/gfx/logo-" .. (scheme == "dark" and "light" or "dark") .. ".png"
  end

  local function ask(entry)
    entry.paint = paints
    if painting[1] then entry.seen[painting[1]] = paints end
  end

  function suite.image(file)
    local entry = pictures[file]
    if entry then
      ask(entry)
      return entry.picture
    end
    if asked[file] and roomWanted or retryAt[file] and clock() < retryAt[file] then return nil end
    local full = file:find(":", 1, true) and file or dir .. file
    local picture = nil
    if os.stat(full) and not utils.isImageTooLarge(full) then picture = lcd.loadBitmap(full) end
    if picture and picture:width() == 0 then
      if asked[file] then
        -- No room behind the collection either: somebody else holds the store.
        asked[file], retryAt[file] = nil, clock() + PICTURE_RETRY
      else
        asked[file], roomWanted = true, true
      end
      return nil
    end
    asked[file] = nil
    entry = {picture = picture, seen = setmetatable({}, WEAK_KEYS)}
    ask(entry)
    pictures[file] = entry
    return picture
  end

  -- The settings page reads what stands in its fields. On the dashboard a theme reads its own settings: Ethos can
  -- pause one of its files, and a phase with another theme is painted meanwhile.
  if not settings then
    local own = path:match("^system/(.*)") or path
    function suite.getPreference(key)
      local values = preferences[own]
      return values and values[key]
    end
  end

  -- Room is made between the dashboard's paints, so pictures are the dashboard's alone.
  if settings then suite.image = nil end

  function suite.standardHeaderBoxes()
    return utils.standardHeaderBoxes(nil, nil, nil, context.preferences.general.txbatt_type)
  end

  return suite
end

--- One touch event over a layout that has `tap` or `swipe`. True keeps the event from Ethos.
-- Up and down are the dashboard's own gestures, so those are let go as soon as they show. The theme
-- is not called here: Ethos ends an event at 20000 instructions, a wakeup it only pauses. What was
-- recognized waits in widget.themeGesture.
function contract.touch(widget, layout, value, x, y)
  if widget.toolbarVisible or widget.infoPanelVisible or not lcd.isVisible() then widget.themeTouch = nil return false end
  if not (x and y) then return false end
  local now, from = clock(), widget.themeTouch
  -- A busy radio leaves out the start of a quick swipe, and no end comes when the finger leaves the
  -- window. So a move begins a new touch where none is going on. A touch belongs to one layout.
  if from and from.layout ~= layout then from.layout, from.over = layout, from.over or false end
  if value == TOUCH_START or (value == TOUCH_MOVE and not (from and now - from.at < TOUCH_GAP)) then
    local w, h = lcd.getWindowSize()
    from = setmetatable({layout = layout, x = x, y = y, w = w, h = h}, WEAK)
    -- In a smaller window the whole touch is left to Ethos, where the layout says so.
    if layout.touch == "fullscreen" and not isFullScreen(w, h) then from.over = false end
    -- The dashboard's own swipe up or down begins here as well, also where the start is missing.
    widget.gestureActive, widget.gestureTriggered = true, false
    widget.gestureStartX, widget.gestureStartY = x, y
  end
  widget.themeTouch = from
  if not from then return false end
  from.at = now
  if from.over == nil then
    local dx, dy = x - from.x, y - from.y
    local wide, high = math.abs(dx), math.abs(dy)
    if wide > TAP_MAX_TRAVEL or high > TAP_MAX_TRAVEL then from.moved = true end
    if high >= UPDOWN_MIN_DY and wide <= UPDOWN_MAX_DX or from.moved and not layout.swipe then
      from.over = false
    elseif wide >= SWIPE_MIN_DX and wide > high then
      from.over = true
      widget.themeGesture = setmetatable({layout = layout, name = "swipe", dx < 0 and "left" or "right"}, WEAK)
    end
  end
  if value == TOUCH_START then return false end
  if value == TOUCH_END then
    widget.themeTouch = nil
    if from.over == nil and not from.moved then
      if not layout.tap then return false end
      widget.themeGesture = setmetatable({layout = layout, name = "tap", from.x, from.y, from.w, from.h}, WEAK)
    end
  end
  -- over: true for a swipe that was handed on, false for a touch that is not the theme's.
  if from.over == false then return false end
  if value == TOUCH_END then widget.gestureActive = false end
  return true
end

--- Hands a recognized gesture to the layout it was made on.
function contract.deliver(gesture)
  local ok, err = pcall(gesture.layout[gesture.name], gesture[1], gesture[2], gesture[3], gesture[4])
  if not ok then print("[dashboard] theme " .. gesture.name .. " failed: " .. tostring(err)) end
end

--- Called before a paint. False when the last ones of this layout were stopped and got no further.
-- Nothing behind a stopped paint runs, the dashboard's own overlays and its armed warning included.
-- So the attempt is counted before it, and paintDone() behind the last overlay clears the count.
function contract.paintStarts(widget, key)
  paints = paints + 1
  painting[1] = widget
  -- A paint that begins at the first box, or with another layout, begins a frame. One that goes on behind a
  -- stop does not: the boxes before the one it goes on with asked for their pictures in the paints before.
  if widget.themePainting ~= key or (widget.dashboardPaintRetryIndex or 1) <= 1 or not widget.themeFrame then
    widget.themeFrame = paints
  end
  if widget.themePainting ~= key then
    widget.themePainting, widget.themePaints, widget.themePaintBox = key, 0, 0
    -- Not in a paint that goes on: the box can have failed before the one that was stopped.
    widget.themeBoxError = nil
  end
  -- A paint goes on at the box where the last one was stopped. A box that none has reached before is progress,
  -- and has all its attempts; themePaintBox is the furthest one, so that paints that take turns come to an end.
  local box = widget.dashboardPaintRetryIndex or 1
  if box > widget.themePaintBox then widget.themePaints, widget.themePaintBox = 0, box end
  widget.themePaints = widget.themePaints + 1
  return widget.themePaints <= PAINT_ATTEMPTS
end

--- Drops every layout of a theme whose paint was stopped too often.
function contract.giveUp(layouts, owners, theme)
  print("[dashboard] theme " .. theme .. " is given up, its paint was stopped too often")
  for key, owner in pairs(owners) do
    if owner == theme then layouts[key] = nil end
  end
end

function contract.paintDone(widget) widget.themePainting = nil end

--- Called for a paint of a layout that is not a contract theme's own (Default in its place, a theme without
--- a contract): the dashboard shows no picture of a suite then. `def` is the definition of the chosen theme: where
--- Default stands in for one that is written for a later contract, the pilot is told of it on this dashboard too.
function contract.paintsOther(widget, def)
  widget.themeFrame = nil
  if def then widget.themeTouchKey = nil end
  if def and contract.isLater(def.contract) then widget.themeLaterShown = true end
end

--- Called behind the paint of a layout. The next wakeup gives the phase to Default where the layout itself
--- failed (`err`), and in a theme for a later contract also where a box that fills half of the window or
--- more did (widget.themeBoxError): one for this contract gets on with the next paint, a later one may
--- never, and the screen would stay empty.
function contract.painted(widget, def, key, layout, ok, result, isStop)
  local err = not ok and not isStop(result) and tostring(result)
  if ok and result ~= false then
    -- Taps and swipes go to the layout that was painted last, and to none without them.
    widget.themeTouchKey = (layout.tap or layout.swipe) and key or nil
  elseif ok and not widget.dashboardPaintRetryIndex then
    -- Not a stop: the engine is still loading the types of the boxes.
    contract.paintDone(widget)
  end
  local later = contract.isLater(def.contract)
  -- The notice is for a dashboard that has shown such a theme, or Default in its place (paintsOther()), not for one
  -- that only had it loaded.
  if later then widget.themeLaterShown = true end
  err = err or later and widget.themeBoxError
  if err then widget.themeFailed = setmetatable({layout = layout, key = key, err = err}, WEAK) end
end

--- The contract's part of a dashboard's wakeup(), here and not there: that file is loaded from the start of the radio,
--- with every theme. `layouts` and the functions are the dashboard's.
function contract.wakeup(widget, context, layouts, setPreferences, noticeDue, replaceLayout)
  local gesture = widget.themeGesture
  if gesture then
    widget.themeGesture = nil
    -- The layout can have changed since the touch.
    if gesture.layout and widget.themeTouchKey and layouts[widget.themeTouchKey] == gesture.layout then
      context.setWidget(widget)
      setPreferences(widget, widget.themeTouchKey:match("^(.+):"))
      contract.deliver(gesture)
      widget.needsPaint = true
    end
  end
  -- A paint that Ethos stopped could not ask for the next one itself.
  if contract.makeRoom(widget) or widget.themePainting then widget.needsPaint = true end
  if noticeDue(widget) ~= widget.themeNoticeShown then widget.needsPaint = true end
  local failed = widget.themeFailed
  widget.themeFailed = nil
  if failed and failed.layout then replaceLayout(widget, failed.key, failed.layout, failed.err) end
end

return contract
