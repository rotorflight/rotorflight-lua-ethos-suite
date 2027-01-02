-- Behaviour check for #3056: the Default button on Setup > Telemetry takes the same sensor set
-- whether or not the link is up when it is pressed, and follows the board that answers.
--
-- Run it (from the repository root):
--     lua5.4 bin/telemetry_defaults_link/verify_telemetry_defaults_link.lua
--     lua5.4 bin/telemetry_defaults_link/verify_telemetry_defaults_link.lua --self-test
--
-- The defaults depend on the firmware's API minor. The live value is cleared when the link is
-- lost, so the button used to count the firmware as too old and left out System Status and
-- System Config (ids 120 and 121). The page runtime now keeps the values the data was read with.
--
-- Drives the real app/pages/telemetry.lua and its catalog. The page runtime is a stand-in that
-- does what PageRuntime:loadData() does for the two values the Default button reads (the board
-- and the API minor, both as the read was issued), and runs the page's onLoaded() on a later
-- wakeup tick, as the real runtime does. A scenario can lose the link, or change the board,
-- before that tick or after it. The Default button is the OK action of the dialog the page
-- opens; the switches record which sensors are selected.
--
-- --self-test puts back the live value for the button and requires the lost-link checks to go red.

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
-- Boards, and stand-ins for the page runtime and the form.
-- ---------------------------------------------------------------------------
local BOARD_A = {mcuId = "board-A", apiVersionMinor = 10}  -- firmware 12.10
local BOARD_B = {mcuId = "board-B", apiVersionMinor = 7}   -- firmware 12.07

local preparedData = nil
local runtimeConfig = nil
local liveRuntime = nil
local openBoard = BOARD_A   -- the board answering when the page opens

local fakeRuntimeClass = {}
fakeRuntimeClass.__index = fakeRuntimeClass
function fakeRuntimeClass:buildChrome() end
function fakeRuntimeClass:registerField() end
function fakeRuntimeClass:markDirty() end
function fakeRuntimeClass:loadInitial()
  -- The read is issued now, so the board and the API minor it belongs to are these. The
  -- page's onLoaded() runs on a later wakeup tick, once the read has completed.
  self.data = preparedData
  self.loaded = true
  self.loadedMcuId = self.mcuId
  self.loadedApiVersionMinor = self.apiVersionMinor
  self.pendingOnLoaded = true
end
function fakeRuntimeClass:wakeup()
  if self.pendingOnLoaded then
    self.pendingOnLoaded = false
    runtimeConfig.onLoaded()
  end
end
function fakeRuntimeClass:dispose() end

local pageRuntimeStub = {
  new = function(config)
    runtimeConfig = config
    liveRuntime = setmetatable({
      controlRef = {},
      mcuId = openBoard.mcuId,
      apiVersionMinor = openBoard.apiVersionMinor,
      data = {},
    }, fakeRuntimeClass)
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

-- What a lost link does to the runtime: no board answers, and the live API minor is cleared.
local function linkLost(rt)
  rt.mcuId, rt.apiVersionMinor = nil, nil
end

-- Another board answers, as when the link comes back to a different flight controller.
local function boardAnswers(board)
  return function(rt)
    rt.mcuId, rt.apiVersionMinor = board.mcuId, board.apiVersionMinor
  end
end

local UP = {open = BOARD_A}
local LOST_BEFORE_ON_LOADED = {open = BOARD_A, beforeOnLoaded = linkLost}
local LOST_AFTER_ON_LOADED = {open = BOARD_A, afterOnLoaded = linkLost}
local OTHER_BOARD = {open = BOARD_A, afterOnLoaded = boardAnswers(BOARD_B)}
local READ_ON_BOARD_B = {open = BOARD_B}   -- the reference for OTHER_BOARD

-- Opens the page as the scenario says, runs its steps around the page's onLoaded tick, presses
-- the Default button and returns the selected sensors by name.
local function pressDefaults(scenario, pageSource)
  resetForm()
  preparedData = {
    telemetry = {crsf_telemetry_mode = 0, slots = {}},
    rx = {serialrx_provider = 9},
  }
  openBoard = scenario.open
  local page = pageSource and assert(load(pageSource, "@" .. PAGE_PATH))() or dofile(PAGE_PATH)
  page.open({})
  if scenario.beforeOnLoaded then scenario.beforeOnLoaded(liveRuntime) end
  liveRuntime:wakeup()
  if scenario.afterOnLoaded then scenario.afterOnLoaded(liveRuntime) end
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

  local up = pressDefaults(UP, pageSource)
  check("with the link up, the Default button selects System Status and System Config",
    systemSelected(up), "selected " .. countSelected(up))

  local function sameAsUp(label, scenario)
    local selected = pressDefaults(scenario, pageSource)
    local same, name = sameSelection(up, selected)
    check(label, same and systemSelected(selected),
      same and "System Status or System Config left out" or ("differs at " .. tostring(name)))
    return same
  end
  results.lostBeforeOnLoaded = sameAsUp(
    "with the link lost before the page's first wakeup, the same sensors are selected", LOST_BEFORE_ON_LOADED)
  results.lostAfterOnLoaded = sameAsUp(
    "with the link lost after the page loaded, the same sensors are selected", LOST_AFTER_ON_LOADED)

  local reference = pressDefaults(READ_ON_BOARD_B, pageSource)
  local other = pressDefaults(OTHER_BOARD, pageSource)
  local same, name = sameSelection(reference, other)
  check("when another flight controller answers, the Default button selects what that one sends",
    same, "differs at " .. tostring(name))
  return results
end

print("Setup > Telemetry, Default button")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the button reads the live value again, and the lost-link checks must go red")
  local source = readFile(PAGE_PATH)
  local mutated, n = source:gsub("applyDefaultSelection%(selected, crsfMode, defaultsApiMinor%(rt%)%)",
    "applyDefaultSelection(selected, crsfMode, rt and rt.apiVersionMinor)")
  check("self-test: the splice applies", n == 1, "applied " .. n)
  -- The checks on the changed page are printed but not counted: only the self-test checks are.
  local countedChecks, countedFailures = checks, failures
  local results = runChecks(mutated)
  checks, failures = countedChecks, countedFailures
  check("self-test: the lost-link check before the first wakeup goes red", results.lostBeforeOnLoaded == false)
  check("self-test: the lost-link check after the page loaded goes red", results.lostAfterOnLoaded == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
