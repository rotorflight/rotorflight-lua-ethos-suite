-- Behaviour check for #2939 (part of #2356): the in-flight tuning function table, the channel
-- geometry, and the derivation of the tunable set from the board's own adjustment slots.
--
-- Run it (from the repository root):
--     lua5.4 bin/inflight/verify_inflight.lua
--     lua5.4 bin/inflight/verify_inflight.lua --self-test
--
-- What it pins:
--   A. the function table: ids, groups, scopes, order, names, firmware and slot bounds;
--   B. the geometry: bank parking values, row windows, Var value to microseconds (5.12 us per
--      percent, measured on the Ethos 26.2.2 simulator, #2938), receiver map fields;
--   C. the derivation (lib/inflight_slots.lua) against what the firmware does with a slot
--      (fc/rc_adjustments.c, fc/rc_modes.h): slots that block tuning, one-channel slots, always-on
--      slots, refused banks, cells two slots share;
--   D. the tuning list: group order, entry order, flight list, absent cells, Cyclic and Other.
-- Most cases are ported from the EdgeTX suite's bin/dashboard/verify_inflight_foreign_slots.lua
-- and verify_inflight_groups.lua.
--
-- The names are resolved from bin/i18n/json/en.json, as the deploy step resolves @i18n tags.
--
-- --self-test loads two mutants (the bank parking test removed, the blocking-slot refusal removed)
-- and requires the checks that guard them to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local FUNCTIONS_SRC = ROOT .. "/src/rfsuite/lib/inflight_functions.lua"
local SLOTS_SRC = ROOT .. "/src/rfsuite/lib/inflight_slots.lua"
local EN_JSON = ROOT .. "/bin/i18n/json/en.json"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

-- The English strings of widgets.inflight, read from the locale source the build uses.
local EN = {}
do
  local text = readFile(EN_JSON)
  local from = text:find('\n    "inflight": {', 1, true)
  assert(from, "widgets.inflight is missing from bin/i18n/json/en.json")
  local to = text:find("\n    }", from + 1, true) or #text
  for key, value in text:sub(from, to):gmatch('"([%w_]+)": {\n%s*"english": "(.-)",\n') do
    EN[key] = value
  end
end
local function resolve(source)
  return (source:gsub("@i18n%(widgets%.inflight%.([%w_]+)%)@", function(key)
    return assert(EN[key], "no English text for widgets.inflight." .. key)
  end))
end

local failures, checks = 0, 0
local silent = false
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    if not silent then print("FAIL  " .. label .. (detail and ("  -- " .. detail) or "")) end
  end
end

local function load(functionsSource, slotsSource)
  package.loaded["rfsuite.lib.inflight_functions"] = nil
  package.loaded["rfsuite.lib.inflight_slots"] = nil
  local Functions = assert(_G.load(resolve(functionsSource), "@inflight_functions.lua", "t"))()
  package.loaded["rfsuite.lib.require"] = function(name)
    if name == "lib/inflight_functions.lua" then return Functions end
    error("unexpected require: " .. tostring(name))
  end
  local Slots = assert(_G.load(slotsSource, "@inflight_slots.lua", "t"))()
  return Functions, Slots
end

-- The standard set (bank -> row -> function id), the layout the suggested-functions writer (#2942)
-- puts on the board. Used here as a board fixture only.
local STANDARD_SET = {
  [1] = {14, 18, 22, 49, 27, 26},
  [2] = {15, 19, 23, 50, 28, 29},
  [3] = {16, 20, 24, 51, 39, 40},
  [4] = {17, 21, 25, 52, 66, 75},
  [5] = {59, 60, 54, 55, 61, 63},
  [6] = {56, 57, 58, 48, 80, 53},
}

local function runTests(F, S)
  local BANK, VALUE = 11, 12
  local BANK_FIELD, VALUE_FIELD = F.wireToAuxField(BANK), F.wireToAuxField(VALUE)
  local FOREIGN_FIELD, OTHER_FIELD = 3, 4 -- channels 9 and 10
  local SLOT = 40 -- outside the standard set's slots 3 to 38

  -- The standard set on the bank and value channels: slot 3 + n, bank-major.
  local function board(extra, mutate)
    local records, n = {}, 0
    for bank = 1, 6 do
      local band = F.REFERENCE_BANDS[bank]
      for row = 1, 6 do
        local inc = F.REFERENCE_ROW_WINDOWS[row]
        local fn = F.byId(STANDARD_SET[bank][row])
        records[3 + n] = {adjFunction = fn.id, enaChannel = BANK_FIELD, enaRange = {start = band.min, ["end"] = band.max},
          adjChannel = VALUE_FIELD, adjRange1 = {start = 3000 - inc.max, ["end"] = 3000 - inc.min},
          adjRange2 = {start = inc.min, ["end"] = inc.max}, adjMin = fn.min, adjMax = fn.max, adjStep = 5}
        n = n + 1
      end
    end
    records[SLOT] = extra
    if mutate then mutate(records) end
    return records
  end
  local function slot(fields)
    local record = {adjFunction = 5, enaChannel = FOREIGN_FIELD, enaRange = {start = 1300, ["end"] = 1700},
      adjChannel = VALUE_FIELD, adjRange1 = {start = 1000, ["end"] = 1100}, adjRange2 = {start = 1900, ["end"] = 2000},
      adjMin = 0, adjMax = 200, adjStep = 1}
    for key, value in pairs(fields or {}) do record[key] = value end
    return record
  end
  local function derive(records) return S.deriveSet(records, nil, BANK, VALUE) end

  -- A. The function table ---------------------------------------------------------------------
  local seen, count = {}, 0
  for id in F.functionIds() do
    count = count + 1
    seen[id] = (seen[id] or 0) + 1
  end
  local dup = false
  for _, n in pairs(seen) do if n > 1 then dup = true end end
  check("A1. 82 functions, each id once", count == 82 and not dup, "count=" .. count)
  check("A2. ids 30 and 31 (no ADJ_ENTRY in 4.6 firmware) are absent", seen[30] == nil and seen[31] == nil)
  local ungrouped = {}
  for id in F.functionIds() do
    if not F.SELECTORS[id] and F.groupOf(id) == #F.GROUPS then ungrouped[#ungrouped + 1] = id end
  end
  check("A3. every function but the profile selectors has a group of its own (not Other)", #ungrouped == 0,
    table.concat(ungrouped, ","))
  local function range(id) local fn = F.byId(id); return fn and (fn.min .. ".." .. fn.max .. "/" .. tostring(fn.fwMax)) end
  check("A3b. ranges: head speed 0..10000 (firmware 50000), stop gain 25..250, acc trim -300..300, rescue altitude 0..2500",
    range(80) == "0..10000/50000" and range(26) == "25..250/nil" and range(64) == "-300..300/nil"
      and range(41) == "0..2500/nil" and range(14) == "0..250/1000" and F.byId(30) == nil and F.byId(85) == nil,
    tostring(range(80)) .. " " .. tostring(range(26)) .. " " .. tostring(range(64)))
  check("A3d. firmware minimum 1 for RC rates 8..10 and cross coupling cutoff 63",
    F.byId(8).min == 1 and F.byId(9).min == 1 and F.byId(10).min == 1 and F.byId(63).min == 1 and F.byId(5).min == 0)
  check("A3h. the tuning list needs a readable version for 83 and 84; other ids do not",
    not F.entryKnownAvailable(83, "garbage") and not F.entryKnownAvailable(83, nil)
      and F.entryKnownAvailable(83, "4.7.0") and not F.entryKnownAvailable(83, "4.6.0")
      and F.entryKnownAvailable(80, nil) and not F.entryKnownAvailable(30, "4.7.0"))
  check("A3f. a version as a string ('4.7.0') works; an unreadable version counts the id for blocking",
    not F.entryAvailable(83, "4.6.0") and F.entryAvailable(83, "4.7.0") and F.entryAvailable(84, "4.7.1-dev")
      and F.entryAvailable(83, "garbage") and F.entryAvailable(83, nil) and F.entryAvailable(83, {}))
  local bounds = {[26] = {25, 250}, [39] = {0, 1000}, [41] = {0, 2500}, [47] = {25, 255}, [48] = {0, 250},
    [62] = {0, 200}, [64] = {-300, 300}, [78] = {0, 100}, [83] = {25, 200}}
  local boundsOk = true
  for id, b in pairs(bounds) do
    local fn = F.byId(id)
    if fn == nil or fn.min ~= b[1] or fn.max ~= b[2] then boundsOk = false end
  end
  check("A3g. bounds of nine functions as the firmware's ADJ_ENTRY (and MASTER_GAIN_MIN/MAX) give them", boundsOk)
  check("A3e. 83 and 84 need 4.7; without a version every id counts; 30 and 31 never count",
    not F.entryAvailable(83, {major = 4, minor = 6}) and F.entryAvailable(83, {major = 4, minor = 7})
      and F.entryAvailable(84, {major = 4, minor = 7}) and F.entryAvailable(83) and F.entryAvailable(80, {major = 4, minor = 6})
      and not F.entryAvailable(30) and not F.entryAvailable(31, {major = 5, minor = 0})
      and F.entryAvailable(120, {major = 4, minor = 6}))
  local g = F.groupOf
  check("A3c. groups: Cyclic 83, Roll 18, Pitch 14, Yaw 84, Governor 76, Rates 5, Filter 33, Cross 61, Rescue 39, Acc 64",
    g(83) == 1 and g(18) == 2 and g(14) == 3 and g(84) == 4 and g(76) == 5 and g(5) == 6 and g(33) == 7
      and g(61) == 8 and g(39) == 9 and g(64) == 10 and g(250) == 11 and g(1) == 11)
  check("A4. selectors are rate, PID, LED, OSD and battery profile",
    F.SELECTORS[1] and F.SELECTORS[2] and F.SELECTORS[3] and F.SELECTORS[4] and F.SELECTORS[82])
  check("A5. scopes: PID gain -> pid, rate -> rate, governor config -> none, head speed -> pid",
    F.scopeOf(14) == "pid" and F.scopeOf(5) == "rate" and F.scopeOf(76) == nil and F.scopeOf(80) == "pid")
  local o = F.parameterOrder
  check("A6. Roll P, I, D, F, B, O in that order",
    o(18) < o(19) and o(19) < o(20) and o(20) < o(21) and o(21) < o(57) and o(57) < o(60))
  check("A7. an unknown id is named by its number", F.nameOf(250) == "Function 250", F.nameOf(250))
  check("A8. a name starting with its group's title is shown without it",
    F.shortName(49) == "P-gain" and F.shortName(83) == "Master Gain" and F.shortName(26) == "CW Stop Gain",
    F.shortName(49) .. " | " .. F.shortName(83) .. " | " .. F.shortName(26))
  check("A9. a name not starting with its title stays whole", F.shortName(39) == "Rescue Climb Collective", F.shortName(39))
  check("A10. firmware range: PID gain 0..1000, head speed 0..50000, outside refused",
    F.inFirmwareRange(14, 1000) and not F.inFirmwareRange(14, 1001) and F.inFirmwareRange(80, 50000)
      and not F.inFirmwareRange(26, 24) and F.inFirmwareRange(999, -5))
  check("A11. a value outside the slot's adjMin..adjMax is out of bounds, unknown is not",
    F.outOfSlotBounds({adjMin = 10, adjMax = 200}, 600) and not F.outOfSlotBounds({adjMin = 10, adjMax = 200}, 10)
      and not F.outOfSlotBounds({adjMin = 10, adjMax = 200}, nil) and not F.outOfSlotBounds({}, 5))
  local fl = F.flightList("18, 57,x,0,2.5,250")
  check("A12. a flight list keeps positive whole ids only", fl[18] and fl[57] and fl[250] and not fl[0] and fl[2.5] == nil)

  -- B. Geometry -------------------------------------------------------------------------------
  local expected = {-98, -59, -29, 24, 63, 100}
  local same = true
  for i = 1, 6 do if F.REFERENCE_BAND_VALUES[i] ~= expected[i] then same = false end end
  check("B1. bank values park in the middle of each reference band", same,
    table.concat(F.REFERENCE_BAND_VALUES, ","))
  local inside = true
  for i = 1, 6 do
    local us = F.valueToUs(F.REFERENCE_BAND_VALUES[i])
    if us < F.REFERENCE_BANDS[i].min or us >= F.REFERENCE_BANDS[i].max then inside = false end
  end
  check("B2. every bank value lands inside its band", inside)
  check("B3. 5.12 us per percent, as measured on the simulator (50 -> 1756, -29 -> 1352, 100 -> 2012)",
    F.valueToUs(50) == 1756 and math.floor(F.valueToUs(-29) + 0.5) == 1352 and F.valueToUs(100) == 2012)
  local rowsOk = true
  for row = 1, 6 do
    local inc = F.REFERENCE_ROW_WINDOWS[row]
    local up = F.windowCode({start = inc.min, ["end"] = inc.max})
    local down = F.windowCode({start = 3000 - inc.max, ["end"] = 3000 - inc.min})
    if up == nil or down == nil or up <= 0 or down >= 0 then rowsOk = false
    else
      local us, usd = F.valueToUs(up), F.valueToUs(down)
      if us < inc.min or us >= inc.max or usd < 3000 - inc.max or usd >= 3000 - inc.min then rowsOk = false end
    end
  end
  check("B4. every reference row window has an increment and a decrement value inside it", rowsOk)
  check("B5. windows the firmware never reads have no bounds",
    F.windowBounds({start = 1500, ["end"] = 1500}) == nil and F.windowBounds({start = 870, ["end"] = 1000}) == nil
      and F.windowBounds({start = 2000, ["end"] = 2130}) == nil and F.windowBounds({start = 1600, ["end"] = 1500}) == nil)
  check("B6. an unreachable window has no step value (2100..2125 is past 2012 us)",
    F.windowCode({start = 2100, ["end"] = 2125}) == nil)
  check("B7. the documented row ladder is 90, 75, 60, 45, 30, 15",
    F.rowCode(1, true) == 90 and F.rowCode(6, true) == 15 and F.rowCode(3, false) == -60 and F.rowCode(7, true) == nil)
  check("B8. AUX fields 5 and 6 are CH11 and CH12, and back",
    F.auxToWireChannel(5) == 11 and F.auxToWireChannel(6) == 12 and BANK_FIELD == 5 and VALUE_FIELD == 6)
  local map = {aux1 = 10, aux2 = 5, aux3 = 6}
  check("B9. fields 0..2 go through the receiver map, 3 and up are the identity",
    F.auxToWireChannel(0, map) == 11 and F.wireToAuxField(11, map) == 0 and F.auxToWireChannel(3, map) == 9
      and F.wireToAuxField(9, map) == 3 and F.wireToAuxField(6, {aux1 = 10, aux2 = 11, aux3 = 12}) == nil
      and F.auxToWireChannel(13) == nil)
  local partial = {aux1 = 3}
  local partialOk = F.wireToAuxField(4, partial) == 0 and F.wireToAuxField(7, partial) == 1
    and F.wireToAuxField(6, partial) == nil and F.wireToAuxField(8, partial) == 2
  for field = 0, 12 do
    if F.wireToAuxField(F.auxToWireChannel(field, partial), partial) ~= field then partialOk = false end
  end
  check("B9c. a partial receiver map: remapped fields answer through the map, the others keep their defaults",
    partialOk, "CH6 with aux1=3 must be unreachable, CH7 must be field 1")
  check("B11. usToBand is half-open: 1100 is the second reference band",
    F.usToBand(1100, F.REFERENCE_BANDS) == 2 and F.usToBand(1099, F.REFERENCE_BANDS) == 1)
  -- Without a map, fields 0..2 are the default order (CH6..CH8), so the inverse finds them too.
  local roundTrip = true
  for field = 0, 12 do
    if F.wireToAuxField(F.auxToWireChannel(field)) ~= field then roundTrip = false end
  end
  check("B9b. with no receiver map, every AUX field round-trips through its wire channel", roundTrip
    and F.wireToAuxField(6) == 0 and F.wireToAuxField(5) == nil)
  check("B10. a raw channel reading of 512 is 1756 us", F.channelRawToUs(512) == 1756 and F.channelRawToUs(5000) == nil)

  -- C. Derivation -----------------------------------------------------------------------------
  local control, controlSkipped, controlConflict = derive(board(nil))
  check("C1. control: the standard set derives 36 cells, none skipped, none refusing",
    control ~= nil and control.placed == 36 and #controlSkipped == 0 and controlConflict == nil,
    "placed=" .. tostring(control and control.placed))
  local bankOk = control ~= nil
  for i = 1, 6 do if not control or control.bankValues[i] ~= expected[i] then bankOk = false end end
  check("C2. the board's six bands park at the reference values", bankOk)
  check("C3. row 1 is the outermost increment window",
    control ~= nil and control.set[1][1] == 14 and control.rowValues[1][1].up ~= nil
      and F.valueToUs(control.rowValues[1][1].up) >= 1925)

  -- C4..C7: a slot that touches the pair in part refuses the whole set and is named.
  local d, skipped, conflict = derive(board(slot({})))
  check("C4. a value-channel slot with a foreign enable refuses the set and names slot " .. SLOT,
    d == nil and conflict == SLOT and #skipped == 0, "conflict=" .. tostring(conflict))
  check("C5. a slot with function 0 refuses nothing", derive(board(slot({adjFunction = 0}))) ~= nil)
  check("C6. a foreign enable window the firmware never reads refuses nothing",
    derive(board(slot({enaRange = {start = 1500, ["end"] = 1500}}))) ~= nil)
  local function refuses(fields) return select(3, derive(board(slot(fields)))) == SLOT end
  local function ignored(fields)
    local r, sk, c = derive(board(slot(fields)))
    return r ~= nil and c == nil and #sk == 0
  end
  check("C7. a bank-channel slot reading a foreign channel refuses the set",
    refuses({enaChannel = BANK_FIELD, adjChannel = FOREIGN_FIELD}))
  check("C8. a slot with the two roles swapped refuses the set", refuses({enaChannel = VALUE_FIELD, adjChannel = BANK_FIELD}))
  check("C9. an always-on slot reading the bank channel refuses the set", refuses({enaChannel = 255, adjChannel = BANK_FIELD}))
  check("C10. a slot enabled by the value channel reading another channel refuses the set",
    refuses({enaChannel = VALUE_FIELD, adjChannel = OTHER_FIELD}))
  check("C11. a slot enabled elsewhere reading the bank channel refuses the set", refuses({adjChannel = BANK_FIELD}))
  check("C12. a slot with both channels elsewhere refuses nothing", ignored({adjChannel = OTHER_FIELD}))

  -- C13..C20: one channel doing both jobs steps only where its enable and step windows overlap.
  check("C13. a value-channel-only slot whose enable window holds no step window refuses nothing",
    ignored({enaChannel = VALUE_FIELD}))
  check("C14. ... and one whose enable window overlaps a step window refuses the set",
    refuses({enaChannel = VALUE_FIELD, adjRange1 = {start = 1600, ["end"] = 1700}}))
  check("C15. a step window starting where the enable window ends shares no value (half-open)",
    ignored({enaChannel = VALUE_FIELD, adjRange2 = {start = 1700, ["end"] = 1800}}))
  check("C16. control: a step window starting 5 us inside the enable window refuses the set",
    refuses({enaChannel = VALUE_FIELD, adjRange2 = {start = 1695, ["end"] = 1800}}))
  check("C17. a bank-channel-only slot overlapping its step window refuses the set",
    refuses({enaChannel = BANK_FIELD, adjChannel = BANK_FIELD, adjRange2 = {start = 1500, ["end"] = 2000}})
      and ignored({enaChannel = BANK_FIELD, adjChannel = BANK_FIELD}))
  local function continuous(adjMin, adjMax, start)
    return {enaChannel = VALUE_FIELD, adjStep = 0, adjRange1 = {start = start, ["end"] = start + 200},
      adjMin = adjMin, adjMax = adjMax}
  end
  check("C18. a one-channel continuous slot whose margin (20 us) reaches its enable window refuses",
    refuses(continuous(0, 5, 1715)))
  check("C19. ... with a margin (16 us) ending exactly at the window it refuses nothing (exclusive bound)",
    ignored(continuous(0, 6, 1715)))
  check("C20. a continuous slot with no value width still sets its parameter to adjMin when enabled, so it refuses the set",
    refuses(continuous(7, 7, 1400)))
  check("C20b. ... unless its enable window is never read, which leaves it inactive",
    ignored({enaChannel = VALUE_FIELD, adjStep = 0, adjMin = 7, adjMax = 7, enaRange = {start = 1500, ["end"] = 1500}}))

  -- C21..C24: always-on slots on the value channel fire in every bank.
  local upUs = F.valueToUs(control.rowValues[1][1].up)
  local start = 5 * math.ceil(upUs / 5) + 10
  local function alwaysCont(adjMin, adjMax)
    return slot({enaChannel = 255, adjStep = 0, adjRange1 = {start = start, ["end"] = start + 200},
      adjRange2 = {start = 1500, ["end"] = 1500}, adjMin = adjMin, adjMax = adjMax})
  end
  local wide = derive(board(alwaysCont(0, 5)))
  check("C21. an increment value inside a continuous always-on slot's margin is refused",
    wide ~= nil and wide.rowValues[1][1].up == nil)
  local narrow = derive(board(alwaysCont(0, 1000)))
  check("C22. control: the same value outside a 5 us margin stays available",
    narrow ~= nil and narrow.rowValues[1][1].up ~= nil)
  local second = 5 * math.floor(upUs / 5)
  local unread = derive(board(slot({enaChannel = 255, adjStep = 0, adjRange1 = {start = 900, ["end"] = 950},
    adjRange2 = {start = second, ["end"] = second + 5}, adjMin = 0, adjMax = 1000})))
  check("C23. a continuous slot's second range is never read", unread ~= nil and unread.rowValues[1][1].up ~= nil)
  local held, heldSkipped = derive(board(slot({enaChannel = 255, adjStep = 1, adjRange1 = {start = 1500, ["end"] = 1500},
    adjRange2 = {start = second, ["end"] = second + 5}})))
  check("C24. a stepped always-on slot refuses its row and is counted as skipped",
    held ~= nil and held.rowValues[1][1].up == nil and heldSkipped[1] == SLOT)

  -- C25..C27: banks and cells the surface cannot drive.
  local overlap, overlapSkipped = derive(board(nil, function(records)
    for n = 33, 38 do records[n].enaRange = {start = 1340, ["end"] = 1360} end -- bank 6 moved inside bank 3
  end))
  check("C25. two banks whose middles fall in each other's window are both refused, their 12 slots skipped",
    overlap ~= nil and overlap.bankValues[3] == nil and overlap.bankValues[4] == nil and #overlapSkipped == 12
      and overlap.bankValues[1] ~= nil and overlap.placed == 24,
    "skipped=" .. tostring(overlapSkipped and #overlapSkipped) .. " placed=" .. tostring(overlap and overlap.placed))
  local cont, contSkipped = derive(board(slot({enaChannel = BANK_FIELD, enaRange = {start = 900, ["end"] = 1100},
    adjStep = 0})))
  check("C26. a continuous slot on a bank's own window refuses that bank",
    cont ~= nil and cont.bankValues[1] == nil and #contSkipped == 7 and cont.bankValues[2] ~= nil,
    "skipped=" .. tostring(contSkipped and #contSkipped))
  local shared = derive(board(nil, function(records)
    local copy = {}
    for k, v in pairs(records[3]) do copy[k] = v end
    copy.adjFunction = 83
    records[SLOT] = copy -- a second slot on bank 1 row 1's windows
  end))
  check("C27. a cell two slots share is stepped in neither direction",
    shared ~= nil and shared.set[1][1] == 14 and shared.rowValues[1][1].up == nil and shared.rowValues[1][1].down == nil)
  check("C28. a board with nothing on the pair derives no set", derive({}) == nil and derive(board(nil, function(r)
    for n = 3, 38 do r[n].enaChannel = OTHER_FIELD; r[n].adjChannel = OTHER_FIELD end end)) == nil)

  -- C29: sliced derivation gives the same answer as the whole one.
  local work = S.newDerivation(board(nil), nil, BANK, VALUE)
  local done, result, slices = false, nil, 0
  repeat
    done, result = S.deriveStep(work, 4)
    slices = slices + 1
  until done or slices > 200
  check("C29. a derivation in slices of 4 gives the same 36 cells", result ~= nil and result.placed == 36 and slices > 10,
    "slices=" .. slices)

  -- C30..C32: every usable slot is placed or counted as skipped. Past the six banks or the six rows a
  -- slot cannot be stepped, and it must not vanish from the count.
  local USABLE = 37 -- the standard board's 36 cells plus the one extra stepped slot below
  local function plusSlot(fields)
    return board(slot(fields))
  end
  local function countOf(result, skipped)
    return ((result and result.placed) or 0) + #skipped
  end
  local seventhBankFields = {enaChannel = BANK_FIELD, enaRange = {start = 1450, ["end"] = 1500},
    adjChannel = VALUE_FIELD, adjRange1 = {start = 1000, ["end"] = 1100}, adjRange2 = {start = 1925, ["end"] = 1975},
    adjStep = 5}
  local seventhBank, seventhBankSkipped = derive(plusSlot(seventhBankFields))
  check("C30. a seventh enable window is counted as skipped, not dropped",
    seventhBank ~= nil and countOf(seventhBank, seventhBankSkipped) == USABLE,
    "placed + skipped = " .. tostring(countOf(seventhBank, seventhBankSkipped)))
  -- Banks are taken in rising microseconds, six of them. The new window (1450..1500) lies between the
  -- standard ones, so the highest standard bank (bank 6, slots 33 to 38) is the one that falls out, and
  -- all six of its slots are counted as skipped.
  check("C31. the six slots of the highest enable window (bank 6, slots 33 to 38) are counted as skipped",
    seventhBankSkipped ~= nil and #seventhBankSkipped == 6 and seventhBankSkipped[1] == 33
      and seventhBankSkipped[6] == 38,
    tostring(seventhBankSkipped and seventhBankSkipped[1]))
  local seventhRowFields = {enaChannel = BANK_FIELD, enaRange = {start = 900, ["end"] = 1100},
    adjChannel = VALUE_FIELD, adjRange1 = {start = 1000, ["end"] = 1100}, adjRange2 = {start = 2000, ["end"] = 2050},
    adjStep = 5}
  local seventhRow, seventhRowSkipped = derive(plusSlot(seventhRowFields))
  check("C32. a seventh increment window leaves one row unplaced, counted as skipped",
    seventhRow ~= nil and countOf(seventhRow, seventhRowSkipped) == USABLE and #seventhRowSkipped >= 1,
    "placed + skipped = " .. tostring(countOf(seventhRow, seventhRowSkipped)))

  -- C33: a budgeted cross-check gives the same answer as the whole one, cell windows and all.
  local function sameRows(a, b)
    if a == nil or b == nil then return false end
    for bank = 1, 6 do
      for row = 1, 6 do
        local x = a.rowValues[bank] and a.rowValues[bank][row]
        local y = b.rowValues[bank] and b.rowValues[bank][row]
        if (x == nil) ~= (y == nil) then return false end
        if x and (x.up ~= y.up or x.down ~= y.down) then return false end
      end
    end
    return true
  end
  local function sliced(records, budget)
    local work = S.newDerivation(records, nil, BANK, VALUE)
    local done, result, guard = false, nil, 0
    repeat
      done, result = S.deriveStep(work, budget)
      guard = guard + 1
    until done or guard > 5000
    return result, guard
  end
  local refusing = board(slot({enaChannel = 255, adjChannel = VALUE_FIELD, adjStep = 1, adjRange1 = {start = 1500, ["end"] = 1500},
    adjRange2 = {start = second, ["end"] = second + 5}}))
  local wholeRefusing = derive(refusing)
  local slicedRefusing, guardRefusing = sliced(refusing, 1)
  check("C33. one-unit slices give the same cross-check as the whole derivation (control board)",
    sameRows(control, sliced(board(nil), 1)) and guardRefusing < 5000)
  check("C34. one-unit slices give the same refusal as the whole derivation (always-on board)",
    wholeRefusing ~= nil and slicedRefusing ~= nil and sameRows(wholeRefusing, slicedRefusing)
      and wholeRefusing.rowValues[1][1].up == nil and slicedRefusing.rowValues[1][1].up == nil,
    "guard=" .. guardRefusing)

  -- C35..C41: resting centre, no-entry ids, collapsed ranges, bank places, shared cells, edge margin.
  local restBank, _, restBankConflict = derive(board(slot({enaChannel = BANK_FIELD, enaRange = {start = 900, ["end"] = 1100},
    adjChannel = VALUE_FIELD, adjRange1 = {start = 1450, ["end"] = 1550}})))
  check("C35. a stepped window holding the resting centre (1500) refuses its bank and no other",
    restBank ~= nil and restBankConflict == nil and restBank.bankValues[1] == nil and restBank.bankValues[2] ~= nil,
    "bank1=" .. tostring(restBank and restBank.bankValues[1]))
  local _, _, restConflict = derive(board(slot({enaChannel = 255, adjChannel = VALUE_FIELD, adjStep = 1,
    adjRange1 = {start = 1450, ["end"] = 1550}, adjRange2 = {start = 1900, ["end"] = 2000}})))
  check("C36. an always-on stepped window holding the resting centre names its slot and offers no set",
    restConflict == SLOT, tostring(restConflict))
  local _, _, noEntryConflict = derive(board(slot({adjFunction = 30, enaChannel = FOREIGN_FIELD})))
  check("C37. function 30 has no adjustment entry in the firmware, so a slot naming it refuses nothing",
    noEntryConflict == nil and derive(board(slot({adjFunction = 31, enaChannel = FOREIGN_FIELD}))) ~= nil)
  check("C38. a continuous slot with a collapsed first range but a value width leaves the set alone",
    ignored({enaChannel = VALUE_FIELD, adjStep = 0, adjMin = 0, adjMax = 250, adjRange1 = {start = 1500, ["end"] = 1500}}))
  local unreadBank = derive(board(slot({enaChannel = BANK_FIELD, enaRange = {start = 1500, ["end"] = 1500},
    adjChannel = VALUE_FIELD})))
  check("C39. a slot whose enable window the firmware never reads takes no bank place",
    ignored({enaChannel = BANK_FIELD, enaRange = {start = 1500, ["end"] = 1500}, adjChannel = VALUE_FIELD})
      and unreadBank ~= nil and unreadBank.bankValues[6] ~= nil)
  local _, sharedSkipped = derive(board(nil, function(records)
    local copy = {}
    for k, v in pairs(records[3]) do copy[k] = v end
    copy.adjFunction = 83
    records[SLOT] = copy
  end))
  local sharedHit = false
  for _, n in ipairs(sharedSkipped or {}) do if n == SLOT then sharedHit = true end end
  check("C40. a second slot on an occupied cell is counted as skipped", sharedHit)
  local marginSet = derive(board(slot({enaChannel = BANK_FIELD, enaRange = {start = 1001, ["end"] = 1010},
    adjChannel = VALUE_FIELD})))
  local sharedDown = derive(board(nil, function(records)
    local copy = {}
    for k, v in pairs(records[3]) do copy[k] = v end
    copy.adjFunction = 83
    copy.adjRange1 = {start = 1200, ["end"] = 1250} -- same increment window, a different decrement window
    records[SLOT] = copy
  end))
  check("C42. two slots sharing an increment window leave their cell with neither direction",
    sharedDown ~= nil and sharedDown.rowValues[1][1].up == nil and sharedDown.rowValues[1][1].down == nil,
    "down=" .. tostring(sharedDown and sharedDown.rowValues[1][1].down))
  check("C41. a parked value 2 us outside a neighbouring window refuses its bank (edge margin)",
    marginSet ~= nil and marginSet.bankValues[1] == nil, "bank1=" .. tostring(marginSet and marginSet.bankValues[1]))

  -- C43..C44: master gains 83 and 84 are not in 4.6.0; a slot naming one counts only from 4.7.
  local function deriveFw(records, fw) return S.deriveSet(records, nil, BANK, VALUE, fw) end
  local cyc = {enaChannel = FOREIGN_FIELD, adjFunction = 83}
  local set46, _, cycOn46 = deriveFw(board(slot(cyc)), {major = 4, minor = 6})
  local _, _, cycOn47 = deriveFw(board(slot(cyc)), {major = 4, minor = 7})
  check("C43. on 4.6 a slot naming master gain 83 is ignored; on 4.7 it refuses the set like any foreign slot",
    cycOn46 == nil and cycOn47 == SLOT and set46 ~= nil and set46.placed == 36,
    tostring(cycOn46) .. " / " .. tostring(cycOn47) .. " placed=" .. tostring(set46 and set46.placed))
  check("C44. without a version the slot counts, as before",
    select(3, S.deriveSet(board(slot(cyc)), nil, BANK, VALUE)) == SLOT)

  -- C45..C48: the receiver map, the rest position on the increase side, the cross-check on a decrease.
  local map = {aux1 = 8, aux2 = 9, aux3 = 10} -- CH11 is field 2 and CH12 field 6 through this map
  local bf, vf = F.wireToAuxField(BANK, map), F.wireToAuxField(VALUE, map)
  local mappedRecords, mn = {}, 0
  for bank = 1, 6 do
    for row = 1, 6 do
      local band, inc, fn = F.REFERENCE_BANDS[bank], F.REFERENCE_ROW_WINDOWS[row], F.byId(STANDARD_SET[bank][row])
      mappedRecords[3 + mn] = {adjFunction = fn.id, enaChannel = bf, enaRange = {start = band.min, ["end"] = band.max},
        adjChannel = vf, adjRange1 = {start = 3000 - inc.max, ["end"] = 3000 - inc.min},
        adjRange2 = {start = inc.min, ["end"] = inc.max}, adjMin = fn.min, adjMax = fn.max, adjStep = 5}
      mn = mn + 1
    end
  end
  local mapped, mappedSkipped = S.deriveSet(mappedRecords, map, BANK, VALUE)
  check("C45. a board read through a receiver map derives the same 36 cells, nothing skipped",
    mapped ~= nil and mapped.placed == 36 and #mappedSkipped == 0 and mapped.bankValues[1] == control.bankValues[1],
    "placed=" .. tostring(mapped and mapped.placed) .. " skipped=" .. #mappedSkipped)
  local restUp = derive(board(slot({enaChannel = BANK_FIELD, enaRange = {start = 900, ["end"] = 1100},
    adjChannel = VALUE_FIELD, adjRange1 = {start = 1000, ["end"] = 1100}, adjRange2 = {start = 1450, ["end"] = 1550}})))
  check("C46. a stepped window on the increase side holding the resting centre refuses its bank",
    restUp ~= nil and restUp.bankValues[1] == nil and restUp.bankValues[2] ~= nil)
  local crossDown = derive(board(slot({enaChannel = BANK_FIELD, enaRange = {start = 900, ["end"] = 1100},
    adjChannel = VALUE_FIELD, adjRange1 = {start = 1000, ["end"] = 1100}, adjRange2 = {start = 1900, ["end"] = 2000}})))
  check("C47. a foreign window holding a cell's decrease value clears that decrease",
    crossDown ~= nil and crossDown.set[1][1] == 14 and crossDown.rowValues[1][1].down == nil,
    "down=" .. tostring(crossDown and crossDown.rowValues[1][1].down))

  -- D. The tuning list ------------------------------------------------------------------------
  local groups, cells, missing = F.deriveGroups(control.set, control.rowValues, control.bankValues, nil)
  local ids = {}
  for i, g in ipairs(groups) do ids[i] = g.id end
  check("D1. standard groups in order: Roll, Pitch, Yaw, Governor, Cross Coupling, Rescue & Level",
    table.concat(ids, ",") == "roll,pitch,yaw,governor,cross,rescue", table.concat(ids, ","))
  local total = 0
  for _, g in ipairs(groups) do total = total + #g.entries end
  check("D2. all 36 cells are listed", total == 36 and #missing == 0, "total=" .. total)
  local roll = {}
  for i, e in ipairs(groups[1].entries) do roll[i] = e.id end
  check("D3. Roll lists P, I, D, F, B, O", table.concat(roll, ",") == "18,19,20,21,57,60", table.concat(roll, ","))
  check("D4. entries keep their bank and row and show the short name",
    groups[4].entries[1].id == 49 and groups[4].entries[1].name == "P-gain" and cells[1][4].id == 49)
  check("D5. governor carries PID and global scopes as a set", groups[4].scopes.pid == true)
  local fg, _, fmissing = F.deriveGroups(control.set, control.rowValues, control.bankValues, "18, 250")
  check("D6. a flight list keeps its parameters and names ids the board lacks",
    #fg == 1 and fg[1].id == "roll" and #fg[1].entries == 1 and fmissing[1] == 250)
  local kept, keptCells, keptMissing = F.filterGroups(groups, "57")
  check("D7. filtering the board's groups copies only the kept entries",
    #kept == 1 and kept[1].entries[1].id == 57 and kept[1].entries[1].index == 1 and keptCells[6][2].id == 57
      and #keptMissing == 0 and groups[1].entries[5].index == 5)
  local rv = {}
  for b, rows in pairs(control.rowValues) do
    rv[b] = {}
    for r, v in pairs(rows) do rv[b][r] = {up = v.up, down = v.down} end
  end
  rv[1][1] = {up = nil, down = rv[1][1].down}
  rv[1][2] = {}
  local partial = F.deriveGroups(control.set, rv, control.bankValues, nil)
  local seenIds, entry14 = {}, nil
  for _, g in ipairs(partial) do for _, e in ipairs(g.entries) do seenIds[e.id] = true; if e.id == 14 then entry14 = e end end end
  check("D8. a cell with one safe direction stays listed, one with none is absent",
    entry14 ~= nil and entry14.up == false and entry14.down == true and not seenIds[18])
  local set = {[1] = {83, 250, 2}}
  local extra = F.deriveGroups(set, nil, {[1] = 0}, nil, {major = 4, minor = 7})
  check("D9. Cyclic comes first with Cyclic Master Gain, an unknown id goes to Other, a selector is never listed",
    #extra == 2 and extra[1].id == "cyclic" and extra[2].id == "other" and extra[2].entries[1].id == 250
      and #extra[1].entries == 1)
  local refusedBank = {}
  for b, v in pairs(control.bankValues) do refusedBank[b] = v end
  refusedBank[1] = nil
  local fewer = F.deriveGroups(control.set, control.rowValues, refusedBank, nil)
  local fewerTotal = 0
  for _, g in ipairs(fewer) do fewerTotal = fewerTotal + #g.entries end
  check("D10. a refused bank contributes no entries", fewerTotal == 30, "total=" .. fewerTotal)
  -- D12: on 4.6 the Cyclic group and a flight-list entry for 83 are not offered; on 4.7 they are.
  local cycSet = {[1] = {83, 14}}
  local cycRows = {[1] = {[1] = {up = 40, down = -40}, [2] = {up = 30, down = -30}}}
  local g46 = F.deriveGroups(cycSet, cycRows, {[1] = 0}, nil, {major = 4, minor = 6})
  local g47 = F.deriveGroups(cycSet, cycRows, {[1] = 0}, nil, {major = 4, minor = 7})
  local _, _, miss46 = F.deriveGroups(cycSet, cycRows, {[1] = 0}, "83", {major = 4, minor = 6})
  local function hasCyclic(gs) for _, g in ipairs(gs) do if g.id == "cyclic" then return true end end return false end
  check("D12. the Cyclic group and a flight-list entry for 83 are absent on 4.6, present on 4.7",
    not hasCyclic(g46) and hasCyclic(g47) and #g46 == 1 and miss46[1] == 83,
    "cyclic46=" .. tostring(hasCyclic(g46)) .. " cyclic47=" .. tostring(hasCyclic(g47)))
  local gNone = F.deriveGroups(cycSet, cycRows, {[1] = 0}, nil, nil)
  check("D13. without a readable version the tuning list omits 83 (an unknown version is not 4.7)",
    not hasCyclic(gNone) and #gNone == 1, "groups=" .. #gNone)

  -- E: the grouping cases of the EdgeTX suite's bin/dashboard/verify_inflight_groups.lua that need no
  -- drive, ported on the same boards. The cases that drive the surface are not ported here.
  local eset = {{1, 82, 250, 5, 14, 4}, {64, 3, 2}}
  local ewin = {{{up = 5}, {up = 5}, {down = -5}, {up = 10}, {up = 15}, {up = 20}},
    {{up = 5}, {up = 10}, {up = 15}}}
  local egroups = F.deriveGroups(eset, ewin, {10, 20})
  check("E1. custom groups: pitch, rates, acc, other; unknown id in Other; selectors excluded",
    #egroups == 4 and egroups[1].id == "pitch" and egroups[2].id == "rates" and egroups[3].id == "acc"
      and egroups[4].id == "other", "groups=" .. #egroups)
  check("E2. unknown id 250 is listed under Other, and the rate scope is kept",
    egroups[4].entries[1].id == 250 and egroups[2].scopes.rate == true)
  ewin[1][3] = {}
  egroups = F.deriveGroups(eset, ewin, {10, 20})
  check("E3. a cell with no safe direction is absent", #egroups == 3)
  local ecyc = F.deriveGroups({{83, 18, 14}}, nil, {10}, nil, {major = 4, minor = 7})
  check("E4. Cyclic precedes Roll and Pitch when the firmware has its slot (4.7)",
    #ecyc == 3 and ecyc[1].id == "cyclic" and ecyc[1].entries[1].id == 83 and ecyc[2].id == "roll"
      and ecyc[3].id == "pitch")
  check("E5. Cyclic is absent without a driveable slot", F.groupOf(83) == 1 and egroups[1].id ~= "cyclic")
  local emissing
  egroups, _, emissing = F.deriveGroups(eset, ewin, {10, 20}, "5,250")
  check("E6. a flight list keeps its ids and reports the ones the board lacks",
    #egroups == 1 and egroups[1].id == "rates" and emissing[1] == 250)
  -- D11: a filtered group carries the scopes of the entries it keeps, not the board's, and the board's
  -- own groups are not changed by filtering.
  local mixed = F.deriveGroups({[1] = {49, 76}},
    {[1] = {[1] = {up = 40, down = -40}, [2] = {up = 30, down = -30}}}, {[1] = 0}, nil)
  local kept11 = F.filterGroups(mixed, "76")
  check("D11. a filtered group keeps only the scopes of the entries it retains",
    #kept11 == 1 and kept11[1].scopes.global == true and kept11[1].scopes.pid == nil
      and mixed[1].scopes.pid == true and mixed[1].scopes.global == true,
    "kept pid=" .. tostring(kept11[1] and kept11[1].scopes.pid) .. " board pid=" .. tostring(mixed[1].scopes.pid))
end

local functionsSource = readFile(FUNCTIONS_SRC)
local slotsSource = readFile(SLOTS_SRC)

if SELF_TEST then
  local function mutantGoesRed(label, source, needle, replacement)
    local i, j = source:find(needle, 1, true)
    local n, mutant = 0, source
    if i then mutant, n = source:sub(1, i - 1) .. replacement .. source:sub(j + 1), 1 end
    assert(n == 1, "self-test: the mutation for '" .. label .. "' did not apply")
    failures, checks, silent = 0, 0, true
    -- Red only when the intended checks fail. A crash (a syntax error in the mutant, or an error
    -- inside a check) is not a detection and does not count.
    local ok, err = pcall(function() runTests(load(functionsSource, mutant)) end)
    silent = false
    if not ok then print("        " .. tostring(err)) end
    local red = ok and failures > 0
    print((red and "ok    " or "FAIL  ") .. "self-test: " .. label .. " goes red (" .. failures .. " failed)")
    return red
  end
  local a = mutantGoesRed("no bank parking test", slotsSource,
    "local ok = us ~= nil and low ~= nil and us >= low + EDGE_US and us < high - EDGE_US and not work.restKeys[band.key]\n      if ok then",
    "local ok = true\n      if false then")
  local b = mutantGoesRed("no blocking-slot refusal", slotsSource,
    "          return true, nil, {}, slot\n        end\n      end\n    end\n    if #work.usable == 0",
    "        end\n      end\n    end\n    if #work.usable == 0")
  if not (a and b) then os.exit(1) end
  print("self-test passed")
  os.exit(0)
end

runTests(load(functionsSource, slotsSource))
print(string.format("%d in-flight function checks, %d failed", checks, failures))
if failures > 0 then os.exit(1) end
