-- Checks what widgets/dashboard/theme_contract.lua promises a dashboard theme that says
-- `contract = 1` (docs/dashboard-theme-contract.md), on the real dashboard widget.
--
-- Run it from anywhere:
--     lua5.4 bin/theme_contract/verify_theme_contract.lua [--self-test]
--
-- The themes are written below and served from SCRIPTS:/rfsuite.user/dashboard. The widget runs on
-- bin/perf/instruction_harness.lua's Ethos stubs. Two things Ethos does are played with coroutines:
-- a paint it stops at the instruction limit never goes on, and a wakeup it pauses goes on after
-- other callbacks have run.
--
-- --self-test takes out one piece at a time and requires a check to go red for each.

local DIR = arg[0]:match("^(.*)[/\\]") or "."
local USER = "SCRIPTS:/rfsuite.user/dashboard/"
local CONTRACT, DASHBOARD, PAGE = "widgets/dashboard/theme_contract.lua", "widgets/dashboard.lua", "app/pages/settings_dashboard_settings.lua"
local THEMES, DECLARED, ENGINE = "app/pages/settings_dashboard_theme.lua", "app/declared_contract.lua", "widgets/dashboard/engine.lua"
local WRAPPER = "widgets/dashboard/lib/wrapper_factory.lua"
local PROFILE = "lib/battery_profile_index.lua"

-- name, file, text taken out, text put in
local MUTATIONS = {
  {"the declaration", DASHBOARD, 'if def and type(def.contract) == "number" then', "if def then def.contract = 1"},
  {"the declaration on the settings page", PAGE, "    if declared then\n      -- A theme with a contract takes", "    if true then declared = 1\n      -- A theme with a contract takes"},
  {"a load from before the caches were emptied", DASHBOARD, "if clears ~= themeClears then return loadThemeDef(theme) end", ""},
  {"a failed load from before the caches were emptied", DASHBOARD, "if clears ~= themeClears then return", "if def and clears ~= themeClears then return"},
  {"a touch that keeps no layout", CONTRACT, 'local WEAK = {__mode = "v"}', "local WEAK = {}"},
  {"the later contract", CONTRACT, 'return type(declared) == "number" and declared > CONTRACT end', "return false end"},
  {"telling once", CONTRACT, "if told[theme] or not", "if not"},
  {"one notice behind a tool", DASHBOARD, "  themeContract = nil\n", "  themeContract = nil\n  laterThemes = {}\n"},
  {"the end of the notice", CONTRACT, "if told.till and clock() >= told.till then", "if false then"},
  {"the time from the first paint", CONTRACT, "told[theme], told.due, told.till = true, true, nil", "told[theme], told.due, told.till = true, true, clock() + NOTICE_SECONDS"},
  {"ten seconds for each theme", CONTRACT, "told[theme], told.due, told.till = true, true, nil", "told[theme], told.due = true, true"},
  {"an arm state that was read", CONTRACT, "widget.isArmed == false and", "widget.isArmed ~= true and"},
  {"the ground", CONTRACT, 'widget.flightmodeState ~= "inflight" and', ""},
  {"a warning before the notice", CONTRACT, "and alert == nil", ""},
  {"the bar of the Lua files before the notice", CONTRACT, "and not (widget.luacNotice and widget.luacNotice.notice)", ""},
  {"the toolbar before the notice", CONTRACT, "widget.toolbarVisible or", ""},
  {"fewer words where they do not fit", CONTRACT, "if lcd.getTextSize(text) > w then", "if false then"},
  {"the paint for the notice", CONTRACT, "if noticeDue(widget) ~= widget.themeNoticeShown then widget.needsPaint = true end", ""},
  {"the paint behind the notice", CONTRACT, "noticeDue(widget) ~= widget.themeNoticeShown", "noticeDue(widget) and not widget.themeNoticeShown"},
  {"Default for a layout that fails", DASHBOARD, "replaceLayout(widget, key, layout, result) end", "error(result, 0) end"},
  {"the error of a theme without a contract", DASHBOARD, "if not themeSuites[theme] or stateOwners[key] ~= theme then return step(widget, layout, w, h) end", ""},
  {"another dashboard that goes", DASHBOARD, "  clearThemeCache()\n  repaintAll()\n", "  clearThemeCache()\n"},
  {"another dashboard that loads the themes anew", DASHBOARD, "  repaintAll()\n  resetDashboardPrewarm(widget)\n", "  resetDashboardPaintRetry(widget)\n  requestPaint(widget)\n  resetDashboardPrewarm(widget)\n"},
  {"a layout that fails behind a tool", DASHBOARD, "if contract and contract.replace(", "if themeContract.replace("},
  {"a tap that goes on behind a tool", CONTRACT, "if contract.makeRoom(widget) or", "if package.loaded['rfsuite.widgets.dashboard.theme_contract'].makeRoom(widget) or"},
  {"the toolbar's own stops", DASHBOARD, "if widget.toolbarVisible or widget.infoPanelVisible or widget.batteryPicker then widget.themePaints", "if widget.infoPanelVisible or widget.batteryPicker then widget.themePaints"},
  {"the info panel's own stops", DASHBOARD, "if widget.toolbarVisible or widget.infoPanelVisible or widget.batteryPicker then widget.themePaints", "if widget.toolbarVisible or widget.batteryPicker then widget.themePaints"},
  {"the battery choice's own stops", DASHBOARD, "if widget.toolbarVisible or widget.infoPanelVisible or widget.batteryPicker then widget.themePaints", "if widget.toolbarVisible or widget.infoPanelVisible then widget.themePaints"},
  {"asking again behind the info panel", DASHBOARD, "or widget.batteryPicker then widget.themePaints = 0 end", "or widget.batteryPicker then widget.themePainting = nil end"},
  {"a load that goes on under the tool", DASHBOARD, "    if appRunning then\n      -- Ethos", "    if false then\n      -- Ethos"},
  {"the layout that failed", CONTRACT, "if failed and failed.layout then replaceLayout(widget, failed.key, failed.layout, failed.err) end",
    'if failed then local key = failed.key:match("^(.+:)") .. (widget.flightmodeState or "preflight") replaceLayout(widget, key, layouts[key], failed.err) end'},
  {"an error under the tool", DASHBOARD, "      if ok or isInstructionBudgetError(prepared) then return end\n", "      do return end\n"},
  {"what is let go before that error", DASHBOARD, "      markForRebuild(widget)\n      releaseDashboardModules()\n", "      if not ok then error(prepared, 0) end\n      markForRebuild(widget)\n      releaseDashboardModules()\n"},
  {"the word on a manifest that failed meanwhile", DASHBOARD, "  if not def then print(", "  if not def and clears == themeClears then print("},
  {"the word on a manifest that fails on the settings page", DECLARED, '    print("[settings] " .. dir .. "/init.lua failed: " .. tostring(manifest))\n', ""},
  {"a suite for a theme whose manifest fails", DECLARED, "    return 0\n", "    return nil\n"},
  {"the types of the boxes behind the release", ENGINE, "while pendingTypeCursor <= #pendingTypeQueue and", "while pendingTypeCursor <= count and"},
  {"the word on a layout that failed under the tool", DASHBOARD, '  print("[dashboard] theme " .. key .. " failed: " .. tostring(err))\n', ""},
  {"an error in a box's wakeup", ENGINE, "      box._dashboardFailed = tostring(result)\n", ""},
  {"a type the suite has not got", ENGINE, '      box._dashboardFailed = "no box of the type " .. tostring(box.type)\n', ""},
  {"a subtype the suite has not got", WRAPPER, '                box._dashboardFailed = "no box of the subtype " .. tostring(subtype)\n', ""},
  {"a failure that is over", WRAPPER, "        box._dashboardFailed = nil\n", ""},
  {"Default for an empty screen", CONTRACT, "local failed = widget.themeFailed", "local failed = nil"},
  {"a small box that fails", ENGINE, "if widget and rect.w * rect.h * 2 >= preparedW * preparedH then", "if widget then"},
  {"a box that fails in a theme for this contract", CONTRACT, "err = err or later and widget.themeBoxError", "err = err or widget.themeBoxError"},
  {"a box that failed before the one that was stopped", CONTRACT, "    widget.themeBoxError = nil\n  end\n", "  end\n  widget.themeBoxError = nil\n"},
  {"a layout that fails in the paint", CONTRACT, "local err = not ok and not isStop(result) and tostring(result)", "local err = false"},
  {"every dashboard from its first box", DASHBOARD, "  for widget in pairs(liveWidgets) do\n    resetDashboardPaintRetry(widget)\n    requestPaint(widget)\n  end", ""},
  {"a configure.lua that does not load", PAGE, "local ok, result = pcall(function() return assert(loadfile(theme.configure))(suite) end)", "local ok, result = true, assert(loadfile(theme.configure))(suite)"},
  {"a settings page that ends early", PAGE, "complete, err = pcall(themeModule.configure)", "themeModule.configure()"},
  {"no saving of half a page", PAGE, "headerHandle.setSaveEnabled(complete)", "headerHandle.setSaveEnabled(true)"},
  {"telling where the theme is chosen", THEMES, "  if not later then return end", ""},
  {"telling of a later contract alone", DECLARED, "return contract, suite ~= nil and contract > suite", "return contract, true"},
  {"the version from theme_contract.lua", DECLARED, 'version = tonumber(line:match("^local CONTRACT = (%d+)%s*$"))', "version = 9"},
  {"no module compiled for the version", THEMES, 'local _, later = assert(loadfile("app/declared_contract.lua"))()(dir)',
    'local declared = assert(loadfile("app/declared_contract.lua"))()(dir) local later = declared and assert(loadfile("widgets/dashboard/theme_contract.lua"))().isLater(declared)'},
  {"other themes' manifests on the settings page", DECLARED, [[not line:find("^%s*%-%-") and line:find("%f[%w_]contract%f[^%w_]") ~= nil]], "true"},
  {"a declaration over two lines", DECLARED, [["%f[%w_]contract%f[^%w_]"]], [["contract%s*="]]},
  {"the first line that names it", DECLARED, "while line and not named do", "while line do"},
  {"manifests that only speak of a contract", DECLARED, [[not line:find("^%s*%-%-") and]], ""},
  {"a failure of another phase", DASHBOARD, "  widget.themePainting, widget.themeTouchKey = nil, nil\n", "  widget.themePainting, widget.themeTouchKey, widget.themeFailed = nil, nil, nil\n"},
  {"a number on the settings page", DECLARED, 'if type(contract) ~= "number" then return nil end', "if not contract then return nil end"},
  {"no argument for other themes", DASHBOARD, "if themeSuites[theme] then return themeSuites[theme] end", "return themeSuites[theme]"},
  {"handing over suite", DASHBOARD, "pcall(chunk, ...)", "pcall(chunk)", noSuite = true},
  {"keeping a loaded file", CONTRACT, "if modules[file] == nil then modules[file] = module end", ""},
  {"the first result stands", CONTRACT, "if modules[file] == nil then modules[file] = module end", "modules[file] = module"},
  {"a flight that goes on without a link", CONTRACT, 'if armed and widget.isArmed == nil then mode', "if false then mode"},
  {"the session's memory of the arm state", DASHBOARD, "widget.sessionArmed = snapshot.armedUnconfirmed == true", ""},
  {"an arm state that was not read", CONTRACT, "armed or widget.isArmed ~= nil", "true"},
  {"the active battery profile", PROFILE, "if profileCapacity and profileCapacity > 0 then", "if false then"},
  {"the counted cells", CONTRACT, "if cells == nil or cells <= 0 then cells = tonumber(widget.telemetryCellCount) end", ""},
  {"state before the files load", DASHBOARD, "if themeSuites[theme] then\n        dashboardContext", "if false then\n        dashboardContext"},
  {"the first layout stands", DASHBOARD, "if stateDefs[key] then return stateDefs[key] end\n  stateDefs", "stateDefs"},
  {"a flight that goes on behind a lost link", CONTRACT, "if armed and widget.isArmed == nil then mode", 'if armed and mode == "offline" then mode'},
  {"room only behind the collection", CONTRACT, "  if roomWanted then\n    for", "  if roomWanted then\n    roomWanted = false\n    for"},
  {"a dropped theme's layout", DASHBOARD, "if suite and themeSuites[themeKey(theme)] ~= suite then return stateDef end", ""},
  {"the logo's ground", CONTRACT, 'scheme == "dark" and "light" or "dark"', 'scheme == "dark" and "dark" or "light"'},
  {"a picture without room", CONTRACT, "picture:width() == 0", "false"},
  {"collecting for a picture", CONTRACT, 'collectgarbage("collect")', ""},
  {"room from other phases", CONTRACT, "if not shown(entry) then", "if false then"},
  {"the pictures of this paint", CONTRACT, "if not shown(entry) then", "if true then"},
  {"the frame a stopped paint goes on with", CONTRACT, "or (widget.dashboardPaintRetryIndex or 1) <= 1 or", "or true or"},
  {"room from a dashboard that is not seen", DASHBOARD, "    if themeContract then themeContract.paintsOther(widget) end\n    return", "    return"},
  {"suite.state for a theme with a contract alone", DASHBOARD, "if themeContract and themeSuites[theme] then themeContract.refresh(widget, lastHelicopter) end", "if themeContract then themeContract.refresh(widget, lastHelicopter) end"},
  {"no layout from before a tool opened", DASHBOARD, "  if clears ~= themeClears then return stateDef end\n", ""},
  {"the notice where the theme was shown", CONTRACT, "widget.themeLaterShown == true and", ""},
  {"asking for a paint with the picture", CONTRACT, "contract.makeRoom(widget) or", ""},
  {"a paint of every dashboard behind it", CONTRACT, "rooms ~= (widget.themeRooms or 0)", "rooms ~= (contract.seen or 0) contract.seen = rooms"},
  {"asking twice in one paint", CONTRACT, "asked[file] and roomWanted or", ""},
  {"the first manifest stands", DASHBOARD, "if themeDefs[theme] then return themeDefs[theme] end\n  if clears", "if clears"},
  {"a pause between two tries", CONTRACT, "clock() + PICTURE_RETRY", "0"},
  {"another try later", CONTRACT, "clock() + PICTURE_RETRY", "math.huge"},
  {"a move that begins a touch", CONTRACT, "(value == TOUCH_MOVE and not (from and now - from.at < TOUCH_GAP))", "false"},
  {"an end to a touch that got lost", CONTRACT, "(from and now - from.at < TOUCH_GAP)", "from"},
  {"moves for a dashboard that is not seen", CONTRACT, "widget.infoPanelVisible or not lcd.isVisible() then", "widget.infoPanelVisible then"},
  {"up and down stay the suite's", CONTRACT, "high >= UPDOWN_MIN_DY and wide <= UPDOWN_MAX_DX or", ""},
  {"one swipe for each gesture", CONTRACT, "if from.over == nil then", "if true then"},
  {"no tap behind a swipe", CONTRACT, "if from.over == nil and not from.moved then", "if true then"},
  {"a touch on one layout alone", CONTRACT, "if from and from.layout ~= layout then from.layout, from.over = layout, from.over or false end", ""},
  {"where a touch began on another layout", CONTRACT, "then from.layout, from.over = layout, from.over or false end", "then from = nil end"},
  {"a swipe that was handed over on another layout", CONTRACT, "from.over = layout, from.over or false end", "from.over = layout, false end"},
  {"the toolbar over a theme", CONTRACT, "if widget.toolbarVisible or widget.infoPanelVisible or not lcd.isVisible() then widget", "if not lcd.isVisible() then widget"},
  {"taps and swipes in full screen alone", CONTRACT, 'if layout.touch == "fullscreen" and', "if false and"},
  {"the word for full screen alone", CONTRACT, 'if layout.touch == "fullscreen" and', "if"},
  {"the window of a touch that begins", CONTRACT, "local w, h = lcd.getWindowSize()", "local w, h = widget.dashboardWindowW, widget.dashboardWindowH"},
  {"a touch that Ethos was left", CONTRACT, "isFullScreen(w, h) then from.over = false end", "isFullScreen(w, h) then from = nil end"},
  {"the size of the window for a tap", CONTRACT, "from.x, from.y, from.w, from.h}", "from.x, from.y}"},
  {"the place a swipe up or down began at", CONTRACT, "    widget.gestureStartX, widget.gestureStartY = x, y\n", ""},
  {"the last helicopter without a link", DASHBOARD, "if widget.connected or widget.modelStats then", "if true then"},
  {"nothing of the last helicopter for the next one", DASHBOARD, "if widget.connected or widget.modelStats then", "if widget.modelStats then"},
  {"the last helicopter behind a tool", DASHBOARD, "  themeContract = nil\n", "  themeContract = nil\n  lastHelicopter = {}\n"},
  {"resetting the flight without a link", DASHBOARD, "  lastHelicopter.timerLive = 0\n", ""},
  {"the unit of the link", CONTRACT, 'if name == "link" and lastHelicopter and lastHelicopter.linkQualityIsPercent then', "if false then"},
  {"the last helicopter for a dashboard on another screen", DASHBOARD, "local last = lastHelicopter", "if not lcd.isVisible() then return end local last = lastHelicopter"},
  {"the timer of a flight that is held", DASHBOARD, "if widget.connected or widget.timerLive > 0 then last", "if widget.connected or widget.modelStats then last"},
  {"a timer that falls to 0", DASHBOARD, "if widget.connected or widget.timerLive > 0 then last", "if true then last"},
  {"what the dashboard itself knows of a helicopter", CONTRACT, "if widget.connected == true or not last then", "if not last then"},
  {"the last dashboard that goes", DASHBOARD, "  if next(liveWidgets) == nil then lastHelicopter = {} end\n", ""},
  {"another dashboard that stays", DASHBOARD, "if next(liveWidgets) == nil then lastHelicopter = {} end", "lastHelicopter = {}"},
  {"a battery profile from 1", CONTRACT, 'if name == "battery_profile" then', "if false then"},
  {"handing a gesture over", CONTRACT, "      contract.deliver(gesture)\n", ""},
  {"the layout a gesture was made on", CONTRACT, "layouts[widget.themeTouchKey] == gesture.layout then", "true then"},
  {"counting stopped paints", CONTRACT, "return widget.themePaints <= PAINT_ATTEMPTS", "return true"},
  {"asking again after a stopped paint", CONTRACT, "or widget.themePainting then", "then"},
  {"Default from its first box", DASHBOARD, "    repaintAll()\n    return false", "    return false"},
  {"a stop behind the theme", DASHBOARD, "  local ok, result = pcall(dashboardEngine.paint, widget, def, sdef, state, w, h)\n",
    "  local ok, result = pcall(dashboardEngine.paint, widget, def, sdef, state, w, h)\n  if themeContract then themeContract.paintDone(widget) end\n"},
  {"the armed warning", DASHBOARD, "if widget.isArmed ~= true then return end", "if true then return end"},
  {"Default in its place", DASHBOARD, "loaded = loadStateDef(dashboardThemes.DEFAULT_KEY, state)", "loaded = {boxes = {}}"},
  {"write() on the settings page", PAGE, "      local ok, err = pcall(themeModule.write)", "      local ok, err = true, nil"},
  {"an error in write()", PAGE, "      local ok, err = pcall(themeModule.write)", "      local ok, err = true, themeModule.write()"},
  {"taking back what write() set", PAGE, "        ensureDashboardContext().widgets.dashboard.setPreferences(settingsStore.dashboardTheme(settings, key))\n", ""},
  {"telling that write() failed", PAGE, "        settingsSave.reportFailure()\n        return", "        return"},
  {"back to the themes behind a Reload", PAGE, "          open(opts)\n        end\n        form.openDialog", "        end\n        form.openDialog"},
  {"no focus for a page that is gone", PAGE, "          headerHandle = nil\n", ""},
  {"the notice over Default", CONTRACT, "  if def and contract.isLater(def.contract) then widget.themeLaterShown = true end\n", ""},
  {"telling that a page did not open", PAGE, "          message = NOT_OPENED,", "          message = nil,"},
  {"a paint that got through", CONTRACT, "function contract.paintDone(widget) widget.themePainting = nil end", "function contract.paintDone() end"},
  {"paints that take turns", CONTRACT, "if box > widget.themePaintBox then", "if box ~= widget.themePaintBox then"},
  {"a paint that gets on", CONTRACT, "if box > widget.themePaintBox then widget.themePaints, widget.themePaintBox = 0, box end", "widget.themePaintBox = box"},
  {"all attempts for a box that was reached", CONTRACT, "widget.themePaints, widget.themePaintBox = 0, box end", "widget.themePaints, widget.themePaintBox = math.max(widget.themePaints - 1, 0), box end"},
  {"its own settings for each theme", CONTRACT, "if not settings then", "if false then"},
  {"the settings page's own values", CONTRACT, "if not settings then", "if true then"},
  {"settings that were changed", CONTRACT, "if widget.dashboardPrefsTheme then", "if widget.dashboardPrefsTheme and not preferences[widget.dashboardPrefsTheme] then"},
  {"saving only on the settings page", CONTRACT, "settings and dashboard.savePreference or nil", "dashboard.savePreference"},
  {"suite for the settings page", PAGE, "return assert(loadfile(theme.configure))(suite) end", "return assert(loadfile(theme.configure))() end"},
  {"a panel's stop that leaves the paint open", DASHBOARD, "        if themeContract then themeContract.paintDone(widget) end\n        drawFocusFrame(w, h)\n        requestPaint(widget)\n        return", "        drawFocusFrame(w, h)\n        requestPaint(widget)\n        return"},
}

