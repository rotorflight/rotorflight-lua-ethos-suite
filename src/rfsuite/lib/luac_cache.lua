-- Rules for the background bytecode cache (issue #2977). Pure functions: no file access here, the
-- caller supplies the file stamps, so the rules can be tested on the desktop.
--
-- A .luac beside a .lua is used only when the suite's build identity stored with the bytecode
-- matches the installed build, and when the bytecode is not older than its source. Timestamps on
-- an SD card have two-second resolution, so a difference up to FAT_TOLERANCE_S is not a change.

local M = {}

M.FAT_TOLERANCE_S = 2

-- Seconds since 1970-01-01 00:00:00 for a calendar stamp {year, mon, day, hour, min, sec}, as
-- fstat reports them. Days from the civil date, valid for the Gregorian calendar.
local function daysFromCivil(year, mon, day)
  if mon <= 2 then year = year - 1 end
  local era = math.floor(year / 400)
  local yoe = year - era * 400
  local mp = (mon + 9) % 12
  local doy = math.floor((153 * mp + 2) / 5) + day - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end

-- A field of a stamp under either name: the radio's os.stat says month, minute and second (checked on
-- an X18RS); the short names are the ones the rules were first written with.
local function field(stamp, long, short)
  local v = stamp[long]
  if v == nil then v = stamp[short] end
  return v
end

function M.toSeconds(stamp)
  if type(stamp) ~= "table" then return nil end
  local year, mon, day = field(stamp, "year", "year"), field(stamp, "month", "mon"), field(stamp, "day", "day")
  if type(year) ~= "number" or type(mon) ~= "number" or type(day) ~= "number" then return nil end
  local days = daysFromCivil(year, mon, day)
  return days * 86400 + (field(stamp, "hour", "hour") or 0) * 3600
    + (field(stamp, "minute", "min") or 0) * 60 + (field(stamp, "second", "sec") or 0)
end

-- True when the source is newer than its bytecode by more than the FAT tolerance. Without both stamps
-- nothing is known, so nothing is stale: the bytecode is used as before (no stat on this radio).
function M.stale(sourceStamp, bytecodeStamp)
  if sourceStamp == nil or bytecodeStamp == nil then return false end
  local s, b = M.toSeconds(sourceStamp), M.toSeconds(bytecodeStamp)
  if s == nil or b == nil then return false end
  return s - b > M.FAT_TOLERANCE_S
end

-- True when the stored identity names the installed build. An unreadable or empty identity never
-- matches, so a radio without one compiles nothing and keeps loading the sources.
function M.identityMatches(stored, installed)
  if type(stored) ~= "string" or type(installed) ~= "string" then return false end
  local a = stored:match("^%s*(.-)%s*$")
  local b = installed:match("^%s*(.-)%s*$")
  return a ~= "" and a == b
end

-- The bytecode path for a source path, or nil when the path is not a .lua file.
function M.bytecodePath(sourcePath)
  if type(sourcePath) ~= "string" or sourcePath:sub(-4) ~= ".lua" then return nil end
  return sourcePath:sub(1, -5) .. ".luac"
end

-- Whether a source must be compiled again: it exists, and there is no bytecode yet, or the source
-- is newer than the bytecode by more than the FAT tolerance.
function M.needsCompile(sourceStamp, bytecodeStamp)
  if sourceStamp == nil then return false end
  if bytecodeStamp == nil then return true end
  return M.toSeconds(sourceStamp) - M.toSeconds(bytecodeStamp) > M.FAT_TOLERANCE_S
end

-- The first source in the list that needs compiling, or nil. statFn(path) returns the source's
-- stamp and the bytecode's stamp (either may be nil).
function M.nextToCompile(sources, statFn)
  for _, path in ipairs(sources) do
    local sourceStamp, bytecodeStamp = statFn(path)
    if M.needsCompile(sourceStamp, bytecodeStamp) then return path end
  end
  return nil
end

-- The name of the bytecode scheme. Bytecode is trusted per file, by its timestamp against its source
-- (needsCompile, stale), not by a build identity: the installer writes no build file. Change this
-- name when the bytecode or the pass changes, so every radio compiles again once.
M.PASS_IDENTITY = "bytecode-pass-1"

-- Finds every .lua below root with listFiles(path) alone: no stat per entry. listFiles returns the
-- names in a directory, and nil when it is missing. A name without a dot is a directory, because no
-- directory of the suite carries one and every file has an extension. "." and ".." are skipped, and
-- so are macOS "._" metadata files, which end in .lua but hold no source.
--
-- The walk takes ONE directory per step(). A single callback of the radio stops at 20 000 VM
-- instructions ("Max instructions count reached"); the whole suite tree in one call measured about
-- 31 800 on the desktop, so the listing is spread over the ticks of the background task.
-- step() returns true when the walk is complete; sources then holds the paths relative to root,
-- sorted, like "lib/bus.lua".
function M.newSourceWalk(listFiles, root)
  local walk = {pending = {""}, sources = nil}
  function walk.step()
    if walk.sources then return true end
    local rel = table.remove(walk.pending)
    if rel == nil then
      table.sort(walk.out)
      walk.sources = walk.out
      return true
    end
    local dir = rel == "" and root or (root .. "/" .. rel)
    -- Every directory the walk has found must list. One that does not (or an error raised by the
    -- listing) fails the whole walk: a partial list must never mark the pass as done (CodeRabbit,
    -- #2993). The pass then defers and stores nothing.
    local okList, names = pcall(listFiles, dir)
    if not okList or type(names) ~= "table" then
      walk.failed = true
      walk.sources = {}
      return true
    end
    for _, name in ipairs(names) do
      if name ~= "." and name ~= ".." and name:sub(1, 2) ~= "._" then
        local child = rel == "" and name or (rel .. "/" .. name)
        if name:find(".", 1, true) == nil then
          walk.pending[#walk.pending + 1] = child
        elseif name:sub(-4) == ".lua" then
          walk.out[#walk.out + 1] = child
        end
      end
    end
    return false
  end
  walk.out = {}
  return walk
end

-- The whole listing in one call (for tests and the desktop; the radio uses newSourceWalk per tick).
function M.collectSources(listFiles, root)
  local walk = M.newSourceWalk(listFiles, root)
  while not walk.step() do end
  return walk.sources
end

return M
