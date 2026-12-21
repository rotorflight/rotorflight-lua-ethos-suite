-- Gate: settingsStore.dashboardTheme() reads one dashboard theme section without normalizing
-- the whole settings table (issue #2893). The widget calls it on every settings change.
--
-- Run it from the repository root:
--     lua5.4 bin/perf/verify_dashboard_theme_read.lua
--
-- Two things are checked. First, the result is the same as the old implementation's for every
-- shipped theme and for the edge cases (a missing section, a section that is not a table, an
-- empty or whitespace theme name, a settings table that is nil). The old implementation is kept
-- here as the reference: withDefaults() and then a copy of the section. Second, the cost of one
-- call on a Toolbar-sized settings table stays within BUDGET and below the old cost.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/instruction_harness.lua")

local LIMIT = H.LIMIT
local print = H.print -- the harness replaces the global print
-- What one dashboardTheme() call may take. The old call took about 4557 on the full settings
-- table (measured below, with the old implementation as the reference).
local BUDGET = 500

-- The themes shipped with the suite (lib/dashboard_themes.lua, SHIPPED).
local SHIPPED_THEMES = {
  "bastion", "aerc-n", "aerc", "claude", "danielrc", "default", "gismo", "helihud",
  "kevd", "kse4", "kse5", "rfstatus", "rt-rc-n", "rt-rc", "srb-rc", "timer",
}

local failures, checks = 0, 0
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

-- A fresh INI module, as in verify_settings_save_budget.lua. This harness writes no file.
package.loaded["rfsuite.lib.ini"] = nil
local requireModule = assert(loadfile("lib/require.lua"))()
local settingsStore = requireModule("lib/settings_store.lua")
local tableClone = requireModule("lib/table_clone.lua")

-- The old implementation, kept as the reference.
local function reference(settings, theme)
  return tableClone.shallow(settingsStore.withDefaults(settings)["dashboard." .. tostring(theme or "")])
end

local function sameValue(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for key, value in pairs(a) do
    if not sameValue(value, b[key]) then return false end
  end
  for key in pairs(b) do
    if a[key] == nil then return false end
  end
  return true
end

-- A settings table as the file holds it: every schema key and a saved section per theme.
local function fullSettings()
  local settings = {}
  for section, values in pairs(settingsStore.withDefaults({})) do
    if type(values) == "table" then
      settings[section] = {}
      for key, value in pairs(values) do settings[section][key] = value end
    else
      settings[section] = values
    end
  end
  for index, theme in ipairs(SHIPPED_THEMES) do
    local section = {}
    -- Values of every type, and a key the suite no longer has: the section is kept whole.
    section.flag = index % 2 == 0
    section.count = index
    section.name = "theme " .. theme
    section.stale_key = "kept"
    settings["dashboard." .. theme] = section
  end
  settings["dashboard.user/good"] = {accent = 3, flag = false}
  settings["dashboard.bastion"].extra = 7
  settings.dashboard.toolbar_slot_1 = "erase"
  return settings
end

print("theme section reads")
local settings = fullSettings()
for _, theme in ipairs(SHIPPED_THEMES) do
  local got = settingsStore.dashboardTheme(settings, theme)
  local want = reference(settings, theme)
  check(string.format("%s matches withDefaults()", theme), sameValue(got, want), "theme section differs")
end

local cases = {
  {"a user theme", settings, "user/good"},
  {"a theme with no saved section", settings, "gismo_missing"},
  {"a theme that is not a table", {["dashboard.kevd"] = "text"}, "kevd"},
  {"a theme that is false", {["dashboard.kevd"] = false}, "kevd"},
  {"an empty theme name", {["dashboard."] = {a = 1}}, ""},
  {"a nil theme", {["dashboard."] = {a = 1}}, nil},
  {"a theme name with a space", {["dashboard.a b"] = {a = 1}}, "a b"},
  {"a settings table that is nil", nil, "bastion"},
  {"a settings table that is empty", {}, "bastion"},
  {"a settings table with no dashboard sections", {dashboard = {theme = "system/kevd"}}, "kevd"},
  {"a theme section that is empty", {["dashboard.kse4"] = {}}, "kse4"},
}
-- A fresh install has no saved section for its themes yet. Each shipped theme is removed in turn
-- from a full table, so every shipped theme is checked on the missing-section path too.
for _, theme in ipairs(SHIPPED_THEMES) do
  local input = fullSettings()
  input["dashboard." .. theme] = nil
  cases[#cases + 1] = {"a shipped theme with no saved section: " .. theme, input, theme}
end
for _, case in ipairs(cases) do
  local label, input, theme = case[1], case[2], case[3]
  local ok, got = pcall(settingsStore.dashboardTheme, input, theme)
  local want = reference(input, theme)
  check(label, ok and sameValue(got, want), tostring(got))
end

-- The result is a copy: changing it must not change the settings it was read from.
local copy = settingsStore.dashboardTheme(settings, "bastion")
copy.count = 999
check("the result is a copy of the section", settings["dashboard.bastion"].count ~= 999)

-- Cost. The old call is measured the same way, on the same table.
print("\ncost of one call")
local oldCost, newCost
H.start()
oldCost = H.measure(function() reference(settings, "bastion") end)
newCost = H.measure(function() settingsStore.dashboardTheme(settings, "bastion") end)
H.stop()
print(string.format("  withDefaults() and copy: %d instructions", oldCost))
print(string.format("  dashboardTheme():        %d instructions", newCost))
check(string.format("a call takes %d, within its %d budget", newCost, BUDGET), newCost <= BUDGET)
check(string.format("a call takes %d, below the old %d", newCost, oldCost), newCost < oldCost)
check(string.format("a call takes %d, under the %d limit", newCost, LIMIT), newCost < LIMIT)

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
