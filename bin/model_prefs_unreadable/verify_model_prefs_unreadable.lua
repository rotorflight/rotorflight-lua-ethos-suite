-- Behaviour check for #2923: a model preference file that is there but could not be read is not
-- written over with the defaults. A missing file still gets its defaults.
--
-- Run it (from the repository root):
--     lua5.4 bin/model_prefs_unreadable/verify_model_prefs_unreadable.lua
--     lua5.4 bin/model_prefs_unreadable/verify_model_prefs_unreadable.lua --self-test
--
-- Drives the real src/rfsuite/lib/model_preferences.lua. The file system is a stand-in for the
-- model's path: missing (ENOENT), there but refused (EACCES), or read with an error in the middle.
-- The INI reader and writer are recording stand-ins, so the check sees every write the module makes.
--
-- It pins:
--   1. a missing file is created with the defaults on load (the normal new-model case);
--   2. a file that cannot be opened is not written by load, and save() refuses it;
--   3. a file whose read breaks off is not written by load, and save() refuses it;
--   4. once the file reads again, load and save write as usual.
--
-- --self-test puts the write guards back (load and save) and requires the refused-write checks to
-- go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SRC = ROOT .. "/src/rfsuite"
local PAGE_PATH = SRC .. "/lib/model_preferences.lua"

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
-- The stand-ins.
-- ---------------------------------------------------------------------------
local MODEL_PREFIX = "SCRIPTS:/rfsuite.user/models/"
local state = "missing"        -- "missing" | "denied" | "denied_nocode" | "ok" | "readerror"
local storedData = {}          -- what the INI reader returns when the file reads
local writes = {}              -- every save_ini_file call: {path=, data=}

-- ini.lua loads its own requires through this, the same way the suite's modules do.
package.loaded["rfsuite.lib.require"] = function(name)
  return assert(loadfile(SRC .. "/" .. name))()
