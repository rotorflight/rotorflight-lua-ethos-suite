-- Behaviour check for #2923 (the settings.ini half): a settings file that is there but could not
-- be read is not written over with the defaults. A missing file still gets the defaults.
--
-- Run it (from the repository root):
--     lua5.4 bin/settings_unreadable/verify_settings_unreadable.lua
--     lua5.4 bin/settings_unreadable/verify_settings_unreadable.lua --self-test
--
-- Drives the real src/rfsuite/lib/settings_store.lua. The INI reader and writer are recording
-- stand-ins, so the check sees every write the module makes. The file is missing, refused on open,
-- or read with an error in the middle.
--
-- It pins:
--   1. a missing file: a commit writes the settings;
--   2. a file that cannot be opened: load gives the defaults, commit returns nil and save returns
--      false, and nothing is written;
--   3. a file whose read breaks off: the same as 2;
--   4. once the file reads again, commit writes.
--
-- --self-test takes the write guard out and requires the refused-write checks to go red.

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
local state = "missing"        -- "missing" | "denied" | "denied_nocode" | "ok" | "readerror"
local card = {}                -- the settings table the reader returns when the file reads
local writes = 0

-- ini.lua loads its own requires through this, the same way the suite's modules do.
package.loaded["rfsuite.lib.require"] = function(name)
  return assert(loadfile(SRC .. "/" .. name))()
end
local realIni = assert(loadfile(SRC .. "/lib/ini.lua"))()
local ini = setmetatable({
  load_ini_file = function()
    if state == "missing" or state == "denied" or state == "denied_nocode" then return nil end
    if state == "readerror" then
      return {general = {flightcount = 3}}, "I/O error"
    end
    return card
  end,
  -- Why the file could not be opened, as the real reader reports it.
  open_reader = function()
    if state == "missing" then
      return nil, "SCRIPTS:/rfsuite.user/settings.ini: No such file or directory", 2
    elseif state == "denied" then
      return nil, "SCRIPTS:/rfsuite.user/settings.ini: Permission denied", 13
    elseif state == "denied_nocode" then
      -- A platform that fails the open without a code: the message alone says what happened.
      return nil, "SCRIPTS:/rfsuite.user/settings.ini: Permission denied", nil
    end
    return {data = {}}
  end,
  save_ini_file = function()
    writes = writes + 1
    return true
  end,
  close_reader = function() end,
}, {__index = realIni})

package.loaded["rfsuite.lib.require"] = function(name)
  return assert(loadfile(SRC .. "/" .. name))()
end

local function freshModule(source)
  package.loaded["rfsuite.lib.settings_store"] = nil
  writes = 0
  local mod
  if source then
    mod = assert(load(source, "@" .. MODULE_PATH))()
  else
    mod = dofile(MODULE_PATH)
  end
  return mod
end

-- Stand-ins for the modules the settings store loads, where the real one needs the radio.
local stubs = {
  ["lib/ini.lua"] = ini,
}
local realRequire = package.loaded["rfsuite.lib.require"]
package.loaded["rfsuite.lib.require"] = function(name)
  if stubs[name] then return stubs[name] end
  return realRequire(name)
end

local function changedSettings(mod)
  local s = mod.load()
  s.general.user_level = "expert"
  return s
end

local function runChecks(source)
  local results = {}
  local mod, s, saved

  -- 1. A missing file: the settings are written.
  state = "missing"
  mod = freshModule(source)
  s = changedSettings(mod)
  local committed = mod.commit(s)
  results.missing = committed ~= nil and writes == 1
  check("a missing settings file is written by commit", results.missing,
    "commit " .. tostring(committed ~= nil) .. ", writes " .. writes)

  -- 2. A file that cannot be opened: commit and save refuse, nothing is written.
  state = "denied"
  mod = freshModule(source)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.denied = committed == nil and writes == 0
  check("a settings file that cannot be opened is not written by commit", results.denied,
    "commit returned " .. tostring(committed) .. ", writes " .. writes)
  saved = mod.save(s)
  results.deniedSave = saved == false and writes == 0
  check("and save refuses to write it", results.deniedSave,
    "save returned " .. tostring(saved) .. ", writes " .. writes)

  -- 2b. A refused open with no code: a message that says permission denied is not missing.
  state = "denied_nocode"
  mod = freshModule(source)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.deniedNoCode = committed == nil and writes == 0
  check("a settings file refused without a code is not taken as missing", results.deniedNoCode,
    "commit returned " .. tostring(committed) .. ", writes " .. writes)

  -- 3. A file whose read breaks off: commit and save refuse, nothing is written.
  state = "readerror"
  mod = freshModule(source)
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.readError = committed == nil and writes == 0
  check("a settings file whose read breaks off is not written by commit", results.readError,
    "commit returned " .. tostring(committed) .. ", writes " .. writes)
  saved = mod.save(s)
  results.readErrorSave = saved == false and writes == 0
  check("and save refuses to write it after a broken read", results.readErrorSave,
    "save returned " .. tostring(saved) .. ", writes " .. writes)

  -- 4. Once the file reads again, the same module commits as usual. It is not reset: the
  -- recovery is the module's own, as the settings pages see it.
  state = "ok"
  card = {general = {user_level = "beginner"}}
  s = changedSettings(mod)
  committed = mod.commit(s)
  results.recovered = committed ~= nil and writes == 1
  check("once the file reads again, commit writes", results.recovered,
    "commit " .. tostring(committed ~= nil) .. ", writes " .. writes)

  -- 5. A settings table from the refused read is not committed after another read succeeds: a
  -- page keeps the defaults it was given and the background task reads the file again. A fresh
  -- table from the successful read still commits.
  state = "denied"
  mod = freshModule(source)
  local retained = mod.load()
  state = "ok"
  card = {general = {user_level = "expert"}}
  local fresh = mod.load()
  local before = writes
  committed = mod.commit(retained)
  results.retainedStaysRefused = committed == nil and writes == before
  check("a table from the refused read is not committed after another read succeeds",
    results.retainedStaysRefused, "commit returned " .. tostring(committed) .. ", writes "
      .. (writes - before))
  saved = mod.save(retained)
  check("and save refuses it too", saved == false and writes == before,
    "save returned " .. tostring(saved) .. ", writes " .. (writes - before))
  committed = mod.commit(fresh)
  results.freshCommits = committed ~= nil and writes == before + 1
  check("while a table from the successful read commits", results.freshCommits,
    "commit " .. tostring(committed ~= nil) .. ", writes " .. (writes - before))

  return results
end

print("Settings store, unreadable settings.ini (#2923)")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the write guard out, and the refused-write checks must go red")
  local source = readFile(MODULE_PATH)
  local noGuard, n = source:gsub("  if keepFile then return false end", "")
  check("self-test: the guard splice applies", n == 1, "applied " .. n)
  -- The table mark refuses a commit of the defaults too, so the guard out means the mark out.
  local noGuardNoMark, n3 = noGuard:gsub("  if refusedSnapshots%[settings%] then return nil end", "")
  check("self-test: the table-mark splice applies", n3 == 1, "applied " .. tostring(n3))
  local before = failures
  local results = runChecks(noGuardNoMark)
  failures = before
  check("self-test: the refused-write checks go red without the guard",
    results.denied == false or results.deniedSave == false or results.readError == false
      or results.readErrorSave == false)
  local noMark = source:gsub("  if refusedSnapshots%[settings%] then return nil end", "")
  local beforeMark = failures
  local marked = runChecks(noMark)
  failures = beforeMark
  check("self-test: the race check goes red without the table mark alone",
    marked.retainedStaysRefused == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
