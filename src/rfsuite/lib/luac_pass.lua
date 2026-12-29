-- The background bytecode pass (issue #2977). Pure: every access to the radio is injected, so the
-- pass can be tested on the desktop. lib/luac_cache.lua holds the naming rule it uses.
--
-- One source is compiled per step, like EdgeTX. A source is compiled when its bytecode is missing,
-- or when the build identity stored by the last finished pass is not the installed one. When the
-- list is done, the identity is stored with the failed sources, so the loader leaves them alone.
-- An interrupted pass starts over: the identity is stored only at the end, so a new run compiles
-- every source again. That costs time, never correctness.

local cache = nil -- set by the caller: the rules module, so this file needs no require

local M = {}

-- deps:
--   cache      the rules module (lib/luac_cache.lua)
--   files      list of source paths, e.g. "lib/bus.lua"
--   installed  the build identity of the installed suite, or nil (a development install)
--   stored     the identity the last finished pass stored, or nil
--   exists(path) -> boolean            the bytecode is there
--   compile(path) -> boolean           compile one source, true on success
--   writeStored(identity, failed)      store the identity and the failed sources
--   isIdle() -> boolean                nothing that must not be disturbed is running
-- Whether the pass may compile now. state: isArmed (true, false or nil), connected (the link to the
-- flight controller), seenArmed (the model was armed at some point since boot).
--
-- A model known to be disarmed is idle. A model whose state is unknown is idle only without a link,
-- and only while it has never been seen armed. This was accepted on 27.12. (Björn): with no link
-- the armed state cannot be read, and the failsafe keeps an armed model from losing its link
-- unnoticed, so the pass runs then too. Once seen armed, the pass waits until the next boot.
function M.idle(state)
  -- The tool is open: its pages may read the bytecode files this pass writes (Motor Override writes
  -- every 0.25 s, and the flight controller drops an override that is not refreshed in 1 s).
  if state.toolOpen then return false end
  if state.isArmed == false then return true end
  if state.seenArmed then return false end
  if state.isArmed == nil and state.connected ~= true then return true end
  return false
end

-- The progress file (rfsuite.user/luac_progress.txt): the build identity of the pass, the index of the
-- next source, then the failed sources. Written when the pass waits and every SAVE_EVERY sources, so
-- a pass cut short by an arming or a power-off resumes where it was, not from the first source.
local SAVE_EVERY = 10

-- Sources checked per step. The radio limits the work of one callback, so a long check of existing
-- bytecode continues over several steps.
local SCAN_PER_STEP = 8

-- Parse the progress text. Returns identity, next index, failed list; nil when there is none.
function M.parseProgress(text)
  if type(text) ~= "string" then return nil end
  local lines = {}
  for line in text:gmatch("[^\r\n]+") do
    lines[#lines + 1] = line:match("^%s*(.-)%s*$")
  end
  local identity, index = lines[1], tonumber(lines[2] or "")
  if identity == nil or identity == "" or index == nil then return nil end
  local failed = {}
  for i = 3, #lines do
    if lines[i] ~= "" then failed[#failed + 1] = lines[i] end
  end
  return identity, math.floor(index), failed
end

local function listHas(list, value)
  for _, v in ipairs(list) do
    if v == value then return true end
  end
  return false
end

-- Removes every occurrence; true when something was removed.
local function listRemove(list, value)
  local removed = false
  for i = #list, 1, -1 do
    if list[i] == value then
      table.remove(list, i)
      removed = true
    end
  end
  return removed
end

function M.new(deps)
  cache = deps.cache
  local self = {index = 1, done = false, compiled = 0, failed = {}, savedIndex = 1}
  -- The failed list changed in this pass: the stored one must be written again.
  local changed = false
  -- Whether every source is compiled again, whatever bytecode exists: the stored identity is not
  -- the installed one. Fixed for the pass, so the identity written below does not change it.
  local needAll = deps.stored ~= deps.installed
  -- Set once the identity is emptied on the card (before the first compile of this pass). Until the
  -- pass ends, a stored identity that matches the installed build would vouch for bytecode the pass is
  -- overwriting, or a bytecode file it has not written yet (review of #2987). Emptying it switches the
  -- loader off: every source is loaded as text until the identity is stored again.
  local emptied = false
  -- The identity this pass starts from. When it is not the installed one, the sources were loaded
  -- at boot, and the bytecode this pass writes takes effect only after the next restart.
  local startedFrom = deps.stored

  -- The lists are restored as sets, so the constructor stays linear: a long stored list must fit the
  -- instruction limit of a callback (CodeRabbit, #2987).
  local function uniquePaths(list)
    local seen, out = {}, {}
    for _, path in ipairs(list or {}) do
      if not seen[path] then
        seen[path] = true
        out[#out + 1] = path
      end
    end
    return out
  end

  -- Resume an earlier pass of this same build. Its files before the saved index are done. Its failure
  -- list is the complete one as of that save, and it already has the removals of the pass: it replaces
  -- the stored list, it is not merged with it (CodeRabbit, #2987). Another build's progress is ignored.
  local resumed = false
  if deps.installed ~= nil and deps.loadProgress then
    local identity, index, failed = deps.loadProgress()
    if identity == deps.installed and index ~= nil then
      self.index = math.max(1, math.min(index, #deps.files + 1))
      self.savedIndex = self.index
      self.failed = uniquePaths(failed)
      resumed = true
    end
  end

  -- A source that failed for this build stays excluded until it compiles (CodeRabbit, #2987): a pass
  -- of the same build starts with the exclusions stored for it, not with an empty list.
  if not resumed and deps.installed ~= nil and deps.stored == deps.installed then
    self.failed = uniquePaths(deps.storedFailed)
  end

  local function save()
    if deps.saveProgress and deps.installed ~= nil then
      deps.saveProgress(deps.installed, self.index, self.failed)
      self.savedIndex = self.index
    end
  end

  function self.step()
    if self.done then return "done" end
    -- The source list did not load: nothing is compiled and no identity is stored (CodeRabbit,
    -- #2987). The loader keeps every source as text, which is the correct state for that build.
    if deps.listFailed then return "deferred" end
    if deps.installed == nil then
      self.done = true
      return "done"
    end
    if not deps.isIdle() then
      if self.index ~= self.savedIndex then save() end
      return "idle"
    end
    local scanned = 0
    while self.index <= #deps.files do
      scanned = scanned + 1
      if scanned > SCAN_PER_STEP then return "scanning" end
      local path = deps.files[self.index]
      self.index = self.index + 1
      local bytecode = cache.bytecodePath(path)
      if bytecode and (needAll or not deps.exists(bytecode) or (deps.stale ~= nil and deps.stale(path))) then
        if not emptied then
          -- A failed store is tried again by the next step, with this source still to do.
          if deps.writeStored("", {}) == false then
            self.index = self.index - 1
            return "failed"
          end
          -- The progress file names this build and the next file to do, so an older progress file
          -- (another build, possibly interrupted over these same files) cannot resume a pass here.
          if deps.saveProgress and deps.saveProgress(deps.installed, self.index - 1, self.failed) == false then
            self.index = self.index - 1
            return "failed"
          end
          emptied = true
        end
        if deps.compile(path) then
          self.compiled = self.compiled + 1
          if listRemove(self.failed, path) then changed = true end
        elseif not listHas(self.failed, path) then
          self.failed[#self.failed + 1] = path
          changed = true
        end
        if self.index - self.savedIndex >= SAVE_EVERY then save() end
        return "compiled"
      end
    end
    -- The identity is stored only when the store succeeds. A failed store leaves the pass
    -- unfinished, so the next step tries it again and the progress file is kept (CodeRabbit, #2987).
    if deps.stored ~= deps.installed or emptied or changed or #self.failed > 0 then
      -- The final list goes into the progress file first. If the clear below fails and the radio stops,
      -- the next boot resumes with this list, not with an older one of this build that would bring back
      -- the exclusions of sources compiled since (CodeRabbit, #2987).
      if deps.saveProgress and deps.saveProgress(deps.installed, #deps.files + 1, self.failed) == false then
        return "failed"
      end
      if deps.writeStored(deps.installed, self.failed) == false then return "failed" end
    end
    -- A progress file that is not cleared would resume this pass after the next boot and bring back
    -- the exclusions of sources it has compiled since (CodeRabbit, #2987): the pass is not done
    -- until the clear is stored, and the next step tries it again.
    if deps.saveProgress and deps.saveProgress(nil) == false then return "failed" end
    self.done = true
    return "done"
  end

  function self.isDone() return self.done end

  -- Files passed so far, and the number of files in the list.
  function self.progress()
    return math.min(self.index - 1, #deps.files), #deps.files
  end

  -- The pass finished and new bytecode exists, or the sources were loaded at boot and the identity has
  -- since changed (a resumed pass may compile nothing, CodeRabbit #2987): the loader applies the
  -- bytecode at the next boot either way.
  function self.restartNeeded()
    if not self.done then return false end
    return self.compiled > 0 or (deps.installed ~= nil and startedFrom ~= deps.installed)
  end

  return self
end

-- What the dashboard shows. p.running: the last step compiled a source. p.restartNeeded: the pass
-- finished in this boot with new bytecode. "progress" while compiling, "restart" after that, else nil.
-- A pass that waits (the model is armed, or not known to be disarmed) shows nothing.
function M.notice(p)
  if p == nil then return nil end
  if p.running then return "progress" end
  if p.restartNeeded then return "restart" end
  return nil
end

return M
