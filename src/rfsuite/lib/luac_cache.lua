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

function M.toSeconds(stamp)
  if type(stamp) ~= "table" then return nil end
  local days = daysFromCivil(stamp.year, stamp.mon, stamp.day)
  return days * 86400 + (stamp.hour or 0) * 3600 + (stamp.min or 0) * 60 + (stamp.sec or 0)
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

return M
