-- lib/live_sensors.lua builds only the active protocol's sensor candidates.
--
-- Run it:
--     lua5.4 bin/live_sensor_candidates/verify_live_sensor_candidates.lua
--
-- The candidate lists for S.Port and CRSF were one table literal, built when
-- the module loaded and kept for the session, though a model uses only one
-- protocol. Each protocol's list is now its own file under
-- lib/live_sensor_candidates/, loaded on its first lookup. This pins
-- that a lookup still finds the same sensors, that a lookup on one protocol
-- leaves the other's list unbuilt, that an unknown protocol answers nil, and
-- that the list not built is a saving worth keeping.

local NS = "rfsuite"

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../../src/" .. NS .. "/"
local PATH = ROOT .. "lib/live_sensors.lua"

-- The radio resolves a script's paths from the suite's folder.
local realLoadfile = loadfile
loadfile = function(path, ...)
  if type(path) == "string" and path:sub(1, 4) == "lib/" then path = ROOT .. path end
  return realLoadfile(path, ...)
end

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

CATEGORY_TELEMETRY_SENSOR = 1

-- getSource answers only the candidates in `present`, and records each ask.
local asked = {}
local present = {}
local function key(c)
  if type(c) == "string" then return c end
  return string.format("%s/%04X/%s", tostring(c.category), c.appId or 0, tostring(c.subId))
end
system = {
  getVersion = function() return {simulation = false} end,
  getSource = function(c)
    asked[#asked + 1] = key(c)
    return present[key(c)] and {name = key(c)} or nil
  end,
}

local function upvalue(fn, name)
  for i = 1, 255 do
    local n, v = debug.getupvalue(fn, i)
    if not n then return nil end
    if n == name then return v end
  end
end

local function kb()
  collectgarbage(); collectgarbage()
  return collectgarbage("count")
end

-- The module caches itself in package.loaded; each load here is a fresh one.
local function load()
  package.loaded[NS .. ".lib.live_sensors"] = nil
  local chunk = assert(realLoadfile(PATH))
  return chunk()
end

local mod = load()
local built = upvalue(mod.source, "LIVE_SENSOR_CANDIDATES")
check("the module keeps a table of built candidate lists", type(built) == "table")
check("no list is built when the module loads", built and next(built) == nil)

-- S.Port rssi: the first candidate is appId 0xF010 subId 0.
present["nil/F010/0"] = true
local src = mod.source("sport", "rssi")
check("an S.Port lookup finds its sensor", src and src.name == "nil/F010/0", src and src.name)
check("an S.Port lookup builds the S.Port list", built and type(built.sport) == "table")
check("an S.Port lookup leaves the CRSF list unbuilt", built and built.crsf == nil)

-- S.Port voltage tries its four candidates in order and takes the third.
asked = {}
present["1/0218/nil"] = true
src = mod.source("sport", "voltage")
check("an S.Port lookup tries its candidates in order",
  #asked == 3 and asked[1] == "1/0210/nil" and asked[2] == "1/0211/nil" and asked[3] == "1/0218/nil",
  table.concat(asked, ","))
check("an S.Port lookup takes the first candidate present", src and src.name == "1/0218/nil")

-- headspeed is rpm under another name.
present["1/0500/nil"] = true
src = mod.source("sport", "headspeed")
check("headspeed still resolves to the rpm sensor", src and src.name == "1/0500/nil")

-- CRSF builds its own list on its first lookup.
present["1/10B2/nil"] = true
src = mod.source("crsf", "altitude")
check("a CRSF lookup finds its sensor", src and src.name == "1/10B2/nil")
check("a CRSF lookup builds the CRSF list", built and type(built.crsf) == "table")

-- An unknown protocol or name answers nil.
check("an unknown protocol answers nil", mod.source("fport", "rssi") == nil)
check("an unknown protocol is remembered as having no list", built and built.fport == false)
check("an unknown name answers nil", mod.source("sport", "nosuchsensor") == nil)

-- The saving: the heap with one protocol's list against both.
present = {}
mod, built, src = nil, nil, nil
package.loaded[NS .. ".lib.live_sensors"] = nil
local base = kb()
mod = load()
mod.source("sport", "rssi")
local one = kb() - base
mod.source("crsf", "rssi")
local both = kb() - base
print(string.format("  one protocol: %.1f KB, both: %.1f KB", one, both))
check("leaving the other protocol's list unbuilt saves at least 2 KB", both - one >= 2,
  string.format("%.1f KB", both - one))

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
