-- Flight log, part 1 (#2345): one CSV line per flight, appended when the flight ends.
--
-- The file is LOGS:/rfsuite/flightlog/flights.csv, next to the suite's other logs, and it is
-- meant to be read off the radio:
--
--   date,time,model,battery_id,flight_s[,<statistics columns>]
--
-- The header is written once, when the file is created; a line appended to an existing file
-- carries none. The statistics columns are optional: a five-column line is valid, and it is what
-- a flight without a flight record gets. battery_id stays empty until the battery registry comes
-- with part 2 of #2345.
--
-- Appending is not a rewrite. The file is opened for append, and it must have grown by exactly the
-- bytes written; a write that cannot be verified is reported as such, not assumed.
--
-- Stats come from lib/flight_stats.lua (extremes, #2344) and its per-profile headspeed bands
-- (#2372). The columns the record does not measure yet (sag counts, the battery's own voltage
-- sag) are written empty.

local M = {}

local DATA_DIR = "LOGS:/rfsuite/flightlog"

-- The columns that may follow flight_s, in one ordered list so the writer and the header cannot
-- drift apart. The same list and names as the EdgeTX suite's flight log, so both suites write one
-- format.
M.STAT_KEYS = {
  "mah",
  "vcel_min", "vcel_max",
  "hs1_min", "hs1_max", "hs2_min", "hs2_max", "hs3_min", "hs3_max",
  "curr_min", "curr_max", "tesc_min", "tesc_max",
  "vbec_min", "vbec_max", "sags", "sag_min"
}

local STAT_FORMAT = {
  mah = "%d",
  vcel_min = "%.2f", vcel_max = "%.2f",
  hs1_min = "%.0f", hs1_max = "%.0f",
  hs2_min = "%.0f", hs2_max = "%.0f",
  hs3_min = "%.0f", hs3_max = "%.0f",
  curr_min = "%.1f", curr_max = "%.1f",
  tesc_min = "%.0f", tesc_max = "%.0f",
  vbec_min = "%.2f", vbec_max = "%.2f",
  sags = "%d", sag_min = "%.2f"
}

M.CSV_HEADER = "date,time,model,battery_id,flight_s," .. table.concat(M.STAT_KEYS, ",") .. "\n"

local function trim(s)
  return string.match(tostring(s or ""), "^%s*(.-)%s*$")
end

function M.csvPath()
  return DATA_DIR .. "/flights.csv"
end

-- os.mkdir answers an error for a folder that is already there; that is not a failure here, so
-- nothing is told apart. One level at a time.
local function ensureDir()
  if not (os and os.mkdir) then return end
  pcall(os.mkdir, "LOGS:")
  pcall(os.mkdir, "LOGS:/rfsuite")
  pcall(os.mkdir, DATA_DIR)
end

-- Size in bytes, or nil when the file is not there or cannot be measured. A folder is not a file.
local function fileSize(path)
  if not (os and os.stat) then return nil end
  local ok, info = pcall(os.stat, path)
  if not ok or type(info) ~= "table" or info.mode == 16 then return nil end
  return tonumber(info.size)
end

-- The file's last byte: true when it is anything but "\n", false when the file ends a line, and nil
-- when the tail cannot be read (open, seek or read failed). A nil is not a "no": the file may end
-- in a fragment, and a line appended onto a fragment would be lost with it, so the caller refuses.
local function endsMidLine(path, size)
  local f = io.open(path, "rb")
  if not f then return nil end
  local ok, last = pcall(function()
    -- A failed seek returns nil and a message rather than raising, so its result is checked too.
    if f:seek("set", size - 1) == nil then return nil end
    return f:read(1)
  end)
  pcall(function() f:close() end)
  if not ok or type(last) ~= "string" or last == "" then return nil end
  return last ~= "\n"
end

local function statField(stats, key)
  local value = stats and stats[key]
  if type(value) ~= "number" then return "" end
  local format = STAT_FORMAT[key] or "%s"
  if format == "%d" then
    value = math.tointeger(math.floor(value))
    if value == nil then return "" end
  end
  return string.format(format, value)
end

-- The statistics columns of one flight, from the flight record: the session's flight_stats
-- object (`stats` and `bands`). A value the record did not measure is nil and the column is empty.
function M.columnsFrom(record)
  local stats = type(record) == "table" and record.stats or {}
  local bands = type(record) == "table" and record.bands or {}
  return {
    mah = stats.maxConsumption,
    vcel_min = stats.minCellVoltage, vcel_max = stats.maxCellVoltage,
    hs1_min = bands.minRpmP1, hs1_max = bands.maxRpmP1,
    hs2_min = bands.minRpmP2, hs2_max = bands.maxRpmP2,
    hs3_min = bands.minRpmP3, hs3_max = bands.maxRpmP3,
    curr_min = stats.minCurrent, curr_max = stats.maxCurrent,
    tesc_min = stats.minTempEsc, tesc_max = stats.maxTempEsc,
    vbec_min = stats.minBecVoltage, vbec_max = stats.maxBecVoltage,
  }
end

-- "YYYY-MM-DD HH:MM:SS" into its two columns. Anything else gives empty columns, and the caller
-- refuses such a flight rather than writing a line with no date.
local function splitStart(startedAt)
  local date, time = string.match(tostring(startedAt or ""), "^(%d%d%d%d%-%d%d%-%d%d) (%d%d:%d%d:%d%d)$")
  return date, time
end

-- One line for one flight, ending in "\n". A comma in the model name would open a column that is
-- not there, and a double quote or a control character (a line feed above all) would break the
-- record, so each of them is replaced by a space. A name that starts with = + - or @ is written
-- behind an apostrophe: a spreadsheet would otherwise run it as a formula. `columns` may be nil for
-- the five-column form.
function M.buildLine(startedAt, craftName, seconds, columns)
  local date, time = splitStart(startedAt)
  local model = (string.gsub(trim(craftName), "[,\"%c]", " "))
  if string.match(model, "^[=+%-@]") then model = "'" .. model end
  local line = string.format("%s,%s,%s,,%d",
    date or "", time or "", model, math.floor(tonumber(seconds) or 0))
  if columns ~= nil then
    for i = 1, #M.STAT_KEYS do
      line = line .. "," .. statField(columns, M.STAT_KEYS[i])
    end
  end
  return line .. "\n"
end

-- Whether the file starts with the header text (without its line feed). false when the file starts
-- with something else or is cut short, nil when it cannot be read.
local function headerIntact(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local head = string.sub(M.CSV_HEADER, 1, -2)
  local ok, got, err = pcall(function() return f:read(#head) end)
  pcall(function() f:close() end)
  if not ok or (got == nil and err ~= nil) then return nil end
  return got == head
end

-- Moves a file. The return value of os.rename is not trusted: Ethos may return nothing on success
-- (see lib/atomic_write.lua). The file state decides: the source is gone and the target is there.
local function moveFile(from, to)
  pcall(os.rename, from, to)
  return fileSize(from) == nil and fileSize(to) ~= nil
end

-- Moves a file whose header is cut short out of the way, under the first free name of
-- flights.broken.csv, flights.broken-2.csv, ... Nothing is deleted. Returns true when it moved.
local function moveAside(path)
  for i = 1, 9 do
    local target = DATA_DIR .. (i == 1 and "/flights.broken.csv" or ("/flights.broken-" .. i .. ".csv"))
    if fileSize(target) == nil then return moveFile(path, target) end
  end
  return false
end

-- Appends one flight. Returns true only when the file grew by exactly the bytes written. The second
-- return names the step that refused: "start" (no start time), "open", "unmeasurable", "tail"
-- (the end of the file could not be read, so a fragment cannot be ruled out), "header" (the file
-- starts with a header cut short and cannot be moved aside), "write" or "unverified". A refusal
-- before the write leaves the file as it was; "write" and "unverified" can leave a complete row or
-- part of one, see docs/reference/flight-log.md.
function M.append(startedAt, craftName, seconds, columns)
  if not splitStart(startedAt) then return false, "start" end
  local line = M.buildLine(startedAt, craftName, seconds, columns)

  ensureDir()
  local path = M.csvPath()

  -- A file that is not there yet is every pilot's first flight. A file that exists but cannot
  -- be measured is a refusal: a header written into the middle of a log is a line the next
  -- reader drops, and a write that cannot be measured afterwards cannot be verified either.
  local before = fileSize(path)
  -- A file that starts with a header cut short (the first write was interrupted inside it) has no
  -- schema for its readers. It is moved aside, and the log starts again with a full header.
  if before ~= nil and before > 0 then
    local intact = headerIntact(path)
    if intact == nil then return false, "unmeasurable" end
    if not intact then
      -- The new log is staged first, with its header and this flight. Then the broken file moves
      -- aside and the staged file takes its name. If the swap fails, the flight stays in the staging
      -- file, and the log itself is never left without a file it can read.
      local stage = DATA_DIR .. "/flights.new.csv"
      if fileSize(stage) ~= nil then pcall(os.remove, stage) end
      local staged = M.CSV_HEADER .. line
      local sf = io.open(stage, "wb")
      if not sf then return false, "open" end
      local okStage, res, stageErr = pcall(sf.write, sf, staged)
      pcall(function() sf:close() end)
      if not okStage or res == false or (res == nil and stageErr ~= nil) or fileSize(stage) ~= #staged then
        pcall(os.remove, stage)
        return false, "write"
      end
      if not moveAside(path) then
        pcall(os.remove, stage)
        return false, "header"
      end
      if not moveFile(stage, path) then return false, "header" end
      return true
    end
  end
  if before == nil then
    local created = io.open(path, "a")
    if not created then return false, "open" end
    pcall(function() created:close() end)
    before = fileSize(path)
    if before == nil then return false, "unmeasurable" end
  end

  -- A line the card took only part of leaves the file without its "\n". The next line would run
  -- on from that fragment, so it is ended here and the fragment stays a line of its own.
  local data = line
  if before == 0 then
    data = M.CSV_HEADER .. data
  else
    local midLine = endsMidLine(path, before)
    if midLine == nil then return false, "tail" end
    if midLine then data = "\n" .. data end
  end

  local f = io.open(path, "a")
  if not f then return false, "open" end
  local okWrite, result, writeErr = pcall(f.write, f, data)
  pcall(function() f:close() end)
  if not okWrite or result == false or (result == nil and writeErr ~= nil) then
    return false, "write"
  end

  local after = fileSize(path)
  if after == nil or after ~= before + #data then return false, "unverified" end
  return true
end

-- The flight that the flight timer has just closed, as a line that is not written yet: `event`
-- carries its start time and seconds, `craftName` the model it was flown as, `record` the
-- session's flight_stats object, or nil when the statistics do not belong to this flight. The
-- statistics are copied now: the record moves on once the next flight starts, and the line may
-- only be written once its flight controller is known (see writeEntry). Returns nil for a
-- malformed event.
function M.entry(event, craftName, record)
  if type(event) ~= "table" then return nil end
  local columns = nil
  if type(record) == "table" and type(record.stats) == "table" then
    columns = M.columnsFrom(record)
  end
  return {
    startedAt = event.startedAt,
    craftName = craftName,
    seconds = event.finishedSegment,
    columns = columns,
  }
end

-- Writes an entry from M.entry. Returns true only when the file grew by the bytes written.
function M.writeEntry(entry)
  if type(entry) ~= "table" then return false, "start" end
  return M.append(entry.startedAt, entry.craftName, entry.seconds, entry.columns)
end

-- Whether a finished flight of `seconds` is logged under the flight log settings (Tools -> Flight
-- log -> Settings): `enabled` switches the log on, and an arm shorter than `minSeconds` is a
-- spool-up check rather than a flight. Returns true, or false with the reason: "disabled", "short".
function M.shouldLog(seconds, enabled, minSeconds)
  if enabled ~= true then return false, "disabled" end
  local minimum = tonumber(minSeconds) or 0
  if minimum > 0 and (tonumber(seconds) or 0) < minimum then return false, "short" end
  return true
end

-- The flight that the flight timer has just closed, written at once. The five-column form is
-- written when the record is nil or holds no statistics.
function M.recordFlight(event, craftName, record)
  if type(event) ~= "table" then return false, "start" end
  return M.writeEntry(M.entry(event, craftName, record))
end

package.loaded["rfsuite.lib.flight_log"] = M
return M
