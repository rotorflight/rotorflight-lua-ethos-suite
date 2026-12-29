-- Loads the background bytecode (issue #2977) in place of the sources, once the pass has finished
-- for the installed build. Until then, and for any build without a matching stored identity, every
-- load goes to the source as before. Sources the pass could not compile are never replaced.
--
-- The stored file lives with the pilot's settings (SCRIPTS:/rfsuite.user): its first line is the
-- identity of the build the bytecode was compiled for, each following line a source that stays text.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local cache = requireModule("lib/luac_cache.lua")

local M = {}

M.SUITE_DIR = "SCRIPTS:/rfsuite/"
M.STORED_PATH = "SCRIPTS:/rfsuite.user/luac_identity.txt"

-- The whole file as one string, or nil when it cannot be read.
function M.readText(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local parts = {}
  while true do
    local line = f:read("L")
    if not line then break end
    parts[#parts + 1] = line
  end
  f:close()
  return table.concat(parts)
end

-- Parse the text of the stored file. Returns {identity = string, skip = {[path] = true}} or nil.
function M.parseStored(text)
  if type(text) ~= "string" then return nil end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    lines[#lines + 1] = line:match("^%s*(.-)%s*$")
  end
  local identity = lines[1]
  if identity == nil or identity == "" then return nil end
  local skip = {}
  for i = 2, #lines do
    if lines[i] ~= "" then skip[lines[i]] = true end
  end
  return {identity = identity, skip = skip}
end

M.open = io.open

-- True when the file starts with the Lua bytecode signature. An empty or half-written file is a valid
-- text chunk that returns nothing: loading it would hand a module `true` instead of its code, so it
-- is refused here and the source loads instead (review of #2987).
function M.isBytecode(path)
  local f = M.open(path, "rb")
  if not f then return false end
  local head = f:read(4)
  f:close()
  return head == "\27Lua"
end

-- The modification time of a file as os.stat reports it, or nil when it cannot be read. The radio has
-- os.stat with a table of year, month, day, hour, minute and second; without it nothing is stale.
M.statFn = function(path)
  local ok, st = pcall(os.stat, path)
  if ok and type(st) == "table" then return st.mtime end
  return nil
end

-- The full path of a suite file: relative names are the suite's own.
function M.fullPath(path)
  if path:sub(1, #M.SUITE_DIR) == M.SUITE_DIR then return path end
  return M.SUITE_DIR .. path
end

-- True when the source of a .luac is newer than the bytecode (review of #2987): bytecode from an
-- older source is not loaded, and the pass compiles it again.
function M.stale(sourcePath, bytecodePath)
  return cache.stale(M.statFn(M.fullPath(sourcePath)), M.statFn(M.fullPath(bytecodePath)))
end

-- Replace loadfile so a source loads its bytecode when the stored identity names the installed
-- build. Returns true when the replacement is in place. realLoadfile is the loadfile it wraps.
function M.install(realLoadfile, stored, installed)
  if type(stored) ~= "table" or installed == nil or stored.identity ~= installed then return false end
  local skip = stored.skip
  loadfile = function(path, ...)
    -- Only the suite's own sources have a build identity. A path to the pilot's files (a user
    -- theme under SCRIPTS:/rfsuite.user/) is loaded as it is, never replaced (CodeRabbit, #2987).
    local ownSource = type(path) == "string" and (path:sub(1, #M.SUITE_DIR) == M.SUITE_DIR or not path:find(":", 1, true))
    if ownSource and path:sub(-4) == ".lua" and not skip[path] then
      local luac = path:sub(1, -5) .. ".luac"
      if M.isBytecode(luac) and not M.stale(path, luac) then
        local chunk = realLoadfile(luac, ...)
        if chunk then return chunk end
      end
    end
    return realLoadfile(path, ...)
  end
  return true
end

-- Read the installed identity and the stored one from the card, then install the wrapper.
function M.installFromCard(realLoadfile)
  local build = M.readText(M.SUITE_DIR .. "build.txt")
  local installed = build and build:match("^%s*(.-)%s*$") or nil
  local stored = M.parseStored(M.readText(M.STORED_PATH))
  return M.install(realLoadfile, stored, installed)
end

return M
