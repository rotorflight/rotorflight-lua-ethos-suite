-- Gate: a Save on a local settings page stays well under the Ethos instruction limit
-- (issue #2892). The Save callback runs the store's work and then every settings.update
-- subscriber in the same callback, so the store's share has to leave room for them.
--
-- Run it from the repository root:
--     lua5.4 bin/perf/verify_settings_save_budget.lua
--
-- What is measured: settingsStore.commit(), which every local settings page calls for its
-- Save, on a Toolbar-sized settings table. The real INI writer runs, into a temporary file:
-- the settings path is mapped there for the file calls. Each clone() normalizes the whole
-- schema, so the number of normalizations in a Save is what the check guards. The
-- subscribers are not measured here; instruction_harness.lua says what is counted.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/instruction_harness.lua")

local LIMIT = H.LIMIT
local print = H.print -- the harness replaces the global print
-- What the store may take of one callback. The rest is headroom for the subscribers.
local BUDGET = 12000
-- What the dashboard widget's settings.update handler may take: a copy of the snapshot.
local HANDLER_BUDGET = 1000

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

-- The settings file goes to a temporary file. The harness leaves paths that start with an
-- upper-case drive letter alone, so the temporary name is lower-cased.
local BASE = os.tmpname():gsub("^(%u):", function(d) return d:lower() .. ":" end)
local function mapped(path)
  if type(path) == "string" and path:match("^SCRIPTS:/rfsuite%.user/") then
    return BASE .. "-" .. path:match("([^/]+)$")
  end
  return path
end
local realOpen, realRename, realRemove = io.open, os.rename, os.remove
io.open = function(path, mode) return realOpen(mapped(path), mode) end
os.rename = function(from, to) return realRename(mapped(from), mapped(to)) end
os.remove = function(path) return realRemove(mapped(path)) end

-- A fresh INI module: the harness stubs ini.save_ini_file in the cached one.
package.loaded["rfsuite.lib.ini"] = nil
local requireModule = assert(loadfile("lib/require.lua"))()
local settingsStore = requireModule("lib/settings_store.lua")

-- A file as the Toolbar page leaves it: every schema key, the theme sections, and the
-- toolbar slots changed by the pilot.
local settings = {}
for section, values in pairs(settingsStore.withDefaults({})) do
  if type(values) == "table" then
    settings[section] = {}
    for key, value in pairs(values) do settings[section][key] = value end
  else
    settings[section] = values
  end
end
settings["dashboard.bastion"] = {}
for i = 1, 40 do settings["dashboard.bastion"]["k" .. i] = i end
settings.dashboard.toolbar_slot_1 = "erase"

-- What every local settings page does on Save.
local function pageSave()
  local published, baseline = settingsStore.commit(settings)
  assert(published and baseline, "commit refused the write")
  return baseline, published
end

print("settings save budget")
-- H.measure() catches errors and returns only the count, so the outcome is recorded inside.
local saveOk, saveResult
H.start()
local cost = H.measure(function() saveOk, saveResult = pcall(pageSave) end)
H.stop()
os.remove(BASE .. "-settings.ini")
os.remove(BASE .. "-settings.ini.tmp")

check("a Save completes", saveOk, tostring(saveResult))
check(string.format("a Save takes %d, within its %d budget", cost, BUDGET), cost <= BUDGET)
check(string.format("a Save takes %d, under the %d limit", cost, LIMIT), cost < LIMIT)

-- The dashboard widget's settings.update handler runs in the same callback as the Save
-- (issue #2892). It copies the normalized table it receives instead of normalizing it again.
requireModule("widgets/dashboard.lua").init({})
local def = assert(H.registered.widgets[1], "dashboard did not register a widget")
local widget = def.create()
local wakeOk, wakeErr = pcall(def.wakeup, widget) -- subscribes the settings.update handler
check("the dashboard widget subscribes its settings handler",
  wakeOk and type(widget.settingsHandler) == "function", tostring(wakeErr))
local published = settingsStore.withDefaults(settings)
-- Called directly, so an error in the handler is not swallowed by the bus.
local handlerOk, handlerErr
H.start()
local handlerCost = H.measure(function() handlerOk, handlerErr = pcall(widget.settingsHandler, published) end)
H.stop()
check("the dashboard handler runs to the end", handlerOk, tostring(handlerErr))
check(string.format("the dashboard handler takes %d, within %d", handlerCost, HANDLER_BUDGET),
  handlerCost <= HANDLER_BUDGET)

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