-- The text of a file, with line endings as the suite has them.
local function readSource(path)
  local f = assert(io.open(path, "r"))
  local source = f:read("a"):gsub("\r\n", "\n")
  f:close()
  return source
end

-- The text of a file without its piece: the text, or nil and what is wrong with the mutation.
local function mutatedSource(mutation, path)
  local source = readSource(path)
  local from, to = source:find(mutation[3], 1, true)
  if not from then return nil, "the text to take out is not in " .. mutation[2] end
  return source:sub(1, from - 1) .. mutation[4] .. source:sub(to + 1)
end

-- The chunk of a file without its piece: the chunk, or nil and what is wrong with the mutation.
local function mutated(mutation, path)
  local source, wrong = mutatedSource(mutation, path)
  if not source then return nil, wrong end
  return load(source, "@" .. mutation[2])
end

if arg[1] ~= "--run" then
  local lua = os.getenv("LUA") or arg[-1] or "lua5.4"
  -- A run has reached its end when it exits with 0 and its last word is DONE. A mutation whose
  -- expected failure is that the theme gets no suite (noSuite) may end at NO-SUITE-END instead.
  local function reachedEnd(text, code, mutation)
    if code ~= 0 then return false, "exit " .. tostring(code) end
    local last = text:match("(%S+)%s*$")
    if last == "DONE" then return true end
    if last == "NO-SUITE-END" and mutation and mutation.noSuite then return true end
    return false, "did not reach the end"
  end
  local function run(index, quiet)
    local pipe = assert(io.popen(string.format('%s "%s" --run %d 2>&1', lua, arg[0], index)))
    local text = pipe:read("a")
    local _, _, code = pipe:close()
    local checks, failed = 0, 0
    for flag, label in text:gmatch("CHECK (%d) ([^\n]*)") do
      checks = checks + 1
      if flag == "0" then failed = failed + 1 end
      if not quiet then print((flag == "1" and "  ok    " or "  FAIL  ") .. label) end
    end
    local ended, why = reachedEnd(text, code, MUTATIONS[index])
    if not ended then
      -- Under a mutation only a run that reached its end counts: a check that went red before a
      -- crash proves nothing, so that is no detection either.
      if quiet then return 0, checks, why end
      print("  FAIL  " .. why .. "\n" .. text:sub(-800))
      return failed + 1, checks
    end
    return failed, checks
  end
  print("Dashboard theme contract:")
  local failed, checks = run(0)
  print(string.format("\n%d checks, %d failed", checks, failed))
  if failed > 0 then os.exit(1) end
  if arg[1] == "--self-test" then
    print("\nSelf-test (each piece taken out must turn a check red):")
    local missed = 0
    for i, mutation in ipairs(MUTATIONS) do
      -- Looked at before the run: there the dashboard's own pcall() would turn it into checks that fail.
      local chunk, wrong = mutated(mutation, DIR .. "/../../src/rfsuite/" .. mutation[2])
      local red, why = 0, nil
      if chunk then red, _, why = run(i, true) end
      if wrong then print("  " .. wrong) end
      if why then print("        run " .. why) end
      print(string.format("  %s  without %s: %d red", red > 0 and "ok  " or "FAIL", mutation[1], red))
      if red == 0 then missed = missed + 1 end
    end
    if missed > 0 then os.exit(1) end
    print("\nself-test passed")
  end
  os.exit(0)
end

local mutation = MUTATIONS[tonumber(arg[2])]
local H = dofile(DIR .. "/../perf/instruction_harness.lua")
local function check(ok, label, detail)
  H.print(string.format("CHECK %d %s%s", ok and 1 or 0, label, not ok and detail ~= nil and " (" .. tostring(detail) .. ")" or ""))
end

