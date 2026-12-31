-- The field cache (app/field_layout.lua) is released on tool close only from Ethos
-- 26.2.2 on (issue #3006). Ethos 26.2.0 and 26.2.1 keep form callbacks after a
-- dialog closes, and those callbacks can reference the cached fields.
--
-- Run it:
--     lua5.4 bin/field_cache_gate/verify_field_cache_gate.lua
--     lua5.4 bin/field_cache_gate/verify_field_cache_gate.lua --self-test
--
-- The claim: lib/ethos_version.lua's fieldCacheReleasable() is true from 26.2.2 on
-- and false for anything older, and for a radio whose version cannot be read.
-- Only system.getVersion is stubbed.
--
-- --self-test loads a copy of the module that moves the threshold to 26.2.1 and
-- requires the 26.2.1 check to go red on it.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SELF_TEST = arg and arg[1] == "--self-test"

local function readModule(threshold)
  local f = assert(io.open(ROOT .. "/src/rfsuite/lib/ethos_version.lua", "rb"))
  local src = f:read("a")
  f:close()
  if threshold then
    local n
    src, n = src:gsub("ethos_version%.atLeast%(%{26, 2, 2%}%)", "ethos_version.atLeast({26, 2, " .. threshold .. "})")
    assert(n == 1, "threshold line not found")
  end
  return assert(load(src, "=ethos_version"))()
end

local failures = 0
local function check(name, ok)
  io.stdout:write(string.format("%s  %s\n", ok and "ok  " or "FAIL", name))
  if not ok then failures = failures + 1 end
end

local function versionStub(v)
  system = system or {}
  system.getVersion = function() return v end
end

local CASES = {
  {name = "26.1.2 keeps the cache", version = {major = 26, minor = 1, revision = 2}, want = false},
  {name = "26.2.0 keeps the cache", version = {major = 26, minor = 2, revision = 0}, want = false},
  {name = "26.2.1 keeps the cache", version = {major = 26, minor = 2, revision = 1}, want = false},
  {name = "26.2.2 releases the cache", version = {major = 26, minor = 2, revision = 2}, want = true},
  {name = "26.2.3 releases the cache", version = {major = 26, minor = 2, revision = 3}, want = true},
  {name = "26.3.0 releases the cache", version = {major = 26, minor = 3, revision = 0}, want = true},
  {name = "27.0.0 releases the cache", version = {major = 27, minor = 0, revision = 0}, want = true},
  {name = "an unreadable version keeps the cache", version = {}, want = false},
}

local ethosVersion = readModule(SELF_TEST and "1" or nil)
for _, c in ipairs(CASES) do
  versionStub(c.version)
  local got = ethosVersion.fieldCacheReleasable() == true
  if SELF_TEST then
    -- The self-test copy moves the threshold to 26.2.1: only the 26.2.1 case must go red.
    if c.name == "26.2.1 keeps the cache" then check(c.name .. " (self-test: must be red)", got == c.want) end
  else
    check(c.name, got == c.want)
  end
end

if SELF_TEST then
  local caught = failures > 0
  io.stdout:write(caught and "self-test: the moved threshold was caught (the FAIL line above is meant to be there)\n"
    or "self-test: the moved threshold was NOT caught\n")
  os.exit(caught and 0 or 1)
end

os.exit(failures == 0 and 0 or 1)
