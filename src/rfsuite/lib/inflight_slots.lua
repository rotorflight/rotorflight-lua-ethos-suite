-- In-flight tuning: which parameter the board's own adjustment slots let the tuning surface step,
-- and which slots stop tuning altogether (#2939, part of #2356).
--
-- Input is the slot table as the ground read decodes it (lib/msp_adjustments.lua, one record per
-- slot: adjFunction, enaChannel, enaRange, adjChannel, adjRange1, adjRange2, adjMin, adjMax,
-- adjStep), the receiver map, and the two channels the radio devotes to tuning (bank, value).
-- Output is the set: bank -> row -> function id, with the Var value that parks each bank and the
-- value-channel step for each row and direction, or the number of the slot that refuses tuning.
--
-- Nothing in this file talks to the radio or the flight controller; it can be run a slice at a
-- time under an instruction budget. Ported from the EdgeTX suite's
-- widgets/dashboard/inflight/prime.lua (deriveSet / newDerivation / deriveStep). The rules follow
-- what the firmware does with a slot (fc/rc_adjustments.c, processRcAdjustments; fc/rc_modes.h,
-- isRangeActive and isRangeUsable).
--
-- Not loaded at boot. Only the in-flight tuning code requires it.

if package.loaded["rfsuite.lib.inflight_slots"] then
  return package.loaded["rfsuite.lib.inflight_slots"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
-- The margin, in microseconds, that a bank's parked value and a foreign window's edge keep from each
-- other. Ethos sends channel values rounded to whole CRSF steps, so an exact comparison can read a
-- value on the wrong side of a window edge (on a simulated flight controller a value sent as 998 us was
-- read back as 999 us). The margin is a suggestion, not a measurement.
local EDGE_US = 3
local Functions = requireModule("lib/inflight_functions.lua")

local M = {}

-- The firmware's adjustment slot count (MAX_ADJUSTMENT_RANGE_COUNT), as lib/msp_adjustments.lua reads it.
M.SLOT_COUNT = 42

local function windowKey(window)
  if type(window) ~= "table" then return nil end
  local from = tonumber(window.start)
  local to = tonumber(window["end"])
  if from == nil or to == nil then return nil end
  return tostring(from) .. ":" .. tostring(to), from, to
end

-- The window a continuous slot sets its parameter in: its first range only, widened by
-- rangeMargin = MAX(5, rangeWidth / (valueWidth * 2)) on either side, and none if either width is
-- zero or less (fc/rc_adjustments.c). The firmware's lower bound is exclusive; it is taken as
-- inclusive here, one microsecond wider, since a row value is not a whole number of microseconds.
local function continuousWindow(record)
  local range = type(record.adjRange1) == "table" and record.adjRange1 or {}
  local lower, upper = tonumber(range.start), tonumber(range["end"])
  local valueWidth = (tonumber(record.adjMax) or 0) - (tonumber(record.adjMin) or 0)
  if lower == nil or upper == nil or upper <= lower or valueWidth <= 0 then return nil end
  local margin = math.max(5, math.floor((upper - lower) / (valueWidth * 2)))
  return lower - margin, upper + margin
end

-- Whether a slot whose enable and value share one channel can ever change its parameter. With one
-- channel both readings are the same value, so the slot steps only when its enable window overlaps
-- one of its step windows: either range of a stepped slot, the widened first range of a continuous
-- one. Every window is half open, as isRangeActive reads it.
local function sameChannelSteps(record)
  local enableLow, enableHigh = Functions.windowBounds(record.enaRange)
  if enableLow == nil then return false end
  local low, high, low2, high2
  if (tonumber(record.adjStep) or 0) > 0 then
    low, high = Functions.windowBounds(record.adjRange1)
    low2, high2 = Functions.windowBounds(record.adjRange2)
  else
    -- Here the exclusive lower bound is taken as it stands: the test asks whether one whole
    -- channel value lies in both windows, and the first one past that bound is one higher.
    low, high = continuousWindow(record)
    if low ~= nil then low = low + 1 end
  end
  return (low ~= nil and low < enableHigh and enableLow < high)
    or (low2 ~= nil and low2 < enableHigh and enableLow < high2)
end

--- The set the board is configured for, derived whole. Answers set, skipped, conflict:
--   set       nil when nothing usable came back or when a slot refuses tuning, else
--             {bands, bankValues, records, set, rowValues, placed}
--   skipped   1-based numbers of slots on the pair the surface cannot drive
--   conflict  the 1-based number of the slot that refuses tuning, numbered as the Adjustments
--             page numbers its ranges; nil when none does
function M.deriveSet(records, map, bankChannel, valueChannel, fw)
  local work = M.newDerivation(records, map, bankChannel, valueChannel, fw)
  if work == nil then return nil, {} end
  local done, result, skipped, conflict
  repeat
    done, result, skipped, conflict = M.deriveStep(work)
  until done
  return result, skipped, conflict
end

--- The same derivation, prepared to run a slice at a time (M.deriveStep with a budget).
--
-- The BANKS are the distinct enable windows of the usable slots, in rising microseconds: the order
-- a switch or a Var walks them in. The ROWS are the distinct INCREMENT windows, in FALLING
-- microseconds, so row 1 is the one furthest from centre. At most six of each are used.
function M.newDerivation(records, map, bankChannel, valueChannel, fw)
  if type(records) ~= "table" then return nil end
  return {
    records = records, map = map, fw = fw,
    bankCh = bankChannel, valueCh = valueChannel,
    phase = "scan", at = 0,
    usable = {}, usableSlot = {}, skipped = {}, alwaysWindows = {},
    bands = {}, bandSeen = {}, rows = {}, rowSeen = {},
    enableWindows = {}, enableSeen = {}, refusedBank = {}, restKeys = {},
    set = {}, rowValues = {}, cellRecord = {}, bankWindows = {}, cells = {}, placed = 0,
  }
end

--- One slice. Answers done, result, skipped, conflict; result is nil until the last slice. With a
-- `budget`, at most that many units of work are done before the slice returns not done.
function M.deriveStep(work, budget)
  if type(work) ~= "table" then return true, nil, {} end
  local taken = 0

  if work.phase == "scan" then
    -- Classify and collect in one walk. A slot is usable only when it steps (a continuous slot has
    -- no park position) and when both of its channels are the pair. A slot with both channels
    -- elsewhere belongs to a switch the pilot flies with and is left alone.
    while work.at < M.SLOT_COUNT do
      if budget ~= nil and taken >= budget then return false, nil, nil end
      work.at = work.at + 1
      taken = taken + 1
      local slot = work.at
      local record = work.records[slot]
      if type(record) == "table" and (tonumber(record.adjFunction) or 0) ~= 0
        and Functions.entryAvailable(record.adjFunction, work.fw) then
        local enableCh = Functions.auxToWireChannel(record.enaChannel, work.map)
        local valueCh = Functions.auxToWireChannel(record.adjChannel, work.map)
        -- The firmware runs a slot with enable field 255 whatever the enable channel carries.
        -- Fields 13..254 index past the channels the board has; treating them as always on is the
        -- safe superset.
        local alwaysOn = (tonumber(record.enaChannel) or 0) >= Functions.AUX_FIELD_COUNT
        -- A continuous slot whose value range has no width still runs. The firmware starts from the value
        -- it remembers and only constrains it to adjMin..adjMax, so it sets the parameter to adjMin once,
        -- when the remembered value differs (fc/rc_adjustments.c: :321 start from the cache, :364 width
        -- test, :374 constrain, :376 write on a change). On the pair it cannot be left out of the set, so
        -- it refuses the set and is named, as a foreign slot does. A collapsed first range with a value
        -- width leaves the remembered value alone unless it lies outside the range (not refused here).
        local valueWidth = (tonumber(record.adjMax) or 0) - (tonumber(record.adjMin) or 0)
        local continuousNoWidth = (tonumber(record.adjStep) or 0) <= 0 and valueWidth <= 0
        local onPair = valueCh == work.valueCh or valueCh == work.bankCh
          or (enableCh ~= nil and (enableCh == work.valueCh or enableCh == work.bankCh))
        if continuousNoWidth and onPair and (alwaysOn or Functions.windowBounds(record.enaRange) ~= nil) then
          return true, nil, {}, slot
        end
        -- An always-on stepped window that holds the channel's resting centre steps its parameter
        -- whatever the bank does, so no set is offered and the slot is named.
        if alwaysOn and valueCh == work.valueCh and (tonumber(record.adjStep) or 0) > 0
          and (Functions.windowHoldsRest(record.adjRange1) or Functions.windowHoldsRest(record.adjRange2)) then
          return true, nil, {}, slot
        end
        if alwaysOn and valueCh == work.valueCh then
          -- Fires in every bank. Its windows refuse the step directions they hold (phase "cross").
          work.skipped[#work.skipped + 1] = slot
          if (tonumber(record.adjStep) or 0) > 0 then
            for _, range in ipairs({record.adjRange1, record.adjRange2}) do
              local low, high = Functions.windowBounds(range)
              if low ~= nil then work.alwaysWindows[#work.alwaysWindows + 1] = {low = low, high = high, slot = record} end
            end
          else
            -- A continuous slot reads only its first range, widened.
            local low, high = continuousWindow(record)
            if low ~= nil then work.alwaysWindows[#work.alwaysWindows + 1] = {low = low, high = high, slot = record} end
          end
        elseif enableCh == work.bankCh and valueCh == work.valueCh and Functions.windowBounds(record.enaRange) ~= nil then
          -- Every enable window of the pair, stepped or continuous: the board runs each slot whose
          -- window holds the bank channel, and a continuous one then follows the value channel.
          -- The id is not checked against the table: a newer firmware can carry a function the
          -- table does not name yet, and it still fires.
          local enableKey = windowKey(record.enaRange)
          -- A stepped window holding the resting centre steps the bank's parameter while the bank is parked.
          if enableKey ~= nil and (tonumber(record.adjStep) or 0) > 0
            and (Functions.windowHoldsRest(record.adjRange1) or Functions.windowHoldsRest(record.adjRange2)) then
            work.restKeys[enableKey] = true
          end
          local continuous = (tonumber(record.adjStep) or 0) <= 0
          local seen = enableKey ~= nil and work.enableSeen[enableKey] or nil
          if seen ~= nil then
            if continuous then seen.continuous = true end
          elseif enableKey ~= nil then
            local low, high = Functions.windowBounds(record.enaRange)
            local window = {key = enableKey, low = low, high = high, continuous = continuous}
            work.enableSeen[enableKey] = window
            if low ~= nil then work.enableWindows[#work.enableWindows + 1] = window end
          end
          if not continuous then
            work.usable[#work.usable + 1] = record
            work.usableSlot[#work.usable] = slot
            local bandKey, bandFrom, bandTo = windowKey(record.enaRange)
            if bandKey ~= nil and work.bandSeen[bandKey] == nil then
              work.bandSeen[bandKey] = true
              work.bands[#work.bands + 1] = {key = bandKey, min = bandFrom, max = bandTo}
            end
            local rowKey, rowFrom, rowTo = windowKey(record.adjRange2)
            if rowKey ~= nil and work.rowSeen[rowKey] == nil then
              work.rowSeen[rowKey] = true
              work.rows[#work.rows + 1] = {key = rowKey, min = rowFrom, max = rowTo}
            end
          else
            work.skipped[#work.skipped + 1] = slot
          end
        elseif ((work.valueCh ~= nil and (valueCh == work.valueCh or enableCh == work.valueCh))
              or (work.bankCh ~= nil and (enableCh == work.bankCh or valueCh == work.bankCh)))
            and (alwaysOn or Functions.windowBounds(record.enaRange) ~= nil)
            and (alwaysOn or enableCh == nil or enableCh ~= valueCh or sameChannelSteps(record)) then
          -- A slot that can be enabled and touches the pair in any other arrangement: enabled by
          -- another switch while it reads the value channel, enabled in a bank while it reads
          -- another channel, or with the two roles swapped. The board would fire it beside the
          -- parameter the screen names, and the surface cannot hold its other channel still, so no
          -- set is offered and the slot is named. An enable window the firmware never reads never
          -- enables it, and a one-channel slot that can never step is left alone too.
          return true, nil, {}, slot
        end
      end
    end
    if #work.usable == 0 then return true, nil, work.skipped end
    work.phase = "order"
    return false, nil, nil
  end

  if work.phase == "order" then
    table.sort(work.bands, function(a, b)
      if a.min ~= b.min then return a.min < b.min end
      return a.max < b.max
    end)
    table.sort(work.rows, function(a, b)
      if a.min ~= b.min then return a.min > b.min end
      return a.max > b.max
    end)
    work.bandIndex, work.rowIndex = {}, {}
    work.outBands, work.bankValues = {}, {}
    for i = 1, #work.bands do
      if i > Functions.BANK_COUNT then break end
      work.bandIndex[work.bands[i].key] = i
      work.outBands[i] = {min = work.bands[i].min, max = work.bands[i].max}
      work.bankValues[i] = Functions.bandMidValue(work.outBands[i])
    end
    for i = 1, #work.rows do
      if i > Functions.ROW_COUNT then break end
      work.rowIndex[work.rows[i].key] = i
    end
    work.phase = "park"
    work.at = 0
    return false, nil, nil
  end

  if work.phase == "park" then
    -- A bank is offered only when the value that parks it enables that bank and no other. The
    -- middle of a window is clamped to the channel's travel, so a window past 2012 us is parked in
    -- whichever window holds 2012 us, and two overlapping windows can share their middle. The test
    -- is the firmware's own (start inclusive, end exclusive) against every enable window of the
    -- pair; a continuous slot on the bank's OWN window fails it as well. A bank that fails is
    -- refused, not moved: its slots count as skipped and its cells stay empty.
    while work.at < #work.outBands do
      if budget ~= nil and taken >= budget then return false, nil, nil end
      work.at = work.at + 1
      taken = taken + 1
      local bank = work.at
      local band = work.bands[bank]
      local value = work.bankValues[bank]
      local us = value ~= nil and Functions.valueToUs(value) or nil
      local low, high = Functions.windowBounds({start = band.min, ["end"] = band.max})
      local ok = us ~= nil and low ~= nil and us >= low + EDGE_US and us < high - EDGE_US and not work.restKeys[band.key]
      if ok then
        for i = 1, #work.enableWindows do
          local window = work.enableWindows[i]
          if (window.key ~= band.key or window.continuous) and us >= window.low - EDGE_US and us < window.high + EDGE_US then
            ok = false
            break
          end
        end
      end
      if not ok then
        work.bankValues[bank] = nil
        work.refusedBank[bank] = true
      end
    end
    work.phase = "place"
    work.at = 0
    return false, nil, nil
  end

  if work.phase == "place" then
    while work.at < #work.usable do
      if budget ~= nil and taken >= budget then return false, nil, nil end
      work.at = work.at + 1
      taken = taken + 1
      local record = work.usable[work.at]
      local bank = work.bandIndex[windowKey(record.enaRange) or ""]
      local row = work.rowIndex[windowKey(record.adjRange2) or ""]
      local refused = bank ~= nil and work.refusedBank[bank] == true
      if refused then
        work.skipped[#work.skipped + 1] = work.usableSlot[work.at]
        bank = nil
      elseif bank == nil or row == nil then
        -- A slot past the six banks or the six rows cannot be stepped, so it is counted as skipped. Its
        -- windows still enter the cross-check below when its bank is kept, because the board fires it too.
        work.skipped[#work.skipped + 1] = work.usableSlot[work.at]
      end
      if bank ~= nil then
        -- Both windows of every usable slot of the bank, placed or not: the cross-check has to
        -- see them all, because the board fires every slot whose window holds the value.
        local windows = work.bankWindows[bank] or {}
        work.bankWindows[bank] = windows
        local low, high = Functions.windowBounds(record.adjRange1)
        if low ~= nil then windows[#windows + 1] = {low = low, high = high, slot = record, down = true} end
        low, high = Functions.windowBounds(record.adjRange2)
        if low ~= nil then windows[#windows + 1] = {low = low, high = high, slot = record, down = false} end
      end
      if bank ~= nil and row ~= nil then
        work.set[bank] = work.set[bank] or {}
        -- The first slot names a cell it shares. Two slots on the same window pair are stepped
        -- BOTH by the board, so the cross-check refuses that step rather than guess.
        if work.set[bank][row] ~= nil then
          -- Two slots on one cell: the board steps both, so the cell names neither, in either direction.
          -- The cell keeps no direction, which takes it out of the groups whatever the two decrement
          -- windows are. The second slot is counted as skipped.
          if work.rowValues[bank] and work.rowValues[bank][row] then work.rowValues[bank][row] = {} end
          work.skipped[#work.skipped + 1] = work.usableSlot[work.at]
        else
          work.set[bank][row] = math.floor(tonumber(record.adjFunction) or 0)
          work.rowValues[bank] = work.rowValues[bank] or {}
          work.rowValues[bank][row] = {
            up = Functions.windowCode(record.adjRange2),
            down = Functions.windowCode(record.adjRange1),
          }
          work.cellRecord[bank] = work.cellRecord[bank] or {}
          work.cellRecord[bank][row] = record
          work.cells[#work.cells + 1] = {bank = bank, row = row}
          work.placed = work.placed + 1
        end
      end
    end
    if work.placed == 0 then return true, nil, work.skipped end
    work.phase = #work.alwaysWindows > 0 and "always" or "cross"
    work.at = 0
    return false, nil, nil
  end

  if work.phase == "always" then
    -- An always-on slot on the value channel fires in every bank: add its windows to each.
    while work.at < #work.alwaysWindows do
      if budget ~= nil and taken >= budget then return false, nil, nil end
      work.at, taken = work.at + 1, taken + 1
      for _, windows in pairs(work.bankWindows) do windows[#windows + 1] = work.alwaysWindows[work.at] end
    end
    work.phase, work.at = "cross", 0
    return false, nil, nil
  end

  if work.phase == "cross" then
    -- A value the board would read as a SECOND slot of the same bank is refused. The firmware
    -- fires every active slot whose window holds the value, decrement window first, so a value aimed
    -- at one window that also sits inside another would step two parameters at once.
    -- One unit per window compared. A cell with more windows than a slice allows is continued in the
    -- next slice from the window after the last one compared (work.win), so no slice exceeds its budget
    -- and no window is skipped.
    work.win = work.win or 0
    while work.at < #work.cells do
      local cell = work.cells[work.at + 1]
      local windows = work.bankWindows[cell.bank]
      local values = work.rowValues[cell.bank][cell.row]
      local own = work.cellRecord[cell.bank][cell.row]
      while work.win < #windows do
        if budget ~= nil and taken >= budget then return false, nil, nil end
        work.win, taken = work.win + 1, taken + 1
        local window = windows[work.win]
        local foreign = window.slot ~= own
        local usUp = values.up ~= nil and Functions.valueToUs(values.up) or nil
        local usDown = values.down ~= nil and Functions.valueToUs(values.down) or nil
        -- The slot's own increment window holds its increment value by construction; its own
        -- decrement window holding it is a decrement, because the board tests that one first.
        if usUp ~= nil and (foreign or window.down) and usUp >= window.low - EDGE_US and usUp < window.high + EDGE_US then
          values.up = nil
        end
        if usDown ~= nil and foreign and usDown >= window.low - EDGE_US and usDown < window.high + EDGE_US then
          values.down = nil
        end
      end
      work.at, work.win = work.at + 1, 0
    end
    return true, {bands = work.outBands, bankValues = work.bankValues, records = work.cellRecord,
                  set = work.set, rowValues = work.rowValues, placed = work.placed}, work.skipped
  end

  return true, nil, work.skipped
end

package.loaded["rfsuite.lib.inflight_slots"] = M
return M
