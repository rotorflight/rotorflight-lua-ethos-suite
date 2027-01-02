-- Behaviour check for #3048: Discard on the Setup Wizard's Governor headspeed screen puts back
-- every profile's own headspeed, also after two profiles were changed.
--
-- Run it (from the repository root):
--     lua5.4 bin/wizard_governor_discard/verify_wizard_governor_discard.lua
--     lua5.4 bin/wizard_governor_discard/verify_wizard_governor_discard.lua --self-test
--
-- Drives the real app/pages/setup_wizard_governor.lua. The UI and art modules are recording stubs,
-- and the MSP builders are stubs that hand back a request. A simulated flight controller with three
-- PID profiles (the middle one active) answers the requests one at a time, in the order they were
-- sent, as the message queue does.
--
-- Discard is the restore list of the wizard's changes, run from the last change to the first, as
-- the shell's revert() does. Each restore is a chain of its own (select, write, select the active
-- profile again). Two chains started at once interleave on the FC: a profile then gets another
-- one's headspeed (#3048).
--
-- It pins:
--   1. after Discard, every profile has its own original headspeed;
--   2. the FC ends on the active profile.
-- --self-test takes the chain serialisation out and requires check 1 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SRC = ROOT .. "/src/rfsuite"
local PAGE_PATH = SRC .. "/app/pages/setup_wizard_governor.lua"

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
-- The simulated flight controller: three PID profiles, the middle one active.
-- ---------------------------------------------------------------------------
local fc
local function resetFc()
  fc = {
    current = 1,
    count = 3,
    profiles = {
      [0] = {governor_headspeed = 1000},
      [1] = {governor_headspeed = 2000},
      [2] = {governor_headspeed = 3000},
    },
  }
end

local function copyOf(t)
  local c = {}
  for k, v in pairs(t) do c[k] = v end
  return c
end

-- Requests wait here and are answered one at a time, in order.
local pending = {}
local function pumpAll()
  local n = 0
  while #pending > 0 do
    local m = table.remove(pending, 1)
    m.done()
    n = n + 1
    assert(n < 10000, "the pump does not end")
  end
end

-- ---------------------------------------------------------------------------
-- Stand-ins for the modules the page requires.
-- ---------------------------------------------------------------------------
local function request(done) return {done = done} end

local statusStub = {
  buildReadMessage = function(ok)
    return request(function() ok({current_pid_profile_index = fc.current, pid_profile_count = fc.count}) end)
  end,
}
local selectStub = {
  buildWriteMessage = function(index, ok)
    return request(function() fc.current = index; ok() end)
  end,
}
local profileStub = {
  buildReadMessage = function(ok)
    return request(function() ok(copyOf(fc.profiles[fc.current])) end)
  end,
  buildWriteMessage = function(data, ok)
    return request(function() fc.profiles[fc.current] = copyOf(data); ok() end)
  end,
}

-- The UI: the screen records its rows, and the forward and start actions, so the check can press them.
local lastRows, forwardPress, startPress
local ui = {}
function ui.new()
  local scr = {}
  function scr:begin() end
  function scr:text() end
  function scr:picture() end
  function scr:step() end
  function scr:safety(_, _, _, onStart) startPress = onStart end
  function scr:row(_, _, forward) if forward then forwardPress = forward.press end end
  function scr:checks(rows) lastRows = rows end
  function scr:refresh() end
  function scr:paint() end
  return scr
end
local art = {image = function() return {} end}

local stubs = {
  ["app/setup_wizard_ui.lua"] = ui,
  ["app/setup_wizard_art.lua"] = art,
  ["lib/msp_governor_profile.lua"] = profileStub,
  ["lib/msp_select_profile.lua"] = selectStub,
  ["lib/msp_status.lua"] = statusStub,
}
local cache = {}
package.loaded["rfsuite.lib.require"] = function(name)
  if stubs[name] then return stubs[name] end
  if cache[name] == nil then cache[name] = assert(loadfile(SRC .. "/" .. name))() end
  return cache[name]
end

-- ---------------------------------------------------------------------------
-- The wizard around the page: it records the changes, as the shell does.
-- ---------------------------------------------------------------------------
local changes
local function makeWizard()
  changes = {}
  return {
    rebuild = function() end,
    send = function(msg) pending[#pending + 1] = msg end,
    change = function(key, original, restore)
      changes[#changes + 1] = {key = key, original = original, restore = restore}
    end,
    governorMode = function() return 3 end,
    governorConfig = function() return {} end,
    editGovernor = function() end,
    setFeature = function() end,
    requestReboot = function() end,
  }
end

-- Opens the speed screen, loaded from the FC.
local function openSpeedScreen(page)
  page.build()            -- prepare
  startPress()            -- to the mode screen
  page.build()            -- mode
  forwardPress()          -- to the speed screen
  page.build()            -- speed: starts the load
  pumpAll()
  page.build()            -- speed, now with the profiles
end

local function runChecks(pageSource)
  resetFc()
  local page = (pageSource and assert(load(pageSource, "@" .. PAGE_PATH)) or assert(loadfile(PAGE_PATH)))().new(makeWizard())
  openSpeedScreen(page)

  -- Two profiles changed, one after the other: profile 1 (index 0) and profile 3 (index 2).
  lastRows[1].number[4](1100)
  pumpAll()
  lastRows[3].number[4](3300)
  pumpAll()

  -- Discard: the restores run from the last change to the first, as the shell's revert() does.
  for i = #changes, 1, -1 do
    changes[i].restore(changes[i].original)
  end
  pumpAll()

  local own = fc.profiles[0].governor_headspeed == 1000
    and fc.profiles[1].governor_headspeed == 2000
    and fc.profiles[2].governor_headspeed == 3000
  local detail = string.format("profiles %d / %d / %d",
    fc.profiles[0].governor_headspeed, fc.profiles[1].governor_headspeed, fc.profiles[2].governor_headspeed)
  local results = {own = own}
  check("after Discard every profile has its own headspeed back", own, detail)
  check("and the FC is on the active profile again", fc.current == 1, "FC on profile " .. tostring(fc.current))
  return results
end

print("Setup Wizard, Governor headspeed: Discard")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the restores are chains of their own again, and the own-headspeed check must go red")
  local source = readFile(PAGE_PATH)
  local mutated, n = source:gsub("    inTurn%(steps, function%(ok%)", "    chain(steps, function(ok)")
  check("self-test: the splice applies", n == 1, "applied " .. n)
  local before = failures
  local results = runChecks(mutated)
  failures = before
  check("self-test: the own-headspeed check goes red without the serialisation", results.own == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
