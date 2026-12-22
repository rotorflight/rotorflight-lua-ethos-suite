-- Behaviour check for lib/flight_log_reader.lua (#2345, part 2): the flight log's reader behind the
-- Flight log page. It reads flights.csv a few lines per step(), keeps the newest rows and totals
-- every line, and skips what it cannot read.
--
-- Run it:
--     lua5.4 bin/flight_log_reader/verify_flight_log_reader.lua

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

package.loaded["rfsuite.lib.require"] = function(path)
  local result = assert(loadfile(ROOT .. "/src/rfsuite/" .. path))()
  return result
end
local requireModule = package.loaded["rfsuite.lib.require"]

local flightLog = requireModule("lib/flight_log.lua")
local reader = requireModule("lib/flight_log_reader.lua")
local HEADER = flightLog.CSV_HEADER

local function writeFile(path, text)
  local f = assert(io.open(path, "wb"))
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

print("a line is read by the header's column names")
do
  local full = reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1500,4.10,4.30,1200,1400,,,,,,,,,,,,")
  check("a line with statistics gives its date, time, model, seconds and mAh",
    full ~= nil and full.date == "2026-12-21" and full.time == "17:00:00" and full.model == "Heli X"
      and full.seconds == 95 and full.mah == 1500)
  local five = reader.parseLine("2026-12-21,17:00:00,Heli X,,95\n")
  check("a five-column line is valid, its mAh is nil", five ~= nil and five.seconds == 95 and five.mah == nil)
  check("a CRLF line ending is no part of the model",
    reader.parseLine("2026-12-21,17:00:00,Heli X,,95\r\n").model == "Heli X")
  check("the header line is not a flight", reader.parseLine(HEADER) == nil)
  check("a line without a flight time is not a flight", reader.parseLine("2026-12-21,17:00:00,Heli X,,") == nil)
  check("an empty line is not a flight", reader.parseLine("\n") == nil)
  check("a line with too few columns is not a flight", reader.parseLine("2026-12-21,17:00:00") == nil)
end

print("a file is totalled per line, bad lines are skipped and counted")
do
  writeFile(tmp, HEADER
    .. full("2026-12-21,17:00:00,Heli X,,600,1500,4.10,4.30") .. "\n"
    .. "2026-12-21,18:00:00,Heli X,,300\n"
    .. "garbage line without columns\n"
    .. full("2026-12-22,09:00:00,Heli Y,,120,800") .. "\n")
  local r = reader.new(tmp)
  while not r:step(10) do end
  check("the flights are counted", r.flights == 3, tostring(r.flights))
  check("the flight time is summed", r.seconds == 1020, tostring(r.seconds))
  check("the mAh are summed over the flights that have them", r.mah == 2300, tostring(r.mah))
  check("the bad line is counted as skipped", r.skipped == 1, tostring(r.skipped))
  check("the state is done", r.state == "done", tostring(r.state))
  local list = r:modelList()
  check("the models are listed by flights, most first",
    #list == 2 and list[1].model == "Heli X" and list[1].flights == 2 and list[2].model == "Heli Y",
    list[1] and list[1].model or "nil")
  check("a model's totals are its own", list[1].seconds == 900 and list[1].mah == 1500,
    tostring(list[1].seconds) .. "/" .. tostring(list[1].mah))
end

print("each step reads a bounded number of lines")
do
  local text = HEADER
  for i = 1, 30 do text = text .. full(string.format("2026-12-21,17:%02d:00,Heli X,,60,100", i)) .. "\n" end
  writeFile(tmp, text)
  local r = reader.new(tmp)
  local steps = 0
  while not r:step(7) do steps = steps + 1 end
  check("30 flights take 5 steps of 7 lines", steps == 4 and r.flights == 30, tostring(steps))
  check("a finished reader stays finished", r:step(7) == true)
end

print("only the newest flights are kept as rows")
do
  local text = HEADER
  for i = 1, reader.KEEP + 5 do text = text .. string.format("2026-12-21,10:%02d:00,Heli X,,%d\n", i % 60, i) end
  writeFile(tmp, text)
  local r = reader.new(tmp)
  while not r:step(50) do end
  check("the row list holds KEEP rows", #r.rows == reader.KEEP, tostring(#r.rows))
  check("the last row is the newest flight", r.rows[#r.rows].seconds == reader.KEEP + 5)
  check("the totals still count every flight", r.flights == reader.KEEP + 5)
end

print("a missing file is an empty log, not an error")
do
  local r = reader.new(tmp .. ".does-not-exist")
  check("the state is missing", r.state == "missing", tostring(r.state))
  check("a missing file finishes at once", r:step(10) == true)
  check("and has no flights", r.flights == 0)
end

print("a line that is too long is skipped, and closing early is safe")
do
  writeFile(tmp, HEADER .. "2026-12-21,17:00:00,Heli X,,60," .. string.rep("1", reader.MAX_LINE) .. "\n"
    .. "2026-12-21,18:00:00,Heli X,,90\n")
  local r = reader.new(tmp)
  while not r:step(10) do end
  check("the long line is skipped and counted", r.skipped == 1, tostring(r.skipped))
  check("the next flight is still read", r.flights == 1)

  local early = reader.new(tmp)
  early:step(1)
  early:close()
  check("closing early finishes the reader", early:step(10) == true)
end

print("a reader for one model keeps that model's rows, and its totals count every model")
do
  writeFile(tmp, HEADER
    .. full("2026-12-21,17:00:00,Heli X,,600,1500") .. "\n"
    .. "2026-12-21,18:00:00,Heli Y,,300\n"
    .. full("2026-12-22,09:00:00,Heli X,,120,800") .. "\n")
  local r = reader.new(tmp, {model = "Heli X"})
  while not r:step(10) do end
  check("only the model's flights are rows", #r.rows == 2 and r.rows[1].model == "Heli X" and r.rows[2].model == "Heli X",
    tostring(#r.rows))
  check("the totals still count every flight", r.flights == 3)
  check("the model's own totals are there", r.models["Heli X"].flights == 2 and r.models["Heli X"].seconds == 720)
end

print("a flight's details come from its line")
do
  local row = reader.parseLine("2026-12-19,10:00:00,Alpha,,300,1000,4.10,4.30,1200,1400,,,,,10.5,80.2,30.5,55,7.90,8.10,,\r\n")
  check("the row keeps its line without the line end",
    row ~= nil and row.text == "2026-12-19,10:00:00,Alpha,,300,1000,4.10,4.30,1200,1400,,,,,10.5,80.2,30.5,55,7.90,8.10,,")
  local values, any = reader.parseDetail(row.text)
  check("the statistics are read by column name", any == true and values.mah == 1000 and values.vcel_min == 4.10
    and values.hs1_max == 1400 and values.curr_max == 80.2 and values.tesc_min == 30.5 and values.vbec_max == 8.10)
  check("an empty column is absent", values.hs2_min == nil and values.sags == nil)
  local five, anyFive = reader.parseDetail(reader.parseLine("2026-12-21,12:00:00,Alpha,,120").text)
  check("a five-column line has no statistics", anyFive == false and next(five) == nil)
  check("no line at all has none either", select(2, reader.parseDetail(nil)) == false)
end

print("a read that fails is an error, not the end of the file")
do
  local content = HEADER .. "2026-12-21,17:00:00,Heli X,,600\n" .. "2026-12-21,18:00:00,Heli X,,300\n"
  local realOpen = io.open
  local pos = 1
  local fake = {
    read = function(_, n)
      if pos > #content then return nil, "Input/output error" end
      local piece = string.sub(content, pos, pos + n - 1)
      pos = pos + n
      return piece
    end,
    close = function() end,
  }
  io.open = function(path, mode)
    if path == "fake-failing-read" then return fake end
    return realOpen(path, mode)
  end
  local r = reader.new("fake-failing-read")
  while not r:step(10) do end
  io.open = realOpen
  check("a failed read sets the state to error", r.state == "error", tostring(r.state))
  check("the lines read before the failure stay counted", r.flights == 2 and r.seconds == 900,
    tostring(r.flights) .. "/" .. tostring(r.seconds))
end

print("a file that is there but cannot be opened is an error, a missing one is an empty log")
do
  local realOpen, realStat = io.open, os.stat
  io.open = function(path, mode)
    if path == "locked.csv" then return nil, "Permission denied" end
    return realOpen(path, mode)
  end
  os.stat = function(path)
    if path == "locked.csv" then return {mode = 32768, size = 10} end
    return nil
  end
  local locked = reader.new("locked.csv")
  local absent = reader.new("absent.csv")
  io.open, os.stat = realOpen, realStat
  check("a file that is there but cannot be opened is the state error", locked.state == "error", tostring(locked.state))
  check("a file that is not there is the state missing", absent.state == "missing", tostring(absent.state))

  -- A folder at the path, and an os.stat that raises, are not "not there": they are errors.
  io.open = function(path, mode)
    if path == "folder" or path == "raises" then return nil, "Is a directory" end
    return realOpen(path, mode)
  end
  os.stat = function(path)
    if path == "folder" then return {mode = 16, size = 0} end
    if path == "raises" then error("stat failed") end
    return nil
  end
  local folder = reader.new("folder")
  local raises = reader.new("raises")
  io.open, os.stat = realOpen, realStat
  check("a folder at the path is the state error", folder.state == "error", tostring(folder.state))
  check("an os.stat that raises is the state error, not missing", raises.state == "error", tostring(raises.state))
end

print("a duration or mAh that is not a usable number is not a flight's value")
do
  check("an infinite duration is no flight", reader.parseLine("2026-12-21,17:00:00,Heli X,,1e999") == nil)
  check("a negative duration is no flight", reader.parseLine("2026-12-21,17:00:00,Heli X,,-5") == nil)
  check("a fractional duration is no flight", reader.parseLine("2026-12-21,17:00:00,Heli X,,12.5") == nil)
  check("a duration past the limit is no flight", reader.parseLine("2026-12-21,17:00:00,Heli X,,1e10") == nil)
  local f = reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1e999" .. string.rep(",", 16))
  check("an infinite mAh drops the mAh and keeps the flight", f ~= nil and f.seconds == 95 and f.mah == nil)
  local values = reader.parseDetail("2026-12-21,17:00:00,Heli X,,95,1500,1e999,4.30")
  check("an infinite statistic is absent", values.mah == 1500 and values.vcel_min == nil and values.vcel_max == 4.30)
  writeFile(tmp, HEADER .. "2026-12-21,17:00:00,Heli X,,1e999\n" .. "2026-12-21,18:00:00,Heli X,,90\n")
  local r = reader.new(tmp)
  while not r:step(10) do end
  check("a file with an infinite duration is read through", r.flights == 1 and r.seconds == 90 and r.skipped == 1,
    tostring(r.flights) .. "/" .. tostring(r.seconds) .. "/" .. tostring(r.skipped))
end

print("a line cut short by an interrupted append is not a flight")
do
  -- 22 columns when complete: 6 to 21 fields is a line that stopped part way.
  check("a line cut inside the statistics is no flight",
    reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1500,4.10,4.30,1200") == nil)
  check("a line one column short of its statistics is no flight",
    reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1500,4.10,4.30,1200,1400,,,,,,,,,,,") == nil)
  check("a line with one column too many is no flight",
    reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1500,4.10,4.30,1200,1400,,,,,,,,,,,,,,") == nil)
  check("a complete line with statistics is still a flight",
    reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1500,4.10,4.30,1200,1400,,,,,,,,,,,,") ~= nil)
  check("a five-column line is still a flight", reader.parseLine("2026-12-21,17:00:00,Heli X,,95") ~= nil)
  writeFile(tmp, HEADER .. "2026-12-21,17:00:00,Heli X,,600\n"
    .. "2026-12-21,18:00:00,Heli X,,300,80,4.1\n"
    .. "2026-12-21,19:00:00,Heli X,,90,1000,4.10,4.30,1200,1400,,,,,,,,,,,,\n")
  local r = reader.new(tmp)
  while not r:step(10) do end
  check("the cut line is skipped, the two whole ones are counted", r.flights == 2 and r.seconds == 690 and r.skipped == 1,
    tostring(r.flights) .. "/" .. tostring(r.seconds) .. "/" .. tostring(r.skipped))
end

print("a line of any length is held to a bounded piece, and a last line without its end counts")
do
  local long = string.rep("1", 200000)
  writeFile(tmp, HEADER .. "2026-12-21,17:00:00,Heli X,,60," .. long .. "\n" .. "2026-12-21,18:00:00,Heli X,,90\n")
  local r = reader.new(tmp)
  -- The first step takes the header line; the second is the 200 KB line, read in pieces.
  check("the header step ends before the long line", r:step(1) == false and r.flights == 0)
  local done = r:step(1)
  local position = r.file:seek("cur")
  check("the long line's step stops at its read budget, not at the line end", done == false
    and position <= (reader.MAX_CHUNKS + 1) * reader.CHUNK and #r.buffer <= reader.MAX_LINE + reader.CHUNK,
    "position " .. tostring(position) .. " buffer " .. tostring(#r.buffer))
  while not r:step(10) do end
  check("the long line is skipped, the next flight is read", r.skipped == 1 and r.flights == 1 and r.seconds == 90,
    tostring(r.skipped) .. "/" .. tostring(r.flights))

  writeFile(tmp, HEADER .. "2026-12-21,18:00:00,Heli X,,90\n" .. "2026-12-21,19:00:00,Heli X,,30")
  local last = reader.new(tmp)
  while not last:step(10) do end
  check("a last line without its line end is still read", last.flights == 2 and last.seconds == 120,
    tostring(last.flights) .. "/" .. tostring(last.seconds))

  writeFile(tmp, HEADER .. "2026-12-21,18:00:00,Heli X,,90\n" .. string.rep("x", 5000))
  local tail = reader.new(tmp)
  while not tail:step(10) do end
  check("a too long last line with no line end is skipped and counted", tail.flights == 1 and tail.skipped == 1,
    tostring(tail.flights) .. "/" .. tostring(tail.skipped))
end

print("a stopped reader keeps what it read and does not read on")
do
  local text = HEADER
  for i = 1, 30 do text = text .. full(string.format("2026-12-21,17:%02d:00,Heli X,,60,100", i)) .. "\n" end
  writeFile(tmp, text)
  local r = reader.new(tmp)
  r:step(5)
  r:stop()
  check("the state is stopped, not done", r.state == "stopped", tostring(r.state))
  check("the lines read so far stay", r.flights == 4, tostring(r.flights))
  check("a stopped reader does not read on", r:step(50) == true and r.flights == 4)
  r:close()
  check("closing a stopped reader keeps the state", r.state == "stopped")
end

os.remove(tmp)

print(string.format("\n%d checks, %d failures", checks, failures))
if failures > 0 then
  print("FAILED")
  os.exit(1)
end
print("ALL CHECKS PASSED")