-- ---------------------------------------------------------------------------
-- The themes
-- ---------------------------------------------------------------------------
T = {}   -- what the themes report
local MANIFEST = 'T.initArgs = select("#", ...) if T.pauseInit then T.pauseInit = false coroutine.yield() elseif T.inits then T.inits = T.inits + 1 end return {contract = 1, preflight = "ground.lua", inflight = "flight.lua", postflight = "ground.lua", armed_badge = "left"}'
local FILES = {
  ["plain/init.lua"] = 'T.initArgs = select("#", ...) return {suite = 5, stopped = true, preflight = "ground.lua", inflight = "ground.lua", postflight = "ground.lua"}',
  ["plain/ground.lua"] = 'T.plain = select("#", ...) T.drawn = "plain" return {boxes = {}, tap = function() T.plainTap = true end}',
  ["words/init.lua"] = '-- a later one, contract = 1\nT.wordsInit = true return {preflight = "ground.lua"}',
  ["words/configure.lua"] = 'T.wordsConfigure = select("#", ...) return {configure = function() end}',
  ["other-kind/init.lua"] = 'local contract = 1 return {contract = "none", preflight = "ground.lua"}',
  ["lines/init.lua"] = 'return {\n  name = "A--B", contract = -- the first\n    1,\n  preflight = "ground.lua",\n}',
  ["lines/configure.lua"] = 'T.linesSuite = ... return {configure = function() end}',
  ["apart/init.lua"] = 'return {\n  contract\n    = 1,\n  preflight = "ground.lua",\n}',
  ["apart/configure.lua"] = 'T.apartSuite = ... return {configure = function() end}',
  ["quoted/init.lua"] = 'return {["contract"] = 1, preflight = "ground.lua"}',
  ["quoted/configure.lua"] = 'T.quotedSuite = ... return {configure = function() end}',
  ["late/init.lua"] = 'return {contract = 1, preflight = "ground.lua", inflight = "ground.lua", postflight = "ground.lua"}',
  ["late/ground.lua"] = 'local suite = ... if T.pauseLate then T.pauseLate = false coroutine.yield() end T.lateSetting = suite.getPreference("v") return {boxes = {}}',
  ["other-kind/configure.lua"] = 'T.otherKind = select("#", ...) return {configure = function() end}',
  ["later/init.lua"] = 'return {contract = 2, preflight = "ground.lua", inflight = "ground.lua", postflight = "ground.lua"}',
  ["later/ground.lua"] = [[
    T.later = ...
    return {boxes = {{type = "func", col = 1, row = 1, paint = function()
      if T.empty then T.later.somethingNew() end
      T.laterPaints = (T.laterPaints or 0) + 1
    end}, {type = "func", x = 0, y = 0, w = 9, h = 9, paint = function()
      T.small = (T.small or 0) + 1
      if T.stopSmall then T.stopSmall = false coroutine.yield() end
      if T.smallFails then T.later.somethingNew() end
    end}}}]],
  ["fails/init.lua"] = 'return {contract = 1, preflight = "ground.lua", inflight = "flight.lua", postflight = "ground.lua"}',
  ["fails/ground.lua"] = "return {boxes = {}}",
  ["later2/init.lua"] = 'return {contract = 3, preflight = "ground.lua", inflight = "ground.lua", postflight = "ground.lua"}',
  ["later2/ground.lua"] = "return {boxes = {}}",
  ["wakes/init.lua"] = 'return {contract = 2, preflight = "ground.lua"}',
  ["wakes/ground.lua"] = 'local suite = ... return {boxes = {{type = "func", col = 1, row = 1, wakeup = function() return suite.somethingNew() end, paint = function() end}}}',
  ["subkind/init.lua"] = 'return {contract = 2, preflight = "ground.lua"}',
  ["subkind/ground.lua"] = 'local boxes = {{type = "text", subtype = "something_new", col = 1, row = 1, wakeupinterval = 0.5}} for i = 2, 9 do boxes[i] = {type = "func", x = 0, y = 0, w = 9, h = 9} end return {boxes = boxes}',
  ["once/init.lua"] = 'return {contract = 2, preflight = "ground.lua"}',
  ["once/ground.lua"] = 'return {boxes = {{type = "func", col = 1, row = 1, wakeup = function() if not T.woken then T.woken = true error("not yet") end end, paint = function() T.oncePaints = (T.oncePaints or 0) + 1 end}}}',
  ["inch/init.lua"] = [[return {name = '6" Rotor', contract = 1, preflight = "ground.lua"}]],
  ["inch/configure.lua"] = 'T.inchSuite = ... return {configure = function() end}',
  ["keyed/init.lua"] = 'return {["contract"] = 1, preflight = "ground.lua"}',
  ["keyed/configure.lua"] = 'T.keyedSuite = ... return {configure = function() end}',
  ["slow/init.lua"] = 'return {preflight = "ground.lua", inflight = "ground.lua", postflight = "ground.lua"}',
  ["slow/ground.lua"] = [[
    T.slowRuns = (T.slowRuns or 0) + 1
    local run = T.slowRuns
    if T.pauseSlow then T.pauseSlow = false coroutine.yield() end
    return {boxes = {{type = "func", col = 1, row = 1, paint = function() T.slowDrawn = run end}}}]],
  ["both/init.lua"] = 'return {contract = 2, preflight = "ground.lua", inflight = "flight.lua", postflight = "ground.lua"}',
  ["both/ground.lua"] = 'local suite = ... return {boxes = {{type = "func", col = 1, row = 1, paint = function() if T.empty then suite.somethingNew() end end}}}',
  ["both/flight.lua"] = 'local suite = ... return {boxes = function() return suite.somethingNew() end}',
  ["kind/init.lua"] = 'return {contract = 2, preflight = "ground.lua"}',
  ["kind/ground.lua"] = 'return {boxes = {{type = "something_new", col = 1, row = 1}}}',
  ["fails/flight.lua"] = 'local suite = ... return {boxes = function() T.asked = (T.asked or 0) + 1 if T.pauseBoxes then T.pauseBoxes = false coroutine.yield() end return suite.somethingNew() end}',
  ["taps/init.lua"] = 'return {contract = 1, preflight = "ground.lua"}',
  ["taps/ground.lua"] = 'local suite = ... return {boxes = {{type = "func", col = 1, row = 1, paint = function() T.drawn = suite end}}, tap = function() suite.load("page.lua") end}',
  ["taps/page.lua"] = "if T.pausePage then T.pausePage = false coroutine.yield() end return {}",
  ["full/init.lua"] = 'return {contract = 1, preflight = "ground.lua"}',
  ["full/ground.lua"] = [[
    T.suite = ...
    return {touch = T.touch, boxes = {{type = "func", col = 1, row = 1, paint = function() end}},
      tap = function(...) T.tapWith = table.concat({...}, " ") end, swipe = function(direction) T.swiped = (T.swiped or "") .. direction end}]],
  ["leaves/init.lua"] = 'return {contract = 1, preflight = "ground.lua", inflight = "flight.lua"}',
  ["leaves/ground.lua"] = 'return {boxes = {}, swipe = function(direction) T.swipes = (T.swipes or "") .. direction .. " " end}',
  ["leaves/flight.lua"] = "return {boxes = {}}",
  ["room/init.lua"] = 'return {contract = 2, preflight = "ground.lua"}',
  ["room/ground.lua"] = 'local suite = ... return {boxes = {{type = "func", col = 1, row = 1, paint = function() T.drawn = suite if T.picture then suite.image(T.picture) suite.somethingNew() end end}}}',
  ["bare/init.lua"] = 'return {preflight = "ground.lua", inflight = "ground.lua", postflight = "ground.lua"}',
  ["bare/ground.lua"] = 'return {boxes = function() if T.pauseBoxes then T.pauseBoxes = false coroutine.yield() package.loaded["rfsuite.widgets.dashboard.behind"] = {} end error(T.boxError or "bare") end}',
  ["plain/configure.lua"] = 'T.plainConfigure = select("#", ...) return {configure = function() end}',
  ["mine/init.lua"] = MANIFEST,
  ["mine/shared.lua"] = "T.sharedRuns = (T.sharedRuns or 0) + 1 return {}",
  ["mine/ground.lua"] = [[
    local suite = ...
    T.suite, T.groundRuns = suite, (T.groundRuns or 0) + 1
    T.atLoad = {phase = suite.state.flightMode, setting = suite.getPreference("v")}
    local run = T.groundRuns
    if T.pauseLoad then T.pauseLoad = false coroutine.yield() end
    T.shared = suite.load("shared.lua")
    local layout = {boxes = {{type = "func", col = 1, row = 1, paint = function()
      T.paints, T.drawn, T.drawnRun = (T.paints or 0) + 1, suite, run
      if T.stop == 1 then coroutine.yield() end
      if T.picture then T.got = suite.image(T.picture) end
      if T.second then T.gotSecond = suite.image(T.second) end
      if T.twice then T.got = suite.image(T.picture) end
    end}, {type = "func", x = 0, y = 0, w = 9, h = 9, paint = function()
      if T.stop == 2 then coroutine.yield() end
      if T.boxTwo then T.gotTwo = suite.image(T.boxTwo) end
    end}}}
    layout.tap = function(x, y) T.taps = (T.taps or 0) + 1 T.tapAt = x .. "," .. y T.tapIn = T.callback end
    layout.swipe = function(direction) T.swipes = (T.swipes or "") .. direction .. " " end
    T.layout = setmetatable({layout}, {__mode = "v"})
    return layout]],
  ["mine/flight.lua"] = 'local suite = ... T.sharedInFlight = suite.load("shared.lua") return {boxes = {}, tap = function() T.flightTap = true end}',
  ["mine/configure.lua"] = 'T.configureSuite = ... return {configure = function() end, write = function() T.configureSuite.savePreference("v", 8) end}',
  ["other/init.lua"] = MANIFEST,
  ["other/ground.lua"] = "return {boxes = {}}",
  ["other/flight.lua"] = [[
    local suite = ...
    return {boxes = {{type = "func", col = 1, row = 1, paint = function()
      T.otherGot = suite.image("big.png")
      if not T.otherGot then T.otherEmpty = (T.otherEmpty or 0) + 1 end
    end}}}]],
}

