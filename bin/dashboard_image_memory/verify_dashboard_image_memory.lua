-- Behaviour check for #3065: a model photo is judged by the memory it takes, and a picture the
-- simulator hands back with width 0 (its store is full) is not kept as a picture.
--
-- Run it from the repository root:
--     lua5.4 bin/dashboard_image_memory/verify_dashboard_image_memory.lua
--
-- Pinned:
--   1. a PNG of 1600 x 960 is too large even in a 64-byte file: 2 bytes a pixel is 3 MB in memory;
--   2. a PNG of 400 x 240 is not too large although its file is 281 kB: 188 kB in memory;
--   3. a file that is not a PNG is still judged by its size (above and below the limit);
--   4. a load that gets width 0 from lcd.loadBitmap gives no picture, and is not cached;
--   5. a normal picture is still loaded and cached.
--
-- The pre-fix tree fails 1, 2 and 4: the check went by the file size, and the width-0 picture was kept.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local function resolvePath(name)
  local f = io.open(name, "r")
  if f then
    f:close()
    return name
  end
  return SUITE .. "/" .. name
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then
    path = resolvePath(path)
  end
  if env ~= nil then
    return realLoadfile(path, mode, env)
  elseif mode ~= nil then
    return realLoadfile(path, mode)
  else
    return realLoadfile(path)
  end
end

local failures = 0
local checks = 0

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

-- ---------------------------------------------------------------------------
-- Harness
-- ---------------------------------------------------------------------------

-- rfsuite.lib.require is loadfile() against Ethos' path prefixes on a radio.
-- Here it resolves relative to the suite directory when run from repository root.
local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk, err = loadfile(resolvePath(name))
  if not chunk then error(err) end
  local ok, result = pcall(chunk)
  if not ok then error(result) end
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule

-- Which paths the stub filesystem claims to have. Kept explicit so a case can
-- make a file appear between two resolutions -- that is the only way to tell
-- a cleared negative memo from a retained one (case 8).
local existingFiles = {}

-- Every bitmap the stub lcd has handed out, keyed by resolved path. `issued`
-- and `outstanding` are both weak and neither is ever read for the purpose of
-- keeping a bitmap alive: the stub mints a *fresh* handle on every decode, so
-- "the handle I got back is the same object" means "served from cache" and
-- anything else means "re-decoded". Holding a handle in a local is how a case
-- keeps one specific bitmap alive on purpose, and `outstanding` then reports
-- it as retained even after the suite has let go -- which is the honest
-- outcome for a reference the test itself owns.
local issued = setmetatable({}, {__mode = "v"})
local outstanding = setmetatable({}, {__mode = "v"})
local loadBitmapCalls = 0

lcd = setmetatable({
  RGB = function() return 0 end,
  getWindowSize = function() return 800, 480 end,
  isVisible = function() return true end,
  font = function() end,
  getTextSize = function() return 0, 0 end,
  loadBitmap = function(path)
    loadBitmapCalls = loadBitmapCalls + 1
    local bitmap = {path = path}
    issued[path] = bitmap
    outstanding[path] = bitmap
    return bitmap
  end,
-- Unknown members resolve to one shared no-op, not a fresh closure per access:
-- case 11 measures allocation on the draw path, and a stub that mints a
-- function every time lcd.drawBitmap is read would be what it measured.
}, {__index = function(t, k) local fn = function() end; rawset(t, k, fn); return fn end})

os.stat = function(path)
  if existingFiles[path] then return {size = existingFiles[path]} end
  return nil
end

system = {
  registerWidget = function(w) _G.__widget = w end,
  getVersion = function() return {simulation = false} end,
  voltageRange = function() return 7.2, 8.4 end,
  getSource = function() return nil end,
  killEvents = function() end,
}
model = {bitmap = function() return nil end}
form = setmetatable({}, {__index = function() return function() end end})

