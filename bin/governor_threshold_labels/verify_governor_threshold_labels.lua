-- Behaviour check for issue #2842: a dashboard governor box colours its text by comparing the
-- displayed state with the theme's thresholds, string for string. The displayed state comes from
-- GOVERNOR_LABELS in widgets/dashboard/context.lua and is the same in every language ("THR OFF",
-- "IDLE", ...). The shipped thresholds were @i18n(widgets.governor.*)@ markers, which the build
-- replaces with the locale's words ("THR-OFF", "LEERLAUF", "RALENTI"), so THR OFF never matched
-- and outside English few or no states got their colour.
--
-- Run it from the repository root:
--     lua5.4 bin/governor_threshold_labels/verify_governor_threshold_labels.lua
--     lua5.4 bin/governor_threshold_labels/verify_governor_threshold_labels.lua --self-test
--
-- What it checks:
--   * Every threshold list in src/rfsuite/widgets/dashboard/themes that holds a governor state
--     (any GOVERNOR_LABELS value but DISARMED, or a widgets.governor marker for one) is a governor
--     list. Each of its values must be a text getGovernorState() can display: a GOVERNOR_LABELS
--     value, ARMED, PASSTHRU or UNKNOWN. A marker is refused: it is translated, the state is not.
--   * The armflags boxes are left alone: armflags.lua displays the translated
--     @i18n(widgets.governor.ARMED/DISARMED)@, so their markers are right.
--   * The real resolveThresholdColor() gives each displayed state its colour from a fixed list.
--
-- Can-fail: against master every governor list fails; --self-test feeds one marker list and one
-- misspelt label and checks that both are refused.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"
local CONTEXT_PATH = SUITE .. "/widgets/dashboard/context.lua"
local THEMES = SUITE .. "/widgets/dashboard/themes"

local THEME_FILES = {
  "aerc/preflight.lua", "aerc-n/preflight.lua", "claude/preflight.lua", "claude/inflight.lua",
  "gismo/preflight.lua", "kse4/common.lua", "kse5/common.lua", "rfstatus/preflight.lua",
  "rfstatus/inflight.lua", "rt-rc/preflight.lua", "rt-rc/inflight.lua", "rt-rc-n/preflight.lua",
  "rt-rc-n/inflight.lua", "kevd/preflight.lua", "kevd/inflight.lua", "kevd/postflight.lua",
  "danielrc/common.lua", "bastion/inflight.lua", "bastion/preflight.lua",
}

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. detail .. ")") or ""))
end

local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return (data:gsub("\r\n", "\n"))
end

-- The labels getGovernorState() can return, read from context.lua itself.
local contextSource = readFile(CONTEXT_PATH)
local labelsBlock = contextSource:match("local GOVERNOR_LABELS%s*=%s*(%b{})")
local DISPLAYED = {ARMED = true, PASSTHRU = true, UNKNOWN = true}
local GOVERNOR_ONLY = {}
local labelCount = 0
for label in (labelsBlock or ""):gmatch('=%s*"([^"]*)"') do
  DISPLAYED[label] = true
  labelCount = labelCount + 1
  if label ~= "DISARMED" then GOVERNOR_ONLY[label] = true end
end
check("GOVERNOR_LABELS is read from context.lua", labelCount >= 10, "labels " .. labelCount)

local MARKER_KEYS = {OFF = true, IDLE = true, SPOOLUP = true, RECOVERY = true, ACTIVE = true, THROFF = true}

-- Returns the governor threshold lists in `source` as {values}, and the lists that are refused.
local function governorLists(source)
  local lists = {}
  for _, name in ipairs({"thresholds", "rs_govthresholds", "GOVERNOR_THRESHOLDS"}) do
    for block in source:gmatch(name .. "%s*=%s*(%b{})") do
      local values, isGovernor = {}, false
      for value in block:gmatch('value%s*=%s*"([^"]*)"') do
        values[#values + 1] = value
        if GOVERNOR_ONLY[value] then isGovernor = true end
        local key = value:match("^@i18n%(widgets%.governor%.(%w+)%)@$")
        if key and MARKER_KEYS[key] then isGovernor = true end
      end
      if isGovernor then lists[#lists + 1] = values end
    end
  end
  return lists
end

local function refused(values)
  local bad = {}
  for _, value in ipairs(values) do
    if not DISPLAYED[value] then bad[#bad + 1] = value end
  end
  return bad
end

print("Governor threshold lists use the labels the governor box displays (#2842)")
local total = 0
for _, file in ipairs(THEME_FILES) do
  local lists = governorLists(readFile(THEMES .. "/" .. file))
  for i, values in ipairs(lists) do
    total = total + 1
    local bad = refused(values)
    check(string.format("%s, list %d: every value is a displayed state", file, i), #bad == 0,
      "not displayed: " .. table.concat(bad, ", "))
  end
end
check("the governor lists were found (at least 16)", total >= 16, "found " .. total)

do
  local source = readFile(THEMES .. "/danielrc/common.lua")
  check("danielrc's armflags boxes keep their translated ARMED/DISARMED markers",
    source:find("@i18n(widgets.governor.ARMED)@", 1, true) ~= nil and #governorLists(source) == 0)
end

-- The real resolveThresholdColor() with a governor list as the themes now write it.
do
  local utilsSource = contextSource:match("(function utils%.resolveThresholdColor.-\nend)\n")
  check("resolveThresholdColor() is found in context.lua", utilsSource ~= nil)
  if utilsSource then
    local env = {ipairs = ipairs, type = type, utils = {
      getParam = function(box, key) return box[key] end,
      resolveThemeColor = function(_, color) return color end,
    }}
    local chunk = assert(load(utilsSource, "@" .. CONTEXT_PATH, "t", env))
    chunk()
    local box = {textcolor = "default", thresholds = {
      {value = "DISARMED", textcolor = "red"}, {value = "OFF", textcolor = "red"},
      {value = "IDLE", textcolor = "blue"}, {value = "SPOOLUP", textcolor = "blue"},
      {value = "RECOVERY", textcolor = "orange"}, {value = "ACTIVE", textcolor = "green"},
      {value = "THR OFF", textcolor = "red"},
    }}
    for _, row in ipairs(box.thresholds) do
      local got = env.utils.resolveThresholdColor(row.value, box, "textcolor", "textcolor")
      check(string.format("%-9s gets its colour (%s)", row.value, row.textcolor), got == row.textcolor, "got " .. tostring(got))
    end
    check("a state with no threshold keeps the default colour",
      env.utils.resolveThresholdColor("BAILOUT", box, "textcolor", "textcolor") == "default")
  end
end

local selfTest = false
for _, a in ipairs(arg or {}) do
  if a == "--self-test" then selfTest = true end
end
if selfTest then
  print()
  print("--self-test: a marker list and a misspelt label must be refused")
  local markerLists = governorLists('thresholds = {{value = "@i18n(widgets.governor.DISARMED)@"}, {value = "@i18n(widgets.governor.THROFF)@"}}')
  check("self-test: a list of markers is a governor list", #markerLists == 1)
  check("self-test: and its markers are refused", markerLists[1] and #refused(markerLists[1]) == 2)
  local typo = governorLists('thresholds = {{value = "IDLE"}, {value = "THR-OFF"}}')
  check("self-test: \"THR-OFF\" is refused", typo[1] and #refused(typo[1]) == 1)
end

print()
print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
