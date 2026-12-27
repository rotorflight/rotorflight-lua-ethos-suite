-- Run from the repository root with Lua 5.4: lua5.4 bin/tune_advisor_load/verify_tune_advisor_load.lua
--
-- Issue #2861: opening the Tune Advisor with saved flights stopped with "Max
-- instructions count reached ...tasks/background.lua:258". The page read
-- history.csv, changes.csv and its advice in one go: on the open press (23578
-- instructions with five flights), and inside the background task's tick when
-- the aircraft arrived with a session.update after the page had opened (bus
-- handlers run where the publish happens). Ethos aborts a callback at 20000.
--
-- Drives the real lib/tune_history_reader.lua, lib/tune_history.lua,
-- lib/tune_history_changes.lua, lib/bus.lua and app/pages/tune_advisor.lua on
-- real files (LOGS: is mapped to temporary files) and counts the VM
-- instructions of functions under src/rfsuite/, as bin/perf/ does. Pins:
--   * the reader returns exactly what the one-shot parse returned, for the
--     flights (marks, foreign and missing files, CRLF, stray lines) and for
--     the Apply record (rows, the backup alone, legacy rows, no record);
--   * every step() stays under STEP_BUDGET with five flights and a 16 KiB
--     record;
--   * the page's open press, a session.update that brings the aircraft and a
--     tune_history.saved stay under HANDLER_BUDGET: none of them parses;
--   * the page then reads over its wakeups, each under WAKE_BUDGET, shows
--     "Loading..." until done and the advice after;
--   * leaving the page, or Reload, part way closes the open record.

local ROOT = "src/rfsuite/"
local LIMIT = 20000
-- A quarter of the limit: the page's wakeup adds render() (~2900) to the last step
local STEP_BUDGET = 5000
-- What a callback may cost that only starts a read
local HANDLER_BUDGET = 8000
-- Half the limit: a wakeup steps the reader once, and renders when it is done
local WAKE_BUDGET = 10000

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print("  ok    " .. label)
  else
    failures = failures + 1
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

-- ---------------------------------------------------------------------------
-- LOGS: on real temporary files, flat: one file per LOGS: path
-- ---------------------------------------------------------------------------
local BASE = os.tmpname()
local created = {}
local opened = {}                 -- {path, handle} of every LOGS: file opened for reading
local function real(path)
  local p = BASE .. "_" .. path:gsub("[:/\\]", "_")
  created[p] = true
  return p