local function retainedBitmaps()
  collectgarbage("collect")
  collectgarbage("collect")
  local n = 0
  for _ in pairs(outstanding) do n = n + 1 end
  return n
end

local function resetStubFilesystem()
  for key in pairs(existingFiles) do existingFiles[key] = nil end
  for key in pairs(issued) do issued[key] = nil end
  for key in pairs(outstanding) do outstanding[key] = nil end
  loadBitmapCalls = 0
end

local context = requireModule("widgets/dashboard/context.lua")
local dashboardUtils = context.widgets.dashboard.utils
local SELF_DIR = scriptDir()

-- ---------------------------------------------------------------------------
-- Cases. Files are written to the temp directory and seen through the stub's os.stat.
-- ---------------------------------------------------------------------------

local function be32(n)
  return string.char(n // 16777216 % 256, n // 65536 % 256, n // 256 % 256, n % 256)
end

-- A PNG file: the signature, the IHDR chunk with the width and height, then filler to `size`.
local function pngHeader(w, h, size)
  local head = "\137PNG\13\10\26\10" .. "\0\0\0\13IHDR" .. be32(w) .. be32(h)
  return head .. string.rep("\0", size - #head)
end

local TMP = ((os.getenv("TEMP") or os.getenv("TMP") or "/tmp"):gsub("\\", "/"))
local function writeTemp(name, bytes)
  local path = TMP .. "/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(bytes)
  f:close()
  existingFiles[path] = #bytes
  return path
end

-- 1. Too large by its memory: 1600 x 960 at 2 bytes a pixel, though its file is 64 bytes.
local big = writeTemp("rf3065_big.png", pngHeader(1600, 960, 64))
check("1. a 1600 x 960 picture is too large, though its file is 64 bytes",
  dashboardUtils.isImageTooLarge(big) == true, tostring(dashboardUtils.isImageTooLarge(big)))

-- 2. Not too large by its memory: 400 x 240 at 2 bytes a pixel is 188 kB, though its file is 281 kB.
local small = writeTemp("rf3065_small.png", pngHeader(400, 240, 281600))
check("2. a 400 x 240 picture is not too large, though its file is 281 kB",
  dashboardUtils.isImageTooLarge(small) == false, tostring(dashboardUtils.isImageTooLarge(small)))

-- 3. Not a PNG: still judged by its file size, above and below the limit.
local junkBig = writeTemp("rf3065_junk_big.bin", string.rep("x", 300 * 1024))
local junkSmall = writeTemp("rf3065_junk_small.bin", string.rep("x", 10 * 1024))
check("3. a file that is not a PNG and is over the limit is too large",
  dashboardUtils.isImageTooLarge(junkBig) == true)
check("3. a file that is not a PNG and is under the limit is not",
  dashboardUtils.isImageTooLarge(junkSmall) == false)

-- 4. The simulator hands back width 0 for a load it cannot store: no picture, and nothing cached.
local full = writeTemp("rf3065_full.png", pngHeader(64, 64, 128))
local realLoadBitmap = lcd.loadBitmap
local fullCalls = 0
lcd.loadBitmap = function(path)
  if path == full then
    fullCalls = fullCalls + 1
    return {width = function() return 0 end}
  end
  return realLoadBitmap(path)
end
local gotFull = dashboardUtils.loadImage(full)
local gotFullAgain = dashboardUtils.loadImage(full)
check("4. a width-0 picture is no picture", gotFull == nil, tostring(gotFull))
check("4. and is not kept: the next load asks the simulator again", fullCalls == 2, "asked " .. fullCalls .. " times")
lcd.loadBitmap = realLoadBitmap

-- 5. A normal picture is loaded, and cached as before.
local ok = writeTemp("rf3065_ok.png", pngHeader(64, 64, 128))
local got = dashboardUtils.loadImage(ok)
check("5. a normal picture is loaded", got ~= nil)
check("5. and cached: the same handle comes back", dashboardUtils.loadImage(ok) == got)

print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