local hLoadfile, loads = loadfile, {}
loadfile = function(path, ...)
  loads[path] = (loads[path] or 0) + 1
  if T.pauseFile == path then
    T.pauseFile = nil
    coroutine.yield()
    if T.fileError then return nil, T.fileError end
  end
  local file = tostring(path):sub(1, #USER) == USER and path:sub(#USER + 1)
  if file then
    if not FILES[file] then return nil, "cannot open " .. path end
    return load(FILES[file], "@" .. path)
  end
  if mutation and path == mutation[2] then
    return mutated(mutation, path)
  end
  return hLoadfile(path, ...)
end

-- ---------------------------------------------------------------------------
-- Ethos' picture store: room for one large picture, given back by the collector alone
-- ---------------------------------------------------------------------------
lcd.invalidate = function() T.invalid = true end
local store = setmetatable({}, {__mode = "k"})
local onCard = {["mine/big.png"] = true, ["mine/more.png"] = true, ["other/big.png"] = true}
os.stat = function(path)
  local file = path:sub(1, #USER) == USER and path:sub(#USER + 1)
  if file and not onCard[file] then return nil end
  return {size = 1000}
end
lcd.loadBitmap = function(path)
  local held = 0
  for _ in pairs(store) do held = held + 1 end
  local wide = held == 0 and 800 or 0
  local picture = {width = function() return wide end, path = path}
  if wide > 0 then store[picture] = true end
  return picture
end

-- ---------------------------------------------------------------------------
-- One dashboard
-- ---------------------------------------------------------------------------
local function dashboard(settings)
  for key in pairs(package.loaded) do
    if key:find("^rfsuite%.") and key ~= "rfsuite.lib.ini" then package.loaded[key] = nil end
  end
  H.registered.widgets = {}
  H.settings = settings
  T = {}
  local requireModule = assert(loadfile("lib/require.lua"))()
  local D = {bus = requireModule("lib/bus.lua"), requireModule = requireModule}
  requireModule(DASHBOARD).init({})
  local def = H.registered.widgets[1]
  D.widget = def.create()

  -- One callback. It comes back as a coroutine where it was left in the middle.
  function D.call(name, ...)
    T.callback = name
    local co = coroutine.create(def[name])
    local ok, result = coroutine.resume(co, D.widget, ...)
    T.callback = nil
    if not ok then D.err = D.err or tostring(result) end
    return result, coroutine.status(co) == "suspended" and co or nil
  end
  -- Goes on with a callback that was left in the middle. An error in it counts like any other. True at its end.
  function D.resume(co)
    if not co then return end
    local ok, result = coroutine.resume(co)
    if not ok then D.err = D.err or tostring(result) end
    return coroutine.status(co) == "dead"
  end
  -- Runs wakeup() until one is left in the middle.
  function D.pausedWakeup()
    for _ = 1, 12 do
      H.advance(0.05)
      local _, co = D.call("wakeup")
      if co then return co end
    end
  end
  function D.create() return def.create() end
  function D.call2(widget, name, ...)
    local own = D.widget
    D.widget = widget
    local result, co = D.call(name, ...)
    D.widget = own
    return result, co
  end
  function D.tick(n)
    for _ = 1, n or 1 do
      H.advance(0.05)
      D.call("wakeup")
      D.call("paint")
    end
  end
  function D.session(fields)
    local snapshot = H.sessionSnapshot(false)
    snapshot.flightState = "preflight"
    for k, v in pairs(fields or {}) do if v == "nil" then snapshot[k] = nil else snapshot[k] = v end end
    D.bus.publish("session.update", snapshot)
  end
  function D.touch(...)
    local taken
    for _, e in ipairs({...}) do
      taken = D.call("event", EVT_TOUCH, e[1], e[2], e[3])
      -- Ethos sends an event that nobody takes a second time.
      if taken ~= true then D.call("event", EVT_TOUCH, e[1], e[2], e[3]) end
    end
    return taken
  end
  return D
end

local function chosen(theme, extra)
  local settings = {dashboard = {use_same_theme = true, theme_preflight = "user/" .. theme}}
  for k, v in pairs(extra or {}) do settings[k] = v end
  return settings
end
local DOWN, MOVE, UP = TOUCH_START, TOUCH_MOVE, TOUCH_END

-- A theme without a contract
do
  local D = dashboard(chosen("plain"))
  D.session()
  D.tick(12)
  check(T.drawn == "plain" and T.plain == 0 and T.initArgs == 0 and D.err == nil, "a theme without a contract is handed nothing", D.err)
  D.touch({DOWN, 100, 100}, {UP, 100, 100})
  D.tick(2)
  check(not T.plainTap, "a theme without a contract gets no tap")
  check(package.loaded["rfsuite.widgets.dashboard.theme_contract"] == nil, "without a contract the module is not loaded")
end

-- A theme that is written for a later contract is run with what there is, and the pilot is told
local GROUND, NOTICE = "widgets/dashboard/themes/default/preflight.lua", "@i18n(widgets.dashboard.theme_later_contract)@"
do
  local hPrint, hDraw, logged, texts = print, lcd.drawText, 0, {}
  print = function(text, ...)
    if tostring(text):find("is written for version 2 of the theme contract, this suite has 1", 1, true) then logged = logged + 1 end
    return hPrint(text, ...)
  end
  lcd.drawText = function(x, y, text, ...)
    texts[tostring(text)] = true
    return hDraw(x, y, text, ...)
  end
  -- As Ethos does it: a paint only where one was asked for. `texts` is what stands on the screen.
  -- Returns whether it stands there at the end, for how many seconds it did, and the number of paints.
  local function run(D, seconds, fields)
    if fields then D.session(fields) end
    local stood, paints = 0, 0
    for _ = 1, math.floor(seconds / 0.05 + 0.5) do
      H.advance(0.05)
      D.bus.publish("task.status", {running = true})
      D.call("wakeup")
      if T.invalid then
        T.invalid, texts = false, {}
        paints = paints + 1
        D.call("paint")
      end
      if texts[NOTICE] then stood = stood + 0.05 end
    end
    return texts[NOTICE] == true, stood, paints
  end
  local function never(...) local _, stood = run(...) return stood == 0 end

  for _, toast in ipairs({false, H.noop}) do
    local radio = toast and ", with toasts" or ", without toasts"
    system.toast = toast
    local D = dashboard(chosen("later"))
    loads[GROUND], logged = nil, 0
    local unread = not never(D, 3, {isArmed = "nil"})
    check(T.later and T.later.contract == 1 and T.laterPaints and not loads[GROUND] and D.err == nil, "a theme for a later contract is run with the suite there is" .. radio, D.err)
    check(not unread and never(D, 3, {isArmed = true, flightState = "inflight"}) and never(D, 1, {isArmed = false, flightState = "inflight"}),
      "it is not told while the model is armed, flies or was not read" .. radio)
    check(never(D, 12, {mainPowerLost = true}), "nor beside a warning" .. radio)
    D.bus.publish("luac.progress", {notice = "restart"})
    check(never(D, 12, {}), "nor beside the notice of the Lua files" .. radio)
    D.bus.publish("luac.progress", {})
    D.widget.toolbarVisible, D.widget.toolbarLastActive = true, math.huge
    check(never(D, 12, {}), "nor over the toolbar" .. radio)
    D.widget.toolbarVisible = false
    -- Nothing changes on the screen from here on, so the notice has to ask for its paints itself.
    local after, stood = run(D, 12)
    check(stood > 9.8 and stood < 10.2 and not after, "the pilot is told on the ground once nothing else is, for ten seconds" .. radio, stood)
    local _, _, paints = run(D, 2)
    check(paints == 0, "behind it the dashboard comes to rest" .. radio, paints)
    D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
    local again = not never(D, 3, {})
    D.bus.publish("tool.opening", true)
    check(not again and never(D, 3, {}) and logged == 1, "once, also behind saved settings and a tool, with one line in the log" .. radio, logged)
    check(D.err == nil, "the notice raised no error" .. radio, D.err)

    D = dashboard(chosen("later"))
    check(run(D, 2, {}) and not run(D, 0.2, {isArmed = true, flightState = "inflight"}), "arming takes it from the screen" .. radio)
    D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "system/default", theme_inflight = "user/later", theme_postflight = "system/default"}})
    check(not run(D, 3, {}) and not run(D, 3, {isArmed = true, flightState = "inflight"}) and run(D, 3, {isArmed = false, flightState = "postflight"}),
      "a theme for the flight alone is told of behind the landing" .. radio)
    D = dashboard(chosen("mine"))
    check(never(D, 3, {}) and T.drawn, "a theme for this contract is not told of" .. radio)

    -- Another such theme while the first one's notice stands, and one behind its end before a wakeup saw it
    D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "user/later", theme_inflight = "system/default", theme_postflight = "user/later2"}})
    local first = run(D, 8, {})
    local _, second = run(D, 12, {flightState = "postflight"})
    check(first and second > 9, "a second theme has ten seconds of its own" .. radio, second)

    -- A dashboard that never showed such a theme says nothing of it, beside one that did
    D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "system/default", theme_inflight = "user/later", theme_postflight = "system/default"}})
    run(D, 3, {isArmed = true, flightState = "inflight"})
    local newcomer = D.create()
    D.session({isArmed = false, flightState = "postflight"})
    local own, other = false, false
    for _ = 1, 40 do
      H.advance(0.05)
      D.bus.publish("task.status", {running = true})
      texts = {}
      D.call2(newcomer, "wakeup")
      D.call2(newcomer, "paint")
      other = other or texts[NOTICE] == true
      texts = {}
      D.call("wakeup")
      D.call("paint")
      own = own or texts[NOTICE] == true
    end
    check(own and not other and D.err == nil, "the notice stands on the dashboard that showed the theme, not on another one" .. radio,
      D.err or tostring(own) .. "/" .. tostring(other))

    -- One that never comes to a paint of its own, by what is missing here: Default stands there, and the pilot is told why
    for _, text in ipairs({"local suite = ... suite.somethingNew()", "local suite = ... return {boxes = function() return suite.somethingNew() end}"}) do
      local kept = FILES["later/ground.lua"]
      FILES["later/ground.lua"] = text
      D = dashboard(chosen("later"))
      local _, told = run(D, 14, {})
      FILES["later/ground.lua"] = kept
      check(told > 9.8 and told < 10.2 and D.err == nil, "the notice stands over Default in the place of such a theme" .. radio, D.err or told)
    end
  end
  system.toast = nil

  -- Half a screen
  local hSize, D = lcd.getTextSize, dashboard(chosen("later"))
  lcd.getTextSize = function(text) if text == NOTICE then return H.window.w + 1, 16 end return hSize(text) end
  local whole = run(D, 2, {})
  check(not whole and texts["@i18n(widgets.dashboard.theme_later_contract_short)@"], "where the words are too wide there are fewer")
  lcd.getTextSize = hSize

  -- What it asks for and does not get
  D = dashboard(chosen("later"))
  loads[GROUND] = nil
  run(D, 2, {})
  T.smallFails = true
  local before = T.laterPaints
  run(D, 1, {})
  check(T.laterPaints > before and not loads[GROUND] and D.err == nil, "a small box that fails leaves the rest of the theme", D.err)
  T.smallFails, T.empty = nil, true
  run(D, 1, {})
  local small = T.small
  check(loads[GROUND] == 1, "a box that is the whole screen and fails gives the phase to Default")
  local label = "@i18n(widgets.dashboard.info_armed)@"
  run(D, 1, {})
  check(T.small == small and D.err == nil, "and Default stays", D.err)
  for _, name in ipairs({"wakes", "kind", "subkind"}) do
    local other = dashboard(chosen(name))
    loads[GROUND] = nil
    run(other, 2, {})
    check(loads[GROUND] == 1 and other.err == nil, name == "wakes" and "so does one that fails in its wakeup" or "so does one of a " .. (name == "kind" and "type" or "subtype") .. " the suite has not got", other.err)
  end

  -- Two dashboards of different sizes: each one makes the engine begin its first pass over all boxes anew
  D = dashboard(chosen("subkind"))
  local small2 = D.create()
  loads[GROUND] = nil
  D.session()
  for _ = 1, 40 do
    H.advance(0.05)
    D.call("wakeup")
    D.call("paint")
    H.window.w, H.window.h = 400, 300
    D.call2(small2, "wakeup")
    D.call2(small2, "paint")
    H.window.w, H.window.h = 800, 480
  end
  check(loads[GROUND] == 1 and D.err == nil, "so does one that two dashboards of different sizes never get through", D.err)
  -- A wakeup that failed once, seen by no paint before the next one got through
  D = dashboard(chosen("once"))
  loads[GROUND] = nil
  D.session()
  for _ = 1, 12 do H.advance(0.05) D.call("wakeup") end
  run(D, 1, {})
  check(T.oncePaints and not loads[GROUND] and D.err == nil, "but not one that has got over it by the time it is painted", D.err)

  -- Ethos pauses the load of the box's file and paints meanwhile
  D = dashboard(chosen("later"))
  loads[GROUND] = nil
  T.pauseFile = "widgets/dashboard/objects/func/func.lua"
  D.session()
  local loading
  for _ = 1, 20 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    loading = co
    D.call("paint")
    if loading then break end
  end
  D.resume(loading)
  run(D, 1, {})
  check(loading and T.laterPaints and not loads[GROUND] and D.err == nil, "nor one whose file is still being loaded", D.err)

  -- The phase changes between the box that fails and the wakeup that acts on it
  D = dashboard(chosen("later"))
  run(D, 1, {isArmed = true, flightState = "inflight"})
  run(D, 1, {})
  loads[GROUND], loads["widgets/dashboard/themes/default/inflight.lua"] = nil, nil
  T.empty = true
  D.call("paint")
  T.empty = nil
  run(D, 1, {isArmed = true, flightState = "inflight"})
  check(loads[GROUND] == 1 and not loads["widgets/dashboard/themes/default/inflight.lua"], "the phase whose box failed is given up, not the one that came meanwhile", loads[GROUND])

  -- The large box fails and Ethos stops the paint in the next one
  D = dashboard(chosen("later"))
  run(D, 1, {})
  loads[GROUND] = nil
  T.empty = true
  for _ = 1, 2 do
    T.stopSmall = true
    D.session()
    D.call("wakeup")
    D.call("paint")
    T.empty = nil
    D.call("wakeup")
    D.call("paint")
  end
  run(D, 0.5)
  check(loads[GROUND] == 1, "a large box that fails counts, also where the paint is stopped behind it")

  -- `boxes` fails in the paint: another dashboard's size made the engine ask again
  FILES["fails/flight.lua"], T.flight = 'return {boxes = function() if T.failNow then error("now") end return {} end}', FILES["fails/flight.lua"]
  local kept = T.flight
  D = dashboard(chosen("fails"))
  run(D, 2, {isArmed = true, flightState = "inflight"})
  loads["widgets/dashboard/themes/default/inflight.lua"] = nil
  T.failNow, H.window.w = true, 400
  D.call("paint")
  T.failNow, H.window.w = false, 800
  local pending = D.widget.themeFailed ~= nil
  run(D, 1)
  check(pending and loads["widgets/dashboard/themes/default/inflight.lua"] == 1 and D.err == nil, "a layout that fails in the paint gives its phase to Default as well", D.err)
  FILES["fails/flight.lua"] = kept

  -- One dashboard has a failure of the ground to act on while another one meets one of the flight
  D = dashboard(chosen("both"))
  local other2 = D.create()
  run(D, 1, {})
  for _ = 1, 20 do H.advance(0.05) D.call2(other2, "wakeup") D.call2(other2, "paint") end
  T.empty = true
  D.session()
  D.call("wakeup")
  D.call("paint")
  local waiting = D.widget.themeFailed
  T.empty = nil
  loads[GROUND], loads["widgets/dashboard/themes/default/inflight.lua"] = nil, nil
  D.session({isArmed = true, flightState = "inflight"})
  for _ = 1, 8 do H.advance(0.05) D.call2(other2, "wakeup") D.call2(other2, "paint") end
  local flight = loads["widgets/dashboard/themes/default/inflight.lua"]
  run(D, 0.5)
  check(waiting and flight == 1 and loads[GROUND] == 1 and D.err == nil, "a failure is acted on also when another one of another phase was first", D.err or flight)

  -- Two dashboards in the middle of one layout when it is given up
  D = dashboard(chosen("later"))
  local other = D.create()
  run(D, 1, {})
  for _ = 1, 20 do H.advance(0.05) D.call2(other, "wakeup") D.call2(other, "paint") end
  T.stopSmall = true
  D.call2(other, "paint")
  local middle = other.dashboardPaintRetryIndex
  T.empty = true
  run(D, 1, {})
  check((middle or 0) > 1 and other.dashboardPaintRetryIndex == nil, "the other dashboard begins Default with its first box, too", middle)

  D = dashboard(chosen("mine"))
  FILES["mine/ground.lua"], T.ground = [[
    return {boxes = {{type = "func", col = 1, row = 1, paint = function() T.tries = (T.tries or 0) + 1 error("not yet") end}}}]], FILES["mine/ground.lua"]
  loads[GROUND] = nil
  run(D, 1, {})
  before = T.tries
  run(D, 1, {})
  check(before and T.tries > before and not loads[GROUND], "a theme for this contract keeps a box that failed once", T.tries)
  FILES["mine/ground.lua"] = T.ground

  -- A layout whose `boxes` fails takes the armed warning with it, were it not replaced
  D = dashboard(chosen("fails"))
  run(D, 3, {})
  loads["widgets/dashboard/themes/default/inflight.lua"] = nil
  run(D, 1, {isArmed = true, flightState = "inflight"})
  check(loads["widgets/dashboard/themes/default/inflight.lua"] == 1 and T.asked == 1 and D.err == nil, "a layout that fails gives its phase to Default", D.err or T.asked)
  check(texts[label], "and the armed warning is drawn")
  -- One dashboard is paused in it, the other one meets the same error meanwhile, then the first goes on
  D = dashboard(chosen("fails"))
  local second = D.create()
  run(D, 1, {})
  T.pauseBoxes = true
  D.session({isArmed = true, flightState = "inflight"})
  local paused
  for _ = 1, 8 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = paused or co
    if paused then break end
  end
  for _ = 1, 8 do H.advance(0.05) D.call2(second, "wakeup") D.call2(second, "paint") end
  D.resume(paused)
  run(D, 1, {isArmed = true, flightState = "inflight"})
  check(paused and D.err == nil and texts[label], "a layout that fails for two dashboards at a time ends in Default without an error", D.err)
  D = dashboard(chosen("bare"))
  run(D, 1, {})
  check(D.err and D.err:find("bare", 1, true), "a theme without a contract ends its wakeup as before", D.err)
  print, lcd.drawText = hPrint, hDraw
end

