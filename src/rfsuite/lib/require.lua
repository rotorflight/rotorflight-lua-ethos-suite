-- Shared loadfile() memoizer.
--
-- Every lib/*.lua (and most app/*, widgets/*) module already self-caches:
-- `if package.loaded[key] then return package.loaded[key] end` at its own
-- top, keyed into the same package.loaded table require() uses. That guard
-- only saves re-running the module body, though -- every call site still
-- says `local bus = assert(loadfile("lib/bus.lua"))()`, and Ethos's own
-- loadfile() has no idea about package.loaded: it unconditionally re-reads
-- the file off the SD card and re-parses/-compiles it into a fresh chunk
-- *before* that chunk ever runs far enough to hit its own guard and bail
-- out early. A live boot-time trace confirmed this is real, not
-- theoretical: lib/bus.lua and lib/mspcodec.lua were each loadfile()'d 12
-- times, lib/settings_store.lua 10 times, in well under a second -- half
-- of all loadFile() calls logged in that window were reloading a file the
-- boot had already loaded.
--
-- This module moves the package.loaded check in front of loadfile()
-- itself, so a repeat request becomes a table lookup instead of a second
-- disk read + parse + execute. Because it reads and writes the *same*
-- package.loaded table (under the same "rfsuite.<path>" keys) every
-- module already self-registers into, this is purely an optimization of
-- *how* a module gets loaded, never a change to *whether* it's shared or
-- to its lifecycle: app/page_runtime.lua's unloadPackageKeys still frees
-- a page's modules exactly as before (nil out package.loaded[key]), and
-- the next requireModule() call for that key correctly reloads a fresh
-- copy, same as the very first load ever did.
--
-- Usage (replaces `local bus = assert(loadfile("lib/bus.lua"))()`):
--   local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
--   local bus = requireModule("lib/bus.lua")
--
-- The `package.loaded[...] or` half of that bootstrap line matters just
-- as much as requireModule() itself: a live trace after the first version
-- of this file shipped (which had every call site do the simpler
-- `local requireModule = assert(loadfile("lib/require.lua"))()`) showed
-- lib/require.lua itself as the single most-loadfile()'d file in the
-- whole boot -- the guard on lines 38-40 below skips re-running *this*
-- file's own body, but every call site's raw loadfile("lib/require.lua")
-- still paid its own disk-read+parse cost first, same blind spot this
-- module exists to fix for every *other* file. package.loaded is a real
-- Lua global (not a per-chunk-local), and the whole rest of this scheme
-- already depends on it being shared process-wide -- every module's own
-- self-cache guard only works because a module loaded from one subsystem
-- (say tasks/background.lua) is correctly seen by another (app/tool.lua,
-- widgets/dashboard.lua) -- so reading it directly, before ever calling
-- loadfile(), is safe by the same evidence that already validated this
-- file's core idea in production. Only the *first* call in the whole
-- process (main.lua's own top-level bootstrap line, guaranteed to run
-- before anything else loads) actually pays for a real loadfile() here;
-- every call after that anywhere else in the codebase is a plain table
-- lookup.
--
-- Only for static, literal paths known at the call site. A handful of
-- call sites resolve their path at runtime (dashboard theme/state
-- loaders, the app menu's MENUS table) -- those are left on plain
-- loadfile() rather than routed through here, since a runtime-computed
-- path's cache key needs the same scrutiny a hand-written one gets
-- automatically from matching an existing package.loaded convention.
if package.loaded["rfsuite.lib.require"] then
  return package.loaded["rfsuite.lib.require"]
end

local NAMESPACE = "rfsuite"

-- What an owner (the background task, or the system tool's open session) loads
-- so that it can let go of it again (tasks/background.lua's unloadTask,
-- app/tool.lua's close). An entry is coroutine-scoped by default -- Ethos can
-- pause a callback and run another script's callback (see requireModule below),
-- and what that one loads is not this owner's. The system tool turns its
-- capture on for the whole open session, so it uses the allCoroutines form:
-- its own callbacks are entered by Ethos one at a time while the tool is open.
local captures = {}
local running = coroutine and coroutine.running

-- Contexts record a capture list's token rather than the list itself:
-- detaching a session invalidates its token, so a wrapper that saved the token
-- before teardown cannot restore the retired list afterwards. A token lives
-- across a session's normal capture on/off cycles (a handler keeps its owner
-- between callbacks) and is replaced when the list is activated after detach.
local captureTokens = setmetatable({}, { __mode = "k" })
local function tokenFor(list)
  local token = captureTokens[list]
  if token and token.valid then return token end
  token = { list = list, valid = true }
  captureTokens[list] = token
  return token
end
local function invalidateToken(list)
  local token = captureTokens[list]
  if token then
    token.valid = false
    captureTokens[list] = nil
  end
end
local function validContext(context)
  if context == nil or context == false then return context end
  if context.valid then return context end
  return false
end

local function setCapture(list, allCoroutines)
  if list then
    -- Adding the all-coroutines capture is idempotent: it is the tool's one
    -- session, and a retried open after an interrupted activation or close
    -- must not stack a second entry for the same list.
    if allCoroutines then
      for i = #captures, 1, -1 do
        if captures[i].all and captures[i].list == list then return end
      end
    end
    tokenFor(list)
    captures[#captures + 1] = {
      list = list,
      owner = (not allCoroutines) and running and running() or nil,
      all = allCoroutines == true,
    }
    return
  end
  local current = running and running() or nil
  if allCoroutines then
    -- Remove every all-coroutines entry: only the tool uses this form, and a
    -- retried close after an interrupted deactivation must leave none behind.
    for i = #captures, 1, -1 do
      if captures[i].all then table.remove(captures, i) end
    end
    return
  end
  for i = #captures, 1, -1 do
    local entry = captures[i]
    if not entry.all and (not running or entry.owner == current) then
      table.remove(captures, i)
      return
    end
  end
end

-- A bus handler runs inside whichever coroutine published, but its loads belong
-- to the subsystem that registered it (lib/bus.lua): the handler's own capture
-- list, or false when it is deliberately outside every capture. The context is
-- scoped to the running coroutine: Ethos can pause a callback inside a handler
-- (and run another script callback before it resumes), which must not inherit
-- that handler's owner. Weak keys let a finished coroutine's entry go with it.
local contexts = setmetatable({}, { __mode = "k" })
local noCoroutineKey = {}

local function contextKey()
  if running then
    local current = running()
    if current ~= nil then return current end
  end
  return noCoroutineKey
end

local function currentContext()
  return contexts[contextKey()]
end

local function activeCapture()
  local context = currentContext()
  if context ~= nil then
    if context and context.valid then return context.list end
    return nil
  end
  if not running then
    local n = #captures
    return n > 0 and captures[n].list or nil
  end
  local current = running()
  -- The coroutine's own capture wins over an all-coroutines one added later:
  -- Ethos can pause a task callback and open the tool before it resumes, and
  -- the resumed task's loads must still belong to the task.
  for i = #captures, 1, -1 do
    local entry = captures[i]
    if not entry.all and entry.owner == current then
      return entry.list
    end
  end
  for i = #captures, 1, -1 do
    local entry = captures[i]
    if entry.all then
      return entry.list
    end
  end
  return nil
end

-- The key of the module whose body is running: the module that loads
-- another, and the one a subscription belongs to (lib/bus.lua).
local loadingKey = nil

-- For each module an owner loaded, the module that loaded it (false: the owner
-- itself) and the capture list that owns it. One another subsystem asks for as
-- well is shared, and so is everything it loaded: the unload leaves those alone.
local loadedBy = {}
local loadedOwner = {}
-- Weak values: a competing module is kept alive by package.loaded (and its
-- caller) while an overlapping load needs it, but a completed module whose
-- package.loaded entry a page clears must still be reclaimable.
local loadedValue = setmetatable({}, { __mode = "v" })
local shared = {}

local function isShared(key)
  while key do
    if shared[key] then return true end
    key = loadedBy[key]
  end
  return false
end

-- Notes which module loaded `key` (nil: its owner itself), but not one that is `key` itself or hangs on
-- it: isShared() would not end on such a ring (#3047). That parent comes from a stop: where Ethos ends a
-- callback in a module's body, that module's key stays in `loadingKey`. Another load that runs while this
-- one is paused between the look and the note is not seen.
local function noteLoadedBy(key, parent)
  local above = parent
  while above and above ~= key do above = loadedBy[above] end
  loadedBy[key] = not above and parent or false
end

local function enterContext(list)
  local key = contextKey()
  local previous = contexts[key]
  contexts[key] = list and tokenFor(list) or false
  return previous
end

local function leaveContext(previous)
  contexts[contextKey()] = validContext(previous)
end

-- Clear a capture list from any coroutine that still holds it in its context
-- (for example a handler paused inside callHandler() when its owner closes),
-- and invalidate its token so a saved enclosing wrapper cannot restore it, so
-- resuming cannot book later loads into the released, reused list.
local function detachCapture(list)
  if list == nil then return end
  invalidateToken(list)
  for key, owner in pairs(contexts) do
    if owner == list or (owner and owner.list == list) then contexts[key] = false end
  end
end

-- Runs fn with every capture suspended -- this module's and, when it is
-- loaded, lib/bus.lua's -- for a subsystem that is not the tool and must not
-- have what it loads or subscribes attributed to the open tool session.
-- Module-level so the protected call builds no closure per use.
local function runWithoutCapture(key, bus, fn, ...)
  contexts[key] = false
  if bus and bus.enterContext then bus.enterContext(false) end
  return fn(...)
end

local function withoutCapture(fn, ...)
  local key = contextKey()
  local previous = contexts[key]
  local bus = package.loaded["rfsuite.bus"]
  -- Read the bus context before the transition: enterContext() assigns the
  -- new value before it could fail, so its return value cannot be relied on
  -- to restore what was there.
  local busPrevious
  if bus and bus.context then busPrevious = bus.context() end
  local ok, result = pcall(runWithoutCapture, key, bus, fn, ...)
  contexts[key] = validContext(previous)
  if bus and bus.context and bus.leaveContext then
    local restored, restoreErr = pcall(bus.leaveContext, busPrevious)
    if not restored and ok then error(restoreErr, 0) end
  end
  if not ok then error(result, 0) end
  return result
end

-- Removes every entry of this list. Repeating it finds nothing more to remove, so a removal that a
-- stop cut off is finished by the next one (#3017). setCapture(nil) removes one entry per call.
local function releaseCapture(list)
  for i = #captures, 1, -1 do
    if captures[i].list == list and not captures[i].all then table.remove(captures, i) end
  end
end

local capture = {
  set = setCapture,
  releaseCapture = releaseCapture,
  active = activeCapture,
  context = currentContext,
  loading = function() return loadingKey end,
  isShared = isShared,
  enter = enterContext,
  leave = leaveContext,
  withoutCapture = withoutCapture,
  detach = detachCapture,
  -- Called by the unload for each module it took out of package.loaded.
  forget = function(key)
    loadedBy[key] = nil
    loadedOwner[key] = nil
    loadedValue[key] = nil
    shared[key] = nil
  end,
}

-- "lib/bus.lua" -> "rfsuite.lib.bus", matching the key every module
-- already self-registers under (see e.g. lib/table_clone.lua).
local function deriveKey(path)
  return NAMESPACE .. "." .. path:gsub("%.lua$", ""):gsub("/", ".")
end

-- cacheKey is optional -- only needed if a path ever has to be cached
-- under something other than its own derived key (no current caller
-- needs this; kept for the same reason field_layout.lua's spec tables
-- take more parameters than today's callers use, see its own history).
local function requireModule(path, cacheKey)
  cacheKey = cacheKey or deriveKey(path)
  local cached = package.loaded[cacheKey]
  if cached ~= nil then
    if loadedBy[cacheKey] ~= nil and activeCapture() ~= loadedOwner[cacheKey] then
      shared[cacheKey] = true
    end
    return cached
  end

  local chunk = assert(loadfile(path))
  local outerKey = loadingKey
  loadingKey = cacheKey
  -- Remember when another callback finishes loading this key while this chunk
  -- is paused: a self-caching chunk overwrites package.loaded with its own
  -- copy on the way out, and the copy cached first is the one callers hold.
  loadedValue[cacheKey] = nil
  local ok, result = pcall(chunk)
  loadingKey = outerKey
  if not ok then error(result, 0) end
  local competing = loadedValue[cacheKey]
  if competing ~= nil and result ~= nil and competing ~= result then
    package.loaded[cacheKey] = competing
  end
  -- Ethos can pause a long module body and run another script callback
  -- before it returns; if that callback required the same path, it built
  -- and cached its own copy first. Keep that one: callers already hold it,
  -- and two live copies of a stateful module (widgets/dashboard/context.lua
  -- left the dashboard blank this way) must never coexist.
  local existing = package.loaded[cacheKey]
  if existing == nil then
    -- A module that returns nothing (relies purely on package.loaded's
    -- own self-guard returning it on the *next* raw loadfile(), never on
    -- this wrapper) would otherwise recompute `cached ~= nil` as false on
    -- every call and defeat its own cache -- store `true` as a sentinel,
    -- same convention the old RF-2.2.x compile.require() used.
    existing = (result == nil) and true or result
    package.loaded[cacheKey] = existing
  elseif result ~= nil and existing ~= result then
    -- Another callback's copy, not this load's. If a different capture now
    -- reuses it, treat it as shared the same way the cached path above does.
    if loadedBy[cacheKey] ~= nil and activeCapture() ~= loadedOwner[cacheKey] then
      shared[cacheKey] = true
    end
    loadedValue[cacheKey] = existing
    return existing
  end
  -- Most modules cache themselves under cacheKey before returning: that is
  -- still this load's. A different capture reusing it makes it shared before
  -- the owner below is reassigned.
  local active = activeCapture()
  if loadedBy[cacheKey] ~= nil and active ~= loadedOwner[cacheKey] then
    shared[cacheKey] = true
  end
  if active then
    -- A page that unloaded a module and is loading it again should not put a
    -- second copy of the key in the same session's list.
    if loadedOwner[cacheKey] ~= active then
      active[#active + 1] = cacheKey
      loadedOwner[cacheKey] = active
    end
    noteLoadedBy(cacheKey, outerKey)
  end
  loadedValue[cacheKey] = existing
  return existing
end

package.loaded["rfsuite.lib.require_capture"] = capture
package.loaded["rfsuite.lib.require"] = requireModule
return requireModule
