-- Behaviour check for the Flight log page (#2345, part 2): Tools -> Flight log.
--
-- Run it:
--     lua5.4 bin/flight_log_page/verify_flight_log_page.lua
--
-- The claim:
--   * The page is in the Tools menu, opens offline, is locked while armed (reading the file costs
--     RAM and CPU the flight needs), and is no longer a root tile beside Logs.
--   * Writing is off by default; the Flights and Models tabs say so while it is off.
--   * The row buttons end at the header's right edge, not under the scrollbar.
--   * Three tabs, as in the EdgeTX suite's flight log: Flights, Models, Settings.
--   * Flights: while the file is read only the loading line; then the count and total time, a
--     table header and the flights newest first, PAGE_ROWS per page with Prev and Next. `>` opens
--     the flight with its statistics, Back returns to the list.
--   * Models: one row per model, most flights first. `>` opens that model's flights alone, Back
--     returns to Models, and Back again leaves the page.
--   * Settings: "Write a flight log" and "Minimum flight length", saved to the settings file
--     through the header's Save. Another tab with unsaved changes asks first.
--   * lib/settings_store keeps the two settings in range, with the log on and 30 s by default.
--
-- What it drives: the real src/rfsuite/app/pages/flight_log.lua, lib/flight_log_reader.lua,
-- lib/settings_store.lua (its file mapped to a temporary one), app/diagnostics_common.lua and
-- app/leave_confirm.lua, with a recording form and header stub. The i18n tags are resolved from
-- bin/i18n/json/en.json the way the package step resolves them.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
  return ok
end

-- ---------------------------------------------------------------------------
-- A minimal JSON reader for bin/i18n/json/en.json (objects, strings, literals).
-- ---------------------------------------------------------------------------
local function parseJson(s)
  local pos = 1
  local function skipSpace()
    pos = s:find("[^ \t\r\n]", pos) or (#s + 1)
  end
  local value
  local function readString()
    local out = {}
    pos = pos + 1
    while true do
      local c = s:sub(pos, pos)
      if c == "" then error("unterminated string") end
      if c == '"' then
        pos = pos + 1
        break
      elseif c == "\\" then
        local n = s:sub(pos + 1, pos + 1)
        local escapes = {n = "\n", t = "\t", r = "\r", b = "\b", f = "\f"}
        out[#out + 1] = escapes[n] or n
        pos = pos + 2
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    return table.concat(out)
  end
  value = function()
    skipSpace()
    local c = s:sub(pos, pos)
    if c == "{" then
      pos = pos + 1
      local object = {}
      skipSpace()
      if s:sub(pos, pos) == "}" then
        pos = pos + 1
        return object
      end
      while true do
        skipSpace()
        local key = readString()
        skipSpace()
        if s:sub(pos, pos) ~= ":" then error("expected ':' at " .. pos) end
        pos = pos + 1
        object[key] = value()
        skipSpace()
        local d = s:sub(pos, pos)
        pos = pos + 1
        if d == "}" then return object end
        if d ~= "," then error("expected ',' or '}' at " .. pos) end
      end
    elseif c == '"' then
      return readString()
    else
      local literal = s:match("^[%w%.%-+]+", pos)
      if not literal then error("unexpected character at " .. pos) end
      pos = pos + #literal
      if literal == "true" then return true end
      if literal == "false" then return false end
      if literal == "null" then return nil end
      return tonumber(literal)
    end
  end
  return value()
end

local EN = parseJson(assert(io.open(ROOT .. "/bin/i18n/json/en.json", "rb")):read("a"))
local TEXT = {}
for key, entry in pairs(EN.app.modules.flight_log) do TEXT[key] = entry.translation end
local APP = EN.app

-- The tag's English text, with the characters a Lua string literal needs escaped.
local function resolveTags(source)
  return (source:gsub("@i18n%(([%w%._%-]+)%)@", function(key)
    local node = EN
    for part in key:gmatch("[^%.]+") do
      node = type(node) == "table" and node[part] or nil
    end
    local text = type(node) == "table" and node.translation or nil
    if type(text) ~= "string" then error("no English text for i18n key " .. key) end
    return (text:gsub('[\\"]', "\\%0"))
  end))
end

-- ---------------------------------------------------------------------------
-- SCRIPTS:/ on a temporary prefix, so lib/settings_store reads and writes a real file.
-- ---------------------------------------------------------------------------
local TMP_PREFIX = os.tmpname()
local function mapped(path)
  if type(path) ~= "string" then return path end
  local rest = path:match("^SCRIPTS:/(.*)$")
  if not rest then return path end
  return TMP_PREFIX .. "_" .. rest:gsub("[/:]", "_")
end
local realOpen, realRename, realRemove = io.open, os.rename, os.remove
io.open = function(path, mode) return realOpen(mapped(path), mode) end
os.rename = function(from, to) return realRename(mapped(from), mapped(to)) end
os.remove = function(path) return realRemove(mapped(path)) end
os.mkdir = function() return true end
local SETTINGS_FILE = "SCRIPTS:/rfsuite.user/settings.ini"
os.remove(SETTINGS_FILE)

-- ---------------------------------------------------------------------------
-- Loading the real sources, with their i18n tags resolved.
-- ---------------------------------------------------------------------------
local function resolvePath(name)
  local f = realOpen(name, "r")
  if f then f:close() return name end
  return SUITE .. "/" .. name
end

local function loadSource(name)
  local path = resolvePath(name)
  local f = assert(realOpen(path, "rb"))
  local source = f:read("a")
  f:close()
  return assert(load(resolveTags(source), "@" .. path))
end

local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local result = loadSource(name)()
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule
-- lib/ethos_version.lua asks for it when the page is left.
system = system or {getVersion = function() return {major = 26, minor = 2, revision = 2} end}

-- ---------------------------------------------------------------------------
-- Ethos stubs: a form that records its lines and controls in order, a header, globals.
-- ---------------------------------------------------------------------------
GREEN, RED = "green", "red"
LEFT, CENTERED, TEXT_LEFT = 0, 1, 2

local lines = {}
local lastDialog = nil
form = {
  clear = function() lines = {} end,
  addLine = function(label)
    local line = {label = label, texts = {}, buttons = {}, fields = {}}
    lines[#lines + 1] = line
    return line
  end,
  getFieldSlots = function() return {{x = 0, y = 0, w = 480, h = 30}} end,
  addStaticText = function(line, _, text)
    local index = #line.texts + 1
    line.texts[index] = text
    return setmetatable({}, {__index = {
      value = function(_, v)
        if v == nil then return line.texts[index] end
        line.texts[index] = v
      end,
      color = function() end,
    }})
  end,
  addButton = function(line, rect, opts)
    local button = {text = opts.text, press = opts.press, enabled = true, rect = rect}
    button.enable = function(self, on) self.enabled = on ~= false end
    button.focus = function(self) self.focused = true end
    line.buttons[#line.buttons + 1] = button
    return button
  end,
  addBooleanField = function(line, _, get, set)
    local field = {kind = "bool", get = get, set = set}
    line.fields[#line.fields + 1] = field
    return field
  end,
  addNumberField = function(line, _, minimum, maximum, get, set)
    local field = {kind = "number", min = minimum, max = maximum, get = get, set = set}
    field.suffix = function(self, s) self.suffixText = s end
    line.fields[#line.fields + 1] = field
    return field
  end,
  openDialog = function(args) lastDialog = args end,
}
lcd = setmetatable({}, {__index = function() return function() end end})

-- The header's buttons end here, left of the scrollbar; the window itself is wider (480).
local HEADER_RIGHT_EDGE = 440
local lastHeader, saveEnabled, reloadEnabled = nil, nil, nil
package.loaded["rfsuite.app.header"] = {build = function(_, headerOpts)
  lastHeader = headerOpts
  return {
    rightEdge = HEADER_RIGHT_EDGE,
    setSaveEnabled = function(on) saveEnabled = on end,
    setReloadEnabled = function(on) reloadEnabled = on end,
    focusMenu = function() end, focusSave = function() end, focusReload = function() end,
    focusTool = function() end, setToolEnabled = function() end,
  }
end}
package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return false end}

local flightLog = requireModule("lib/flight_log.lua")
local settingsStore = requireModule("lib/settings_store.lua")
local page = requireModule("app/pages/flight_log.lua")
local HEADER = flightLog.CSV_HEADER

-- ---------------------------------------------------------------------------
-- Reading the screen.
-- ---------------------------------------------------------------------------
local function lineText(line)
  local parts = {}
  if line.label and line.label ~= "" then parts[#parts + 1] = line.label end
  for i = 1, #line.texts do parts[#parts + 1] = line.texts[i] end
  for i = 1, #line.fields do parts[#parts + 1] = "<" .. line.fields[i].kind .. ">" end
  for i = 1, #line.buttons do parts[#parts + 1] = "[" .. tostring(line.buttons[i].text) .. "]" end
  return table.concat(parts, " | ")
end

local function screen()
  local out = {}
  for i = 1, #lines do out[i] = lineText(lines[i]) end
  return out
end

local function same(actual, expected)
  if #actual ~= #expected then return false end
  for i = 1, #expected do
    if actual[i] ~= expected[i] then return false end
  end
  return true
end

local function show(list)
  return "\n          " .. table.concat(list, "\n          ")
end

local function button(text)
  for i = 1, #lines do
    for j = 1, #lines[i].buttons do
      if lines[i].buttons[j].text == text then return lines[i].buttons[j] end
    end
  end
  return nil
end

-- The n-th `>` on screen, counted from the top.
local function rowButton(n)
  local seen = 0
  for i = 1, #lines do
    for j = 1, #lines[i].buttons do
      if lines[i].buttons[j].text == ">" then
        seen = seen + 1
        if seen == n then return lines[i].buttons[j] end
      end
    end
  end
  return nil
end

local function field(kind)
  for i = 1, #lines do
    for j = 1, #lines[i].fields do
      if lines[i].fields[j].kind == kind then return lines[i].fields[j] end
    end
  end
  return nil
end

local function dialogButton(label)
  if not lastDialog then return nil end
  for i = 1, #lastDialog.buttons do
    if lastDialog.buttons[i].label == label then return lastDialog.buttons[i] end
  end
  return nil
end

local function tabs(active)
  local function tab(key, id)
    return "[" .. (active == id and "• " or "") .. TEXT[key] .. "]"
  end
  return tab("tab_flights", "flights") .. " | " .. tab("tab_models", "models") .. " | " .. tab("tab_settings", "settings")
end

local function loadingScreen(active)
  return {tabs(active), TEXT.loading}
end

-- ---------------------------------------------------------------------------
-- Opening the page.
-- ---------------------------------------------------------------------------
local wakeup, leftPage = nil, false
-- The page's cleanup: each page opened here is closed before the next one opens, as the menu does,
-- so an earlier page does not stay subscribed to the session and redraw the screen.
local cleanup = nil
local function openOn(path)
  if cleanup then cleanup() end
  cleanup = nil
  flightLog.csvPath = function() return path end
  wakeup, leftPage = nil, false
  page.open({
    setWakeupHandler = function(fn) wakeup = fn end,
    setCleanupHandler = function(fn) cleanup = fn end,
    onBack = function() leftPage = true end,
  })
end

local function wakeUntilRead(limit)
  local count = 0
  while count < limit do
    count = count + 1
    wakeup()
    local s = screen()
    if s[2] ~= TEXT.loading then break end
  end
  return count
end

local function writeFile(path, text)
  local f = assert(realOpen(path, "wb"))
  f:write(text)
  f:close()
end

-- A line with statistics has all 22 columns, as lib/flight_log.lua writes it.
local function full(line)
  local fields = select(2, string.gsub(line, ",", "")) + 1
  if fields == 5 then return line end
  return line .. string.rep(",", 22 - fields)
end

local tmp = os.tmpname()

-- ---------------------------------------------------------------------------
-- 1. Menu
-- ---------------------------------------------------------------------------
print("menu")
do
  local source = assert(realOpen(SUITE .. "/app/menu_data.lua", "r")):read("a")
  local rootPart = source:match("ROOT_ENTRIES%s*=%s*(%b{})") or ""
  local toolsPart = source:match("tools_menu%s*=%s*(%b{})") or ""
  local entry = toolsPart:match('[^\n]*script = "app/pages/flight_log%.lua"[^\n]*')
  check("the Flight log entry is in the Tools menu", entry ~= nil)
  check("it is not a root tile any more", not rootPart:find("flight_log", 1, true))
  check("it opens offline", entry ~= nil and entry:find("offline = true", 1, true) ~= nil)
  -- Reading the whole file costs RAM and CPU the flight needs (bin/armed_gating, 2d, exception).
  check("it is locked while armed", entry ~= nil and entry:find("lockedWhileArmed = true", 1, true) ~= nil)
end

-- ---------------------------------------------------------------------------
-- 2. lib/settings_store: the two settings
-- ---------------------------------------------------------------------------
print("settings store")
do
  local enabled, minimum = settingsStore.flightLogPolicy(settingsStore.withDefaults({}))
  check("by default the log is off and the minimum is 30 s", enabled == false and minimum == 30,
    tostring(enabled) .. " " .. tostring(minimum))
  local s = settingsStore.withDefaults({flightlog = {enabled = 0, min_seconds = 9999}})
  check("an off switch in the file is off", s.flightlog.enabled == false)
  check("a minimum past 600 s is held at 600", s.flightlog.min_seconds == 600, tostring(s.flightlog.min_seconds))
  s = settingsStore.withDefaults({flightlog = {min_seconds = -5}})
  check("a negative minimum is held at 0", s.flightlog.min_seconds == 0, tostring(s.flightlog.min_seconds))
end

-- ---------------------------------------------------------------------------
-- 3. A missing file
-- ---------------------------------------------------------------------------
print("missing file")
do
  local missing = tmp .. ".missing"
  realRemove(missing)
  openOn(missing)
  -- A file that does not open is known at once, so there is nothing to wait for. With the
  -- settings at their defaults, writing is off, and the page says so above the empty log.
  local expected = {tabs("flights"), TEXT.writing_off, TEXT.no_flights}
  check("with writing off by default, the page says so above the no-flights notice", same(screen(), expected),
    show(screen()))
  wakeup()
  check("and a wakeup leaves it so", same(screen(), expected), show(screen()))
end

-- From here on writing is switched on, as a pilot who uses the log has it, so the screens below
-- carry no notice about it.
settingsStore.save(settingsStore.withDefaults({flightlog = {enabled = true, min_seconds = 30}}))

-- ---------------------------------------------------------------------------
-- 4. Flights, a flight's details, Models, a model's flights
-- ---------------------------------------------------------------------------
print("flights and models")
do
  writeFile(tmp, table.concat({
    HEADER,
    "2026-12-19,10:00:00,Alpha,,300,1000,4.10,4.30,1200,1400,,,,,10.5,80.2,30.5,55,7.90,8.10,,\n",
    full("2026-12-20,11:00:00,Beta,,600,2000") .. "\n",
    "garbage line\n",
    "2026-12-21,12:00:00,Alpha,,120\n",
  }))
  openOn(tmp)
  local wakeups = wakeUntilRead(10)
  check("a short file is read in one wakeup", wakeups == 1, "wakeups: " .. wakeups)
  local flightsScreen = {
    tabs("flights"),
    "3 flights, 17:00",
    "Date | Model | Time | mAh",
    "2026-12-21 12:00 | Alpha | 2:00 | - | [>]",
    "2026-12-20 11:00 | Beta | 10:00 | 2000 | [>]",
    "2026-12-19 10:00 | Alpha | 5:00 | 1000 | [>]",
  }
  check("Flights: count and time, the table header, the flights newest first", same(screen(), flightsScreen),
    show(screen()))
  check("Reload is offered on Flights, Save is not", reloadEnabled == true and saveEnabled == false)
  local beyond = {}
  for i = 1, #lines do
    for j = 1, #lines[i].buttons do
      local b = lines[i].buttons[j]
      if b.rect and b.rect.x + b.rect.w > HEADER_RIGHT_EDGE then
        beyond[#beyond + 1] = tostring(b.text) .. " ends at " .. (b.rect.x + b.rect.w)
      end
    end
  end
  local lastRow = rowButton(3)
  check("every button, the row's > included, ends at the header's right edge, not under the scrollbar",
    #beyond == 0 and lastRow.rect.x + lastRow.rect.w == HEADER_RIGHT_EDGE, table.concat(beyond, ", "))

  rowButton(3).press()
  check("> opens the flight with its statistics (fractions shown as whole °C)", same(screen(), {
    tabs("flights"),
    "2026-12-19 10:00:00",
    "Model | Alpha",
    "Flight time | 5:00",
    "Consumption | 1000 mAh",
    "Cell voltage | 4.10 - 4.30 V",
    "Headspeed P1 | 1200 - 1400 rpm",
    "Current | 10.5 - 80.2 A",
    "ESC temperature | 30 - 55 °C",
    "BEC voltage | 7.90 - 8.10 V",
  }), show(screen()))
  lastHeader.onBack()
  check("Back from the flight returns to the list", same(screen(), flightsScreen), show(screen()))

  rowButton(1).press()
  check("a five-column flight says it has no statistics", same(screen(), {
    tabs("flights"), "2026-12-21 12:00:00", "Model | Alpha", "Flight time | 2:00", TEXT.no_stats,
  }), show(screen()))
  lastHeader.onBack()

  button(TEXT.tab_models).press()
  local modelsScreen = {
    tabs("models"),
    "3 flights, 17:00",
    "Model | Flights | Time",
    "Alpha | 2 | 7:00 | [>]",
    "Beta | 1 | 10:00 | [>]",
  }
  check("Models: one row per model, most flights first", same(screen(), modelsScreen), show(screen()))

  rowButton(1).press()
  check("> on a model reads that model's flights", same(screen(), loadingScreen("flights")), show(screen()))
  wakeUntilRead(10)
  check("the model's flights alone, under its name and its own count", same(screen(), {
    tabs("flights"),
    "Alpha",
    "2 flights, 7:00",
    "Date | Model | Time | mAh",
    "2026-12-21 12:00 | Alpha | 2:00 | - | [>]",
    "2026-12-19 10:00 | Alpha | 5:00 | 1000 | [>]",
  }), show(screen()))
  lastHeader.onBack()
  check("Back from the model's flights returns to Models", same(screen(), modelsScreen), show(screen()))
  lastHeader.onBack()
  check("Back from Models leaves the page", leftPage == true)
end

-- ---------------------------------------------------------------------------
-- 5. Paging
-- ---------------------------------------------------------------------------
print("paging")
do
  local content = {HEADER}
  for i = 1, 45 do
    content[#content + 1] = full(string.format("2026-01-01,%02d:00:00,Gamma,,60,100", i % 24)) .. "\n"
  end
  writeFile(tmp, table.concat(content))
  openOn(tmp)
  -- Each wakeup counted the way Ethos counts toward its 20000-instruction callback limit. The
  -- stubbed form runs in Lua here, so the count is above what the radio spends on the same work.
  local wakeups, worst = 0, 0
  while wakeups < 10 do
    wakeups = wakeups + 1
    local n = 0
    debug.sethook(function() n = n + 1 end, "", 1)
    wakeup()
    debug.sethook()
    if n > worst then worst = n end
    if screen()[2] ~= TEXT.loading then break end
  end
  check("46 lines at 25 per wakeup take two", wakeups == 2, "wakeups: " .. wakeups)
  check("no wakeup, the one that builds the full page included, nears the 20000 limit", worst < 15000,
    "worst: " .. worst)
  local s = screen()
  check("page 1: the summary, the header, 20 flights and the pager", #s == 2 + 1 + 20 + 1, "lines: " .. #s)
  -- lineText lists a line's texts before its buttons: Prev, the range and Next sit on one line.
  check("the pager says which flights are shown", s[#s] == "1-20 of 45 | [" .. TEXT.prev .. "] | [" .. TEXT.next .. "]",
    s[#s])
  check("Prev is off on the first page", button(TEXT.prev).enabled == false)
  check("the newest flight is first", s[4] == "2026-01-01 21:00 | Gamma | 1:00 | 100 | [>]", s[4])
  button(TEXT.next).press()
  s = screen()
  check("Next shows flights 21 to 40", s[#s]:find("21-40 of 45", 1, true) ~= nil, s[#s])
  -- The 21st newest is the 25th line of the file: hour 25 % 24 = 1.
  check("the 21st newest flight heads page 2", s[4] == "2026-01-01 01:00 | Gamma | 1:00 | 100 | [>]", s[4])
  button(TEXT.next).press()
  s = screen()
  check("the last page holds the 5 oldest", s[#s]:find("41-45 of 45", 1, true) ~= nil and #s == 2 + 1 + 5 + 1,
    s[#s] .. " lines: " .. #s)
  check("Next is off on the last page", button(TEXT.next).enabled == false)

  -- Reload: a flight written since is read in.
  content[#content + 1] = full("2026-01-02,08:00:00,Delta,,90,300") .. "\n"
  writeFile(tmp, table.concat(content))
  lastHeader.onReload()
  check("Reload reads the file again", same(screen(), loadingScreen("flights")), show(screen()))
  wakeUntilRead(10)
  s = screen()
  check("after Reload the new flight is counted and first", s[2] == "46 flights, 46:30"
    and s[4] == "2026-01-02 08:00 | Delta | 1:30 | 300 | [>]", show(s))
end

-- ---------------------------------------------------------------------------
-- 6. Settings
-- ---------------------------------------------------------------------------
print("settings")
do
  openOn(tmp)
  wakeUntilRead(10)
  button(TEXT.tab_settings).press()
  check("Settings: the switch and the minimum", same(screen(), {
    tabs("settings"),
    TEXT.enabled .. " | <bool>",
    TEXT.min_seconds .. " | <number>",
  }), show(screen()))
  check("Save is off and Reload is off while nothing changed", saveEnabled == false and reloadEnabled == false)
  local switch, minimum = field("bool"), field("number")
  check("the fields show the saved values: on, 30 s", switch.get() == true and minimum.get() == 30)
  check("the minimum runs from 0 to 600 s", minimum.min == 0 and minimum.max == 600 and minimum.suffixText == "s")

  minimum.set(60)
  check("a change turns Save on", saveEnabled == true)
  lastDialog = nil
  button(TEXT.tab_flights).press()
  check("another tab with unsaved changes asks first", lastDialog ~= nil and dialogButton(APP.btn_save.translation) ~= nil
    and dialogButton(APP.btn_discard.translation) ~= nil and dialogButton(APP.btn_stay.translation) ~= nil)
  dialogButton(APP.btn_stay.translation).action()
  check("Stay keeps the settings tab", screen()[1] == tabs("settings"))
  button(TEXT.tab_flights).press()
  dialogButton(APP.btn_discard.translation).action()
  check("Discard goes to the other tab", screen()[1] == tabs("flights"))
  local enabled, minSeconds = settingsStore.flightLogPolicy(settingsStore.load())
  check("and nothing was saved", enabled == true and minSeconds == 30, tostring(enabled) .. " " .. tostring(minSeconds))

  button(TEXT.tab_settings).press()
  check("the settings tab starts from the saved values again", field("number").get() == 30)
  field("bool").set(false)
  field("number").set(45)
  lastDialog = nil
  lastHeader.onSave()
  check("Save asks first", lastDialog ~= nil and dialogButton(APP.btn_ok.translation) ~= nil)
  dialogButton(APP.btn_ok.translation).action()
  enabled, minSeconds = settingsStore.flightLogPolicy(settingsStore.load())
  check("OK writes both settings to the file", enabled == false and minSeconds == 45,
    tostring(enabled) .. " " .. tostring(minSeconds))
  check("Save is off again after the save", saveEnabled == false)
  lastDialog = nil
  button(TEXT.tab_models).press()
  check("saved settings let another tab open without asking", lastDialog == nil and screen()[1] == tabs("models"))
  check("with writing saved off, Models says so", screen()[2] == TEXT.writing_off, screen()[2])
end

-- ---------------------------------------------------------------------------
-- 5b. Models: paged like the flights, so a long list of models stays under the callback limit.
-- ---------------------------------------------------------------------------
print("models paging")
do
  local function contains(list, text)
    for _, line in ipairs(list) do if line == text then return true end end
    return false
  end
  local bus = requireModule("lib/bus.lua")
  bus.publish("session.update", {isArmed = false})
  local content = {HEADER}
  for i = 1, 120 do content[#content + 1] = full(string.format("2026-12-21,10:00:00,M%03d,,60,100", i)) .. "\n" end
  writeFile(tmp, table.concat(content))
  openOn(tmp)
  local guard = 0
  repeat guard = guard + 1; wakeup() until screen()[#screen()] ~= TEXT.loading or guard > 100

  local function countInstructions(fn)
    local n = 0
    debug.sethook(function() n = n + 1 end, "", 100)
    fn()
    debug.sethook()
    return n * 100
  end
  local cost = countInstructions(function() button(TEXT.tab_models).press() end)
  local s = screen()
  local rows = 0
  for _, text in ipairs(s) do if text:find(" | 1 | 1:00 | [>]", 1, true) then rows = rows + 1 end end
  check("Models: 20 models on the first page, not all 120", rows == 20, "rows: " .. rows)
  check("Models: the pager says 1-20 of 120", s[#s]:find("1-20 of 120", 1, true) ~= nil, s[#s])
  check("Models: the first page is the first 20 by name", contains(s, "M001 | 1 | 1:00 | [>]")
    and contains(s, "M020 | 1 | 1:00 | [>]") and not contains(s, "M021 | 1 | 1:00 | [>]"), show(s))
  check("Models: one tab switch to a page of 20 costs well under the callback limit", cost < 15000,
    "instructions: " .. cost)
  check("Models: Prev is off on the first page", button(TEXT.prev).enabled == false)

  button(TEXT.next).press()
  s = screen()
  check("Models: Next shows models 21 to 40", s[#s]:find("21-40 of 120", 1, true) ~= nil, s[#s])
  check("Models: the 21st model heads page 2", contains(s, "M021 | 1 | 1:00 | [>]")
    and not contains(s, "M020 | 1 | 1:00 | [>]"), show(s))
  for _ = 1, 5 do button(TEXT.next).press() end
  s = screen()
  check("Models: the last page holds the last 20", s[#s]:find("101-120 of 120", 1, true) ~= nil, s[#s])
  check("Models: Next is off on the last page", button(TEXT.next).enabled == false)

  button(TEXT.tab_flights).press()
  button(TEXT.tab_models).press()
  check("Models: a new visit starts on the first page", screen()[#screen()]:find("1-20 of 120", 1, true) ~= nil,
    screen()[#screen()])
  if cleanup then cleanup() end
  cleanup = nil
end

-- ---------------------------------------------------------------------------
-- 6. Armed: the lock holds for the page's whole life, not only at the opening.
-- ---------------------------------------------------------------------------
print("armed")
do
  local bus = requireModule("lib/bus.lua")
  local function last(list) return list[#list] end
  local big = {HEADER}
  for i = 1, 60 do big[#big + 1] = full(string.format("2026-12-21,17:%02d:00,Heli X,,60,100", i % 60)) .. "\n" end
  writeFile(tmp, table.concat(big))

  bus.publish("session.update", {isArmed = false})
  openOn(tmp)
  wakeup()
  check("disarmed, the list is still being read", last(screen()) == TEXT.loading, show(screen()))
  check("Reload is offered while disarmed", reloadEnabled == true)

  bus.publish("session.update", {isArmed = true})
  check("arming during the read stops it at once: the armed notice, no list", last(screen()) == TEXT.armed_stop,
    show(screen()))
  check("the notice is the only line of the list, no partial totals", #screen() <= 3, show(screen()))
  check("Reload is off while armed", reloadEnabled == false)
  local frozen = show(screen())
  wakeup()
  wakeup()
  wakeup()
  check("wakeups while armed read nothing", show(screen()) == frozen, show(screen()))
  lastHeader.onReload()
  check("Reload while armed does nothing", show(screen()) == frozen, show(screen()))

  bus.publish("session.update", {isArmed = false})
  check("disarming does not resume the read by itself", show(screen()) == frozen, show(screen()))
  check("Reload is offered again after disarming", reloadEnabled == true)
  lastHeader.onReload()
  local wakeups = 0
  repeat
    wakeups = wakeups + 1
    wakeup()
  until last(screen()) ~= TEXT.loading or wakeups > 10
  check("Reload reads the log again, to the end, in more than one wakeup", last(screen()) ~= TEXT.armed_stop
    and wakeups >= 3, "wakeups: " .. wakeups .. " " .. show(screen()))
  local summary = false
  for _, text in ipairs(screen()) do
    if text == "60 flights, 1:00:00" then summary = true end
  end
  check("the list shows all 60 flights", summary, show(screen()))

  -- A list that is read to the end costs nothing more while armed, so it stays on the screen.
  local listed = show(screen())
  bus.publish("session.update", {isArmed = true})
  check("armed again, a finished list stays, and Reload is off", last(screen()) ~= TEXT.armed_stop
    and reloadEnabled == false, show(screen()))
  -- A repeat of the same state draws nothing: counted through the form's clear().
  local clears = 0
  local realClear = form.clear
  form.clear = function() clears = clears + 1; realClear() end
  bus.publish("session.update", {isArmed = true})
  check("a repeat of the same state draws nothing", clears == 0, "redraws: " .. clears)
  form.clear = realClear
  check("the finished list is the same after arming", show(screen()) == listed, show(screen()))
  bus.publish("session.update", {isArmed = false})

  -- A page opened while the model is armed never reads at all.
  bus.publish("session.update", {isArmed = true})
  openOn(tmp)
  check("a page opened while armed shows the notice straight away", last(screen()) == TEXT.armed_stop,
    show(screen()))
  wakeup()
  wakeup()
  check("and does not read while armed", last(screen()) == TEXT.armed_stop, show(screen()))
  bus.publish("session.update", {isArmed = false})
  lastHeader.onReload()
  wakeUntilRead(10)
  check("disarmed, it reads the log", last(screen()) ~= TEXT.armed_stop)

  -- A flight opened from the list is still shown while armed: it is in memory already.
  bus.publish("session.update", {isArmed = false})
  if cleanup then cleanup() end
  cleanup = nil
end

realRemove(tmp)
os.remove(SETTINGS_FILE)

print("")
print(string.format("%d checks, %d failures", checks, failures))
if failures > 0 then
  os.exit(1)
end
print("ALL CHECKS PASSED")
