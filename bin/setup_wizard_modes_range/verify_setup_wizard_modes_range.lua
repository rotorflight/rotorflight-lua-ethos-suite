-- Behaviour check for #2950: a mode learned from one end of a three-position switch must
-- not be on in the middle.
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_modes_range/verify_setup_wizard_modes_range.lua
--     lua5.4 bin/setup_wizard_modes_range/verify_setup_wizard_modes_range.lua --self-test
--
-- What it drives: rangeForSwitch() of the real src/rfsuite/app/pages/setup_wizard_modes.lua.
-- The function is local to the page, so a copy of the page is loaded with one line added
-- that exports it; the UI, bus and MSP modules are empty stubs, as nothing else runs.
--
-- It pins, for a full throw between 1000 and 2000 us in either direction:
--   1. the mode is off in the middle (1500 us), as the firmware's range test (from the lower
--      edge, without the upper one) would have it;
--   2. the mode is on at the end the switch landed on;
--   3. the range is in 25 us steps and keeps the end stop at the outer end;
--   4. a switch learned in the middle takes the middle (a control).
--
-- --self-test runs the same checks on a copy with the half-throw reach the Configurator uses
-- put back, and requires both middle checks (1, for a throw up and for a throw down) to go
-- red: the middle is then inside the range.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local PAGE = ROOT .. "/src/rfsuite/app/pages/setup_wizard_modes.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local failures, checks = 0, 0
-- The labels of the checks that failed, so that --self-test can read which gates went red.
local failedLabels = {}
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print("  ok    " .. label)
  else
    failures = failures + 1
    failedLabels[label] = true
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

-- ── stubs: the page's requires, none of which the range touches ───────

local stubs = {
  ["lib/bus.lua"] = {},
  ["app/setup_wizard_ui.lua"] = {notLoaded = function() return {} end},
  ["app/setup_wizard_art.lua"] = {},
  ["lib/msp_modes.lua"] = {},
  ["lib/msp_rx_map.lua"] = {},
  -- The real lib/i18n_format.lua: the page formats its two-placeholder texts with it (#3079).
  ["lib/i18n_format.lua"] = assert(loadfile(ROOT .. "/src/rfsuite/lib/i18n_format.lua"))(),
}
package.loaded["rfsuite.lib.require"] = function(path)
  local s = stubs[path]
  if s == nil then error("unexpected require: " .. tostring(path)) end
  return s
end

--- Load the page from `source` with rangeForSwitch exported as a global.
local function loadRangeFor(source)
  local mark = "\nlocal function new(wiz)"
  local at = source:find(mark, 1, true)
  assert(at, "cannot find new() in the page")
  local exported = source:sub(1, at) .. "RANGE_FOR_SWITCH = rangeForSwitch\n" .. source:sub(at + 1)
  RANGE_FOR_SWITCH = nil
  assert(load(exported, "@setup_wizard_modes.lua", "t"))()
  return assert(RANGE_FOR_SWITCH, "rangeForSwitch was not exported")
end

local MIDDLE = 1500

--- Whether `us` is inside a range, with the wizard's own inclusive test (isOn).
local function inside(r, us)
  return us >= r.start and us <= r["end"]
end

local function run(rangeFor, label)
  -- Learned from the low end, flicked to the high end: the ON range is the high side.
  local up = rangeFor(1000, 2000)
  check(label .. ": the mode is off in the middle after a full throw up",
    not inside(up, MIDDLE),
    string.format("range %d..%d holds the middle", up.start, up["end"]))
  check(label .. ": the mode is on at the end the switch landed on (2000 us)",
    inside(up, 2000),
    string.format("range %d..%d", up.start, up["end"]))

  -- Learned from the high end, flicked to the low end.
  local down = rangeFor(2000, 1000)
  check(label .. ": the mode is off in the middle after a full throw down",
    not inside(down, MIDDLE),
    string.format("range %d..%d holds the middle", down.start, down["end"]))
  check(label .. ": the mode is on at the end the switch landed on (1000 us)",
    inside(down, 1000),
    string.format("range %d..%d", down.start, down["end"]))

  -- 25 us steps, and the outer end stop kept.
  local steps = true
  for _, r in ipairs({up, down}) do
    if r.start % 25 ~= 0 or r["end"] % 25 ~= 0 then steps = false end
  end
  check(label .. ": the ranges are in 25 us steps", steps)
  check(label .. ": the end stop at the high end is kept (2100 us)", up["end"] == 2100,
    tostring(up["end"]))

  -- A switch learned in the middle takes the middle: a control that the range is not empty.
  local mid = rangeFor(1000, 1500)
  check(label .. ": a switch learned in the middle is on there", inside(mid, MIDDLE),
    string.format("range %d..%d", mid.start, mid["end"]))
end

-- ── run ───────────────────────────────────────────────────────────────────

local pageSource = readFile(PAGE)
run(loadRangeFor(pageSource), "the page")

if SELF_TEST then
  -- The half-throw reach the Configurator uses, put back in a copy of the page. The same
  -- run() as for the real page goes over it, and its two middle checks must fail there.
  local spliced = pageSource:gsub("local reach = math%.abs%(to %- from%) / 4",
    "local reach = math.abs(to - from) / 2", 1)
  assert(spliced ~= pageSource, "self-test: the reach line was not found")
  local HALF = "the half-throw copy"
  local before = failures
  print("  (the FAIL lines below are the half-throw copy, expected to fail)")
  run(loadRangeFor(spliced), HALF)
  local expectedRed = {
    HALF .. ": the mode is off in the middle after a full throw up",
    HALF .. ": the mode is off in the middle after a full throw down",
  }
  local red = 0
  for _, label in ipairs(expectedRed) do
    if failedLabels[label] then red = red + 1 end
  end
  -- The reds above are the expected result, not failures of this run.
  failures = before
  check("the middle gate goes red with the half-throw reach, both directions", red == 2,
    "red middle checks: " .. red .. " of 2")
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