-- What a theme is handed
do
  local D = dashboard(chosen("mine", {["dashboard.user/mine"] = {v = 7}, general = {temperature_unit = 1}}))
  D.session()
  D.tick(12)
  local suite = T.suite
  check(D.err == nil, "a theme with a contract is drawn without an error", D.err)
  check(T.initArgs == 0, "init.lua is handed nothing")
  check(suite and suite.contract == 1 and suite.path == "user/mine" and suite.dir == USER .. "mine/", "suite names the contract, the theme and its folder")
  if not suite then H.print("NO-SUITE-END") os.exit(0) end
  check(tonumber(T.atLoad.setting) == 7 and T.atLoad.phase == "preflight", "a file can read the settings and the state as it loads", T.atLoad.setting)
  check(suite.savePreference == nil, "a theme on the dashboard saves nothing")
  check(suite.logo("dark"):find("logo-light.png", 1, true) and suite.logo("light"):find("logo-dark.png", 1, true), "the logo for a dark ground is the light one")
  for _, name in ipairs({"getSensor", "getSensorStats", "getLanding", "getPreference", "themeColors", "resolveThemeColor", "resolveFont",
      "isFullScreen", "drawBoxBackground", "drawArc", "standardHeaderLayout", "standardHeaderBoxes", "image", "load", "logo"}) do
    if type(suite[name]) ~= "function" then check(false, "suite." .. name .. " is there") end
  end
  check(#suite.standardHeaderBoxes() == 4 and type(suite.standardHeaderLayout()) == "table", "the standard header can be drawn")

  local ok, err = pcall(suite.load, "none.lua")
  check(not ok and tostring(err):find("none.lua", 1, true), "a file that is missing raises", err)
  FILES["mine/none.lua"] = "return 5"
  -- pcall: a mutation that stops keeping the file must turn these checks red, not end the run.
  local okRead, read = pcall(suite.load, "none.lua")
  check(okRead and read == 5, "and is read once it is there", read)
  FILES["mine/none.lua"] = nil
  local okKept, kept = pcall(suite.load, "none.lua")
  check(okKept and kept == 5, "a file that was read is kept", kept)
  FILES["mine/page.lua"] = "local suite, more = ... return {suite, more}"
  local page, again = suite.run("page.lua", 4), suite.run("page.lua", 4)
  check(page[1] == suite and page[2] == 4 and page ~= again, "run() keeps nothing and hands on what it is given")
  FILES["mine/slow.lua"] = "local suite = ... T.slow = (T.slow or 0) + 1 local me = {T.slow} if T.slow == 1 then coroutine.yield() end return me"
  local slow = coroutine.create(function() return suite.load("slow.lua") end)
  coroutine.resume(slow)
  local first = suite.load("slow.lua")
  local _, second = coroutine.resume(slow)
  check(first == second and suite.load("slow.lua") == first, "two loads of one file at a time end with one result")

  local state = suite.state
  check(state.flightMode == "preflight" and state.rfConnected and state.armedSeen and not state.armed, "state on the ground")
  check(state.batteryCapacity == 5000 and state.batteryCellCount == 6 and state.flights == 3 and state.lastFlightSeconds == 120 and state.totalFlightSeconds == 600
    and state.craftName == "Bench" and state.mcuId == "abc123", "state has the craft, its battery and its flights")
  check(state.units.temperature == "F" and state.scheme == "dark" and state.fuelLevels.low == 30 and state.fuelLevels.critical == 15, "state has the pilot's units, scheme and battery levels")
  D.session({isArmed = "nil"})
  D.tick(2)
  check(state.armedSeen == false and state.armed == false, "an arm state that was not read is told apart")
  D.session({isArmed = true, armedUnconfirmed = true, flightState = "inflight", timerLive = 42})
  D.tick(4)
  check(state.flightMode == "inflight" and state.armed and state.flightSeconds == 42, "state in flight")
  check(T.sharedInFlight == T.shared and T.sharedRuns == 1, "the phases share a loaded file")
  D.session({connected = false, isArmed = "nil", armedUnconfirmed = true, flightState = "offline"})
  D.tick(4)
  check(state.flightMode == "inflight" and state.armed and state.rfConnected == false, "a link lost in flight is still a flight", state.flightMode)
  D.session({isArmed = "nil", armedUnconfirmed = true, flightState = "postflight"})
  D.tick(2)
  local held = state.flightMode
  D.session({isArmed = "nil", armedUnconfirmed = true})
  D.tick(2)
  check(held == "inflight" and state.flightMode == held and state.armed and state.rfConnected, "and still one when the link is back and the arm state is not read yet", state.flightMode)
  local packs = {cellCount = 0, batteryCapacity = 1800, profiles = {[0] = 5000, 3300}}
  D.session({batteryConfig = packs, batteryProfile = "nil", telemetryCellCount = 12})
  D.tick(2)
  local unknown = state.batteryCapacity
  D.session({batteryConfig = packs, batteryProfile = 1})
  D.tick(2)
  check(unknown == 1800 and state.batteryCapacity == 3300, "the capacity is the active profile's, once that is known", unknown)
  D.session({batteryConfig = packs, telemetryCellCount = 12})
  D.tick(2)
  check(state.batteryCellCount == 12, "cells that are not configured are the counted ones", state.batteryCellCount)
  D.session({isArmed = false, flightState = "postflight"})
  D.tick(4)
  D.session({connected = false, isArmed = "nil", flightState = "offline"})
  D.tick(4)
  check(state.flightMode == "offline" and state.armed == false, "a link lost behind the landing is offline", state.flightMode)
  check(D.err == nil, "no callback raised an error", D.err)
end

-- A dashboard that is opened while the link of a flight is lost
do
  local D = dashboard(chosen("mine"))
  D.session({connected = false, isArmed = "nil", armedUnconfirmed = true, flightState = "offline"})
  D.tick(12)
  local suite = T.suite
  check(suite and suite.state.flightMode == "inflight" and suite.state.armed, "a dashboard opened later knows that the flight goes on")
end

-- Touch
do
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  check(D.touch({DOWN, 100, 90}, {UP, 101, 91}) == true and not T.taps, "a tap is taken and the theme is not called in the event")
  D.tick()
  check(T.taps == 1 and T.tapAt == "100,90" and T.tapIn == "wakeup", "the next wakeup hands the tap over, once", T.tapAt)
  D.touch({DOWN, 400, 100}, {MOVE, 380, 102}, {MOVE, 340, 105})
  D.tick()
  D.touch({MOVE, 300, 105}, {MOVE, 200, 105}, {UP, 200, 105})
  D.tick()
  D.touch({DOWN, 200, 100}, {MOVE, 260, 102}, {UP, 260, 102})
  D.tick()
  check(T.swipes == "left right " and T.taps == 1, "a sideways swipe comes once, with its direction, and is no tap", T.swipes)
  local moved = D.touch({DOWN, 400, 100}, {MOVE, 380, 101})
  D.touch({UP, 380, 101})
  D.tick()
  check(moved == true and T.swipes == "left right ", "a short sideways move is neither, and Ethos does not get it")
  H.advance(1)
  D.touch({MOVE, 100, 100}, {MOVE, 160, 100}, {UP, 160, 100})
  D.tick()
  check(T.swipes == "left right right ", "a quick swipe whose start is missing is one", T.swipes)
  D.touch({DOWN, 100, 100}, {MOVE, 110, 100})
  H.advance(1)
  D.touch({MOVE, 300, 100}, {MOVE, 310, 100}, {UP, 310, 100})
  D.tick()
  check(T.swipes == "left right right ", "a touch that never ended does not reach into the next one", T.swipes)
  T.taps = 1
  lcd.isVisible = function() return false end
  D.touch({MOVE, 100, 100}, {MOVE, 300, 100}, {UP, 300, 100})
  lcd.isVisible = function() return true end
  D.tick()
  check(T.taps == 1 and T.swipes == "left right right ", "moves over another page are not the theme's")
  D.session({isArmed = true, flightState = "inflight"})
  D.tick(4)
  D.session()
  D.tick(4)
  D.touch({DOWN, 100, 90}, {UP, 100, 90})
  D.session({isArmed = true, flightState = "inflight"})
  for _ = 1, 4 do D.call("paint") end
  D.tick(3)
  check(T.taps == 1 and D.widget.themeTouchKey == "user/mine:inflight", "a tap is not handed over once another layout is on the screen")
  D.session()
  D.tick(4)
  D.touch({DOWN, 100, 90})
  D.session({isArmed = true, flightState = "inflight"})
  for _ = 1, 4 do D.call("paint") end
  D.touch({UP, 100, 90})
  D.tick(2)
  check(not T.flightTap and T.taps == 1, "a finger that came down on another layout taps none")
  D.session()
  D.tick(4)
  D.touch({DOWN, 400, 300}, {MOVE, 417, 300}, {MOVE, 425, 270}, {MOVE, 430, 240})
  check(D.widget.toolbarVisible == true, "a swipe up opens the toolbar")
  D.touch({UP, 430, 240}, {DOWN, 100, 90}, {UP, 100, 90})
  D.tick()
  check(T.taps == 1, "a tap beside the open toolbar is not the theme's")
  check(D.err == nil, "no touch raised an error", D.err)
end

-- Taps and swipes in full screen alone
do
  local function touched(touch, w, h)
    H.window.w, H.window.h = w, h
    local D = dashboard(chosen("full"))
    T.touch = touch
    D.session()
    D.tick(12)
    local tap = D.touch({DOWN, 100, 90}, {UP, 100, 90})
    D.tick()
    H.advance(1)
    local swipe = D.touch({DOWN, 400, 100}, {MOVE, 380, 102}, {MOVE, 340, 105})
    D.tick()
    H.window.w, H.window.h = 800, 480
    return tap == true, T.tapWith, swipe == true, T.swiped, D.err
  end
  local tap, with, swipe, swiped, err = touched(nil, 784, 294)
  check(tap and with == "100 90 784 294" and swipe and swiped == "left" and not err, "a tap is handed over with the size of the window", err or with)
  tap, with, swipe, swiped, err = touched("fullscreen", 800, 480)
  check(tap and with == "100 90 800 480" and swipe and swiped == "left" and not err, "a layout for full screen alone gets taps and swipes there", err or with)
  tap, with, swipe, swiped, err = touched("fullscreen", 784, 294)
  check(not tap and not with and not swipe and not swiped and not err, "and leaves them to Ethos in a smaller window", err or with or swiped)
  -- The window changes under the finger: the touch stays what it began as
  local D = dashboard(chosen("full"))
  T.touch = "fullscreen"
  D.session()
  D.tick(12)
  D.touch({DOWN, 400, 300}, {MOVE, 340, 300})
  H.window.w, H.window.h = 784, 294
  D.tick()
  D.touch({MOVE, 330, 300}, {MOVE, 330, 270}, {UP, 330, 270})
  D.tick()
  check(T.swiped == "left" and not D.widget.toolbarVisible, "a swipe that was handed over opens no toolbar when the window changes")
  D.touch({DOWN, 100, 90})
  H.window.w, H.window.h = 800, 480
  D.touch({MOVE, 105, 90}, {UP, 105, 90})
  D.tick()
  check(not T.tapWith, "and one that Ethos was left does not become the theme's", T.tapWith)
  -- And a touch behind it is judged by the window there is, before a wakeup has seen it
  H.window.w, H.window.h = 800, 480
  D.tick(4)
  H.window.w, H.window.h = 784, 294
  H.advance(1)
  tap = D.touch({DOWN, 100, 90}, {UP, 100, 90})
  H.window.w, H.window.h = 800, 480
  check(tap ~= true and D.err == nil, "the next touch is judged by the size of the window at that moment", D.err)
end

-- The dashboard's own swipes over a layout with taps and swipes
do
  local function moved(...)
    local D = dashboard(chosen("full"))
    D.session()
    D.tick(12)
    H.advance(1)
    D.touch(...)
    return D
  end
  check(moved({MOVE, 400, 300}, {MOVE, 400, 270}).widget.toolbarVisible, "a quick swipe up whose start is missing opens the toolbar")
  check(moved({MOVE, 400, 200}, {MOVE, 400, 230}).widget.infoPanelVisible, "and one down the info panel")
  local D = moved({DOWN, 400, 300}, {MOVE, 380, 300}, {MOVE, 340, 300})
  H.advance(1)
  D.touch({MOVE, 400, 200}, {MOVE, 400, 212}, {MOVE, 400, 225})
  check(D.widget.infoPanelVisible and not D.widget.toolbarVisible, "a sideways swipe that never ended does not reach into the next one up or down")
  check(D.err == nil, "no swipe raised an error", D.err)
  -- The phase changes under the finger, to a layout with taps and to one without
  for _, theme in ipairs({"mine", "leaves"}) do
    D = dashboard(chosen(theme))
    D.session()
    D.tick(12)
    D.touch({DOWN, 400, 300}, {MOVE, 340, 300})
    D.tick()
    D.session({isArmed = true, flightState = "inflight"})
    for _ = 1, 4 do D.call("wakeup") D.call("paint") end
    D.touch({MOVE, 330, 300}, {MOVE, 330, 270}, {UP, 330, 270})
    check(T.swipes == "left " and not D.widget.toolbarVisible, "a sideways swipe opens no toolbar when another layout comes under the finger, " .. theme, T.swipes)
  end
  D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  D.touch({DOWN, 400, 300}, {MOVE, 340, 300})
  D.tick()
  D.session({isArmed = true, flightState = "inflight"})
  for _ = 1, 4 do D.call("wakeup") D.call("paint") end
  D.touch({MOVE, 400, 270}, {UP, 400, 245})
  D.tick()
  check(T.swipes == "left " and not D.widget.toolbarVisible and not T.flightTap, "nor when the finger goes back to where it began and up", T.swipes)
end

-- What stays of a helicopter whose pack is out
do
  local OUT = {connected = false, isArmed = "nil", flightState = "offline", timerLive = 0, modelStats = "nil", craftName = "nil", mcuId = "nil"}
  local D = dashboard(chosen("mine"))
  local function reads(fields)
    D.session(fields)
    D.tick(12)
    local state = T.suite.state
    return string.format("%s %s %s %s %s %s", state.craftName, state.mcuId, state.flightSeconds, state.lastFlightSeconds, state.totalFlightSeconds, state.flights)
  end
  local none = "nil nil 0 0 0 0"
  check(reads(OUT) == none, "before the first link there is no helicopter and no flight")
  local flown = reads({flightState = "postflight", timerLive = 100, modelStats = {flightcount = 4, totalflighttime = 700, lastflighttime = 100}})
  local out = reads(OUT)
  check(flown == "Bench abc123 100 100 700 4" and out == flown and not T.suite.state.rfConnected, "behind the landing the helicopter and its flights stay without a link", out)
  D.bus.publish("tool.opening", true)
  T.suite = nil
  D.tick(30)
  out = reads(OUT)
  check(out == flown, "also behind the suite's tool", out)
  D.widget.pendingResetFlight = true
  D.tick(2)
  check(T.suite.state.flightSeconds == 0 and T.suite.state.flights == 4, "resetting the flight on the toolbar sets the timer to 0", T.suite.state.flightSeconds)
  out = reads({timerLive = 0, modelStats = "nil", craftName = "nil", mcuId = "nil"})
  check(out == none, "the next one has none of them, also before it is read", out)
  check(reads(OUT) == none and D.err == nil, "nor when it goes unread", D.err)
  -- A link that is lost in flight: the session holds the flight for 30 seconds, then its timer goes to 0
  local stats = {flightcount = 4, totalflighttime = 700, lastflighttime = 60}
  reads({isArmed = true, flightState = "inflight", timerLive = 100, modelStats = stats})
  local LOST = {connected = false, isArmed = "nil", armedUnconfirmed = true, flightState = "offline", timerLive = 100, modelStats = stats}
  local held = reads(LOST)
  out = reads({connected = false, isArmed = "nil", armedUnconfirmed = true, flightState = "offline", timerLive = 0, modelStats = "nil", craftName = "nil", mcuId = "nil"})
  check(held == "Bench abc123 100 60 700 4" and out == held and T.suite.state.flightMode == "inflight", "the timer of a flight whose link is lost stands", out)
  local UNREAD = {isArmed = true, flightState = "inflight", timerLive = 10, modelStats = "nil", craftName = "nil", mcuId = "nil"}
  reads(UNREAD)
  UNREAD.connected, UNREAD.isArmed, UNREAD.armedUnconfirmed, UNREAD.timerLive = false, "nil", true, 11
  out = reads(UNREAD)
  check(out == "nil nil 11 0 0 0", "also that of one that was not read, with its last second", out)

  -- The session's timer still has the flight before when another helicopter is read within its 30 seconds
  reads({mcuId = "other", timerLive = 0})
  D.session({mcuId = "abc123", timerLive = 100})
  D.call("wakeup")
  D.call("paint")
  check(T.suite.state.mcuId == "abc123" and T.suite.state.flightSeconds == 0, "the flight timer of one helicopter does not come with the id of the next", T.suite.state.flightSeconds)
  -- A second dashboard is handed the same snapshot, and has seen no other helicopter
  reads({mcuId = "other", timerLive = 0})
  D.session({mcuId = "abc123", timerLive = 100})
  D.call("wakeup")
  local second = D.create()
  D.call2(second, "wakeup")
  D.tick()
  check(T.suite.state.flightSeconds == 0, "nor when another dashboard is opened just then", T.suite.state.flightSeconds)
  D.call2(second, "destroy")
  -- The session tells every dashboard, also one that is on a screen the pilot does not see
  lcd.isVisible = function() return false end
  D.session({flightState = "postflight", timerLive = 40, modelStats = {flightcount = 5, totalflighttime = 740, lastflighttime = 40}})
  D.call("wakeup")
  D.session(OUT)
  D.call("wakeup")
  lcd.isVisible = function() return true end
  out = reads(OUT)
  check(out == "Bench abc123 40 40 740 5", "a dashboard that was on another screen meanwhile knows the last flight too", out)
  local first = D.widget
  D.widget = D.create()
  out = reads(OUT)
  check(out == "Bench abc123 40 40 740 5" and D.err == nil, "and so does one that is opened behind it", D.err or out)
  D.call2(first, "destroy")
  out = reads(OUT)
  check(out == "Bench abc123 40 40 740 5", "one dashboard that goes takes nothing from the other", out)
  -- Without any dashboard nobody hears of the next helicopter
  D.call("destroy")
  D.widget = D.create()
  T.suite = nil
  D.session(OUT)
  D.tick(20)
  out = reads(OUT)
  check(out == none and D.err == nil, "the last one that goes takes the helicopter with it", D.err or out)
end

-- Readings that are handed over in another form than the suite keeps them
do
  local D = dashboard(chosen("mine"))
  local function reads(name, fields)
    D.session(fields)
    D.tick(4)
    local value, unit = T.suite.getSensor(name)
    return tostring(value) .. " " .. tostring(unit)
  end
  D.session()
  D.tick(12)
  local percent = reads("link", {linkQuality = 88, linkQualityIsPercent = true})
  local dB = reads("link", {linkQuality = -60, linkQualityIsPercent = false})
  check(percent == "88 %" and dB == "-60 dB", "the link comes with the unit the receiver sends", percent .. ", " .. dB)
  -- A theme whose file Ethos paused goes on behind a snapshot, before the dashboard is woken again
  D.session({linkQuality = 88, linkQualityIsPercent = true})
  local value, unit = T.suite.getSensor("link")
  check(value == 88 and unit == "%", "also behind a load that was paused", tostring(value) .. " " .. tostring(unit))
  local first, unread = reads("battery_profile", {batteryProfile = 0}), reads("battery_profile", {batteryProfile = "nil"})
  check(first == "1 nil" and unread == "nil nil", "the battery profile counts from 1", first .. ", " .. unread)
end

-- Pictures
do
  local D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "user/mine", theme_inflight = "user/other", theme_postflight = "user/mine"}})
  D.session()
  D.tick(12)
  collectgarbage("stop")
  T.picture = "none.png"
  D.session()
  D.tick(2)
  check(T.got == nil, "a picture that is missing is nil")
  T.picture = "big.png"
  D.session()
  D.tick(2)
  check(T.got and T.got.width() == 800 and T.suite.image("big.png") == T.got, "a picture is loaded and kept", T.got)
  local first = T.got
  T.second = "more.png"
  for _ = 1, 4 do D.session() D.tick() end
  check(T.got == first and T.gotSecond == nil, "a picture on the screen is not given up for a second one")
  -- No room, asked for twice in one paint: it is tried again behind the collection, not seconds later.
  T.picture, T.second, T.got, first = "more.png", nil, nil, nil
  T.twice = true
  H.advance(6)
  D.session()
  D.tick(1)
  local missing = T.got == nil
  D.tick(2)
  check(missing and T.got and T.got.width() == 800, "a picture drawn twice in one paint gets its room at once")
  -- A paint while Ethos has the collection paused
  T.got, T.twice, T.picture = nil, nil, "big.png"
  H.advance(6)
  D.session()
  D.tick(1)
  local hPause = collectgarbage
  collectgarbage = function(...)
    if (...) == "collect" then collectgarbage = hPause coroutine.yield() end
    return hPause(...)
  end
  H.advance(0.05)
  local _, collecting = D.call("wakeup")
  collectgarbage = hPause
  D.call("paint")
  D.resume(collecting)
  D.tick(2)
  check(collecting and T.got and T.got.width() == 800, "a paint in the middle of the collection does not put the picture off")
  T.got = nil
  D.session({isArmed = true, flightState = "inflight"})
  D.tick(12)
  check(T.otherGot and T.otherGot.width() == 800 and T.otherEmpty == 1, "the next phase's theme has its own picture with its second paint", T.otherEmpty)

  -- Somebody else holds the store: no collection for each paint, and the picture comes when there is room.
  local held = T.otherGot
  T.otherGot = nil
  D.session({isArmed = false, flightState = "postflight"})
  local collections, hCollect = 0, collectgarbage
  collectgarbage = function(...) if (...) == "collect" then collections = collections + 1 end return hCollect(...) end
  for _ = 1, 20 do D.session({isArmed = false, flightState = "postflight"}) D.tick() end
  check(T.got == nil and collections == 1, "a store that stays full is not collected for every paint", collections)
  held = nil
  H.advance(6)
  D.session({isArmed = false, flightState = "postflight"})
  D.tick(3)
  check(T.got and T.got.width() == 800, "and the picture comes once there is room")
  collectgarbage = hCollect
  collectgarbage("restart")
  check(D.err == nil and held == nil, "no picture raised an error", D.err)
