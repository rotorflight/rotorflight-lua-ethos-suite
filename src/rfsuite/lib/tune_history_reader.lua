-- Reads the Tune Advisor's saved flights (history.csv, lib/tune_history.lua) and
-- Apply record (changes.csv, lib/tune_history_changes.lua) a few rows per
-- step(), so that no single Ethos callback parses either file whole.
--
-- Ethos aborts a callback at 20000 VM instructions ("Max instructions count
-- reached"). Five saved flights are 15 rows of 43 columns, and the page read
-- them, the Apply record (up to 16 KiB) and its advice in one callback: on
-- open, and inside the background task's tick when a session.update brought
-- the aircraft in after the page had opened. Five flights alone took ~14000
-- instructions, the page open ~23500. Each step() here parses one flight's
-- rows or CHANGE_ROWS lines of the record.
--
--   local reader = tuneHistoryReader.new(mcuId, true, true)
--   -- once per wakeup:
--   if reader:step() then use(reader.flights, reader.changes) end
--   -- a reader given up before it is done:
--   reader:close()
--
-- Page-only: loaded on first use, like lib/tune_history_changes.lua, so the
-- parser is not part of the boot-resident lib/tune_history.lua.
if package.loaded["rfsuite.lib.tune_history_reader"] then
  return package.loaded["rfsuite.lib.tune_history_reader"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local ini = requireModule("lib/ini.lua")
local tuneHistory = requireModule("lib/tune_history.lua")

-- One flight (one row per axis) per step: ~2500 instructions on desktop Lua 5.4
local HISTORY_ROWS = tuneHistory.AXIS_COUNT
-- ~70 instructions per line of the record (parse and group): ~3300 per step
local CHANGE_ROWS = 48

local FIELDS = tuneHistory.FIELDS
local FIELD_COUNT = #FIELDS
local ROW_COLUMNS = FIELD_COUNT + 3
local AXIS_OF = {}
for n, name in ipairs(tuneHistory.AXIS_NAMES) do AXIS_OF[name] = n end
local MARK_PATTERN = "^" .. tuneHistory.MARK .. ",([^,]*),([^,]*)$"
local BAND_COUNT = 3

-- Every FIELDS entry is set from the row, so only the band tables are built here
local function newAxis()
  local a = {spBands = {}, collBands = {}}
  for i = 1, BAND_COUNT do
    a.spBands[i] = {}
    a.collBands[i] = {}
  end
  return a
end

local Reader = {}
Reader.__index = Reader

local reader = {}

-- The Apply record's rows by setting: byKey[axis .. "|" .. key] holds that
-- axis's rows for that setting, oldest first. pilotValue() only follows rows
-- of the one setting it is asked about, so handing it these instead of the
-- whole record answers the same and walks a 16 KiB record's ~470 rows once
-- per setting no longer: render() asked four settings and took ~16000.
local function addRow(byKey, row)
  local id = row.axis .. "|" .. row.key
  local list = byKey[id]
  if not list then
    list = {}
    byKey[id] = list
  end
  list[#list + 1] = row
end

-- byKey for rows read some other way (lib/tune_history_changes.lua readChanges())
function reader.group(rows)
  local byKey = {}
  for i = 1, #rows do addRow(byKey, rows[i]) end
  return byKey
end

-- history / changes: which of the two files to read. A file not read leaves
-- its results nil: flights, or changes (the rows, oldest first) and byKey.
function reader.new(mcuId, history, changes)
  return setmetatable({
    mcuId = mcuId,
    wantChanges = changes and true or false,
    phase = history and "history" or "changes",
    flights = history and {} or nil,
    changes = changes and {} or nil,
    byKey = changes and {} or nil,
  }, Reader)
end

-- One history.csv line: a row is added to its flight (a new flight where the
-- date changes or an axis comes again); a mark line belongs to the flight whose
-- row is just before it. Anything else is skipped.
function Reader:_historyLine(line)
  local cols = {}
  for v in (line .. ","):gmatch("([^,]*),") do cols[#cols + 1] = v end
  local axis = AXIS_OF[cols[3]]
  local isRow = axis ~= nil and #cols == ROW_COLUMNS
  if not isRow and self.lastWasRow then
    local markDate, markSeconds = line:match(MARK_PATTERN)
    if markDate then self.current.contains = {date = markDate, seconds = tonumber(markSeconds) or 0} end
  end
  self.lastWasRow = isRow
  if not isRow then return end
  local current = self.current
  if not current or current.date ~= cols[1] or current.axes[axis] then
    current = {date = cols[1], seconds = tonumber(cols[2]) or 0, axes = {}}
    self.current = current
    self.flights[#self.flights + 1] = current
  end
  local a = newAxis()
  for n = 1, FIELD_COUNT do
    local f = FIELDS[n]
    local v = tonumber(cols[n + 3]) or 0
    if f.band then a[f.band][f.index][f[2]] = v else a[f[2]] = v end
  end
  current.axes[axis] = a
end

function Reader:_history()
  local text = self.text
  if not text then
    -- First step: the file is read whole (a few KiB: at most MAX_FLIGHTS
    -- flights), its lines parsed over the steps that follow. A missing or
    -- foreign file reads as no flights.
    text = ini.load_file_as_string(tuneHistory.path(self.mcuId))
    local first, last
    if text then first, last = text:find("[^\r\n]+") end
    if not first or text:sub(first, last) ~= tuneHistory.HEADER then
      self.phase = "changes"
      return
    end
    self.text = text
    self.pos = last + 1
    return
  end
  for _ = 1, HISTORY_ROWS do
    local first, last = text:find("[^\r\n]+", self.pos)
    if not first then
      self.text, self.pos, self.current, self.lastWasRow = nil, nil, nil, nil
      self.phase = "changes"
      return
    end
    self.pos = last + 1
    self:_historyLine(text:sub(first, last))
  end
end

function Reader:_changes()
  local file = self.file
  if not file then
    local changes = requireModule("lib/tune_history_changes.lua")
    file = changes.openRecord(self.mcuId)
    if not file then
      self.phase = "done"
      return
    end
    self.file, self.parseRow = file, changes.parseRow
  end
  local parseRow = self.parseRow
  local rows, byKey = self.changes, self.byKey
  for _ = 1, CHANGE_ROWS do
    -- A failed read ends the record as its end does: the rows read so far
    -- stand, as readChanges() keeps them
    local line = file:read("L")
    if not line then
      self:close()
      self.phase = "done"
      return
    end
    local axis, key, from, to, pidProfile = parseRow(line)
    if axis then
      local row = {axis = axis, key = key, from = from, to = to, pidProfile = pidProfile}
      rows[#rows + 1] = row
      addRow(byKey, row)
    end
  end
end

-- Does the next piece of work. Returns true once both files are read; the
-- results are then in reader.flights, reader.changes and reader.byKey.
function Reader:step()
  if self.phase == "history" then
    self:_history()
  elseif self.phase == "changes" then
    if self.wantChanges then self:_changes() else self.phase = "done" end
  end
  return self.phase == "done"
end

-- Closes the record if it is open. A reader given up on must be closed.
function Reader:close()
  local file = self.file
  self.file = nil
  if file then pcall(function() file:close() end) end
end

package.loaded["rfsuite.lib.tune_history_reader"] = reader
return reader
