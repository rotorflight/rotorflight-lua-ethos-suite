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
local state = "missing"        -- "missing" | "denied" | "ok" | "readerror"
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
    if state == "missing" or state == "denied" then return nil end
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

  -- 4. Once the file reads again, load and save write as usual.
  state = "ok"
  storedData = {general = {flightcount = 7}}
  mod = freshModule(source)
  prefs, path = mod.load("m1")
  local before = writtenTo(path)
  saved = mod.save(path, prefs)
  results.recovered = saved == true and writtenTo(path) == before + 1
  check("once the file reads again, save writes", results.recovered,
    "save returned " .. tostring(saved) .. ", writes " .. writtenTo(path))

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
  local noSaveGuard, n2 = source:gsub("  if unreadable%[path%] then return false end", "")
  check("self-test: the save guard splice applies", n2 == 1, "applied " .. n2)
  local both1 = source:gsub("if changed and not readFailed then", "if changed then")
  local both, n3 = both1:gsub("  if unreadable%[path%] then return false end", "")
  check("self-test: both splices apply", n3 == 1, "applied " .. tostring(n3))
  local before = failures
  local results = runChecks(both)
  failures = before
  check("self-test: the refused-write checks go red without the guards",
    results.denied == false or results.deniedSave == false or results.readError == false
      or results.readErrorSave == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