end

-- Two dashboards: room that was made for one lets go of pictures of the other
do
  local D = dashboard(chosen("mine"))
  local second = D.create()
  D.session()
  D.tick(12)
  for _ = 1, 12 do H.advance(0.05) D.call2(second, "wakeup") D.call2(second, "paint") end
  collectgarbage("stop")
  local held = lcd.loadBitmap("full")
  T.picture = "big.png"
  D.session()
  D.call("wakeup")
  D.call2(second, "wakeup")
  D.call("paint")
  D.call2(second, "paint")
  held = nil
  D.widget.needsPaint, second.needsPaint, T.invalid = false, false, false
  D.call("wakeup")
  local one = T.invalid
  T.invalid = false
  D.call2(second, "wakeup")
  check(held == nil and one and T.invalid, "both are painted again when there is room for a picture", tostring(one) .. "/" .. tostring(T.invalid))
  collectgarbage("restart")
  check(D.err == nil, "two dashboards raised no error", D.err)
end

-- A paint that goes on behind a stop belongs to the frame it goes on with: the boxes before the one it goes
-- on with are on the screen, and so are their pictures, when one behind them finds no room.
do
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  collectgarbage("collect")
  collectgarbage("stop")
  local hLoad, bitmaps = lcd.loadBitmap, 0
  lcd.loadBitmap = function(path)
    if path == USER .. "mine/big.png" then bitmaps = bitmaps + 1 end
    return hLoad(path)
  end
  T.picture = "big.png"
  D.session()
  D.tick(2)
  local first, loaded = T.got, bitmaps
  T.stop = 2
  D.session()
  D.call("wakeup")
  D.call("paint")
  T.stop, T.boxTwo = nil, "more.png"
  D.call("wakeup")
  local resumed = D.widget.dashboardPaintRetryIndex
  D.call("paint")
  D.tick(3)
  check(first and first.width() == 800 and resumed == 2 and bitmaps == loaded and T.got == first and D.err == nil,
    "a picture of a box before a stop is kept when a box behind it finds no room", D.err or (tostring(resumed) .. "/" .. (bitmaps - loaded)))
  lcd.loadBitmap = hLoad
  collectgarbage("restart")
end

-- A dashboard on another page of the radio shows no picture, so it keeps none from the one on the screen.
do
  local D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "user/mine", theme_inflight = "user/other", theme_postflight = "user/mine"}})
  local hidden = D.create()
  D.session()
  for _ = 1, 12 do D.tick() D.call2(hidden, "wakeup") D.call2(hidden, "paint") end
  collectgarbage("collect")
  collectgarbage("stop")
  T.picture = "big.png"
  D.session()
  for _ = 1, 2 do D.tick() D.call2(hidden, "wakeup") D.call2(hidden, "paint") end
  local shown = T.got and T.got.width() == 800
  T.picture, T.got = nil, nil
  local hVisible = lcd.isVisible
  D.session({isArmed = true, flightState = "inflight"})
  for _ = 1, 12 do
    D.tick()
    lcd.isVisible = function() return false end
    D.call2(hidden, "wakeup")
    lcd.isVisible = hVisible
  end
  check(shown and T.otherGot and T.otherGot.width() == 800 and D.err == nil, "a dashboard that is not seen keeps no picture from the one that is", D.err or T.otherEmpty)
  collectgarbage("restart")
end

-- suite.state is kept up to date for a theme with a contract, and not in a phase that shows none.
do
  local D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "user/mine", theme_inflight = "system/default", theme_postflight = "user/mine"}})
  D.session()
  D.tick(12)
  local module = package.loaded["rfsuite.widgets.dashboard.theme_contract"]
  local hRefresh, refreshed = module and module.refresh, 0
  if module then module.refresh = function(...) refreshed = refreshed + 1 return hRefresh(...) end end
  D.tick(4)
  local ground = refreshed
  D.session({isArmed = true, flightState = "inflight"})
  D.tick(4)
  refreshed = 0
  D.tick(12)
  if module then module.refresh = hRefresh end
  check(ground > 0 and refreshed == 0 and D.err == nil, "suite.state is brought up to date for a theme with a contract alone", D.err or (ground .. "/" .. refreshed))
end

-- A paint that Ethos stops: in the first box, in the second, and behind the theme's boxes
for where = 1, 3 do
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  local hDraw, hRectangle, rectangles, ground = lcd.drawText, lcd.drawFilledRectangle, 0, false
  local label, labels = "@i18n(widgets.dashboard.info_armed)@", 0
  lcd.drawText = function(x, y, text, ...)
    if text == label then
      if where == 3 and T.stop then coroutine.yield() end
      labels = labels + 1
    end
    return hDraw(x, y, text, ...)
  end
  loads["widgets/dashboard/themes/default/preflight.lua"] = nil
  lcd.drawFilledRectangle = function(x, y, w, h)
    rectangles = rectangles + 1
    if rectangles == 1 then ground = x == 0 and y == 0 and w == 800 and h == 480 end
  end
  T.stop = where
  D.session({isArmed = where == 3})
  local before, whole = T.paints, nil
  for _ = 1, 12 do
    H.advance(0.05)
    D.call("wakeup")
    if T.invalid then
      T.invalid, rectangles, T.drawn = false, 0, nil
      D.call("paint")
      -- The first paint of Default has to begin with the ground, not with the box the theme stopped at.
      if where < 3 and T.paints > before and not D.widget.themePainting and whole == nil and rectangles > 0 then whole = ground end
    end
  end
  local place = ({"in the first box", "in the second box", "in the armed warning"})[where]
  check(T.paints - before == (where == 2 and 1 or 3), "a paint that is stopped three times " .. place .. " is given up", T.paints - before)
  T.stop, labels = nil, 0
  check(loads["widgets/dashboard/themes/default/preflight.lua"] == 1, "the Default theme is loaded, " .. place)
  D.session({isArmed = true})
  D.tick(6)
  check(labels > 0, "and the armed warning is drawn over it, " .. place)
  lcd.drawText, lcd.drawFilledRectangle = hDraw, hRectangle
  before = T.paints
  D.session({flightState = "postflight"})
  D.tick(6)
  D.session()
  D.tick(6)
  check(T.paints == before and D.widget.themePainting == nil and (where == 3 or whole), "Default stands in its place, whole and in every phase, " .. place, whole)
end
-- Ethos' limit as it is: the paint is stopped in the second box, the next one finishes that box and is
-- stopped in the armed warning, and the third begins anew.
do
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  local hDraw, label, labels = lcd.drawText, "@i18n(widgets.dashboard.info_armed)@", 0
  lcd.drawText = function(x, y, text, ...)
    if text == label then
      if T.stop == 3 then coroutine.yield() end
      labels = labels + 1
    end
    return hDraw(x, y, text, ...)
  end
  D.session({isArmed = true})
  for _ = 1, 24 do
    H.advance(0.05)
    D.call("wakeup")
    T.stop = (D.widget.dashboardPaintRetryIndex or 1) > 1 and 3 or 2
    D.call("paint")
  end
  check(labels > 0, "paints that are stopped by turns in the second box and in the armed warning are given up", labels)
  lcd.drawText = hDraw
end
-- Boxes that take several tries each: a box that was reached for the first time has three of its own.
for _, tries in ipairs({2, 3}) do
  FILES["mine/slow.lua"] = [[
    local boxes = {}
    for i = 1, 3 do boxes[i] = {type = "func", x = 0, y = 0, w = 9, h = 9, paint = function()
      T.left[i] = T.left[i] - 1
      if T.left[i] >= 0 then coroutine.yield() end
      if i == 3 then T.frames = (T.frames or 0) + 1 end
    end} end
    return {boxes = boxes}]]
  FILES["mine/init.lua"] = MANIFEST:gsub('preflight = "ground.lua"', 'preflight = "slow.lua"')
  local D = dashboard(chosen("mine"))
  T.left = {0, 0, 0}
  D.session()
  D.tick(12)
  T.left, T.frames, loads[GROUND] = {tries, tries, tries}, 0, nil
  D.widget.needsPaint = true
  for _ = 1, 14 do H.advance(0.05) D.call("wakeup") D.call("paint") end
  check((T.frames > 0) == (tries == 2) and (loads[GROUND] == nil) == (tries == 2), tries == 2 and "boxes that are each done at the third try are drawn" or "a box that is not done at the third try is given up", T.frames)
  FILES["mine/init.lua"], FILES["mine/slow.lua"] = MANIFEST, nil
end
-- A theme with many heavy boxes: each paint gets one box further, and all of them come to an end.
do
  FILES["mine/many.lua"] = [[
    local boxes = {}
    for i = 1, 8 do boxes[i] = {type = "func", x = 0, y = 0, w = 9, h = 9, paint = function()
      if T.heavy and T.heavy ~= i then T.heavy = i coroutine.yield() end
      if i == 8 then T.frames = (T.frames or 0) + 1 end
    end} end
    return {boxes = boxes}]]
  FILES["mine/init.lua"] = MANIFEST:gsub('preflight = "ground.lua"', 'preflight = "many.lua"')
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  T.heavy, T.frames = 0, 0
  D.session()
  for _ = 1, 36 do H.advance(0.05) D.call("wakeup") D.call("paint") end
  check(T.frames >= 4, "a paint that gets one box further each time is not given up", T.frames)
  FILES["mine/init.lua"], FILES["mine/many.lua"] = MANIFEST, nil
end
do
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  for _ = 1, 6 do
    T.stop = 1
    D.call("paint")
    T.stop = nil
    D.call("wakeup")
    D.call("paint")
  end
  local before = T.paints
  D.session()
  D.tick(2)
  check(T.paints > before, "a paint that gets through on the next try keeps the theme")
end

