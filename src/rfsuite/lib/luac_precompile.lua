-- Card side of the background bytecode pass (issue #2977). The rules are in lib/luac_pass.lua; this
-- file reads the source list and the identities, compiles with system.compile(path, true), and
-- stores the identity when the list is done.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local loader = requireModule("lib/luac_loader.lua")
local cache = requireModule("lib/luac_cache.lua")
local pass = requireModule("lib/luac_pass.lua")

local M = {}

-- The progress of an unfinished pass (see lib/luac_pass.lua): identity, next index, failed sources.
local PROGRESS_PATH = "SCRIPTS:/rfsuite.user/luac_progress.txt"

local function sourceList()
  local files = {}
  local text = loader.readText(loader.SUITE_DIR .. "luac_files.txt")
  if not text then return files end
  for line in text:gmatch("[^\r\n]+") do
    local path = line:match("^%s*(.-)%s*$")
    if path ~= "" then files[#files + 1] = path end
  end
  return files
end

-- A new pass. idleFn() returns true when compiling may run (disarmed and known).
function M.new(idleFn)
  local build = loader.readText(loader.SUITE_DIR .. "build.txt")
  local installed = build and build:match("^%s*(.-)%s*$") or nil
  local stored = loader.parseStored(loader.readText(loader.STORED_PATH))
  return pass.new({
    cache = cache,
    files = sourceList(),
    installed = installed,
    stored = stored and stored.identity or nil,
    exists = function(path)
      local f = io.open(loader.SUITE_DIR .. path, "rb")
      if f then f:close() return true end
      return false
    end,
    compile = function(path)
      local ok, res = pcall(system.compile, loader.SUITE_DIR .. path, true)
      return ok and res ~= false
    end,
    loadProgress = function()
      return pass.parseProgress(loader.readText(PROGRESS_PATH))
    end,
    saveProgress = function(identity, index, failed)
      local f = io.open(PROGRESS_PATH, "w")
      if not f then return end
      if identity ~= nil then
        local lines = {identity, tostring(index)}
        for _, path in ipairs(failed or {}) do lines[#lines + 1] = path end
        f:write(table.concat(lines, "\n"), "\n")
      end
      f:close()
    end,
    writeStored = function(identity, failed)
      local lines = {identity}
      for _, path in ipairs(failed) do lines[#lines + 1] = path end
      local f = io.open(loader.STORED_PATH, "w")
      if f then
        f:write(table.concat(lines, "\n"), "\n")
        f:close()
      end
    end,
    isIdle = idleFn,
  })
end

return M
