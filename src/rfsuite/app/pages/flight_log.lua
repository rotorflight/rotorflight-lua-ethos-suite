-- Tools -> Flight log (#2345): the flights in LOGS:/rfsuite/flightlog/flights.csv, under three tabs
-- as in the EdgeTX suite's flight log.
--
--   Flights   a table of the flights, newest first, a page of PAGE_ROWS at a time. `>` opens the
--             flight with its statistics.
--   Models    a table of the models with their number of flights and total time. `>` opens the
--             flights of that model alone.
--   Settings  whether flights are written at all (off by default), and the shortest flight that is
--             (lib/flight_log.shouldLog, applied in tasks/session.lua when the flight ends).
--
-- The page is locked while armed (app/menu_data.lua): reading the whole file costs RAM and CPU
-- the flight needs. The lock holds for the page's whole life, not only at the opening: arming
-- while the page is open stops the read at once, and Reload is off until the model is disarmed.
--
-- The battery tab of the EdgeTX suite follows with the pack registry (#2903).
--
-- The file is read a few lines per wakeup (lib/flight_log_reader.lua), so no single callback
-- parses it whole; the page shows a loading line until the read is done and is then built with
-- exactly the lines it needs. Back steps out of an opened flight, then out of a model's flights,
-- then leaves the page. Unsaved settings ask first, on Back and on another tab alike.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local closeKey = requireModule("app/close_key.lua")
local header = requireModule("app/header.lua")
local common = requireModule("app/diagnostics_common.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local settingsSave = requireModule("app/settings_save.lua")
local leaveConfirm = requireModule("app/leave_confirm.lua")
local flightLogReader = requireModule("lib/flight_log_reader.lua")
local pageModules = requireModule("app/page_modules.lua")

local RELEASE_KEYS = {"rfsuite.lib.flight_log_reader"}
local SHARED_KEYS = {"rfsuite.app.diagnostics_common"}

local T = {
  title = "@i18n(app.modules.flight_log.name)@",
  tabFlights = "@i18n(app.modules.flight_log.tab_flights)@",
  tabModels = "@i18n(app.modules.flight_log.tab_models)@",
  tabSettings = "@i18n(app.modules.flight_log.tab_settings)@",
  loading = "@i18n(app.modules.flight_log.loading)@",
  noFlights = "@i18n(app.modules.flight_log.no_flights)@",
  readFailed = "@i18n(app.modules.flight_log.read_failed)@",
  armedStop = "@i18n(app.modules.flight_log.armed_stop)@",
  summary = "@i18n(app.modules.flight_log.summary)@",
  colDate = "@i18n(app.modules.flight_log.col_date)@",
  colModel = "@i18n(app.modules.flight_log.col_model)@",
  colDuration = "@i18n(app.modules.flight_log.col_duration)@",
  colMah = "@i18n(app.modules.flight_log.col_mah)@",
  colFlights = "@i18n(app.modules.flight_log.col_flights)@",
  prev = "@i18n(app.modules.flight_log.prev)@",
  next = "@i18n(app.modules.flight_log.next)@",
  range = "@i18n(app.modules.flight_log.range)@",
  noStats = "@i18n(app.modules.flight_log.no_stats)@",
  writingOff = "@i18n(app.modules.flight_log.writing_off)@",
  detailDuration = "@i18n(app.modules.flight_log.d_duration)@",
  detailMah = "@i18n(app.modules.flight_log.d_mah)@",
  detailCell = "@i18n(app.modules.flight_log.d_vcel)@",
  detailHeadspeed = "@i18n(app.modules.flight_log.d_hs)@",
  detailCurrent = "@i18n(app.modules.flight_log.d_curr)@",
  detailEscTemp = "@i18n(app.modules.flight_log.d_tesc)@",
  detailBec = "@i18n(app.modules.flight_log.d_vbec)@",
  enabled = "@i18n(app.modules.flight_log.enabled)@",
  minSeconds = "@i18n(app.modules.flight_log.min_seconds)@",
  saveTitle = "@i18n(app.msg_save_settings)@",
  saveBody = "@i18n(app.msg_save_current_page)@",
  ok = "@i18n(app.btn_ok)@",
  cancel = "@i18n(app.btn_cancel)@",
}

-- Lines read per wakeup. A line is a few string operations; this keeps a step well under the
-- instruction limit of an Ethos callback.
local LINES_PER_STEP = 25
-- Flights on one page of the table.
local PAGE_ROWS = 20
-- The `>` button at the end of a row.
local BUTTON_W = 44

local TAB_FLIGHTS, TAB_MODELS, TAB_SETTINGS = "flights", "models", "settings"

local function duration(seconds)
  seconds = math.floor(tonumber(seconds) or 0)
  if seconds >= 3600 then
    return string.format("%d:%02d:%02d", math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60)
  end
  return string.format("%d:%02d", math.floor(seconds / 60), seconds % 60)
end

-- The right edge the rows end at: where the header's buttons end. The window width reaches under
-- the scrollbar, so a row button placed against it was cut off. The header takes its edge from
-- Ethos' own field slots, as app/menu_container.lua does for its tiles.
local function rightEdge(headerHandle)
  local edge = headerHandle and tonumber(headerHandle.rightEdge)
  if edge and edge > 0 then return edge end
  local width = nil
  if lcd and lcd.getWindowSize then width = lcd.getWindowSize() end
  return (tonumber(width) or 480) - 30
end

-- Column rectangles from fractions of the width left of the row's button.
local function columns(width, fractions)
  local usable = width - BUTTON_W - 8
  local list, x = {}, 0
  for i = 1, #fractions do
    local w = (i == #fractions) and (usable - x) or math.floor(usable * fractions[i])
    list[i] = {x = x, w = w}
    x = x + w
  end
  return list
end

local FLIGHT_COLUMNS = {0.38, 0.32, 0.14, 0.16}
local MODEL_COLUMNS = {0.55, 0.17, 0.28}

local function lineArea(line)
  local slots = form.getFieldSlots(line, {0})
  local slot = (slots and slots[1]) or {}
  return slot.y or 0, slot.h or 0
end

-- One table row: a text per column, and `>` at the end when `press` is given.
local function addRow(width, cols, texts, press)
  local line = form.addLine("")
  local y, h = lineArea(line)
  for i = 1, #cols do
    form.addStaticText(line, {x = cols[i].x, y = y, w = cols[i].w, h = h}, texts[i] or "", LEFT)
  end
  if press then
    form.addButton(line, {x = width - BUTTON_W, y = y, w = BUTTON_W, h = h}, {text = ">", press = press})
  end
end

local function number(value, format)
  if value == nil then return "-" end
  return string.format(format, value)
end

-- "min - max unit", with "-" for a side the line does not carry; nil when it carries neither.
local function range(values, minKey, maxKey, format, unit)
  local low, high = values[minKey], values[maxKey]
  if low == nil and high == nil then return nil end
  return number(low, format) .. " - " .. number(high, format) .. " " .. unit
end

local function open(opts)
  opts = opts or {}
  local disposed = false
  local headerHandle = nil
  local state = {tab = TAB_FLIGHTS, model = nil, flight = nil, page = 1, modelPage = 1}
  -- The model is armed, from the session the bus publishes. The subscription lasts as long as the
  -- page, so arming while the page is open is seen too.
  local armed = false
  local sessionHandler = nil
  local allReader = nil
  local modelReader = nil
  local settings, original = nil, nil
  -- Whether flights are written now; the Flights and Models tabs say so when they are not.
  local writingEnabled = settingsStore.flightLogPolicy(settingsStore.load())
  local render

  -- A reader for the log, or for one model's flights. While armed it is stopped before it reads.
  local function newReader(model)
    local reader = flightLogReader.new(nil, model and {model = model} or nil)
    if armed then reader:stop() end
    return reader
  end

  local function unsubscribeSession()
    if sessionHandler then
      bus.unsubscribe("session.update", sessionHandler)
      sessionHandler = nil
    end
  end

  allReader = newReader()

  local function closeReaders()
    allReader:close()
    if modelReader then modelReader:close() end
  end

  local function activeReader()
    if state.tab == TAB_SETTINGS then return nil end
    if state.model then return modelReader end
    return allReader
  end

  local function isDirty()
    return settings ~= nil and original ~= nil and not settingsStore.same(settings, original)
  end

  local function updateSaveEnabled()
    if headerHandle then headerHandle.setSaveEnabled(state.tab == TAB_SETTINGS and isDirty()) end
  end

  local function focusSave()
    if headerHandle and headerHandle.focusSave then headerHandle.focusSave() end
  end

  local function save()
    if disposed or not settings then return false end
    local published, baseline = settingsStore.commit(settings)
    if not published then
      settingsSave.reportFailure(focusSave)
      return false
    end
    original = baseline
    writingEnabled = settingsStore.flightLogPolicy(published)
    bus.publish("settings.update", published)
    updateSaveEnabled()
    return true
  end

  local function confirmSave()
    if not isDirty() then return end
    form.openDialog({
      title = T.saveTitle,
      message = T.saveBody,
      buttons = {
        {label = T.ok, action = function() save(); focusSave(); return true end},
        {label = T.cancel, action = function() focusSave(); return true end},
      },
      wakeup = function() end,
      paint = function() end,
      options = TEXT_LEFT,
    })
  end

  -- Runs `proceed` once unsaved settings are saved or discarded; Stay keeps the settings tab.
  local function guardSettings(proceed)
    if state.tab ~= TAB_SETTINGS or not isDirty() then
      proceed()
      return
    end
    form.openDialog(leaveConfirm.args({
      canSave = true,
      save = function() if save() then proceed() end end,
      discard = function()
        settings, original = nil, nil
        proceed()
      end,
      focus = focusSave,
    }))
  end

  local function leave()
    if disposed then return end
    disposed = true
    closeReaders()
    pageModules.releaseShared(SHARED_KEYS)
    pageModules.release(RELEASE_KEYS)
    unsubscribeSession()
    settings, original = nil, nil
    if opts.setWakeupHandler then opts.setWakeupHandler(nil) end
    if opts.setCleanupHandler then opts.setCleanupHandler(nil) end
    if opts.onBack then opts.onBack() end
  end

  local function closeModel()
    if modelReader then modelReader:close() end
    modelReader = nil
    state.model = nil
  end

  local function goBack()
    if disposed then return end
    if state.flight then
      state.flight = nil
      render()
    elseif state.model then
      closeModel()
      state.tab = TAB_MODELS
      render()
    else
      guardSettings(leave)
    end
  end

  local function switchTab(tab)
    if disposed then return end
    guardSettings(function()
      closeModel()
      state.tab = tab
      state.flight = nil
      state.page = 1
      state.modelPage = 1
      if tab == TAB_SETTINGS then
        settings = settingsStore.load()
        original = settingsStore.clone(settings)
      else
        settings, original = nil, nil
      end
      render()
    end)
  end

  local function reload()
    if disposed or state.tab == TAB_SETTINGS or armed then return end
    allReader:close()
    allReader = newReader()
    if state.model then
      modelReader:close()
      modelReader = newReader(state.model)
    end
    state.flight = nil
    state.page = 1
    state.modelPage = 1
    render()
  end

  local function openModel(name)
    closeModel()
    state.model = name
    state.tab = TAB_FLIGHTS
    state.flight = nil
    state.page = 1
    modelReader = newReader(name)
    render()
  end

  local function openFlight(row)
    state.flight = row
    render()
  end

  local function setPage(page)
    state.page = page
    render()
  end

  local function setModelPage(page)
    state.modelPage = page
    render()
  end

  local function addTabs(width)
    local tabs = {
      {id = TAB_FLIGHTS, label = T.tabFlights},
      {id = TAB_MODELS, label = T.tabModels},
      {id = TAB_SETTINGS, label = T.tabSettings},
    }
    local line = form.addLine("")
    local y, h = lineArea(line)
    local w = math.floor(width / #tabs)
    local activeButton = nil
    for i = 1, #tabs do
      local tab = tabs[i]
      local active = tab.id == state.tab
      local button = form.addButton(line, {x = (i - 1) * w, y = y, w = w - 4, h = h}, {
        text = active and ("• " .. tab.label) or tab.label,
        press = function() switchTab(tab.id) end,
      })
      if active then activeButton = button end
    end
    return activeButton
  end

  -- The pager of a table: Prev and Next move `current` through `pages`, by `goTo`.
  local function addPager(width, first, last, total, pages, current, goTo)
    local line = form.addLine("")
    local y, h = lineArea(line)
    local buttonW = math.floor(width / 4)
    local prev = form.addButton(line, {x = 0, y = y, w = buttonW, h = h}, {
      text = T.prev,
      press = function() if current() > 1 then goTo(current() - 1) end end,
    })
    form.addStaticText(line, {x = buttonW + 4, y = y, w = width - 2 * buttonW - 8, h = h},
      string.format(T.range, first, last, total), CENTERED or LEFT)
    local nextButton = form.addButton(line, {x = width - buttonW, y = y, w = buttonW, h = h}, {
      text = T.next,
      press = function() if current() < pages then goTo(current() + 1) end end,
    })
    if prev.enable then prev:enable(current() > 1) end
    if nextButton.enable then nextButton:enable(current() < pages) end
  end

  local function buildFlights(reader, width)
    local count, seconds = reader.flights, reader.seconds
    if state.model then
      local model = reader.models[state.model]
      count = model and model.flights or 0
      seconds = model and model.seconds or 0
      common.addTextLine(state.model)
    end
    if count == 0 then
      if reader.state ~= "error" then common.addTextLine(T.noFlights) end
      return
    end
    common.addTextLine(string.format(T.summary, count, duration(seconds)))

    local rows = reader.rows
    local total = #rows
    local pages = math.max(1, math.ceil(total / PAGE_ROWS))
    if state.page > pages then state.page = pages end
    local first = (state.page - 1) * PAGE_ROWS + 1
    local last = math.min(total, first + PAGE_ROWS - 1)

    local cols = columns(width, FLIGHT_COLUMNS)
    addRow(width, cols, {T.colDate, T.colModel, T.colDuration, T.colMah})
    for i = first, last do
      local row = rows[total - i + 1]
      addRow(width, cols, {
        row.date .. " " .. string.sub(row.time, 1, 5),
        row.model,
        duration(row.seconds),
        row.mah and tostring(math.floor(row.mah + 0.5)) or "-",
      }, function() openFlight(row) end)
    end
    if total > PAGE_ROWS then
      addPager(width, first, last, total, pages, function() return state.page end, setPage)
    end
  end

  local function buildModels(reader, width)
    if reader.flights == 0 then
      if reader.state ~= "error" then common.addTextLine(T.noFlights) end
      return
    end
    common.addTextLine(string.format(T.summary, reader.flights, duration(reader.seconds)))

    -- Paged like the flights: one callback renders at most PAGE_ROWS models, so a long list of
    -- models cannot exceed the callback's instruction limit.
    local models = reader:modelList()
    local total = #models
    local pages = math.max(1, math.ceil(total / PAGE_ROWS))
    if state.modelPage > pages then state.modelPage = pages end
    local first = (state.modelPage - 1) * PAGE_ROWS + 1
    local last = math.min(total, first + PAGE_ROWS - 1)

    local cols = columns(width, MODEL_COLUMNS)
    addRow(width, cols, {T.colModel, T.colFlights, T.colDuration})
    for i = first, last do
      local model = models[i]
      addRow(width, cols, {model.model, tostring(model.flights), duration(model.seconds)},
        function() openModel(model.model) end)
    end
    if total > PAGE_ROWS then
      addPager(width, first, last, total, pages, function() return state.modelPage end, setModelPage)
    end
  end

  local function buildFlight(row)
    common.addTextLine(row.date .. " " .. row.time)
    common.addValueLine(T.colModel, row.model)
    common.addValueLine(T.detailDuration, duration(row.seconds))
    local values, any = flightLogReader.parseDetail(row.text)
    if not any then
      common.addTextLine(T.noStats)
      return
    end
    if values.mah then common.addValueLine(T.detailMah, string.format("%.0f mAh", values.mah)) end
    local function pair(label, minKey, maxKey, format, unit)
      local text = range(values, minKey, maxKey, format, unit)
      if text then common.addValueLine(label, text) end
    end
    pair(T.detailCell, "vcel_min", "vcel_max", "%.2f", "V")
    -- "%.0f", not "%d": a value read from the file can be fractional, and "%d" refuses those.
    for profile = 1, 3 do
      pair(string.format(T.detailHeadspeed, profile), "hs" .. profile .. "_min", "hs" .. profile .. "_max", "%.0f", "rpm")
    end
    pair(T.detailCurrent, "curr_min", "curr_max", "%.1f", "A")
    pair(T.detailEscTemp, "tesc_min", "tesc_max", "%.0f", "°C")
    pair(T.detailBec, "vbec_min", "vbec_max", "%.2f", "V")
  end

  local function buildSettings()
    form.addBooleanField(form.addLine(T.enabled), nil,
      function() return settings ~= nil and settings.flightlog ~= nil and settings.flightlog.enabled ~= false end,
      function(value)
        if not settings then return end
        settings.flightlog = settings.flightlog or {}
        settings.flightlog.enabled = value == true
        updateSaveEnabled()
      end)
    local field = form.addNumberField(form.addLine(T.minSeconds), nil, 0, 600,
      function()
        return settings and settings.flightlog and tonumber(settings.flightlog.min_seconds) or 0
      end,
      function(value)
        if not settings then return end
        settings.flightlog = settings.flightlog or {}
        settings.flightlog.min_seconds = math.floor(tonumber(value) or 0)
        updateSaveEnabled()
      end)
    if field and field.suffix then field:suffix("s") end
  end

  render = function()
    if disposed then return end
    form.clear()
    headerHandle = header.build(T.title, {
      onBack = goBack,
      onSave = confirmSave,
      onReload = reload,
      -- Back from a model or a flight steps up inside the page (app/header.lua).
      info = state.flight == nil and state.model == nil,
    })
    if headerHandle.setReloadEnabled then headerHandle.setReloadEnabled(state.tab ~= TAB_SETTINGS and not armed) end
    updateSaveEnabled()

    local width = rightEdge(headerHandle)
    local activeButton = addTabs(width)
    if state.tab == TAB_SETTINGS then
      buildSettings()
    else
      -- Writing is off by default, so an empty log most often means it was never switched on.
      if not writingEnabled and not state.flight then common.addTextLine(T.writingOff) end
      local reader = activeReader()
      if reader.state == "open" then
        common.addTextLine(T.loading)
      elseif reader.state == "stopped" and not state.flight then
        common.addTextLine(T.armedStop)
      else
        if reader.state == "error" then common.addTextLine(T.readFailed) end
        if state.flight then
          buildFlight(state.flight)
        elseif state.tab == TAB_MODELS then
          buildModels(reader, width)
        else
          buildFlights(reader, width)
        end
      end
    end
    if activeButton and activeButton.focus then activeButton:focus() end
  end

  render()

  if opts.setEventHandler then
    opts.setEventHandler(function(category, value)
      if closeKey.shouldHandleClose(category, value) then
        goBack()
        return true
      end
      return false
    end)
  end

  -- Subscribed after the first render: the bus may replay the latest session at once, and the
  -- handler re-renders.
  sessionHandler = bus.subscribe("session.update", function(snapshot)
    if disposed then return end
    local nowArmed = snapshot ~= nil and snapshot.isArmed == true
    if nowArmed == armed then return end
    armed = nowArmed
    if armed then
      allReader:stop()
      if modelReader then modelReader:stop() end
    end
    render()
  end)

  if opts.setWakeupHandler then
    opts.setWakeupHandler(function()
      if disposed or armed then return end
      local reader = activeReader()
      if reader and reader.state == "open" and reader:step(LINES_PER_STEP) then render() end
    end)
  end

  if opts.setCleanupHandler then
    opts.setCleanupHandler(function()
      disposed = true
      closeReaders()
      unsubscribeSession()
      settings, original = nil, nil
    end)
  end
end

return {open = open}
