-- Card side of the background bytecode pass (issue #2977). The rules are in lib/luac_pass.lua; this
-- file reads the source list and the identities, compiles with system.compile(path, true), and
-- stores the identity when the list is done.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local loader = requireModule("lib/luac_loader.lua")
local cache = requireModule("lib/luac_cache.lua")
local pass = requireModule("lib/luac_pass.lua")
local atomicWrite = requireModule("lib/atomic_write.lua")

local M = {}

-- The progress of an unfinished pass (see lib/luac_pass.lua): identity, next index, failed sources.
local PROGRESS_PATH = "SCRIPTS:/rfsuite.user/luac_progress.txt"

-- The source list is read from the card, one directory per background tick (cache.newSourceWalk):
-- one callback over the whole tree exceeds the radio's instruction limit. step() the returned walk
-- once per tick until it returns true. A walk that fails leaves the pass deferred: it stores
-- nothing, so an unreadable suite folder is never marked as done (CodeRabbit, #2987).
function M.newListing()
  local ok, walk = pcall(cache.newSourceWalk, system.listFiles, loader.SUITE_DIR:sub(1, -2))
  if not ok then
    return {step = function() return true end, failed = true, sources = {}}
  end
  return walk
end

-- The failed sources stored for a build, as a sorted list (the loader keeps them as a set).
local function storedFailedList(skip)
  local list = {}
  for path in pairs(skip or {}) do list[#list + 1] = path end
  table.sort(list)
  return list
end

-- A new pass. idleFn() returns true when compiling may run (disarmed and known).
function M.new(idleFn, listing)
  -- The scheme name, not a build file: the pass compiles on every radio, whatever installer put the
  -- sources there. Timestamps decide per file (cache.stale), the stored name decides a full pass.
  local installed = cache.PASS_IDENTITY
  local stored = loader.parseStored(loader.readText(loader.STORED_PATH))
  local files = nil
  if not listing.failed then files = listing.sources end
  return pass.new({
    cache = cache,
    files = files or {},
    listFailed = files == nil,
    installed = installed,
    stored = stored and stored.identity or nil,
    storedFailed = stored and storedFailedList(stored.skip) or nil,
    -- Bytecode older than its source is compiled again (review of #2987).
    stale = function(path)
      return loader.stale(path, cache.bytecodePath(path))
    end,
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
    -- Written through atomicWrite: a write that fails leaves the old file, never a half-written one.
    saveProgress = function(identity, index, failed)
      if identity == nil then return atomicWrite.write(PROGRESS_PATH, "") end
      local lines = {identity, tostring(index)}
      for _, path in ipairs(failed or {}) do lines[#lines + 1] = path end
      return atomicWrite.write(PROGRESS_PATH, table.concat(lines, "\n") .. "\n")
    end,
    -- The result is returned, so the pass can see a failed store (false) and not finish.
    writeStored = function(identity, failed)
      local lines = {identity}
      for _, path in ipairs(failed) do lines[#lines + 1] = path end
      return atomicWrite.write(loader.STORED_PATH, table.concat(lines, "\n") .. "\n")
    end,
    isIdle = idleFn,
  })
end

return M