-- A wakeup that Ethos pauses in the middle of a load, and a settings change meanwhile
do
  local D = dashboard(chosen("mine"))
  D.session()
  T.pauseLoad = true
  local paused
  for _ = 1, 12 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = paused or co
    D.call("paint")
    if paused then break end
  end
  check(paused ~= nil, "a load can be paused")
  local old = T.suite
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  D.resume(paused)
  D.tick(12)
  check(T.drawn and T.drawn ~= old, "the layout of a dropped theme is not drawn")
  check(D.err == nil, "a paused load raised no error", D.err)

  -- A load that is overtaken by another one
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  T.pauseLoad, T.drawnRun, paused = true, nil, nil
  for _ = 1, 12 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = co
    if paused then break end
  end
  D.tick(6)
  local painted = T.drawnRun
  D.resume(paused)
  D.session()
  D.tick(6)
  check(paused and painted and T.drawnRun == painted, "a layout that is on the screen is not replaced by a slower load of the same file", T.drawnRun)

  -- The same in the middle of init.lua: one suite for all phases
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  T.pauseInit, T.shared, T.sharedRuns, T.sharedInFlight, paused = true, nil, 0, nil, nil
  for _ = 1, 12 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = co
    if paused then break end
  end
  D.tick(6)
  D.resume(paused)
  D.session({isArmed = true, flightState = "inflight"})
  D.tick(12)
  check(paused and T.sharedRuns == 1 and T.shared and T.sharedInFlight == T.shared, "a manifest that is read twice at a time leaves one suite", T.sharedRuns)

  -- The caches are emptied while init.lua is paused, and nothing is loaded meanwhile
  D.session()
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  T.pauseInit, T.inits, paused = true, 0, nil
  for _ = 1, 12 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = co
    if paused then break end
  end
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  D.resume(paused)
  check(paused and T.inits == 1, "a manifest from before the caches were emptied is read again", T.inits)

  -- The same with a manifest that fails: Default does not stay once the file is right again
  local manifest = FILES["mine/init.lua"]
  FILES["mine/init.lua"] = "coroutine.yield() error('half a file')"
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  for _ = 1, 12 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = co
    if paused then break end
  end
  FILES["mine/init.lua"] = manifest
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  local hPrint, told = print, 0
  print = function(text) if tostring(text):find("half a file", 1, true) then told = told + 1 end end
  D.resume(paused)
  print = hPrint
  check(told == 1, "a manifest that failed before the caches were emptied stands in the log", told)
  T.drawn = nil
  D.tick(12)
  check(paused and T.drawn, "a manifest that failed before the caches were emptied does not leave Default behind")
  D.tick(12)
  D.touch({DOWN, 100, 90})
  local layout = T.layout
  T.suite, T.drawn, T.shared, T.sharedInFlight = nil, nil, nil, nil
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  collectgarbage()
  collectgarbage()
  check(layout[1] == nil, "a dropped theme leaves nothing behind")
end

