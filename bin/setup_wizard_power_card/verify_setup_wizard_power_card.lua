-- Behaviour check for #2800: the Setup Wizard's power screens on the ESC telemetry step.
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_power_card/verify_setup_wizard_power_card.lua
--     lua5.4 bin/setup_wizard_power_card/verify_setup_wizard_power_card.lua --self-test
--
-- What it drives: the real src/rfsuite/app/pages/setup_wizard_esctelemetry.lua and the real
-- src/rfsuite/app/setup_wizard_power.lua, with the screen, the art and the MSP codecs replaced by
-- stubs, and a simulated flight controller behind the wizard's fetch and send. It pins:
--   1. The step has six screens; the voltage and the current source share screen 4, each with
--      its reading below it, and a source change writes that source only.
--   2. Screen 5, on firmware with a cell count per battery profile: the number of packs first
--      (to begin with, every profile up to the last with a capacity, and the active one), then one
--      cell per profile, two to a row, each a cell count list (Auto, 1S to 24S) and a capacity.
--   3. A cell count is written to its own profile, and to the legacy field for the active one.
--   4. Fewer packs: a profile that leaves the table goes back to the values it had, and the
--      profiles beyond the number of packs are never changed.
--   5. Firmware without a cell count per profile: its one cell count beside the number of packs,
--      and a capacity alone in each cell. Fewer packs than reach the active battery profile keep
--      it in the table.
--   6. Screen 6: a line under the SmartFuel choice says what the chosen mode does, and the note
--      for a missing voltage source stays.
--   7. docs/pages/wizards/setup_wizard/esctelemetry.md describes the six screens.
--
-- --self-test runs the checks against three mutants (fewer packs keeps the edited values; no line
-- under the SmartFuel choice; fewer packs can drop the active profile) and requires each to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local PAGE = ROOT .. "/src/rfsuite/app/pages/setup_wizard_esctelemetry.lua"
local POWER = ROOT .. "/src/rfsuite/app/setup_wizard_power.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local function tag(key) return "@i18n(" .. key .. ")@" end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    print("FAIL  " .. label .. (detail and ("  -- " .. detail) or ""))
  end
end

