-- Behaviour check for lib/flight_log.lua (#2345, part 1): one CSV line per finished flight.
--
-- Run it:
--     lua5.4 bin/flight_log/verify_flight_log.lua
--
-- LOGS: is mapped to real temporary files, so the writer runs against an actual file: the
-- header once, the line format, the statistics columns, the refusals (no start time, a size
-- that cannot be verified), a line the card took only part of, and the start time that the flight
-- timer hands over. Ethos' os.stat, os.mkdir, os.rename and os.remove are stood in for on the
-- workstation; the radio itself is not part of this check.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. detail .. ")") or ""))
end

-- ---------------------------------------------------------------------------
-- LOGS: on real temporary files, one flat file per LOGS: path
-- ---------------------------------------------------------------------------
local BASE = os.tmpname()
local created = {}
local function real(path)
  local p = BASE .. "_" .. path:gsub("[:/\\]", "_")
  created[#created + 1] = p
  return p
end
local function isLogs(path)
  return type(path) == "string" and path:sub(1, 5) == "LOGS:"
end

local realOpen, realRemove, realRename = io.open, os.remove, os.rename

-- A size that is wrong on purpose for one os.stat call, to exercise the verification.
local lieOnCall = nil
local statCalls = 0

-- Write modes are opened binary: Ethos does no newline translation, and a text-mode handle on
-- Windows would write CRLF, so the size the card holds would not be the bytes the writer counted.
-- When set, a read-only handle on a log file cannot seek: the tail of the file cannot be read.
local tailUnreadable = false
-- With tailUnreadable set: true makes seek return nil and an error message instead of raising, as
-- a failed seek does in Lua 5.4 (the pcall around it then sees no exception).
local tailSeekReturnsNil = false

io.open = function(path, mode)
  if isLogs(path) then
    mode = mode or "r"
    if not mode:find("b") and not mode:find("r") then mode = mode .. "b" end
    local f = realOpen(real(path), mode)
    if f and tailUnreadable and mode:find("r") then
      -- Every method but seek goes to the real handle; seek fails the way an unsupported one does.
      return setmetatable({}, {__index = function(_, key)
        if key == "seek" then
          if tailSeekReturnsNil then return function() return nil, "Invalid argument" end end
          return function() error("seek is not supported") end
        end
        return function(_, ...) return f[key](f, ...) end
      end})
    end
    return f
  end
  return realOpen(path, mode)
end
os.stat = function(path)
  if not isLogs(path) then return nil end
  statCalls = statCalls + 1
  local f = realOpen(real(path), "rb")
  if not f then return nil end
  local size = f:seek("end")
  f:close()
  if lieOnCall == statCalls then
    lieOnCall = nil
    size = size + 1
  end
  return {mode = 0, size = size}
end
os.mkdir = function(path)
  if isLogs(path) then return true end
  return nil
end
os.remove = function(path)
  if isLogs(path) then return realRemove(real(path)) end
  return realRemove(path)
end
-- renameSilent: a rename that happens but reports nothing (Ethos may do this). renameBlockTo: a
-- rename into that path does not happen and reports nothing.
local renameSilent, renameBlockTo = false, nil
os.rename = function(from, to)
  if isLogs(from) then
    if renameBlockTo and to == renameBlockTo then return nil end
    local ok = realRename(real(from), real(to))
    if renameSilent then return nil end
    return ok
  end
  return realRename(from, to)
end

local function readAll(path)
  local f = realOpen(real(path), "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

local function writeAll(path, text)
  local f = assert(realOpen(real(path), "wb"))
  f:write(text)
  f:close()
end

local function cleanup()
  for _, p in ipairs(created) do pcall(realRemove, p) end
end

-- ---------------------------------------------------------------------------
-- The module, and the flight timer that hands it the start time
-- ---------------------------------------------------------------------------
local flightLog = assert(loadfile(ROOT .. "/src/rfsuite/lib/flight_log.lua"))()
local flightTimerSource = assert(loadfile(ROOT .. "/src/rfsuite/tasks/flight_timer.lua"))
local CSV = "LOGS:/rfsuite/flightlog/flights.csv"
local HEADER = flightLog.CSV_HEADER

local function fresh()
  writeAll(CSV, "")
end

-- Splits a CSV line into its fields (no quoting in this format).
local function fields(line)
  local out = {}
  for field in (line .. ","):gmatch("([^,]*),") do out[#out + 1] = field end
  return out
end

-- ---------------------------------------------------------------------------
print("the header and the first flight")
do
  -- The file does not exist yet: the first flight writes the header and its line.
  os.remove(CSV)
  local ok, reason = flightLog.append("2026-12-21 17:00:00", "Heli X", 95, nil)
  check("the first flight is written", ok == true, tostring(reason))
  check("the file starts with the header and the five-column line",
    readAll(CSV) == HEADER .. "2026-12-21,17:00:00,Heli X,,95\n",
    tostring(readAll(CSV)))
  check("the header names the statistics columns",
    HEADER == "date,time,model,battery_id,flight_s,mah,vcel_min,vcel_max,hs1_min,hs1_max,hs2_min,hs2_max,hs3_min,hs3_max,curr_min,curr_max,tesc_min,tesc_max,vbec_min,vbec_max,sags,sag_min\n")
end

print("a second flight appends without a second header")
do
  local ok = flightLog.append("2026-12-21 18:10:05", "Heli X", 312.4, nil)
  check("the second flight is written", ok == true)
  local text = readAll(CSV) or ""
  local _, headers = text:gsub("date,time,model", "")
  check("the header appears once", headers == 1, "found " .. headers)
  local lines = {}
  for line in text:gmatch("[^\n]+") do lines[#lines + 1] = line end
  check("two data lines after the header", #lines == 3)
  check("flight_s is rounded to whole seconds", fields(lines[3])[5] == "312")
end

print("the statistics columns")
do
  fresh()
  local record = {
    stats = {
      maxConsumption = 1234.6,
      minCellVoltage = 3.61, maxCellVoltage = 4.12,
      minCurrent = 2.0, maxCurrent = 38.4,
      minTempEsc = 41.2, maxTempEsc = 88.9,
      minBecVoltage = 5.98, maxBecVoltage = 6.02,
    },
    bands = {minRpmP1 = 1500, maxRpmP1 = 1700, maxRpmP2 = 2000},
  }
  local columns = flightLog.columnsFrom(record)
  check("mah is the consumption maximum (rounded down on write)", columns.mah == 1234.6)
  check("the profile 1 band fills hs1", columns.hs1_min == 1500 and columns.hs1_max == 1700)
  check("profile 2 has no minimum, so hs2_min is empty", columns.hs2_min == nil and columns.hs2_max == 2000)
  local ok = flightLog.recordFlight({startedAt = "2026-12-21 19:00:00", finishedSegment = 420}, "Heli X", record)
  check("the flight with statistics is written", ok == true)
  local line = readAll(CSV):match("\n([^\n]*)\n?$")
  check("the statistics line is exact",
    line == "2026-12-21,19:00:00,Heli X,,420,1234,3.61,4.12,1500,1700,,2000,,,2.0,38.4,41,89,5.98,6.02,,",
    tostring(line))
  check("the line has all the columns of the header",
    #fields(line) == #fields((HEADER:gsub("\n", ""))))
end

print("the five-column line for a flight without a record")
do
  fresh()
  local ok = flightLog.recordFlight({startedAt = "2026-12-21 20:00:00", finishedSegment = 60}, "Heli X", nil)
  check("written without statistics", ok == true)
  local line = readAll(CSV):match("\n([^\n]*)\n?$")
  check("five columns, the header alone is the format", line == "2026-12-21,20:00:00,Heli X,,60", tostring(line))
end

print("a flight copied at its end, written once its owner is known (#2345)")
do
  fresh()
  local record = {stats = {maxConsumption = 500.2}, bands = {}}
  local entry = flightLog.entry({startedAt = "2026-12-21 22:30:00", finishedSegment = 90}, "Heli X", record)
  -- The record moves on after the flight: a later flight's values must not reach the entry.
  record.stats.maxConsumption = 9999
  record.stats.minCellVoltage = 3.2
  local ok = flightLog.writeEntry(entry)
  check("the entry is written", ok == true)
  local line = readAll(CSV):match("\n([^\n]*)\n?$")
  check("with the statistics it had when the flight ended",
    line == "2026-12-21,22:30:00,Heli X,,90,500" .. string.rep(",", 16), tostring(line))

  fresh()
  local bare = flightLog.entry({startedAt = "2026-12-21 23:00:00", finishedSegment = 75}, "Heli X", nil)
  check("an entry without a record has no columns", bare.columns == nil)
  flightLog.writeEntry(bare)
  line = readAll(CSV):match("\n([^\n]*)\n?$")
  check("and is the five-column line", line == "2026-12-21,23:00:00,Heli X,,75", tostring(line))

  local refused, reason = flightLog.writeEntry(nil)
  check("nothing to write is refused", refused == false and reason == "start", tostring(reason))
  check("a malformed event makes no entry", flightLog.entry(nil, "Heli X", nil) == nil)
end

print("the model name")
do
  fresh()
  flightLog.append("2026-12-21 21:00:00", "Heli, X", 30, nil)
  local line = readAll(CSV):match("\n([^\n]*)\n?$")
  check("a comma in the model name does not open a column",
    #fields(line) == 5 and fields(line)[3] == "Heli  X", tostring(line))
  flightLog.append("2026-12-21 21:05:00", nil, 30, nil)
  line = readAll(CSV):match("\n([^\n]*)\n?$")
  check("no model name writes an empty model column",
    fields(line)[3] == "", tostring(line))
end

print("refusals")
do
  fresh()
  local ok, reason = flightLog.recordFlight({finishedSegment = 30}, "Heli X", nil)
  check("a flight without a start time is refused", ok == false and reason == "start", tostring(reason))
  check("and nothing is written", (readAll(CSV) or "") == "")

  lieOnCall = statCalls + 2  -- the size measured after the write is one byte too large
  ok, reason = flightLog.append("2026-12-21 22:00:00", "Heli X", 60, nil)
  check("a size that does not match is reported, not assumed", ok == false and reason == "unverified", tostring(reason))
end

print("a line the card took only part of")
do
  writeAll(CSV, HEADER .. "2026-12-21,17:00:00,Heli X,,95")  -- no newline at the end
  local ok = flightLog.append("2026-12-21 23:00:00", "Heli X", 50, nil)
  check("the next flight is written", ok == true)
  local text = readAll(CSV)
  local lines = {}
  for line in text:gmatch("[^\n]+") do lines[#lines + 1] = line end
  check("the fragment stays a line of its own, and the new flight is a line of its own",
    #lines == 3 and lines[2] == "2026-12-21,17:00:00,Heli X,,95" and lines[3] == "2026-12-21,23:00:00,Heli X,,50",
    text)
end

print("a tail that cannot be read is a refusal, not an append onto a fragment")
do
  writeAll(CSV, HEADER .. "2026-12-21,17:00:00,Heli X,,95")  -- no newline at the end
  local before = readAll(CSV)
  tailUnreadable = true
  local ok, reason = flightLog.append("2026-12-21 23:30:00", "Heli X", 50, nil)
  tailUnreadable = false
  check("the append is refused with the reason tail", ok == false and reason == "tail", tostring(reason))
  check("and the file is left as it was", readAll(CSV) == before, readAll(CSV))
  ok = flightLog.append("2026-12-21 23:35:00", "Heli X", 50, nil)
  check("once the tail can be read again the next flight is written", ok == true)
end

print("a seek that returns nil (not an error) is also an unreadable tail")
do
  writeAll(CSV, HEADER .. "2026-12-21,17:00:00,Heli X,,95")  -- no newline at the end
  local before = readAll(CSV)
  tailUnreadable = true
  tailSeekReturnsNil = true
  local ok, reason = flightLog.append("2026-12-21 23:30:00", "Heli X", 50, nil)
  tailUnreadable = false
  tailSeekReturnsNil = false
  check("the append is refused with the reason tail", ok == false and reason == "tail", tostring(reason))
  check("and the file is left as it was", readAll(CSV) == before, readAll(CSV))
end

local BROKEN = "LOGS:/rfsuite/flightlog/flights.broken.csv"

print("a header cut short is moved aside, and the log starts again with a full header")
do
  os.remove(CSV)
  os.remove(BROKEN)
  local cut = string.sub(HEADER, 1, 40)  -- the first write was interrupted inside the header
  writeAll(CSV, cut)
  local ok, reason = flightLog.append("2026-12-21 23:40:00", "Heli X", 50, nil)
  check("the flight is written", ok == true, tostring(reason))
  check("the file starts with the full header and holds the flight",
    readAll(CSV) == HEADER .. "2026-12-21,23:40:00,Heli X,,50\n", readAll(CSV))
  check("the cut header is kept aside, not deleted", readAll(BROKEN) == cut, tostring(readAll(BROKEN)))
end

print("a complete header without its line feed is kept, and the line feed is added")
do
  os.remove(CSV)
  os.remove(BROKEN)
  writeAll(CSV, string.sub(HEADER, 1, -2))
  local ok, reason = flightLog.append("2026-12-21 23:45:00", "Heli X", 50, nil)
  check("the flight is written", ok == true, tostring(reason))
  check("the header is not replaced and the line starts on its own line",
    readAll(CSV) == HEADER .. "2026-12-21,23:45:00,Heli X,,50\n", readAll(CSV))
  check("no file is moved aside", readAll(BROKEN) == nil)
end

local STAGE = "LOGS:/rfsuite/flightlog/flights.new.csv"

print("a rename that happens but reports nothing still counts as moved")
do
  os.remove(CSV)
  os.remove(BROKEN)
  os.remove(STAGE)
  local cut = string.sub(HEADER, 1, 40)
  writeAll(CSV, cut)
  renameSilent = true
  local ok, reason = flightLog.append("2026-12-21 23:50:00", "Heli X", 50, nil)
  renameSilent = false
  check("the flight is written", ok == true, tostring(reason))
  check("the log starts with the full header and the flight",
    readAll(CSV) == HEADER .. "2026-12-21,23:50:00,Heli X,,50\n", readAll(CSV))
  check("the cut header is kept aside", readAll(BROKEN) == cut)
  check("the staging file is gone", readAll(STAGE) == nil)
end

print("a cut header that cannot be moved aside leaves the log as it was")
do
  os.remove(CSV)
  os.remove(BROKEN)
  os.remove(STAGE)
  local cut = string.sub(HEADER, 1, 40)
  writeAll(CSV, cut)
  renameBlockTo = BROKEN
  local ok, reason = flightLog.append("2026-12-21 23:55:00", "Heli X", 50, nil)
  renameBlockTo = nil
  check("the append is refused with the reason header", ok == false and reason == "header", tostring(reason))
  check("the file is left as it was", readAll(CSV) == cut, readAll(CSV))
  check("nothing is moved and no staging file stays", readAll(BROKEN) == nil and readAll(STAGE) == nil)
end

print("a flight is kept in the staging file when the new log cannot be swapped in")
do
  os.remove(CSV)
  os.remove(BROKEN)
  os.remove(STAGE)
  local cut = string.sub(HEADER, 1, 40)
  writeAll(CSV, cut)
  renameBlockTo = CSV
  local ok, reason = flightLog.append("2026-12-22 00:05:00", "Heli X", 50, nil)
  renameBlockTo = nil
  check("the append is refused with the reason header", ok == false and reason == "header", tostring(reason))
  check("the flight is kept in flights.new.csv",
    readAll(STAGE) == HEADER .. "2026-12-22,00:05:00,Heli X,,50\n", tostring(readAll(STAGE)))
  check("the cut header is kept aside", readAll(BROKEN) == cut)
end

print("a model name that starts like a spreadsheet formula is written as text")
do
  fresh()
  flightLog.append("2026-12-21 21:20:00", "=HYPERLINK(\"x\")", 30, nil)
  flightLog.append("2026-12-21 21:25:00", "-Heli", 30, nil)
  local lines = {}
  for line in readAll(CSV):gmatch("[^\n]+") do lines[#lines + 1] = line end
  local function model(line)
    local fields = {}
    for f in (line .. ","):gmatch("([^,]*),") do fields[#fields + 1] = f end
    return fields[3]
  end
  check("= is prefixed with an apostrophe", model(lines[2]) == "'=HYPERLINK( x )", tostring(model(lines[2])))
  check("- is prefixed with an apostrophe", model(lines[3]) == "'-Heli", tostring(model(lines[3])))
end

print("a model name with a quote or a line feed stays on one line")
do
  fresh()
  flightLog.append("2026-12-21 21:10:00", 'Heli "X"\nY\r', 30, nil)
  local text = readAll(CSV)
  local lines = {}
  for line in text:gmatch("[^\n]+") do lines[#lines + 1] = line end
  check("the header and one flight line, no record split", #lines == 2, text)
  check("the quote and the control characters become spaces",
    #lines == 2 and fields(lines[2])[3] == "Heli  X  Y", tostring(lines[2]))
end

print("the flight timer hands over the start time")
do
  -- The wall clock is counted here, so each stamp is known: every os.date call for a start time
  -- returns the next minute (10:01, 10:02, ...).
  local realDate = os.date
  local stamps = 0
  os.date = function(fmt, ...)
    if fmt == "%Y-%m-%d %H:%M:%S" then
      stamps = stamps + 1
      return "2026-12-21 10:0" .. stamps .. ":00"
    end
    return realDate(fmt, ...)
  end

  local timer = flightTimerSource()
  timer.reset()
  local _, _, event = timer.update(true, true, 100)
  check("arming opens the flight, no event yet", event == nil)
  local _, _, closed = timer.update(true, false, 130)
  check("disarming ends it with 30 seconds", closed ~= nil and closed.finishedSegment == 30,
    tostring(closed and closed.finishedSegment))
  check("the event carries the start time stamped at arming",
    closed ~= nil and closed.startedAt == "2026-12-21 10:01:00", tostring(closed and closed.startedAt))

  timer.reset()
  timer.update(true, true, 200)                     -- the second stamp: 10:02
  local _, _, e0 = timer.update(false, false, 210)  -- link lost, flight held open
  check("a link loss holds the flight without an event", e0 == nil)
  local _, _, e1 = timer.update(true, true, 215)    -- back in time: the same flight
  check("a reconnect within the grace keeps the flight", e1 == nil)
  -- 200 to 210 before the drop (10 s), 215 to 240 after it (25 s): the whole flight is 35 s.
  local _, _, e2 = timer.update(true, false, 240)
  check("the flight held across the drop ends once, with the whole time",
    e2 ~= nil and e2.finishedSegment == 35, tostring(e2 and e2.finishedSegment))
  check("the held flight keeps the start of its first arming, and the reconnect stamps nothing",
    e2 ~= nil and e2.startedAt == "2026-12-21 10:02:00" and stamps == 2,
    tostring(e2 and e2.startedAt) .. " stamps=" .. stamps)

  os.date = realDate
end

print("the flight log settings decide whether a flight is logged (Tools -> Flight log -> Settings)")
do
  local logged, reason = flightLog.shouldLog(95, true, 30)
  check("a flight at or over the minimum is logged", logged == true and reason == nil)
  check("exactly the minimum is logged", flightLog.shouldLog(30, true, 30) == true)
  logged, reason = flightLog.shouldLog(12, true, 30)
  check("an arm shorter than the minimum is a spool-up check, not logged",
    logged == false and reason == "short", tostring(reason))
  check("a minimum of 0 logs every arm, even 0 seconds", flightLog.shouldLog(0, true, 0) == true)
  logged, reason = flightLog.shouldLog(600, false, 30)
  check("the log switched off writes no flight", logged == false and reason == "disabled", tostring(reason))
  check("an unknown switch state is off, not on", flightLog.shouldLog(600, nil, 0) == false)
end

cleanup()
print(string.rep("-", 60))
print(string.format("checks: %d   failures: %d", checks, failures))
if failures > 0 then
  print("")
  print("FAILED")
  os.exit(1)
end
print("ALL CHECKS PASSED")