-- The settings page
do
  local D = dashboard(chosen("mine", {["dashboard.user/mine"] = {v = 7}}))
  local hOpen, presses, opened, saved, dialogs, choices, savable = io.open, {}, nil, nil, {}, {}, {}
  io.open = function(path, mode)
    if tostring(path):sub(1, #USER) == USER then
      local text = FILES[path:sub(#USER + 1)]
      return text and {close = function() end, read = function() local line, rest = text:match("^([^\n]*\n?)(.*)$") text = rest return line ~= "" and line or nil end} or nil
    end
    -- The suite's own files, which the radio has under SCRIPTS:/rfsuite/.
    local own = tostring(path):match("^SCRIPTS:/rfsuite/(.*)$")
    return hOpen(own or path, mode)
  end
  -- Which form a button belongs to: a button of a form that was cleared takes no focus.
  local forms, stale = 0, 0
  form = H.permissive({
    clear = function() forms = forms + 1 end,
    height = function() return 400 end,
    addExpansionPanel = function() return H.permissive({}) end,
    getFieldSlots = function() return setmetatable({}, {__index = function() return {x = 0, y = 0, w = 60, h = 40} end}) end,
    addButton = function(_, _, options)
      presses[#presses + 1] = options
      local index, of = #presses, forms
      return H.permissive({
        enable = function(_, on) savable[index] = on end,
        focus = function() if of ~= forms then stale = stale + 1 end end,
      })
    end,
    addChoiceField = function(_, _, rows, _, set) choices[#choices + 1] = {rows = rows, set = set} return H.permissive({}) end,
    openDialog = function(dialog)
      dialogs[#dialogs + 1] = dialog.message
      for _, button in ipairs(dialog.buttons) do
        if button.label == "@i18n(app.btn_ok)@" then button.action() end
      end
    end,
  })
  local function openPage(folder)
    system.listFiles = function() return {folder} end
    local page = assert(loadfile(PAGE))()
    presses = {}
    local ok, err = pcall(type(page) == "table" and page.open or page, {})
    opened = #presses
    if ok then ok, err = pcall(presses[opened].press) end
    return ok, err
  end
  T.initArgs = nil
  FILES["later/configure.lua"] = "T.laterConfigure = ... return {configure = function() end}"
  local ok, err = openPage("later")
  check(ok and T.laterConfigure and T.laterConfigure.contract == 1 and savable[opened + 2], "the settings of a theme for a later contract are opened with the suite there is", err)
  FILES["later/configure.lua"] = "local suite = ... suite.somethingNew()"
  dialogs = {}
  ok, err = openPage("later")
  check(ok and #presses == opened, "a configure.lua that fails as it loads does not open, without an error", err)
  local NOT_OPENED = "@i18n(app.modules.settings.dashboard_theme_not_opened)@"
  check(dialogs[1] == NOT_OPENED, "and the pilot is told", dialogs[1])
  -- Reload of an open page, with a configure.lua that fails by now: back to the themes, not the last form.
  FILES["later/configure.lua"] = "T.laterConfigure = ... return {configure = function() end}"
  ok, err = openPage("later")
  local onPage = #presses
  FILES["later/configure.lua"] = "local suite = ... suite.somethingNew()"
  dialogs, stale = {}, 0
  if ok then ok, err = pcall(presses[opened + 3].press) end
  check(ok and #presses > onPage and dialogs[1] == NOT_OPENED, "a Reload that fails goes back to the themes and tells the pilot", err or (#presses - onPage))
  check(stale == 0, "and the focus is not given to a button of the page that is gone", stale)
  FILES["later/configure.lua"] = "local suite = ... return {configure = function() T.half = true suite.somethingNew() end}"
  ok, err = openPage("later")
  check(ok and T.half and savable[opened + 2] == false, "a page that ends early raises no error and cannot be saved", err or savable[opened + 2])
  ok, err = openPage("plain")
  check(T.initArgs == nil, "the manifest of a theme without a contract is not run there")
  check(ok and T.plainConfigure == 0, "the configure.lua of a theme without a contract is handed nothing", err or T.plainConfigure)
  ok, err = openPage("words")
  check(ok and T.wordsConfigure == 0 and not T.wordsInit, "nor is that of one that only speaks of it, and its manifest is not run", err or T.wordsConfigure)
  ok, err = openPage("other-kind")
  check(ok and T.otherKind == 0, "nor is one that is no number", err or T.otherKind)
  ok, err = openPage("lines")
  check(ok and T.linesSuite and T.linesSuite.contract == 1, "a contract is found however it is written", err)
  ok, err = openPage("apart")
  check(ok and T.apartSuite and T.apartSuite.contract == 1, "also over two lines", err)
  ok, err = openPage("quoted")
  check(ok and T.quotedSuite and T.quotedSuite.contract == 1, "and with its name in quotes", err)
  ok, err = openPage("inch")
  check(ok and T.inchSuite and T.inchSuite.contract == 1, "whatever else stands in its line", err)
  ok, err = openPage("keyed")
  check(ok and T.keyedSuite and T.keyedSuite.contract == 1, "and where its key stands in brackets", err)
  -- A manifest that names one and fails: its error stands in the log, and the page is opened with a suite, so
  -- that an error in it does not end the page.
  local hPrint, told = print, 0
  print = function(text) if tostring(text):find("rent/init.lua", 1, true) then told = told + 1 end end
  FILES["rent/configure.lua"] = 'local suite = ... T.rentSuite = suite suite.load("nothing.lua")'
  for i, manifest in ipairs({"return {contract = 1, ", "local contract = nil + 1"}) do
    FILES["rent/init.lua"], T.rentSuite = manifest, nil
    ok, err = openPage("rent")
    check(ok and T.rentSuite and told == i, i == 1 and "a manifest that does not compile stands in the log, and its page raises nothing" or "nor does that of one that fails", err or told)
  end
  print = hPrint
  ok, err = openPage("mine")
  local suite = T.configureSuite
  check(ok and suite and suite.path == "user/mine" and suite.dir == USER .. "mine/", "configure.lua is handed a suite", err)
  if suite then
    check(tonumber(suite.getPreference("v")) == 7 and suite.state.scheme == "dark", "it reads the theme's settings and the radio's scheme")
    -- The page's own row stands behind the button that opened it: Back, then Save.
    D.requireModule("lib/settings_store.lua").commit = function(settings) saved = settings return settings end
    presses[opened + 2].press()
    check(saved and tonumber(saved["dashboard.user/mine"].v) == 8, "the page saves what the theme left")

    -- A write() that fails: nothing is saved, what it set is taken back, and the pilot is told.
    local kept = FILES["mine/configure.lua"]
    FILES["mine/configure.lua"] = 'local suite = ... return {configure = function() end, write = function() suite.savePreference("v", 9) suite.somethingNew() end}'
    ok, err = openPage("mine")
    saved, dialogs = nil, {}
    if ok then ok, err = pcall(presses[opened + 2].press) end
    local context = package.loaded["rfsuite.widgets.dashboard.context"] or package.loaded["rfsuite.dashboard.context"]
    local left = context and context.widgets.dashboard.getPreference("v")
    check(ok and saved == nil and dialogs[1] == "@i18n(app.msg_save_failed_local_body)@" and tonumber(left) == 7,
      "a write() that fails saves nothing, takes back what it set, and says so", err or tostring(left))
    FILES["mine/configure.lua"] = kept
  end

  -- The page where a theme is chosen
  system.listFiles = function() return {"later", "mine", "plain", "words"} end
  FILES["later/init.lua"] = "T.laterRead = (T.laterRead or 0) + 1 " .. FILES["later/init.lua"]
  T.initArgs, dialogs = nil, {}
  local page = assert(loadfile(THEMES))()
  ok, err = pcall(page.open, {})
  check(ok and #choices == 6 and not T.laterRead, "the page of the themes runs no manifest as it opens", err or #choices)
  local function choose(field, name)
    dialogs = {}
    for _, row in ipairs(choices[field].rows) do
      if row[1] == name then
        choices[field].set(row[2])
        return #dialogs, dialogs[1]
      end
    end
  end
  local told, compiled = true, loads[CONTRACT]
  for field = 1, 6 do
    if #choices[field].rows > 0 then
      local count, text = choose(field, "later")
      told = told and count == 1 and text == NOTICE
    end
  end
  check(told, "each of its fields tells of a theme for a later contract")
  check(loads[CONTRACT] == compiled, "without compiling the contract module for it", loads[CONTRACT])
  check(choose(1, "mine") == 0 and choose(1, "plain") == 0 and choose(1, "words") == 0 and not T.wordsInit, "and of no other theme")
end

-- The suite's tool opens over the dashboard: all of a theme goes, and comes back
do
  local D = dashboard(chosen("mine"))
  D.session()
  D.tick(12)
  local layout, before = T.layout, T.groundRuns
  T.suite, T.drawn, T.shared, T.got = nil, nil, nil, nil
  D.bus.publish("tool.opening", true)
  collectgarbage()
  collectgarbage()
  check(layout[1] == nil and package.loaded["rfsuite.widgets.dashboard.theme_contract"] == nil, "a tool that opens leaves nothing of the theme and of the contract")
  D.tick(20)
  T.taps = 0
  D.touch({DOWN, 100, 90}, {UP, 100, 90})
  D.tick()
  check(T.groundRuns == before + 1 and T.drawn and T.taps == 1 and D.err == nil, "and the theme is built again behind it, taps included", D.err or T.groundRuns)
end

-- Ethos opens the tool while a wakeup is paused, and goes on with the wakeup under it, or behind a tool that
-- could not start: then nothing says that one is running.
for _, starts in ipairs({true, false}) do
  for _, where in ipairs({"init.lua", "a phase", "a tap", "a layout that fails", "the collection for a picture"}) do
    local D = dashboard(chosen(where == "a tap" and "taps" or where == "a layout that fails" and "fails" or where == "the collection for a picture" and "room" or "mine"))
    local fields = {}
    D.session()
    local hCollect = collectgarbage
    if where == "init.lua" then
      T.pauseInit = true
    elseif where == "a phase" then
      T.pauseLoad = true
    elseif where == "a tap" then
      D.tick(12)
      D.touch({DOWN, 100, 90}, {UP, 100, 90})
      T.pausePage = true
    elseif where == "a layout that fails" then
      D.tick(12)
      T.pauseBoxes, fields = true, {isArmed = true, flightState = "inflight"}
      D.session(fields)
    else
      -- No room for the picture, and the box fails: the next wakeup() collects, and then gives the phase to Default.
      D.tick(12)
      onCard["room/big.png"] = true
      hCollect("stop")
      T.held, T.picture = lcd.loadBitmap("full"), "big.png"
      D.session()
      D.call("paint")
      T.picture = nil
      collectgarbage = function(...)
        local result = hCollect(...)
        if (...) == "collect" then collectgarbage = hCollect coroutine.yield() end
        return result
      end
    end
    local paused = D.pausedWakeup()
    D.bus.publish("tool.opening", {})
    if starts then D.bus.publish("app.state", {running = true}) end
    D.resume(paused)
    hCollect("restart")
    local left = {}
    if starts then
      for key in pairs(package.loaded) do
        if key:find("widgets.dashboard.", 1, true) or key:find("rfsuite.dashboard.", 1, true) then left[#left + 1] = key end
      end
      D.bus.publish("app.state", {running = false})
    end
    T.drawn, T.held = nil, nil
    D.session()
    D.tick(20)
    check(paused and #left == 0 and (T.drawn or where == "a layout that fails" and D.widget.dashboardEverPainted) and D.err == nil,
      (starts and "a wakeup that goes on under the tool leaves nothing there, and the theme comes back, " or "and one behind a tool that could not start raises nothing, ")
      .. "paused in " .. where, D.err or table.concat(left, " "))
  end
end

-- An error in a wakeup that goes on under the tool, or behind one that could not start: it is raised as without a
-- tool, and only behind the release. The instruction limit is none, and in a theme with a contract it stands in the log.
for _, starts in ipairs({true, false}) do
  for _, case in ipairs({
    {"in a load", theme = "bare", err = "no engine", raised = true},
    {"in a layout", theme = "bare", err = "a real error", raised = true},
    {"in a layout, the instruction limit", theme = "bare", err = "Max instructions count reached"},
    {"in a layout with a contract", theme = "fails", err = "somethingNew", logged = true},
  }) do
    local D = dashboard(chosen(case.theme))
    local hPrint, log = print, {}
    print = function(text) log[#log + 1] = tostring(text) end
    D.session()
    if case[1] == "in a load" then
      T.pauseFile, T.fileError = ENGINE, case.err
    elseif case.theme == "bare" then
      T.pauseBoxes, T.boxError = true, case.err
    else
      D.tick(12)
      T.pauseBoxes = true
      D.session({isArmed = true, flightState = "inflight"})
    end
    local paused = D.pausedWakeup()
    local before = #log
    D.bus.publish("tool.opening", {})
    if starts then D.bus.publish("app.state", {running = true}) end
    -- The layout "bare" leaves a module behind before its error, as a load does.
    local ended = D.resume(paused)
    print = hPrint
    local left = {}
    for key in pairs(package.loaded) do
      if starts and (key:find("widgets.dashboard.", 1, true) or key:find("rfsuite.dashboard.", 1, true)) then left[#left + 1] = key end
    end
    local raised = D.err ~= nil and D.err:find(case.err, 1, true) ~= nil
    local logged = table.concat(log, "\n", before + 1):find(case.err, 1, true) ~= nil
    check(ended and D.widget.needsPaint and raised == (case.raised or false) and (raised or D.err == nil) and logged == (case.logged or false) and #left == 0,
      "an error " .. case[1] .. (starts and ", under the tool, " or ", behind a tool that could not start, ")
      .. (case.raised and "is raised" or case.logged and "stands in the log" or "raises nothing"), D.err or table.concat(left, " "))
    D.bus.publish("app.state", {running = false})
  end
end

-- The release empties the engine's list of box types, also where it is in the middle of loading them.
for _, starts in ipairs({true, false}) do
  local D = dashboard({dashboard = {use_same_theme = true, theme_preflight = "system/default"}})
  T.pauseFile = "widgets/dashboard/objects/gauge.lua"
  D.session()
  local paused = D.pausedWakeup()
  D.bus.publish("tool.opening", {})
  if starts then D.bus.publish("app.state", {running = true}) end
  local ended = D.resume(paused)
  D.bus.publish("app.state", {running = false})
  D.session()
  D.tick(20)
  check(ended and D.err == nil and D.widget.dashboardEverPainted, "a tool that " .. (starts and "opens" or "could not start") .. " while the types of the boxes load raises nothing", D.err)
end

-- A theme without a contract: its layout that was loaded while a tool opened is not kept, also where the tool
-- could not start and nothing lets go of the caches behind it.
do
  local D = dashboard(chosen("slow"))
  T.pauseSlow = true
  D.session()
  local paused = D.pausedWakeup()
  D.bus.publish("tool.opening", {})
  D.resume(paused)
  D.session()
  D.tick(12)
  check(paused and T.slowRuns == 2 and T.slowDrawn == 2 and D.err == nil, "a layout without a contract from before a tool opened is loaded anew", D.err or T.slowDrawn)
end

-- A load that Ethos paused goes on right behind another dashboard giving the theme up: its layout is not kept,
-- although no cache was emptied.
do
  local D = dashboard(chosen("mine"))
  local other = D.create()
  D.session()
  -- Both are warm first: a dashboard's first wakeup() takes the settings, and that empties the caches.
  for _ = 1, 12 do D.tick() D.call2(other, "wakeup") D.call2(other, "paint") end
  D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
  T.pauseLoad = true
  local paused = D.pausedWakeup()
  local hPrint, given = print, false
  print = function(text, ...)
    if tostring(text):find("is given up", 1, true) then given = true end
    return hPrint(text, ...)
  end
  T.stop = 1
  for _ = 1, 20 do
    H.advance(0.05)
    D.call2(other, "wakeup")
    D.call2(other, "paint")
    if given then break end
  end
  print = hPrint
  T.stop = nil
  local paints = T.paints
  D.resume(paused)
  D.tick(6)
  check(paused and given and T.paints == paints and D.err == nil, "a layout loaded while another dashboard gave its theme up is not drawn", D.err or (T.paints or 0) - (paints or 0))
end

-- One of two dashboards is replaced or deleted. Its destroy() empties the caches they share, also while Ethos
-- has a wakeup of the other one paused.
for _, where in ipairs({"no load", "init.lua", "a phase", "a tap"}) do
  local D = dashboard(chosen(where == "a tap" and "taps" or "mine"))
  local other = D.create()
  D.session()
  for _ = 1, 12 do D.tick() D.call2(other, "wakeup") D.call2(other, "paint") end
  local suite, paused = T.drawn, nil
  if where == "a tap" then
    D.touch({DOWN, 100, 90}, {UP, 100, 90})
    T.pausePage = true
  elseif where ~= "no load" then
    D.bus.publish("settings.update", D.requireModule("lib/settings_store.lua").load())
    T[where == "init.lua" and "pauseInit" or "pauseLoad"] = true
  end
  for _ = 1, where == "no load" and 0 or 12 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = co
    if paused then break end
  end
  D.call2(other, "destroy")
  D.resume(paused)
  T.drawn, T.taps = nil, 0
  D.session()
  D.tick(12)
  local fresh = T.drawn and T.drawn ~= suite
  D.touch({DOWN, 100, 90}, {UP, 100, 90})
  D.tick()
  check(suite and (paused or where == "no load") and fresh and (T.taps == 1 or where == "a tap") and D.err == nil,
    "a dashboard that goes leaves the other one its theme, loaded anew" .. (paused and ", paused in " .. where or ""), D.err or T.taps)
end

-- What a dashboard remembers of its last layout does not reach into the one that is loaded behind it, also where
-- another dashboard emptied the caches: by going, because it was the first to see the radio's theme change, or as
-- it is opened with a helicopter that has a dashboard of its own.
for _, how in ipairs({"another dashboard goes", "the radio's theme changes", "another dashboard comes"}) do
  for _, what in ipairs({"stopped paints", "a touch"}) do
    local D = dashboard(chosen("mine"))
    local comes = how == "another dashboard comes"
    if comes then
      D.requireModule("lib/model_preferences.lua").load = function() return {dashboard = {use_same_theme = true, theme_preflight = "user/mine"}} end
    end
    local other = not comes and D.create()
    D.session()
    for _ = 1, 12 do D.tick() if other then D.call2(other, "wakeup") D.call2(other, "paint") end end
    if what == "stopped paints" then
      T.stop = 1
      for _ = 1, 3 do
        D.widget.needsPaint = true
        H.advance(0.05)
        D.call("wakeup")
        D.call("paint")
      end
      T.stop = nil
    end
    local counted = D.widget.themePaints
    local hDark = lcd.darkMode
    if how == "another dashboard goes" then
      D.call2(other, "destroy")
    elseif comes then
      other = D.create()
      D.call2(other, "wakeup")
    else
      lcd.darkMode = function() return false end
      H.advance(6)
      D.call2(other, "wakeup")
    end
    loads[GROUND], T.taps, T.groundRuns = nil, 0, 0
    if what == "stopped paints" then
      D.session()
      D.tick(12)
      check(counted == 3 and not loads[GROUND] and T.groundRuns == 1 and D.err == nil, "stopped paints do not count against the theme that is loaded anew when " .. how, D.err or tostring(counted) .. "/" .. tostring(loads[GROUND]))
    else
      D.widget.needsPaint = true
      for _ = 1, 12 do
        H.advance(0.05)
        D.call("wakeup")
        if T.groundRuns > 0 then break end
      end
      D.touch({DOWN, 100, 90}, {UP, 100, 90})
      H.advance(0.05)
      D.call("wakeup")
      local early = T.taps
      D.tick(6)
      D.touch({DOWN, 100, 90}, {UP, 100, 90})
      D.tick()
      check(T.groundRuns == 1 and early == 0 and T.taps == 1 and D.err == nil, "a layout gets no tap before it was painted when " .. how, D.err or tostring(early) .. "/" .. T.taps)
    end
    lcd.darkMode = hDark
  end
end

-- A theme reads its own settings, also where Ethos pauses one of its files and a phase with another theme is
-- painted or prepared meanwhile. A dashboard paints meanwhile only while it is warm: where the theme itself was
-- loaded before, for the phase in front.
for _, how in ipairs({"its own dashboard paints", "a second dashboard prepares"}) do
  local D = dashboard({dashboard = {use_same_theme = false, theme_preflight = "user/mine", theme_inflight = "user/late", theme_postflight = "user/late"},
    ["dashboard.user/mine"] = {v = 99}, ["dashboard.user/late"] = {v = 7}})
  local other = how == "a second dashboard prepares" and D.create()
  local function run(fields)
    D.session(fields)
    for _ = 1, 12 do D.tick() if other then D.call2(other, "wakeup") D.call2(other, "paint") end end
  end
  run()
  run({isArmed = true, flightState = "inflight"})
  local first = T.lateSetting
  T.pauseLate, T.lateSetting = true, nil
  D.session({isArmed = false, flightState = "postflight"})
  local paused
  for _ = 1, 8 do
    H.advance(0.05)
    local _, co = D.call("wakeup")
    paused = co
    if paused then break end
  end
  D.session({isArmed = false, flightState = "preflight"})
  if other then
    for _ = 1, 4 do H.advance(0.05) D.call2(other, "wakeup") end
  else
    D.call("paint")
  end
  D.resume(paused)
  check(paused and tonumber(first) == 7 and tonumber(T.lateSetting) == 7 and D.err == nil,
    "a file that was paused reads the settings of its own theme when " .. how .. " another one", D.err or T.lateSetting)
end
do
  local D = dashboard(chosen("mine", {["dashboard.user/mine"] = {v = 7}}))
  D.session()
  D.tick(12)
  local before, changed = T.atLoad.setting, D.requireModule("lib/settings_store.lua").load()
  changed["dashboard.user/mine"] = {v = 8}
  D.bus.publish("settings.update", changed)
  D.tick(12)
  check(tonumber(before) == 7 and tonumber(T.atLoad.setting) == 8 and tonumber(T.suite.getPreference("v")) == 8 and D.err == nil,
    "and what the pilot changed", D.err or T.atLoad.setting)
end

-- What the pilot opens over a theme is not the theme's: a paint that is stopped in it does not count, and goes
-- on being asked for. Up to Ethos 26.1 a pcall gets the error, from 26.2 on nothing behind the stop runs.
for _, over in ipairs({"the toolbar", "the info panel", "the battery choice"}) do
  for _, caught in ipairs({true, false}) do
    local D = dashboard(chosen("mine", {general = {battery_profile_startup = over == "the battery choice"}}))
    D.session({batteryConfig = {batteryCapacity = 5000, cellCount = 6, profiles = {[0] = 5000, 3300}}, batteryProfile = 0})
    D.tick(12)
    if over == "the toolbar" then D.widget.toolbarVisible, D.widget.toolbarLastActive = true, math.huge end
    if over == "the info panel" then D.widget.infoPanelVisible = true end
    loads[GROUND] = nil
    local hDraw, stops = lcd.drawText, 0
    lcd.drawText = function()
      stops = stops + 1
      if caught then error("Max instructions count reached", 0) end
      coroutine.yield()
    end
    -- One paint is asked for from outside, the others have to come from the stop itself.
    D.widget.needsPaint = true
    for _ = 1, 12 do
      T.invalid = false
      H.advance(0.05)
      D.call("wakeup")
      if T.invalid then D.call("paint") end
    end
    lcd.drawText = hDraw
    local open = D.widget.toolbarVisible or D.widget.infoPanelVisible or D.widget.batteryPicker
    local how = over .. " is stopped, " .. (caught and "with" or "without") .. " the error caught"
    check(open and stops > 0 and not loads[GROUND], "a theme keeps its place when " .. how, tostring(open) .. "/" .. stops)
    check(stops > 3, "and the paint is tried again when " .. how, stops)
  end
end

-- A stop in the info panel comes behind a theme paint that went through, and that paint is done. It is not left
-- open: the next paint would take the theme's paint for one that was stopped, and count it against the theme.
do
  -- The line of drawInfoPanel in the file this run loads: a mutation of dashboard.lua can move it.
  local panelLine, n = nil, 0
  local source = readSource(DASHBOARD)
  if mutation and mutation[2] == DASHBOARD then source = assert(mutatedSource(mutation, DASHBOARD)) end
  for line in (source .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if not panelLine and line:find("local function drawInfoPanel(", 1, true) then panelLine = n end
  end
  check(panelLine ~= nil, "the info panel is found in the file under test")
  local D = dashboard(chosen("mine", {}))
  D.session({batteryConfig = {batteryCapacity = 5000, cellCount = 6, profiles = {[0] = 5000, 3300}}, batteryProfile = 0})
  D.tick(12)
  D.widget.infoPanelVisible = true
  loads[GROUND] = nil
  local hRect, stops, leftOpen = lcd.drawFilledRectangle, 0, 0
  -- Only the panel's own drawing stops: the theme's paint behind it goes through.
  local function inInfoPanel()
    for level = 3, 60 do
      local info = debug.getinfo(level, "S")
      if not info then return false end
      if info.linedefined == panelLine and info.short_src:find("dashboard.lua", 1, true) then return true end
    end
    return false
  end
  lcd.drawFilledRectangle = function(...)
    if inInfoPanel() then
      stops = stops + 1
      error("Max instructions count reached", 0)
    end
    return hRect(...)
  end
  D.widget.needsPaint = true
  for _ = 1, 8 do
    -- The battery choice opens on connect and is drawn before the panel: it is not this case.
    D.widget.batteryPicker = nil
    T.invalid = false
    H.advance(0.05)
    D.call("wakeup")
    if T.invalid then D.call("paint") end
    if D.widget.dashboardPaintRetryPending and D.widget.themePainting ~= nil then leftOpen = leftOpen + 1 end
  end
  lcd.drawFilledRectangle = hRect
  check(stops > 0 and leftOpen == 0 and not loads[GROUND], "a theme's paint is done when the info panel is stopped behind it",
    leftOpen .. " open of " .. stops .. " stops")
end

H.print("DONE")