local function copy(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

-- ── stubs ─────────────────────────────────────────────────────────────

local scr
local function newScreen()
  local s = {}
  function s:begin() s.title, s.body, s.rows, s.back, s.forward, s.start, s.wideOn, s.stepOf = nil end
  function s:text(title, body) s.title, s.body = title, body end
  function s:step(i, n) s.stepOf = {i, n} end
  function s:picture() end
  function s:wide() s.wideOn = true end
  function s:paint() end
  function s:refresh() end
  function s:setCheckValue(i, v)
    local r = s.rows and s.rows[i]
    if not r or r.value == v then return false end
    r.value = v
    return true
  end
  function s:checks(rows, focus) s.rows, s.focus = rows, focus; return {} end
  function s:row(back, _, forward) s.back, s.forward = back, forward; return {} end
  function s:safety(_, _, _, start) s.start = start; return {} end
  return s
end

-- The flight controller's battery config: capacities in profiles 1 and 2, six cells everywhere.
local function batteryReply(profileCells)
  local b = {
    batteryCapacity = 2000, batteryCellCount = 6, voltageMeterSource = 1, currentMeterSource = 1,
    batteryCapacity_0 = 2000, batteryCapacity_1 = 3000, batteryCapacity_2 = 0,
    batteryCapacity_3 = 0, batteryCapacity_4 = 0, batteryCapacity_5 = 0,
  }
  if profileCells then
    b.hasProfileCells = true
    for i = 0, 5 do b["batteryCellCount_" .. i] = 6 end
  end
  return b
end

local function newWiz(opts)
  local w = {writes = {}, sfWrites = {}, rebuilds = 0}
  local battery = batteryReply(opts.profileCells)
  local smartfuel = {smartfuel_mode = opts.mode or 0}
  function w.apiAtLeast() return true end
  function w.takeResume() return nil end
  function w.setResume() end
  function w.requestReboot() end
  function w.rebootPending() return false end
  function w.finishStep() w.finished = true end
  function w.hasPending() return false end
  function w.saveThen(cb) cb() end
  function w.change() end
  function w.rebuild() w.rebuilds = w.rebuilds + 1 end
  function w.invalidate() end
  function w.forward(fn) return {press = fn} end
  function w.send(msg)
    if msg and msg.kind == "battery_write" then w.writes[#w.writes + 1] = msg.data end
    if msg and msg.kind == "smartfuel_write" then w.sfWrites[#w.sfWrites + 1] = msg.data end
  end
  function w.fetch(requests, cb)
    local r = {}
    if requests.feature then r.feature = {enabledFeatures = 1 << 27} end
    if requests.esc then r.esc = {protocol = 1, half_duplex = 0, pin_swap = 0} end
    if requests.serial then r.serial = {ports = {{identifier = 0, function_mask = 1024}}} end
    if requests.motor then r.motor = {motor_pwm_protocol = 1} end
    if requests.board then r.board = {} end
    if requests.battery then r.battery = copy(battery) end
    if requests.profile then r.profile = {batteryProfile = opts.profile or 0} end
    if requests.smartfuel then r.smartfuel = copy(smartfuel) end
    cb(r, false)
  end
  function w.lastWrite() return w.writes[#w.writes] end
  return w
end

local function msg(kind) return function() return {kind = kind} end end

local powerSource
local stubs = {
  ["app/setup_wizard_ui.lua"] = {new = function() scr = newScreen(); return scr end},
  ["app/setup_wizard_art.lua"] = {image = function() return {} end, power = function() return {} end},
  ["lib/bus.lua"] = {subscribe = function() end, unsubscribe = function() end, publish = function() end},
  ["lib/live_sensors.lua"] = {value = function() return nil end},
  ["lib/msp_analog.lua"] = {buildReadMessage = msg("analog")},
  ["lib/msp_esc_sensor_trial.lua"] = {COMBINATIONS = 4, STATE = {}, buildCancelMessage = msg("x")},
  ["lib/esc_params.lua"] = {familyFor = function() return nil end},
  ["lib/msp_esc_sensor_config.lua"] = {
    choicesFor = function() return {{"None", 0}, {"Protocol 1", 1}} end,
    buildReadMessage = msg("x"), buildWriteMessage = msg("x"),
  },
  ["lib/msp_feature_config.lua"] = {buildReadMessage = msg("x"), buildWriteMessage = msg("x")},
  ["lib/msp_serial_config.lua"] = {buildReadMessage = msg("x"), buildWriteMessage = msg("x")},
  ["lib/msp_motor_config.lua"] = {CASTLE_PROTOCOL = 99, buildReadMessage = msg("x")},
  ["lib/msp_board_info.lua"] = {buildReadMessage = msg("x")},
  ["lib/port_labels.lua"] = {lookup = function() return nil end},
  ["lib/msp_battery_config.lua"] = {
    SOURCE_CHOICES = {{"None", 0}, {"ADC", 1}, {"ESC", 2}, {"FBUS", 3}},
    buildReadMessage = msg("battery_read"),
    buildWriteMessage = function(data) return {kind = "battery_write", data = data} end,
  },
  ["lib/msp_battery_profile.lua"] = {buildReadMessage = msg("profile_read")},
  ["lib/msp_smartfuel_config.lua"] = {
    MODE_CHOICES = {{"OFF (LOCAL)", 0}, {"VOLTAGE", 1}, {"CURRENT", 2}, {"COMBINED", 3}},
    buildReadMessage = msg("smartfuel_read"),
    buildWriteMessage = function(data) return {kind = "smartfuel_write", data = data} end,
  },
}

local loadedPower
-- The real lib/i18n_format.lua: the pages format their Hebrew texts with it (#3010).
local REAL_I18N_FORMAT = assert(loadfile(ROOT .. "/src/rfsuite/lib/i18n_format.lua"))()
package.loaded["rfsuite.lib.require"] = function(path)
  if path == "lib/i18n_format.lua" then return REAL_I18N_FORMAT end
  if path == "app/setup_wizard_power.lua" then
    if not loadedPower then loadedPower = assert(load(powerSource, "@setup_wizard_power.lua", "t"))() end
    return loadedPower
  end
  local s = stubs[path]
  if not s then error("unexpected require: " .. tostring(path)) end
  return s
end

-- ── drive the step ────────────────────────────────────────────────────

local T = {
  srcTitle = tag("app.modules.setup_wizard.pwr_src_title"),
  voltageSource = tag("app.modules.power.voltage_meter_source"),
  currentSource = tag("app.modules.power.current_meter_source"),
  batTitle = tag("app.modules.setup_wizard.pwr_bat_title"),
  packs = tag("app.modules.setup_wizard.pwr_packs"),
  cellCount = tag("app.modules.power.cell_count"),
  auto = tag("app.modules.setup_wizard.pwr_cells_auto"),
  sfVoltage = tag("app.modules.setup_wizard.pwr_sf_voltage"),
  modes = {
    [0] = tag("app.modules.setup_wizard.pwr_sf_mode_off"),
    [1] = tag("app.modules.setup_wizard.pwr_sf_mode_voltage"),
    [2] = tag("app.modules.setup_wizard.pwr_sf_mode_current"),
    [3] = tag("app.modules.setup_wizard.pwr_sf_mode_combined"),
  },
}

local function open(pageSource, opts)
  loadedPower = nil
  local wiz = newWiz(opts)
  local factory = assert(load(pageSource, "@setup_wizard_esctelemetry.lua", "t"))()
  local step = factory.new(wiz)
  step.build()
  scr.start()            -- blades -> setup
  step.build()
  return wiz, step
end

local function forward(step)
  scr.forward.press()
  step.build()
end

local function cellsOf(row) return row and row.cells or {} end

local function runProfileCells(pageSource)
  local before = failures
  local wiz, step = open(pageSource, {profileCells = true, profile = 0})
  forward(step)          -- setup -> wiring
  forward(step)          -- wiring -> sources
  check("1a. the step has six screens", scr.stepOf and scr.stepOf[2] == 6,
    "step " .. tostring(scr.stepOf and scr.stepOf[1]) .. " of " .. tostring(scr.stepOf and scr.stepOf[2]))
  check("1b. screen 4 is the sources card", scr.title == T.srcTitle and scr.stepOf[1] == 4, tostring(scr.title))
  local rows = scr.rows or {}
  check("1c. voltage source, its reading, current source, its reading", #rows == 4
    and rows[1].label == T.voltageSource and rows[1].choice ~= nil and rows[2].value ~= nil
    and rows[3].label == T.currentSource and rows[3].choice ~= nil and rows[4].value ~= nil)
  if rows[3] and rows[3].choice then
    rows[3].choice.set(2)
    local w = wiz.lastWrite()
    check("1d. a current source change writes it and keeps the voltage source",
      w and w.currentMeterSource == 2 and w.voltageMeterSource == 1)
  end

  forward(step)          -- sources -> batteries
  rows = scr.rows or {}
  check("2a. screen 5 is the batteries table, across the width",
    scr.title == T.batTitle and scr.stepOf[1] == 5 and scr.wideOn == true)
  check("2b. the number of packs comes first, a list of 1 to 6",
    rows[1] and rows[1].label == T.packs and rows[1].choice and #rows[1].choice.values == 6)
  check("2c. it starts at the profiles that hold a capacity (2)",
    rows[1] and rows[1].choice and rows[1].choice.get() == 2,
    "got " .. tostring(rows[1] and rows[1].choice and rows[1].choice.get()))
  check("2d. two packs: one row with Battery 1 and Battery 2", #rows == 2 and #cellsOf(rows[2]) == 2)
  local c1 = cellsOf(rows[2])[1]
  check("2e. each cell: a cell count list Auto, 1S to 24S, and a capacity",
    c1 and c1.choice and #c1.choice.values == 25 and c1.choice.values[1].value == 0
      and c1.choice.values[1].text == T.auto and c1.choice.values[25].text == "24S"
      and c1.number ~= nil)

  -- 3. A cell count to its profile, and the legacy field for the active one.
  if c1 and c1.choice then
    c1.choice.set(12)
    local w = wiz.lastWrite()
    check("3a. Battery 1's cell count is written to profile 1 and, active, the legacy field",
      w and w.batteryCellCount_0 == 12 and w.batteryCellCount == 12)
  end
  local c2 = cellsOf(rows[2])[2]
  if c2 and c2.choice then
    c2.choice.set(0)
    local w = wiz.lastWrite()
    check("3b. Battery 2 set to Auto: profile 2 only, the active profile's count stays",
      w and w.batteryCellCount_1 == 0 and w.batteryCellCount == 12)
  end

  -- 4. Three packs, edit the third, then two again: the third goes back.
  rows[1].choice.set(3)
  step.build()
  rows = scr.rows or {}
  check("4a. three packs: a second row with Battery 3 alone, in the left column",
    #rows == 3 and #cellsOf(rows[3]) == 1 and rows[3].columns == 2)
  local c3 = cellsOf(rows[3])[1]
  if c3 then
    c3.choice.set(3)
    c3.number[4](1500)
    local w = wiz.lastWrite()
    check("4b. Battery 3 is written", w and w.batteryCellCount_2 == 3 and w.batteryCapacity_2 == 1500)
  end
  rows[1].choice.set(2)
  step.build()
  rows = scr.rows or {}
  local w = wiz.lastWrite()
  check("4c. two packs again: Battery 3 goes back to the values it had",
    w and w.batteryCellCount_2 == 6 and w.batteryCapacity_2 == 0,
    w and ("cells " .. tostring(w.batteryCellCount_2) .. ", capacity " .. tostring(w.batteryCapacity_2)))
  check("4d. the edits to Battery 1 and 2 stay", w and w.batteryCellCount_0 == 12 and w.batteryCellCount_1 == 0)
  check("4e. profiles 4 to 6 were never changed", w and w.batteryCellCount_3 == 6
    and w.batteryCellCount_4 == 6 and w.batteryCellCount_5 == 6 and w.batteryCapacity_5 == 0)
  check("4f. the table is back to one row of two", #rows == 2 and #cellsOf(rows[2]) == 2)

  -- 6. SmartFuel: the line under the choice.
  forward(step)          -- batteries -> SmartFuel
  rows = scr.rows or {}
  check("6a. screen 6 is SmartFuel", scr.stepOf[1] == 6)
  check("6b. a line under the choice says what the mode does (off)",
    rows[2] and rows[2].note == T.modes[0], rows[2] and tostring(rows[2].note))
  if rows[1] and rows[1].choice then
    for mode = 1, 3 do
      rows[1].choice.set(mode)
      step.build()
      rows = scr.rows or {}
      check("6c. the line follows the mode (" .. mode .. ")", rows[2] and rows[2].note == T.modes[mode],
        rows[2] and tostring(rows[2].note))
    end
  end
  forward(step)
  check("6d. forward from the last screen finishes the step", wiz.finished == true)
  return failures - before
end

local function runLegacyCells(pageSource)
  local before = failures
  local wiz, step = open(pageSource, {profileCells = false, profile = 2, mode = 1})
  forward(step); forward(step); forward(step)  -- setup -> wiring -> sources -> batteries
  local rows = scr.rows or {}
  local first = cellsOf(rows[1])
  check("5a. without per-profile cells: the number of packs and the one cell count side by side",
    #first == 2 and first[1].label == T.packs and first[1].choice ~= nil
      and first[2].label == T.cellCount and first[2].choice and #first[2].choice.values == 25)
  check("5b. it starts with the active profile included (3)", first[1] and first[1].choice.get() == 3)
  if first[1] and first[1].choice then
    first[1].choice.set(1)
    local again = cellsOf((scr.rows or {})[1])
    check("5e. fewer packs than reach the active profile (Battery 3) keeps it in the table",
      again[1] and again[1].choice.get() == 3 and #(scr.rows or {}) == 3)
    rows = scr.rows or {}
    first = again
  end
  local c = cellsOf(rows[2])[1]
  check("5c. each pack is a capacity alone", c and c.number ~= nil and c.choice == nil)
  if first[2] and first[2].choice then
    first[2].choice.set(4)
    local w = wiz.lastWrite()
    check("5d. the one cell count is written", w and w.batteryCellCount == 4)
  end

  -- The note for a missing voltage source stays, after the mode line.
  forward(step)
  rows = scr.rows or {}
  check("6e. the voltage mode line", rows[2] and rows[2].note == T.modes[1])
  return failures - before
end

local function runVoltageMissing(pageSource)
  local before = failures
  local wiz, step = open(pageSource, {profileCells = true, mode = 3})
  forward(step); forward(step)
  scr.rows[1].choice.set(0)     -- voltage source: none
  forward(step); forward(step)
  local rows = scr.rows or {}
  check("6f. combined without a voltage source: the mode line, then the warning",
    rows[2] and rows[2].note == T.modes[3] and rows[3] and rows[3].note == T.sfVoltage)
  return failures - before
end

local function runDocs()
  local before = failures
  local doc = readFile(ROOT .. "/docs/pages/wizards/setup_wizard/esctelemetry.md")
  check("7a. esctelemetry.md: six screens", doc:find("six screens", 1, true) ~= nil)
  check("7b. esctelemetry.md: the sources on one screen", doc:find("Screen 4: the voltage and current source", 1, true) ~= nil)
  check("7c. esctelemetry.md: the number of packs", doc:find("Different packs", 1, true) ~= nil)
  return failures - before
end

local function runAll(pageSource)
  return runProfileCells(pageSource) + runLegacyCells(pageSource) + runVoltageMissing(pageSource)
end

local page = readFile(PAGE)
powerSource = readFile(POWER)

if not SELF_TEST then
  local n = runAll(page) + runDocs()
  if n == 0 then
    print("OK  Setup Wizard power screens: one sources card, the batteries table, the SmartFuel line (" .. checks .. " checks)")
    os.exit(0)
  end
  os.exit(1)
end

-- ── self-test ─────────────────────────────────────────────────────────

local ok = true
local function mutant(name, src, ps)
  failures, checks = 0, 0
  powerSource = ps
  local caught = runAll(src)
  if caught > 0 then
    print("ok    mutant red: " .. name .. " (" .. caught .. " failed checks)")
  else
    print("FAIL  mutant passed: " .. name)
    ok = false
  end
end

local keepless, n1 = page:gsub("if n < packCount then pw%.keepFrom%(n%) end", "")
local floorless, n3 = page:gsub("if active and n < active %+ 1 then n = active %+ 1 end", "")
local sfless, n2 = page:gsub('{note = SF_MODE_TEXT%[pw%.mode%(%)%] or "", plain = true},', "")
if n1 ~= 1 or n2 ~= 1 or n3 ~= 1 then
  print("FAIL  self-test: could not splice the mutants (" .. n1 .. ", " .. n2 .. ", " .. n3 .. ")")
  os.exit(1)
end
mutant("fewer packs keeps the edited values", keepless, readFile(POWER))
mutant("no line under the SmartFuel choice", sfless, readFile(POWER))
mutant("fewer packs can drop the active profile", floorless, readFile(POWER))
if ok then
  print("OK  self-test: every mutant goes red")
  os.exit(0)
end
os.exit(1)
