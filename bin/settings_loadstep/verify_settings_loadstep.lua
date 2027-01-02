-- Behaviour check for #2923 on the settings.ini read in slices (settings_store.loadStep).
--
-- Run it (from the repository root):
--     lua5.4 bin/settings_loadstep/verify_settings_loadstep.lua
--     lua5.4 bin/settings_loadstep/verify_settings_loadstep.lua --self-test
--
-- The background task reads settings.ini in slices through loadStep(), one slice per tick, so
-- the whole parse does not land in one callback. Before the loadStep path took the same guard
-- as load() (#2923), a file that could not be opened or read was treated as missing there, and
-- the next commit wrote the defaults over it. This pins, on the real src/rfsuite/lib/settings_store.lua:
--   1. a missing file: loadStep finishes and a commit writes the settings;
--   2. a file refused on open: loadStep finishes, commit and save refuse, nothing is written;
--   3. a file read in slices: loadStep reports "not yet" per slice and "done" at the end, the
--      settings come from the slices without a second full read, and a commit writes;
--   4. a read that breaks off in a later slice: loadStep finishes, commit refuses, nothing is
--      written; once the file reads again through load(), the settings come from the file and
--      a commit writes.
--
-- The INI reader and writer are recording stand-ins. --self-test takes the refused-open guard
-- out of loadStep and requires the refused-write checks to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SRC = ROOT .. "/src/rfsuite"
local MODULE_PATH = SRC .. "/lib/settings_store.lua"

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print("  ok    " .. label)
  else
    failures = failures + 1
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("a")
  f:close()
  return s
end

-- ---------------------------------------------------------------------------
-- The stand-ins: the reader and writer of settings.ini.
-- ---------------------------------------------------------------------------
local state = "missing"   -- "missing" | "denied" | "ok"
local card = {}           -- the settings the file holds once it reads
local sliceTotal = 3      -- read_lines calls a whole read takes
local failAt = nil        -- read_lines call number that breaks off, or nil
local broken = false      -- the file breaks off for every reader until it is cleared
local writes = 0
local fullReads = 0       -- ini.load_ini_file calls: a full read outside loadStep
local opened = 0          -- ini.open_reader calls
local readerCalls = 0     -- ini.read_lines calls

package.loaded["rfsuite.lib.require"] = function(name)
  return assert(loadfile(SRC .. "/" .. name))()
end
local realIni = assert(loadfile(SRC .. "/lib/ini.lua"))()
local ini = setmetatable({
  load_ini_file = function()
    fullReads = fullReads + 1
    if state == "missing" or state == "denied" then return nil end
    -- A broken file gives the part that was read, and the error, as the real reader does.
    if broken then return {general = {flightcount = 3}}, "I/O error" end
    return card
  end,
  -- Why the file could not be opened, as the real reader reports it.
  open_reader = function()
    opened = opened + 1
    if state == "missing" then
      return nil, "SCRIPTS:/rfsuite.user/settings.ini: No such file or directory", 2
    elseif state == "denied" then
      return nil, "SCRIPTS:/rfsuite.user/settings.ini: Permission denied", 13
    end
    return {data = nil, done = false, pos = 0}
  end,
  -- One slice: advances the reader, breaks off at failAt, and holds the settings at the end.
  read_lines = function(reader)
    readerCalls = readerCalls + 1
    reader.pos = reader.pos + 1
    if failAt and reader.pos == failAt then return nil, "I/O error" end
    if reader.pos >= sliceTotal then
      reader.done = true
      reader.data = card
    end
    return true
  end,
  close_reader = function() end,
  save_ini_file = function()
    writes = writes + 1
    return true
  end,
}, {__index = realIni})

local function freshModule(source)
  package.loaded["rfsuite.lib.settings_store"] = nil
  writes, fullReads, opened, readerCalls = 0, 0, 0, 0
  if source then
    return assert(load(source, "@" .. MODULE_PATH))()
  end
  return dofile(MODULE_PATH)
end

-- Stand-ins for the modules the settings store loads, where the real one needs the radio.
local stubs = {["lib/ini.lua"] = ini}
local realRequire = package.loaded["rfsuite.lib.require"]
package.loaded["rfsuite.lib.require"] = function(name)
  if stubs[name] then return stubs[name] end
  return realRequire(name)
end

-- Runs loadStep until it reports done, at most `limit` calls. Returns the calls and how many
-- of them said "not yet".
local function runLoadStep(mod, limit)
  local calls, notYet = 0, 0
  repeat
    calls = calls + 1
    if mod.loadStep() then return calls, notYet end
    notYet = notYet + 1
  until calls >= (limit or 20)
  return calls, notYet
end

local function changedSettings(mod)
  local s = mod.load()
  s.general.user_level = "intermediate"
  return s
end

local function runChecks(source)
  local results = {}
  local mod, s, committed, saved

  -- 1. A missing file: loadStep finishes at once and a commit writes the settings.
  state = "missing"
  mod = freshModule(source)
  local calls = runLoadStep(mod)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.missing = committed ~= nil and writes == 1
  check("a missing settings file: loadStep finishes and commit writes", results.missing,
    "loadStep calls " .. calls .. ", commit " .. tostring(committed ~= nil) .. ", writes " .. writes)

  -- 2. A file refused on open: loadStep finishes, commit and save refuse, nothing is written.
  state = "denied"
  mod = freshModule(source)
  calls = runLoadStep(mod)
  -- Before any load(): loadStep alone has to keep the file, so a table that did not come from
  -- load() is refused too.
  committed = mod.commit(mod.withDefaults({general = {user_level = "intermediate"}}))
  results.deniedAfterLoadStep = calls == 1 and committed == nil and writes == 0
  check("a refused loadStep alone keeps the file: a table not from load() is not written",
    results.deniedAfterLoadStep, "loadStep calls " .. calls .. ", commit returned "
      .. tostring(committed) .. ", writes " .. writes)
  mod = freshModule(source)
  calls = runLoadStep(mod)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.denied = calls == 1 and committed == nil and writes == 0
  check("a settings file refused on open: loadStep finishes and commit refuses", results.denied,
    "loadStep calls " .. calls .. ", commit returned " .. tostring(committed) .. ", writes " .. writes)
  saved = mod.save(s)
  results.deniedSave = saved == false and writes == 0
  check("and save refuses to write it", results.deniedSave,
    "save returned " .. tostring(saved) .. ", writes " .. writes)

  -- 3. A file read in slices: "not yet" per slice, done at the end, no second full read.
  state = "ok"
  card = {general = {user_level = "beginner"}}
  failAt = nil
  mod = freshModule(source)
  local notYet
  calls, notYet = runLoadStep(mod)
  results.sliced = calls == sliceTotal + 1 and notYet == sliceTotal and readerCalls == sliceTotal
    and opened == 1
  check("a file read in slices: one slice per call, done after the last", results.sliced,
    "calls " .. calls .. ", reads " .. readerCalls .. ", opens " .. opened)
  local level = mod.load().general.user_level
  results.slicedLevel = level == "beginner" and fullReads == 0
  check("the settings come from the slices, without a full read", results.slicedLevel,
    "user_level " .. tostring(level) .. ", full reads " .. fullReads)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.slicedCommits = committed ~= nil and writes == 1
  check("and a commit writes", results.slicedCommits,
    "commit " .. tostring(committed ~= nil) .. ", writes " .. writes)

  -- 4. A read that breaks off in a later slice: loadStep finishes, commit refuses; once the
  -- file reads again through load(), the settings come from the file and a commit writes.
  state = "ok"
  card = {general = {user_level = "advanced"}}
  failAt = 2
  broken = true
  mod = freshModule(source)
  calls = runLoadStep(mod)
  committed = mod.commit(mod.withDefaults({general = {user_level = "intermediate"}}))
  results.breaksAfterLoadStep = calls <= sliceTotal and committed == nil and writes == 0
  check("a broken loadStep alone keeps the file: a table not from load() is not written",
    results.breaksAfterLoadStep, "loadStep calls " .. calls .. ", commit returned "
      .. tostring(committed) .. ", writes " .. writes)
  mod = freshModule(source)
  calls = runLoadStep(mod)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.breaks = calls <= sliceTotal and committed == nil and writes == 0
  check("a read that breaks off in a later slice: loadStep finishes and commit refuses",
    results.breaks, "loadStep calls " .. calls .. ", commit returned " .. tostring(committed)
      .. ", writes " .. writes)
  failAt = nil
  broken = false
  local again = mod.load()
  committed = mod.commit(again)
  results.recovered = again.general.user_level == "advanced" and committed ~= nil and writes == 1
  check("once the file reads again through load(), the file's level is read and commit writes",
    results.recovered, "user_level " .. tostring(again.general.user_level) .. ", writes " .. writes)

  return results
end

print("Settings store, loadStep on settings.ini (#2923)")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the refused-open guard out of loadStep, and the refused-write checks must go red")
  -- The working copy has CRLF line endings; the splices below are written with LF.
  local source = (readFile(MODULE_PATH):gsub("\r\n", "\n"))
  local noGuard, n = source:gsub("keepFile = not isMissing%(code, openError%)", "keepFile = false")
  check("self-test: the loadStep guard splice applies", n == 1, "applied " .. n)
  local before = failures
  local results = runChecks(noGuard)
  failures = before
  check("self-test: the refused-write checks go red without the loadStep guard",
    results.deniedAfterLoadStep == false)

  -- The read that breaks off mid-file must keep the file too (the reader is dropped there).
  local noReadGuard, m = source:gsub("      keepFile = true\n    end\n    return unreadable", "      keepFile = false\n    end\n    return unreadable")
  check("self-test: the read-error guard splice applies", m == 1, "applied " .. m)
  before = failures
  results = runChecks(noReadGuard)
  failures = before
  check("self-test: the broken-read checks go red without the read-error guard",
    results.breaksAfterLoadStep == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
