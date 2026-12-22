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

local tmp = os.tmpname()

print("a line is read by the header's column names")
do
  local full = reader.parseLine("2026-12-21,17:00:00,Heli X,,95,1500,4.10,4.30,1200,1400,,,,,,,,,,,,,")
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
    .. "2026-12-21,17:00:00,Heli X,,600,1500,4.10,4.30\n"
    .. "2026-12-21,18:00:00,Heli X,,300\n"
    .. "garbage line without columns\n"
    .. "2026-12-22,09:00:00,Heli Y,,120,800\n")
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
  for i = 1, 30 do text = text .. string.format("2026-12-21,17:%02d:00,Heli X,,60,100\n", i) end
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
    .. "2026-12-21,17:00:00,Heli X,,600,1500\n"
    .. "2026-12-21,18:00:00,Heli Y,,300\n"
    .. "2026-12-22,09:00:00,Heli X,,120,800\n")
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

os.remove(tmp)

print(string.format("\n%d checks, %d failures", checks, failures))
if failures > 0 then
  print("FAILED")
  os.exit(1)
end
print("ALL CHECKS PASSED")
