-- Behaviour check for #2956: the Setup Wizard's total pitch limit is never stored below the
-- collective limit plus 6 degrees, and 0 stays off.
--
-- Run it (from the repository root):
--     lua5.4 bin/wizard_pitch_total_floor/verify_wizard_pitch_total_floor.lua
--     lua5.4 bin/wizard_pitch_total_floor/verify_wizard_pitch_total_floor.lua --self-test
--
-- What it drives: setLimit() of the real src/rfsuite/app/pages/setup_wizard_pitch.lua, the local
-- function that writes a limit. A copy of the page is loaded with one line added before build()
-- that exports it, and the wizard is a recording stub. The firmware raises a total limit below
-- the collective limit plus 6 degrees when the settings are stored (validateAndFixMixerConfig,
-- flight/mixer.c), so what the page writes must already be that value.
--
-- It pins, with the collective limit at 12 degrees:
--   1. a total typed as 15.0 is stored as 18.0 (the collective plus 6), so the screen shows
--      the value the FC keeps;
--   2. a total at or above the floor is stored as typed (20.0);
--   3. 0 is stored as 0 (off);
--   4. a total typed as 5.0 is stored at the floor, not as 5.0.
--
-- --self-test takes the floor out of the copy and requires check 1 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local PAGE = ROOT .. "/src/rfsuite/app/pages/setup_wizard_pitch.lua"
local HELI = ROOT .. "/src/rfsuite/lib/setup_wizard_heli.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local failures, checks = 0, 0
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

-- ── stubs ─────────────────────────────────────────────────────────────

-- Anything the page requires that the limit does not touch: a table that accepts any call.
local function anything()
  return setmetatable({}, {
    __index = function() return function() return anything() end end,
    __call = function() return anything() end,
  })
end
local realHeli = assert(loadfile(HELI))()
local stubs = {
  ["lib/setup_wizard_heli.lua"] = realHeli,
  -- Constants the page reads at load time.
  ["lib/setup_wizard_adjust.lua"] = {ADJ = {RATE_PROFILE = 1}},
  ["lib/msp_adjustments.lua"] = {RANGE_COUNT = 8},
}
package.loaded["rfsuite.lib.require"] = function(path)
  return stubs[path] or anything()
end

-- The wizard: the collective limit, and the mixer the total limit is written into.
local function newWizard(collectiveDegrees, collectiveMinDegrees)
  local written = {}
  local wiz = {
    inputs = {collective = {max = realHeli.limitRaw(collectiveDegrees),
      min = collectiveMinDegrees and -realHeli.limitRaw(collectiveMinDegrees) or nil}},
    mixConfig = function() return {swash_pitch_limit = 0} end,
    editMix = function(fn)
      local m = {}
      fn(m)
      written.total = m.swash_pitch_limit
    end,
    editInput = function(axis, fn)
      local input = {}
      fn(input)
      written[axis] = input.max
    end,
  }
  return wiz, written
end

--- Load a copy of the page with setLimit exported as SET_LIMIT, and return it.
local function loadSetLimit(source, collectiveMinDegrees)
  local mark = "\n  function self.build()"
  local at = source:find(mark, 1, true)
  assert(at, "cannot find self.build() in the page")
  local copy = source:sub(1, at) .. "\n  SET_LIMIT = setLimit" .. source:sub(at + 1)
  SET_LIMIT = nil
  local module = assert(load(copy, "@setup_wizard_pitch.lua", "t"))()
  local wiz, written = newWizard(12, collectiveMinDegrees)
  module.new(wiz)
  return SET_LIMIT, written
end

-- The stored total in the raw units the mixer holds, back in degrees.
local function totalDegrees(written)
  return realHeli.limitDegrees(written.total)
end

-- ── run ───────────────────────────────────────────────────────────────

local pageSource = readFile(PAGE)
local setLimit, written = loadSetLimit(pageSource)

setLimit("lim_total", 150)  -- 15.0 degrees typed
check("a total of 15.0 with a 12.0 collective is stored as 18.0 (the collective plus 6)",
  math.abs(totalDegrees(written) - 18.0) < 0.05,
  "stored " .. tostring(totalDegrees(written)))

setLimit("lim_total", 200)  -- 20.0 degrees typed
check("a total of 20.0 is stored as typed", math.abs(totalDegrees(written) - 20.0) < 0.05,
  "stored " .. tostring(totalDegrees(written)))

setLimit("lim_total", 0)
check("0 stays off", written.total == 0, "stored " .. tostring(written.total))

setLimit("lim_total", 50)  -- 5.0 degrees typed
check("a total of 5.0 is stored at the floor, not as typed",
  math.abs(totalDegrees(written) - 18.0) < 0.05,
  "stored " .. tostring(totalDegrees(written)))

-- The floor follows the larger of the collective's maximum (12.0) and minimum (-15.0): 15.0 + 6.
local setLimitMin, writtenMin = loadSetLimit(pageSource, 15)
setLimitMin("lim_total", 150)
check("the floor follows the collective minimum when it is larger (15.0 under -15.0 gives 21.0)",
  math.abs(totalDegrees(writtenMin) - 21.0) < 0.05,
  "stored " .. tostring(totalDegrees(writtenMin)))

if SELF_TEST then
  -- The floor taken out of the copy.
  local spliced = pageSource:gsub("tenths = math%.max%(tenths, totalFloorTenths%(%)%)", "tenths = tenths", 1)
  assert(spliced ~= pageSource, "self-test: the floor line was not found")
  local setLimitNoFloor, writtenNoFloor = loadSetLimit(spliced)
  setLimitNoFloor("lim_total", 150)
  local reds = math.abs(totalDegrees(writtenNoFloor) - 18.0) >= 0.05
  check("the floor gate goes red without the floor", reds,
    "the spliced copy stored " .. tostring(totalDegrees(writtenNoFloor)))
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