end
local realOpen, realRename, realRemove = io.open, os.rename, os.remove
io.open = function(path, mode)
  if type(path) == "string" and path:sub(1, 5) == "LOGS:" then
    local handle, err = realOpen(real(path), mode)
    if handle and (mode or "r"):find("r") then opened[#opened + 1] = {path = path, handle = handle} end
    return handle, err
  end
  return realOpen(path, mode)
end
os.rename = function(from, to)
  if type(from) == "string" and from:sub(1, 5) == "LOGS:" then return realRename(real(from), real(to)) end
  return realRename(from, to)
end
os.remove = function(path)
  if type(path) == "string" and path:sub(1, 5) == "LOGS:" then return realRemove(real(path)) end
  return realRemove(path)
end
local function writeFile(path, text)
  local f = assert(realOpen(real(path), "wb"))
  f:write(text)
  f:close()
end
local function removeFile(path) realRemove(real(path)) end
local function openCount(pattern)
  local n = 0
  for _, o in ipairs(opened) do
    if o.path:find(pattern, 1, true) and io.type(o.handle) == "file" then n = n + 1 end
  end
  return n
end
-- Every open of a LOGS: file, open or already closed
local function opens(pattern)
  local n = 0
  for _, o in ipairs(opened) do
    if o.path:find(pattern, 1, true) then n = n + 1 end
  end
  return n
end

-- ---------------------------------------------------------------------------
-- Ethos stand-ins: only what the page touches
-- ---------------------------------------------------------------------------
system = {getVersion = function() return {simulation = false} end}
FONT_S, LEFT, TEXT_LEFT, CENTERED = 0, 0, 0, 0
local drawn = {}
lcd = setmetatable({
  getWindowSize = function() return 800, 480 end,
  darkMode = function() return false end,
  getTextSize = function(t) return #t * 6, 12 end,
  drawText = function(_, _, text) drawn[#drawn + 1] = text end,
}, {__index = function() return function() end end})
local field = setmetatable({}, {__index = function() return function() end end})
form = {
  clear = function() end,
  height = function() return 60 end,
  addLine = function() return field end,
  addChoiceField = function() return field end,
  getFieldSlots = function() return {{x = 0, y = 0, w = 100, h = 30}} end,
  openDialog = function() end,
}

local headerOpts
local cache = {
  ["app/header.lua"] = {build = function(_, o)
    headerOpts = o
    return {setSaveEnabled = function() end, setToolEnabled = function() end,
      focusMenu = function() end, focusReload = function() end}
  end},
}
package.loaded["rfsuite.lib.require"] = function(path)
  if cache[path] == nil then
    local result = assert(loadfile(ROOT .. path))()
    cache[path] = result == nil and true or result
  end
  return cache[path]
end
local requireModule = package.loaded["rfsuite.lib.require"]

-- ---------------------------------------------------------------------------
-- Instruction count: functions defined under src/rfsuite/ only
-- ---------------------------------------------------------------------------
local count = 0
local isSuite = setmetatable({}, {__mode = "k"})
local getinfo = debug.getinfo
local function hook()
  local f = getinfo(2, "f").func
  local suite = isSuite[f]
  if suite == nil then
    suite = getinfo(f, "S").source:find("src/rfsuite/", 1, true) ~= nil
    isSuite[f] = suite
  end
  if suite then count = count + 1 end
end
local function measure(fn, ...)
  local c0 = count
  debug.sethook(hook, "", 1)
  local ok, err = pcall(fn, ...)
  debug.sethook()
  if not ok then error(err, 0) end
  return count - c0
end

local tuneHistory = requireModule("lib/tune_history.lua")
check("the boot-resident history module leaves the reader unloaded",
  package.loaded["rfsuite.lib.tune_history_reader"] == nil)
local changes = requireModule("lib/tune_history_changes.lua")
local historyReader = requireModule("lib/tune_history_reader.lua")
local tuneAdvisor = requireModule("lib/msp_tune_advisor.lua")

local MCU = "abc123"
local HISTORY = "LOGS:/rfsuite/tune/" .. MCU .. "/history.csv"
local CHANGES = "LOGS:/rfsuite/tune/" .. MCU .. "/changes.csv"

-- ---------------------------------------------------------------------------
-- The one-shot parse before #2861 (lib/tune_history.lua read() at c9b6486e1),
-- kept as the reference the reader must match
-- ---------------------------------------------------------------------------
local function referenceRead(mcuId)
  local FIELDS, HEADER, AXIS_NAMES = tuneHistory.FIELDS, tuneHistory.HEADER, tuneHistory.AXIS_NAMES
  local MARK_PATTERN = "^" .. tuneHistory.MARK .. ",([^,]*),([^,]*)$"
  local function newAxis()
    local a = {spBands = {}, collBands = {}}
    for i = 1, 3 do
      a.spBands[i] = {gain = 0, count = 0}
      a.collBands[i] = {gain = 0, count = 0}
    end
    for _, f in ipairs(FIELDS) do
      if not f.band then a[f[2]] = 0 end
    end
    return a
  end
  local flights = {}
  local f = io.open(tuneHistory.path(mcuId), "rb")
  if not f then return flights end
  local text = f:read("a")
  f:close()
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
  if lines[1] ~= HEADER then return flights end
  local current, lastWasRow = nil, false
  for i = 2, #lines do
    local cols = {}
    for v in (lines[i] .. ","):gmatch("([^,]*),") do cols[#cols + 1] = v end
    local axis = nil
    for n = 1, 3 do
      if AXIS_NAMES[n] == cols[3] then axis = n end
    end
    local isRow = axis ~= nil and #cols == #FIELDS + 3
    if not isRow and lastWasRow then
      local markDate, markSeconds = lines[i]:match(MARK_PATTERN)
      if markDate then current.contains = {date = markDate, seconds = tonumber(markSeconds) or 0} end
    end
    lastWasRow = isRow
    if isRow then
      if not current or current.date ~= cols[1] or current.axes[axis] then
        current = {date = cols[1], seconds = tonumber(cols[2]) or 0, axes = {}}
        flights[#flights + 1] = current
      end
      local a = newAxis()
      for n, fd in ipairs(FIELDS) do
        local v = tonumber(cols[n + 3]) or 0
        if fd.band then a[fd.band][fd.index][fd[2]] = v else a[fd[2]] = v end
      end
      current.axes[axis] = a
    end
  end
  return flights
end

local function same(a, b, path)
  path = path or "value"
  if type(a) ~= type(b) then return false, path .. ": " .. type(a) .. " vs " .. type(b) end
  if type(a) ~= "table" then
    if a == b then return true end
    return false, path .. ": " .. tostring(a) .. " vs " .. tostring(b)
  end
  for k, v in pairs(a) do
    local ok, why = same(v, b[k], path .. "." .. tostring(k))
    if not ok then return false, why end
  end
  for k in pairs(b) do
    if a[k] == nil then return false, path .. "." .. tostring(k) .. ": missing" end
  end
  return true
end

-- Reads to the end, one step per call; returns the reader, the steps and the
-- dearest step's instructions
local function readAll(history, record)
  local reader = historyReader.new(MCU, history, record)
  local steps, worst, total = 0, 0, 0
  while true do
    local done
    local cost = measure(function() done = reader:step() end)
    steps, total = steps + 1, total + cost
    if cost > worst then worst = cost end
    if done then break end
    if steps > 1000 then error("the reader never finished") end
  end
  return reader, steps, worst, total
end

-- ---------------------------------------------------------------------------
-- Five flights, saved by the real tuneHistory.save() from the advisor's
-- simulator fixture
-- ---------------------------------------------------------------------------
local function fixtureReplies(seconds, f)
  local replies = {}
  for axis = 1, 3 do
    local m = tuneAdvisor.buildReadMessage(axis, function(d) replies[axis] = d end)
    local buf = {}
    for i, b in ipairs(m.simulatorResponse) do buf[i] = b end
    m.processReply(nil, buf)
    replies[axis].seconds = seconds
    local a = replies[axis].a
    a.polar, a.ring, a.relaxType, a.pidProfile, a.rateProfile = 0, 150, 2, 1, 1
    a.ffCount = a.ffCount + f
  end
  return replies
end
local realDate = os.date
local function saveFlights(n)
  removeFile(HISTORY)
  for f = 1, n do
    os.date = function() return string.format("2026-12-%02d 10:00:00", f) end
    tuneHistory.save(MCU, "Bench", fixtureReplies(100 + f, f), nil)
  end
  os.date = realDate
end

-- An Apply record just under the 16 KiB at which an Apply starts it afresh
local function bigRecord()
  local out = {"date,axis,setting,from,to,pid_profile"}
  local bytes, i = 0, 0
  while bytes < 16 * 1024 - 64 do
    i = i + 1
    local line = string.format("2026-12-01 10:%02d:%02d,%s,%s,%d,%d,%d", (i // 60) % 60, i % 60,
      ({"roll", "pitch", "yaw"})[i % 3 + 1], ({"P", "F", "rcRate", "sRate"})[i % 4 + 1], 40 + i % 30, 41 + i % 30, i % 6 + 1)
    out[#out + 1] = line
    bytes = bytes + #line + 1
  end
  out[#out + 1] = ""
  return table.concat(out, "\n"), i
end

print("The reader returns what the one-shot parse returned")
do
  saveFlights(5)
  local reader = readAll(true, false)
  local ok, why = same(reader.flights, referenceRead(MCU))
  check("five saved flights read the same", ok and #reader.flights == 5, why or #reader.flights)
  check("tuneHistory.read() reads the same", same(tuneHistory.read(MCU), referenceRead(MCU)))

  local text = assert(realOpen(real(HISTORY), "rb")):read("a")
  local header, firstRow = text:match("^([^\n]*)\n([^\n]*)\n")
  local secondRow = text:match("^[^\n]*\n[^\n]*\n([^\n]*)\n")
  local cases = {
    {"marks after a row, after a stray line and at the end",
      header .. "\n" .. firstRow .. "\ncontains,2026-11-30 10:00:00,99\n" .. secondRow
        .. "\nnot a row\ncontains,x,1\n" .. firstRow:gsub("^2026%-12%-01", "2026-12-07") .. "\ncontains,2026-12-01 10:00:00,101\n"},
    {"CRLF line endings and blank lines", text:gsub("\n", "\r\n\r\n")},
    {"a row with a column missing is skipped", header .. "\n" .. firstRow:gsub(",[^,]*$", "") .. "\n" .. secondRow .. "\n"},
    {"a file with other columns reads as no flights", "date,flight_seconds,axis,p\n" .. firstRow .. "\n"},
    {"an empty file reads as no flights", ""},
    {"a header alone reads as no flights", header .. "\n"},
  }
  for _, c in ipairs(cases) do
    writeFile(HISTORY, c[2])
    local r = readAll(true, false)
    local okCase, whyCase = same(r.flights, referenceRead(MCU))
    check(c[1], okCase, whyCase)
  end
  removeFile(HISTORY)
  local r = readAll(true, false)
  check("no file reads as no flights", #r.flights == 0 and same(r.flights, referenceRead(MCU)))
  check("history only leaves the record unread", r.changes == nil)
end

print("The reader returns what readChanges() returned")
do
  removeFile(CHANGES .. ".old")
  local record, rows = bigRecord()
  writeFile(CHANGES, record)
  local r = readAll(false, true)
  local ok, why = same(r.changes, changes.readChanges(MCU))
  check("a 16 KiB record reads the same, row by row", ok and #r.changes == rows, why or #r.changes)
  check("the record is closed once read", openCount("changes.csv") == 0)
  check("the record only leaves the flights unread", r.flights == nil)
  check("group() groups as the reader does", same(historyReader.group(r.changes), r.byKey))
  local full = changes.readChanges(MCU)
  local differs, asked = nil, 0
  for axis = 1, 3 do
    for _, key in ipairs({"P", "F", "rcRate", "sRate", "B"}) do
      for profile = 0, 6 do
        local pid = profile > 0 and profile or nil
        for value = 35, 75 do
          asked = asked + 1
          local want = tuneHistory.pilotValue(full, axis, key, value, pid)
          local got = tuneHistory.pilotValue(r.byKey[axis .. "|" .. key] or {}, axis, key, value, pid)
          if got ~= want and not differs then
            differs = string.format("axis %d %s profile %s value %d: %s vs %s", axis, key, tostring(pid), value, got, want)
          end
        end
      end
    end
  end
  check("the pilot's own value from one setting's rows is the one from the whole record ("
    .. asked .. " asked)", differs == nil, differs)

  writeFile(CHANGES, "date,axis,setting,from,to\n2026-01-01 10:00:00,roll,P,50,55\r\nnot a row\n"
    .. "2026-01-02 10:00:00,yaw,F,-3,4,2\n2026-01-03 10:00:00,sideways,P,1,2,1\n2026-01-04 10:00:00,pitch,B,7,8,")
  r = readAll(false, true)
  ok, why = same(r.changes, changes.readChanges(MCU))
  check("legacy rows, CRLF, stray lines and a last line without terminator read the same", ok and #r.changes == 3, why or #r.changes)

  writeFile(CHANGES .. ".old", record)
  removeFile(CHANGES)
  r = readAll(false, true)
  check("the backup alone reads the same", same(r.changes, changes.readChanges(MCU)) and #r.changes == rows)
  removeFile(CHANGES .. ".old")
  r = readAll(false, true)
  check("no record reads as no changes", #r.changes == 0)
end

print("No step parses a whole file")
do
  saveFlights(5)
  writeFile(CHANGES, (bigRecord()))
  local _, steps, worst, total = readAll(true, true)
  print(string.format("        five flights and a 16 KiB record: %d steps, %d instructions in all, %d at most",
    steps, total, worst))
  check("every step stays under " .. STEP_BUDGET .. " instructions", worst < STEP_BUDGET, worst)
  check("together they are more than one callback may run", total > LIMIT, total)
end

-- ---------------------------------------------------------------------------
-- The page
-- ---------------------------------------------------------------------------
local LOADING = "@i18n(app.msg_loading)@"
local READING = "@i18n(app.modules.tune_advisor.reading)@"
local DATA = "@i18n(app.modules.tune_advisor.data_flights_fmt)@"
local function snapshot(mcuId, fcVersion)
  return {connected = true, isArmed = false, mcuId = mcuId, pidProfile = 1, rateProfile = 1,
    fcVersion = fcVersion, handshake = {mcuId = mcuId ~= nil}}
end

local bus, wakeupFn, paintFn, cleanupFn
local function freshBus()
  package.loaded["rfsuite.bus"] = nil
  cache["lib/bus.lua"] = nil
  bus = requireModule("lib/bus.lua")
end
local function openPage()
  local page = assert(loadfile(ROOT .. "app/pages/tune_advisor.lua"))()
  return measure(function()
    page.open({
      setWakeupHandler = function(f) wakeupFn = f end,
      setPaintHandler = function(f) paintFn = f end,
      setCleanupHandler = function(f) cleanupFn = f end,
      setEventHandler = function() end,
      onBack = function() end,
    })
  end)
end
local function shows(text)
  drawn = {}
  paintFn()
  for _, t in ipairs(drawn) do
    if t == text then return true end
  end
  return false
end
-- Wakeups until the page stops showing "Loading..."; returns their number and
-- the dearest one's instructions
local function wakeUntilLoaded()
  local n, worst = 0, 0
  repeat
    local cost = measure(wakeupFn)
    if cost > worst then worst = cost end
    n = n + 1
  until not shows(LOADING) or n > 100
  return n, worst
end

saveFlights(5)
writeFile(CHANGES, (bigRecord()))

print("Open with the aircraft known: the open press only starts the read")
do
  freshBus()
  bus.publish("session.update", snapshot(MCU))
  local cost = openPage()
  print(string.format("        open press: %d instructions", cost))
  check("the open press stays under " .. HANDLER_BUDGET .. " instructions", cost < HANDLER_BUDGET, cost)
  check("the page shows Loading... after the open press", shows(LOADING))
  local n, worst = wakeUntilLoaded()
  print(string.format("        %d wakeups, %d instructions at most", n, worst))
  check("each wakeup stays under " .. WAKE_BUDGET .. " instructions", worst < WAKE_BUDGET, worst)
  check("the advice is shown once read", shows(DATA) and not shows(LOADING))
  cleanupFn()
end

print("The aircraft arrives after the open: the background task's tick only starts the read")
do
  freshBus()
  bus.publish("session.update", snapshot(nil))
  openPage()
  check("without an aircraft nothing is read", not shows(LOADING))
  local cost = measure(bus.publish, "session.update", snapshot(MCU))
  print(string.format("        session.update with the aircraft: %d instructions", cost))
  check("the session.update that brings the aircraft stays under " .. HANDLER_BUDGET .. " instructions",
    cost < HANDLER_BUDGET, cost)
  check("the page shows Loading... after it", shows(LOADING))
  local _, worst = wakeUntilLoaded()
  check("each wakeup stays under " .. WAKE_BUDGET .. " instructions", worst < WAKE_BUDGET, worst)
  check("the advice is shown once read", shows(DATA))

  cost = measure(bus.publish, "tune_history.saved", MCU)
  print(string.format("        tune_history.saved: %d instructions", cost))
  check("a flight saved while the page is open stays under " .. HANDLER_BUDGET .. " instructions",
    cost < HANDLER_BUDGET, cost)
  check("the page reads again after a save", shows(LOADING))
  wakeUntilLoaded()
  check("and shows the advice again", shows(DATA))
  cleanupFn()
end

print("A capture still reading: open and Reload wait, no files or probe")
do
  freshBus()
  local probes = 0
  bus.subscribe("msp.request", function(msg)
    if msg.command == tuneAdvisor.READ_COMMAND then probes = probes + 1 end
  end)
  bus.publish("tune_history.state", "reading")
  bus.publish("session.update", snapshot(MCU, "4.7.0"))
  local historyOpens, changeOpens = opens("history.csv"), opens("changes.csv")
  local cost = openPage()
  print(string.format("        open press during a capture: %d instructions", cost))
  check("the open press during a capture stays under " .. HANDLER_BUDGET .. " instructions",
    cost < HANDLER_BUDGET, cost)
  check("the page shows the capture is being read", shows(READING) and not shows(LOADING))
  local n = 0
  repeat wakeupFn(); n = n + 1 until n > 5
  check("no flight file is opened while the capture reads",
    opens("history.csv") == historyOpens and opens("changes.csv") == changeOpens)
  check("no probe is sent while the capture reads", probes == 0, probes)
  headerOpts.onReload()
  n = 0
  repeat wakeupFn(); n = n + 1 until n > 5
  check("Reload while reading waits too",
    opens("history.csv") == historyOpens and opens("changes.csv") == changeOpens)
  check("Reload while reading sends no probe either", probes == 0, probes)
  bus.publish("tune_history.state", "idle")
  check("the page starts Loading once the capture ends", shows(LOADING))
  local _, worst = wakeUntilLoaded()
  check("each wakeup stays under " .. WAKE_BUDGET .. " instructions", worst < WAKE_BUDGET, worst)
  check("the advice is shown once read", shows(DATA) and not shows(LOADING))
  check("one probe is sent once the capture ends", probes == 1, probes)
  cleanupFn()
end

print("A capture starting while the flights are being read stops the read")
do
  freshBus()
  bus.publish("session.update", snapshot(MCU, "4.7.0"))
  openPage()
  local n = 0
  repeat wakeupFn(); n = n + 1 until openCount("changes.csv") > 0 or n > 50
  check("(setup) the record is open while the flights are read", openCount("changes.csv") == 1)
  local historyOpens, changeOpens = opens("history.csv"), opens("changes.csv")
  bus.publish("tune_history.state", "reading")
  check("the open record is closed when the capture starts",
    openCount("history.csv") == 0 and openCount("changes.csv") == 0)
  n = 0
  repeat wakeupFn(); n = n + 1 until n > 5
  check("no flight file is opened while the capture reads",
    opens("history.csv") == historyOpens and opens("changes.csv") == changeOpens)
  check("the page shows the capture is being read", shows(READING))
  bus.publish("tune_history.state", "idle")
  check("the page starts Loading once the capture ends", shows(LOADING))
  wakeUntilLoaded()
  check("the advice is shown once read", shows(DATA))
  check("the files are read once after the capture",
    opens("history.csv") == historyOpens + 1 and opens("changes.csv") == changeOpens + 1,
    (opens("history.csv") - historyOpens) .. " / " .. (opens("changes.csv") - changeOpens))
  cleanupFn()
end

print("A flight saved during the capture waits for it before the files are read")
do
  freshBus()
  bus.publish("session.update", snapshot(MCU, "4.7.0"))
  openPage()
  wakeUntilLoaded()
  check("(setup) the advice is shown", shows(DATA))
  bus.publish("tune_history.state", "reading")
  local before = opens("changes.csv")
  bus.publish("tune_history.saved", MCU)
  local n = 0
  repeat wakeupFn(); n = n + 1 until n > 5
  check("a save during the capture does not start a read", opens("changes.csv") == before)
  check("the page still shows the capture is being read", shows(READING))
  bus.publish("tune_history.state", "idle")
  check("the page reads once the capture ends", shows(LOADING))
  wakeUntilLoaded()
  check("and shows the advice again", shows(DATA))
  check("the file was read once after the capture", opens("changes.csv") == before + 1,
    opens("changes.csv") - before)
  cleanupFn()
end

print("Leaving the page, or Reload, part way closes the record")
do
  freshBus()
  bus.publish("session.update", snapshot(MCU))
  openPage()
  local n = 0
  repeat wakeupFn(); n = n + 1 until openCount("changes.csv") > 0 or n > 50
  check("the record is open while it is read", openCount("changes.csv") == 1)
  headerOpts.onReload()
  check("Reload closes it and starts again", openCount("changes.csv") == 0 and shows(LOADING))
  n = 0
  repeat wakeupFn(); n = n + 1 until openCount("changes.csv") > 0 or n > 50
  cleanupFn()
  check("leaving the page closes it", openCount("changes.csv") == 0)

  freshBus()
  bus.publish("session.update", snapshot(MCU))
  openPage()
  n = 0
  repeat wakeupFn(); n = n + 1 until openCount("changes.csv") > 0 or n > 50
  headerOpts.onBack()
  check("Back closes it", openCount("changes.csv") == 0)
end

for p in pairs(created) do realRemove(p) end
realRemove(BASE)

print(string.format("%d checks, %d failed", checks, failures))
if failures > 0 then os.exit(1) end
