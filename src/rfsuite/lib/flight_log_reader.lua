-- Reads the flight log (lib/flight_log.lua, LOGS:/rfsuite/flightlog/flights.csv) a few lines per
-- step(), so that no single Ethos callback parses the whole file. Ethos aborts a callback at 20000
-- VM instructions, and a season's flights are more than that in one pass.
--
--   local reader = flightLogReader.new()
--   -- once per wakeup:
--   if reader:step(LINES_PER_STEP) then use(reader) end
--   -- a reader given up before it is done:
--   reader:close()
--
-- Only the newest KEEP flights are kept as rows, each with its line for the flight's details. The
-- totals count every line the file holds. A reader made for one model keeps only that model's
-- flights as rows, and its totals still count every model. Lines that cannot be read are skipped
-- and counted in `skipped`. A missing file is an empty log.
if package.loaded["rfsuite.lib.flight_log_reader"] then
  return package.loaded["rfsuite.lib.flight_log_reader"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local flightLog = requireModule("lib/flight_log.lua")

local M = {}

-- The newest flights kept as rows, for the list the page can show. A row holds its line, a few
-- hundred bytes, so this bounds what the list costs in memory.
M.KEEP = 100
-- A flight's line is a few hundred bytes. A longer one is a damaged file, not a flight.
M.MAX_LINE = 1024

-- Column index by name, from the format lib/flight_log.lua writes.
local COLUMN = {}
do
  local i = 0
  for name in string.gmatch(flightLog.CSV_HEADER, "[^,\n]+") do
    i = i + 1
    COLUMN[name] = i
  end
end

local function splitFields(text)
  local fields = {}
  for field in string.gmatch(text .. ",", "([^,]*),") do
    fields[#fields + 1] = field
  end
  return fields
end

-- One flight from one line, or nil for a line that is not a flight (the header, an empty line,
-- a line with no flight time). The five-column form has no statistics, so its mAh is nil. `text`
-- is the line without its line end, for parseDetail().
function M.parseLine(line)
  if type(line) ~= "string" then return nil end
  local text = string.gsub(line, "[\r\n]+$", "")
  if text == "" then return nil end
  local fields = splitFields(text)
  local seconds = tonumber(fields[COLUMN.flight_s])
  if seconds == nil then return nil end
  local mahText = fields[COLUMN.mah]
  return {
    date = fields[COLUMN.date] or "",
    time = fields[COLUMN.time] or "",
    model = fields[COLUMN.model] or "",
    seconds = seconds,
    mah = mahText and tonumber(mahText) or nil,
    text = text,
  }
end

-- Every statistics column of a flight's line as a number, by the header's column name. A column
-- the line leaves empty, or does not have (the five-column form), is absent. `any` is true when at
-- least one statistic is there.
function M.parseDetail(text)
  local values = {}
  local any = false
  if type(text) ~= "string" then return values, false end
  local fields = splitFields(text)
  for i = 1, #flightLog.STAT_KEYS do
    local key = flightLog.STAT_KEYS[i]
    local index = COLUMN[key]
    local value = index and tonumber(fields[index]) or nil
    if value ~= nil then
      values[key] = value
      any = true
    end
  end
  return values, any
end

local Reader = {}
Reader.__index = Reader

-- `path` defaults to the flight log's file. The file is opened on creation and read by step().
-- `options.model` keeps only that model's flights as rows.
function M.new(path, options)
  local self = setmetatable({
    path = path or flightLog.csvPath(),
    model = type(options) == "table" and options.model or nil,
    file = nil,
    state = "open",
    rows = {},
    models = {},
    flights = 0,
    seconds = 0,
    mah = 0,
    skipped = 0,
  }, Reader)
  local file = io.open(self.path, "rb")
  if file then
    self.file = file
  else
    self.state = "missing"
  end
  return self
end

local function addFlight(self, flight)
  self.flights = self.flights + 1
  self.seconds = self.seconds + flight.seconds
  if flight.mah then self.mah = self.mah + flight.mah end

  local model = self.models[flight.model]
  if not model then
    model = {model = flight.model, flights = 0, seconds = 0, mah = 0}
    self.models[flight.model] = model
  end
  model.flights = model.flights + 1
  model.seconds = model.seconds + flight.seconds
  if flight.mah then model.mah = model.mah + flight.mah end

  if self.model ~= nil and flight.model ~= self.model then return end
  self.rows[#self.rows + 1] = flight
  if #self.rows > M.KEEP then table.remove(self.rows, 1) end
end

function Reader:close()
  if self.file then
    pcall(function() self.file:close() end)
    self.file = nil
  end
  if self.state == "open" then self.state = "done" end
end

-- Reads up to `maxLines` lines. Returns true once the reader is finished (the end of the file, a
-- missing file, a read error, or a close), false while more lines remain.
function Reader:step(maxLines)
  if self.state ~= "open" then return true end
  for _ = 1, (maxLines or 1) do
    local ok, line = pcall(self.file.read, self.file, "L")
    if not ok then
      self.state = "error"
      self:close()
      return true
    end
    if line == nil then
      self:close()
      return true
    end
    if #line > M.MAX_LINE then
      self.skipped = self.skipped + 1
    else
      local flight = M.parseLine(line)
      if flight then
        addFlight(self, flight)
      elseif not string.find(line, "^date,") then
        self.skipped = self.skipped + 1
      end
    end
  end
  return false
end

-- The models with their totals, most flights first.
function Reader:modelList()
  local list = {}
  for _, model in pairs(self.models) do list[#list + 1] = model end
  table.sort(list, function(a, b)
    if a.flights ~= b.flights then return a.flights > b.flights end
    return a.model < b.model
  end)
  return list
end

package.loaded["rfsuite.lib.flight_log_reader"] = M
return M
