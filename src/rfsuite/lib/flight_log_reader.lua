-- Reads the flight log (lib/flight_log.lua, LOGS:/rfsuite/flightlog/flights.csv) a few lines per
-- step(), so that no single Ethos callback parses the whole file. Ethos aborts a callback at 20000
-- VM instructions, and a season's flights are more than that in one pass.
--
--   local reader = flightLogReader.new()
--   -- once per wakeup:
--   if reader:step(LINES_PER_STEP) then use(reader) end
--   -- a reader given up before it is done:
--   reader:close()     -- the file is finished, the totals are as far as it got
--   reader:stop()      -- the page is locked (armed): the state is "stopped", not "done"
--
-- Only the newest KEEP flights are kept as rows, each with its line for the flight's details. The
-- totals count every line the file holds. A reader made for one model keeps only that model's
-- flights as rows, and its totals still count every model. Lines that cannot be read are skipped
-- and counted in `skipped`. A missing file is an empty log; a file that exists but cannot be read
-- is the state "error", and the lines read before the failure stay counted.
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
-- Bytes per read, and reads per step: a step reads at most CHUNK * MAX_CHUNKS bytes, so a damaged
-- file with no line ends cannot hold one wakeup, and the line being skipped is discarded as it
-- is read rather than held in memory.
M.CHUNK = 256
M.MAX_CHUNKS = 32
-- The longest flight taken as a flight, in seconds (about 30 years). A larger number is a damaged
-- line; it would also make the totals and the duration text unreliable.
M.MAX_SECONDS = 1e9

-- Column index by name, from the format lib/flight_log.lua writes.
local COLUMN = {}
local COLUMN_COUNT = 0
do
  local i = 0
  for name in string.gmatch(flightLog.CSV_HEADER, "[^,\n]+") do
    i = i + 1
    COLUMN[name] = i
  end
  COLUMN_COUNT = i
end

local function splitFields(text)
  local fields = {}
  for field in string.gmatch(text .. ",", "([^,]*),") do
    fields[#fields + 1] = field
  end
  return fields
end

-- A number from a column, or nil when the column is empty, not a number, or not finite. "1e999"
-- reads as infinity in Lua, and a value that is not finite cannot be shown with %d or summed.
local function finite(text)
  if text == nil then return nil end
  local value = tonumber(text)
  if value == nil or value ~= value or value == math.huge or value == -math.huge then return nil end
  return value
end

-- A flight's time or mAh: a finite number that is not negative.
local function nonNegative(text)
  local value = finite(text)
  if value == nil or value < 0 then return nil end
  return value
end

-- One flight from one line, or nil for a line that is not a flight (the header, an empty line,
-- a line with no flight time, a line cut short). A line has the five columns of a flight without
-- statistics, or all of its columns. Any other count is a line an append cut short, see
-- docs/reference/flight-log.md. The five-column form has no statistics, so its mAh is nil. `text`
-- is the line without its line end, for parseDetail().
function M.parseLine(line)
  if type(line) ~= "string" then return nil end
  local text = string.gsub(line, "[\r\n]+$", "")
  if text == "" then return nil end
  local fields = splitFields(text)
  if #fields ~= 5 and #fields ~= COLUMN_COUNT then return nil end
  local seconds = nonNegative(fields[COLUMN.flight_s])
  if seconds == nil or seconds > M.MAX_SECONDS or seconds ~= math.floor(seconds) then return nil end
  return {
    date = fields[COLUMN.date] or "",
    time = fields[COLUMN.time] or "",
    model = fields[COLUMN.model] or "",
    seconds = seconds,
    mah = nonNegative(fields[COLUMN.mah]),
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
    local value = index and finite(fields[index]) or nil
    if value ~= nil then
      values[key] = value
      any = true
    end
  end
  return values, any
end

local Reader = {}
Reader.__index = Reader

-- What os.stat says about `path`, used after the file failed to open. os.stat answers nil for a
-- path that is not there (the same convention as the dashboard's file checks). Anything else is an
-- error: a folder or any other entry at the path, or a call that raised, where absence is not known.
-- Without os.stat at all the reader cannot tell, and an absent file is the empty log.
local function openFailure(path)
  if not (os and os.stat) then return "missing" end
  local ok, info = pcall(os.stat, path)
  if not ok then return "error" end
  if info == nil then return "missing" end
  return "error"
end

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
    buffer = "",
    overlong = false,
  }, Reader)
  local file = io.open(self.path, "rb")
  if file then
    self.file = file
  else
    self.state = openFailure(self.path)
  end
  return self
end

local function addFlight(self, flight)
  self.modelCache = nil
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

-- One line of the file: a flight, the header, or a line to skip. `long` is set for a line whose
-- start was discarded because it was too long to hold.
local function takeLine(self, text, long)
  if long or #text > M.MAX_LINE then
    self.skipped = self.skipped + 1
    return
  end
  local flight = M.parseLine(text)
  if flight then
    addFlight(self, flight)
  elseif not string.find(text, "^date,") then
    self.skipped = self.skipped + 1
  end
end

local function release(self)
  if self.file then
    pcall(function() self.file:close() end)
    self.file = nil
  end
  self.buffer = ""
  self.overlong = false
end

function Reader:close()
  release(self)
  if self.state == "open" then self.state = "done" end
end

-- Ends the reader because the page is locked (the model is armed). What was read stays, but the
-- state is "stopped", so the page does not present a part of the log as the whole.
function Reader:stop()
  if self.state ~= "open" then return end
  release(self)
  self.state = "stopped"
end

-- Reads up to `maxLines` lines. Returns true once the reader is finished (the end of the file, a
-- missing file, a read error, a close or a stop), false while more lines remain.
function Reader:step(maxLines)
  if self.state ~= "open" then return true end
  local lines = maxLines or 1
  local chunks = M.MAX_CHUNKS
  while lines > 0 do
    local nl = string.find(self.buffer, "\n", 1, true)
    if nl then
      local text = string.sub(self.buffer, 1, nl - 1)
      self.buffer = string.sub(self.buffer, nl + 1)
      takeLine(self, text, self.overlong)
      self.overlong = false
      lines = lines - 1
    else
      if chunks <= 0 then return false end
      chunks = chunks - 1
      -- file:read answers nil and an error message on a failed read, it does not raise one; the
      -- pcall covers a read that does raise.
      local ok, piece, err = pcall(self.file.read, self.file, M.CHUNK)
      if not ok or (piece == nil and err ~= nil) then
        self.state = "error"
        self:close()
        return true
      end
      if piece == nil then
        -- The end of the file. A last line without its line end is still a line.
        if self.buffer ~= "" or self.overlong then takeLine(self, self.buffer, self.overlong) end
        self:close()
        return true
      end
      self.buffer = self.buffer .. piece
      if #self.buffer > M.MAX_LINE and not string.find(self.buffer, "\n", 1, true) then
        -- Too long to hold: the rest of this line is read and dropped up to its line end.
        self.overlong = true
        self.buffer = ""
      end
    end
  end
  return false
end

-- The models with their totals, most flights first. Sorted once per change of the totals: the page
-- asks again on every page of the list, and sorting is the costly part.
function Reader:modelList()
  if self.modelCache then return self.modelCache end
  local list = {}
  for _, model in pairs(self.models) do list[#list + 1] = model end
  table.sort(list, function(a, b)
    if a.flights ~= b.flights then return a.flights > b.flights end
    return a.model < b.model
  end)
  self.modelCache = list
  return list
end

package.loaded["rfsuite.lib.flight_log_reader"] = M
return M
