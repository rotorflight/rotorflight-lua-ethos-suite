-- Behaviour check for #3056: the Default button on Setup > Telemetry takes the same sensor set
-- whether or not the link is up when it is pressed.
--
-- Run it (from the repository root):
--     lua5.4 bin/telemetry_defaults_link/verify_telemetry_defaults_link.lua
--     lua5.4 bin/telemetry_defaults_link/verify_telemetry_defaults_link.lua --self-test
--
-- The defaults depend on the firmware's API minor. The live value is cleared when the link is
-- lost, so the button used to count the firmware as too old and left out System Status and
-- System Config (ids 120 and 121). The page now keeps the value it was loaded with.
--
-- Drives the real app/pages/telemetry.lua and its catalog. The page runtime is a stand-in: it
-- runs the page's own onLoaded() and keeps the live runtime, so a check can clear the live API
-- value the way a lost link does. The Default button is the OK action of the dialog the page
-- opens; the switches record which sensors are selected.
--
-- --self-test puts back the live value for the button and requires the lost-link check to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SRC = ROOT .. "/src/rfsuite"
local PAGE_PATH = SRC .. "/app/pages/telemetry.lua"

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
  return data
end

-- ---------------------------------------------------------------------------
-- Stand-ins for the page runtime and the form.
-- ---------------------------------------------------------------------------
local preparedData = nil
local runtimeConfig = nil
local liveRuntime = nil

local fakeRuntimeClass = {}
fakeRuntimeClass.__index = fakeRuntimeClass
function fakeRuntimeClass:buildChrome() end
function fakeRuntimeClass:registerField() end
function fakeRuntimeClass:markDirty() end
function fakeRuntimeClass:loadInitial()
  self.data = preparedData
  self.loaded = true
  runtimeConfig.onLoaded()
end
function fakeRuntimeClass:dispose() end

local pageRuntimeStub = {
  new = function(config)
    runtimeConfig = config
    liveRuntime = setmetatable({controlRef = {}, apiVersionMinor = 10, data = {}}, fakeRuntimeClass)
    liveRuntime.controlRef.runtime = liveRuntime   -- as the real runtime does
    return liveRuntime
  end,
}

local switches, dialog
local function resetForm()
  switches, dialog = {}, nil
end

form = {
  clear = function() end,
  invalidate = function() end,
  openDialog = function(opts) dialog = opts end,
  getFieldSlots = function() return {0, 1, 2} end,
  addExpansionPanel = function()
    return {open = function() end, addLine = function(_, label)
      return {label = label}
    end}
  end,
  addStaticText = function(_, _, text)
    local tag = {text = text}
    function tag:value(v) self.text = v end
    return tag
  end,
  addBooleanField = function(line, _, getter, setter)
    local field = {line = line, get = getter, set = setter}
    function field:enable(on) self.enabled = on end
    switches[#switches + 1] = field
    return field
  end,
}

local stubs = {
  ["app/page_runtime.lua"] = pageRuntimeStub,
}

local cache = {}
package.loaded["rfsuite.lib.require"] = function(name)
  if stubs[name] then return stubs[name] end
  if cache[name] == nil then
    cache[name] = assert(loadfile(SRC .. "/" .. name))()
  end
  return cache[name]
end

local catalog = assert(loadfile(SRC .. "/lib/telemetry_sensor_catalog.lua"))()
local SYSTEM_IDS = {120, 121}
for _, id in ipairs(SYSTEM_IDS) do
  assert(catalog.SENSOR_LIST[id], "sensor " .. id .. " is not in the catalog")
end

-- Opens the page with the link up, optionally loses it, presses the Default button and
-- returns the selected sensors by name.
local function pressDefaults(loseLinkFirst, pageSource)
  resetForm()
  preparedData = {
    telemetry = {crsf_telemetry_mode = 0, slots = {}},
    rx = {serialrx_provider = 9},
  }
  local page = pageSource and assert(load(pageSource, "@" .. PAGE_PATH))() or dofile(PAGE_PATH)
  page.open({})
  if loseLinkFirst then liveRuntime.apiVersionMinor = nil end
  -- The Tool button opens the defaults dialog; its OK button is the Default action.
  runtimeConfig.onTool(function() end)
  dialog.buttons[1].action()
  local selected = {}
  for _, field in ipairs(switches) do
    selected[field.line.label] = field.get() == true
  end
  return selected
end

local function countSelected(selected)
  local n = 0
  for _, on in pairs(selected) do if on then n = n + 1 end end
  return n
end

local function systemSelected(selected)
  local names = {}
  for _, id in ipairs(SYSTEM_IDS) do
    names[#names + 1] = selected[catalog.SENSOR_LIST[id].name] == true
  end
  return names[1] and names[2]
end

local function sameSelection(a, b)
  for name, on in pairs(a) do
    if (b[name] == true) ~= on then return false, name end
  end
  for name, on in pairs(b) do
    if (a[name] == true) ~= on then return false, name end
  end
  return true
end

local function runChecks(pageSource)
  local results = {}

  local up = pressDefaults(false, pageSource)
  check("with the link up, the Default button selects System Status and System Config",
    systemSelected(up), "selected " .. countSelected(up))

  local lost = pressDefaults(true, pageSource)
  local same, name = sameSelection(up, lost)
  results.same = same
  check("with the link lost before the press, the same sensors are selected",
    same and systemSelected(lost),
    same and "System Status or System Config left out" or ("differs at " .. tostring(name)))
  return results
end

print("Setup > Telemetry, Default button")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the button reads the live value again, and the lost-link check must go red")
  local source = readFile(PAGE_PATH)
  local mutated, n = source:gsub("loadedApiMinor or %(rt and rt%.apiVersionMinor%)", "rt and rt.apiVersionMinor")
  check("self-test: the splice applies", n == 1, "applied " .. n)
  local before = failures
  local results = runChecks(mutated)
  failures = before
  check("self-test: the lost-link check goes red without the loaded value", results.same == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