end
local realIni = assert(loadfile(SRC .. "/lib/ini.lua"))()
local ini = setmetatable({
  -- As the real reader: nil when the file cannot be opened, the rows read so far and the error
  -- when a read breaks off.
  load_ini_file = function(path)
    if state == "missing" or state == "denied" or state == "denied_nocode" then return nil end
    if state == "readerror" then
      return {general = {flightcount = 3}}, "I/O error"
    end
    return storedData
  end,
  -- Why the file could not be opened, as the real reader reports it.
  open_reader = function(path)
    if state == "missing" then
      return nil, path .. ": No such file or directory", 2
    elseif state == "denied" then
      return nil, path .. ": Permission denied", 13
    elseif state == "denied_nocode" then
      -- A platform that fails the open without a code: the message alone says what happened.
      return nil, path .. ": Permission denied", nil
    end
    return {data = {}}
  end,
  save_ini_file = function(path, data)
    writes[#writes + 1] = {path = path, data = data}
    return true
  end,
}, {__index = realIni})

local stubs = {
  ["lib/ini.lua"] = ini,
  ["lib/settings_store.lua"] = {load = function() return {} end, audioEvents = function() return {} end},
}
local cache = {}
package.loaded["rfsuite.lib.require"] = function(name)
  if stubs[name] then return stubs[name] end
  if cache[name] == nil then cache[name] = assert(loadfile(SRC .. "/" .. name))() end
  return cache[name]
end

local function freshModule(source)
  package.loaded["rfsuite.lib.model_preferences"] = nil
  writes = {}
  local mod
  if source then
    mod = assert(load(source, "@" .. PAGE_PATH))()
  else
    mod = dofile(PAGE_PATH)
  end
  return mod
end

local function writtenTo(path)
  local n = 0
  for _, w in ipairs(writes) do if w.path == path then n = n + 1 end end
  return n
end

-- Each scenario starts from a fresh module, so no flag carries over.
local function runChecks(source)
  local results = {}
  local mod

  -- 1. A missing file: the defaults are written.
  state = "missing"
  mod = freshModule(source)
  local prefs, path = mod.load("m1")
  results.missing = writtenTo(path) == 1
  check("a missing model file is created with the defaults", results.missing,
    "writes " .. writtenTo(path))

  -- 2. A file that cannot be opened: load writes nothing, save refuses.
  state = "denied"
  mod = freshModule(source)
  prefs, path = mod.load("m1")
  results.denied = writtenTo(path) == 0
  check("a model file that cannot be opened is not written by load", results.denied,
    "writes " .. writtenTo(path))
  local saved = mod.save(path, prefs)
  results.deniedSave = saved == false and writtenTo(path) == 0
  check("and save refuses to write it", results.deniedSave,
    "save returned " .. tostring(saved) .. ", writes " .. writtenTo(path))

  -- 2b. A refused open with no code: a message that says permission denied is not missing.
  state = "denied_nocode"
  mod = freshModule(source)
  prefs, path = mod.load("m1")
  results.deniedNoCode = writtenTo(path) == 0
  check("a refused open without a code is not taken as missing", results.deniedNoCode,
    "writes " .. writtenTo(path))
  saved = mod.save(path, prefs)
  check("and save refuses to write it", saved == false and writtenTo(path) == 0,
    "save returned " .. tostring(saved) .. ", writes " .. writtenTo(path))

  -- 3. A file whose read breaks off: load writes nothing, save refuses.
  state = "readerror"
  mod = freshModule(source)
  prefs, path = mod.load("m1")
  results.readError = writtenTo(path) == 0
  check("a model file whose read breaks off is not written by load", results.readError,
    "writes " .. writtenTo(path))
  saved = mod.save(path, prefs)
  results.readErrorSave = saved == false and writtenTo(path) == 0
  check("and save refuses to write it after a broken read", results.readErrorSave,
    "save returned " .. tostring(saved) .. ", writes " .. writtenTo(path))

  -- 4. Once the file reads again, the same module loads and saves as usual. It is not reset: the
  -- recovery is the module's own, as the session sees it.
  state = "ok"
  storedData = {general = {flightcount = 7}}
  prefs, path = mod.load("m1")
  local before = writtenTo(path)
  saved = mod.save(path, prefs)
  results.recovered = saved == true and writtenTo(path) == before + 1
  check("once the file reads again, save writes", results.recovered,
    "save returned " .. tostring(saved) .. ", writes " .. writtenTo(path))

  -- 5. A table from the refused read is not saved after another reader's read succeeds: the
  -- session keeps its table while the stats page reads the file again. A table derived from it
  -- by a setter is refused too; a table from the successful read still saves.
  state = "denied"
  mod = freshModule(source)
  local retained, retainedPath = mod.load("m1")
  state = "ok"
  local fresh = mod.load("m1")
  before = writtenTo(retainedPath)
  saved = mod.save(retainedPath, retained)
  results.retainedStaysRefused = saved == false and writtenTo(retainedPath) == before
  check("a table from the refused read is not saved after another read succeeds",
    results.retainedStaysRefused, "save returned " .. tostring(saved) .. ", writes "
      .. (writtenTo(retainedPath) - before))
  local derived = mod.setStats(retained, {flightcount = 1})
  saved = mod.save(retainedPath, derived)
  results.derivedStaysRefused = saved == false and writtenTo(retainedPath) == before
  check("nor a table a setter derived from it", results.derivedStaysRefused,
    "save returned " .. tostring(saved) .. ", writes " .. (writtenTo(retainedPath) - before))
  saved = mod.save(retainedPath, fresh)
  results.freshSaves = saved == true and writtenTo(retainedPath) == before + 1
  check("while a table from the successful read saves", results.freshSaves,
    "save returned " .. tostring(saved))

  return results
end

print("Model preferences, unreadable file (#2923)")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the write guards out, and the refused-write checks must go red")
  local source = readFile(PAGE_PATH)
  local noLoadGuard, n1 = source:gsub("if changed and not readFailed then", "if changed then")
  check("self-test: the load guard splice applies", n1 == 1, "applied " .. n1)
  local noSaveGuard, n2 = source:gsub("  if unreadable%[path%] or refusedSnapshots%[prefs%] then return false end", "")
  check("self-test: the save guard splice applies", n2 == 1, "applied " .. n2)
  local both1 = source:gsub("if changed and not readFailed then", "if changed then")
  local both, n3 = both1:gsub("  if unreadable%[path%] or refusedSnapshots%[prefs%] then return false end", "")
  check("self-test: both splices apply", n3 == 1, "applied " .. tostring(n3))
  local before = failures
  local results = runChecks(both)
  failures = before
  check("self-test: the refused-write checks go red without the guards",
    results.denied == false or results.deniedSave == false or results.readError == false
      or results.readErrorSave == false)
  local noMark, n4 = source:gsub(" or refusedSnapshots%[prefs%] then", " then")
  check("self-test: the table-mark splice applies", n4 == 1, "applied " .. tostring(n4))
  local beforeMark = failures
  local marked = runChecks(noMark)
  failures = beforeMark
  check("self-test: the race checks go red without the table mark",
    marked.retainedStaysRefused == false or marked.derivedStaysRefused == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
