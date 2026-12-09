-- Main power lost: the flight pack is gone while the receiver still runs on backup power
-- (#2358). One test for both the audio alert (tasks/audio_events.lua) and the dashboard
-- footer banner (widgets/dashboard.lua). tasks/session.lua evaluates it on every telemetry
-- tick and publishes the result as session.mainPowerLost, so both read the same flag.
--
-- Three things have to be true together, and the second keeps a model whose pack is not
-- measured at all quiet: the pack reads as gone rather than merely low, it has read a real
-- voltage at some point this connection (the latch), and a BEC voltage is there beside it.
-- Without a BEC voltage there is no evidence anything is still powered.
--
-- "Gone" is decided three ways (#2840). An unplugged pack does not read 0 V at once: the
-- ESC's capacitors discharge slowly, and the reading follows them down through every
-- battery threshold. With only the 1.0 V test the pilot heard Low voltage and Battery empty
-- for that whole stretch, and Main power lost last.
--
--   1. Total voltage at or below THRESHOLD_VOLTS. The same number as the EdgeTX suite's
--      lib/audio.lua (MAIN_POWER_LOST_VOLTS); it needs nothing but the voltage.
--   2. Per cell at or below CELL_THRESHOLD_VOLTS, when the cell count is known. No flight
--      pack reaches 2.0 V per cell, not even under load, so nothing a discharge reaches
--      falls inside. It needs its own latch: the pack must have read a voltage that is
--      plausible for that cell count (CELL_PACK_SEEN_VOLTS per cell), so a cell count set
--      too high never turns a healthy pack into a lost one.
--   3. The unplug pattern: the pack voltage keeps falling while the current reads idle.
--      A pack only drops under load and recovers without it; capacitors that are
--      discharging drop with no current at all. See evaluateFall() below. Disarmed there
--      is no motor load, so a falling pack is a discharge whatever the current reads. Armed
--      (or arm state unknown) the pattern needs a current sensor that has shown a load this
--      connection: a model whose current reads 0 all the time would otherwise turn the sag
--      of a spool-up into a lost pack.
--
-- While the pattern is building up (before it is confirmed) evaluate() reports it as the
-- second result, `falling`, so the audio task can hold back Low voltage and Battery empty
-- until Main power lost has had its chance to speak first.

local main_power = {}

-- Below this voltage the pack counts as gone, not merely low.
main_power.THRESHOLD_VOLTS = 1.0
-- Below this voltage per cell the pack counts as gone, when the cell count is known.
main_power.CELL_THRESHOLD_VOLTS = 2.0
-- A pack has to read at least this per cell before the per-cell test applies at all.
main_power.CELL_PACK_SEEN_VOLTS = 3.0

-- The unplug pattern. The current has to read at or below IDLE_AMPS for the whole fall; a
-- rise of more than NOISE_VOLTS ends it (telemetry is often quantised to 0.1 V). A fall of
-- FALL_START_* below the highest reading of the stretch makes it `falling`.
-- It is confirmed as main power lost once the drop has reached FALL_CONFIRM_*, and a reading
-- after the confirm window lands more than NOISE_VOLTS below the lowest reading of that
-- window (#2855). The window is CONFIRM_SECONDS disarmed and CONFIRM_SECONDS_ARMED armed or
-- unknown, the longer one for a sag that takes more than a second to settle at a slower
-- telemetry cadence. A sag that has settled by then, and a one-step wobble of it, is not a
-- fall. If the arm state changes during a fall, the fall starts over: the window changes
-- length, and its baseline would come from the other one.
-- No new lowest reading for STALL_SECONDS ends a fall that is not confirmed yet: a
-- discharging capacitor keeps going down, a load sag levels out. A confirmed loss ends when
-- the voltage comes back RETURN_VOLTS above the lowest reading since, i.e. a pack is
-- plugged in again, or when the current reads above IDLE_AMPS: only a connected pack
-- supplies a load (#2855).
main_power.IDLE_AMPS = 1.0
main_power.NOISE_VOLTS = 0.15
main_power.FALL_START_VOLTS = 0.3
main_power.FALL_START_RATIO = 0.02
main_power.FALL_CONFIRM_VOLTS = 0.5
main_power.FALL_CONFIRM_RATIO = 0.05
main_power.CONFIRM_SECONDS = 1.0
main_power.CONFIRM_SECONDS_ARMED = 2.0
main_power.STALL_SECONDS = 2.0
main_power.RETURN_VOLTS = 1.0

-- The latch is per connection: it turns true once the pack has read a real voltage, and is
-- cleared when the link drops. Create one per owner and clear it with the connection
-- (main_power.resetLatch()).
function main_power.newLatch()
  local latch = {}
  main_power.resetLatch(latch)
  return latch
end

function main_power.resetLatch(latch)
  latch.packSeen = false
  latch.cellPackSeen = false
  latch.cells = nil
  -- The current has read a real load this connection, so an idle reading means idle.
  latch.currentSeen = false
  -- The unplug pattern: the highest reading of the current idle stretch and when it was
  -- read, the lowest since and when, when the fall started, the lowest reading of its
  -- confirm window, and whether it is confirmed.
  latch.anchorV = nil
  latch.anchorT = nil
  latch.lowV = nil
  latch.lowT = nil
  latch.fallSince = nil
  latch.fallLongWindow = nil
  latch.windowLowV = nil
  latch.unplugged = false
end

-- The voltage at or below which the pack counts as gone for this cell count. Without a
-- usable cell count it is THRESHOLD_VOLTS alone.
function main_power.threshold(cellCount)
  local cells = tonumber(cellCount)
  if cells == nil or cells <= 0 then return main_power.THRESHOLD_VOLTS end
  local perCell = cells * main_power.CELL_THRESHOLD_VOLTS
  if perCell > main_power.THRESHOLD_VOLTS then return perCell end
  return main_power.THRESHOLD_VOLTS
end

-- The voltage the pack has to read above to count as back after a loss: the per-cell line
-- once that test applies in this connection, THRESHOLD_VOLTS otherwise (#2855). A cell count
-- set too high never gets the per-cell test to apply, and a pack plugged back in below that
-- line would otherwise never be announced as back.
function main_power.backAboveVolts(latch, cellCount)
  if latch.cellPackSeen then return main_power.threshold(cellCount) end
  return main_power.THRESHOLD_VOLTS
end

local function startStretch(latch, voltage, now)
  latch.anchorV = voltage
  latch.anchorT = now
  latch.lowV = voltage
  latch.lowT = now
  latch.fallSince = nil
  latch.fallLongWindow = nil
  latch.windowLowV = nil
end

local function fallNeeded(anchor, volts, ratio)
  local relative = anchor * ratio
  if relative > volts then return relative end
  return volts
end

-- The unplug pattern, fed one reading at a time. Returns nothing; it updates
-- latch.unplugged and latch.fallSince.
local function evaluateFall(voltage, current, now, armed, latch)
  if current ~= nil and current > main_power.IDLE_AMPS then latch.currentSeen = true end

  if latch.unplugged then
    -- Confirmed: a pack coming back ends it, and so does a load. A confirmation needed the
    -- current at idle, so a reading that freezes at idle keeps that and cannot end it (#2855).
    if current ~= nil and current > main_power.IDLE_AMPS then
      latch.unplugged = false
      startStretch(latch, voltage, now)
      return
    end
    if voltage < latch.lowV then
      latch.lowV = voltage
      latch.lowT = now
    elseif voltage >= latch.lowV + main_power.RETURN_VOLTS then
      latch.unplugged = false
      startStretch(latch, voltage, now)
    end
    return
  end

  -- Not the pattern, start over from this reading: no clock, a real load, or armed without
  -- a current sensor that has proven it reads a load.
  local idle
  if armed == false then
    idle = current == nil or current <= main_power.IDLE_AMPS
  else
    idle = latch.currentSeen and current ~= nil and current <= main_power.IDLE_AMPS
  end
  if not idle or now == nil or latch.anchorV == nil then
    startStretch(latch, voltage, now)
    return
  end

  -- A rise ends the fall; a pack at rest recovers, it does not drop.
  if voltage > latch.lowV + main_power.NOISE_VOLTS then
    startStretch(latch, voltage, now)
    return
  end

  if voltage < latch.lowV then
    latch.lowV = voltage
    latch.lowT = now
  elseif (now - latch.lowT) >= main_power.STALL_SECONDS then
    -- Levelled out: a sag, not a discharge.
    startStretch(latch, voltage, now)
    return
  end

  local drop = latch.anchorV - voltage
  -- The window is the longer one armed or with the arm state unknown (#2855).
  local longWindow = armed ~= false
  if latch.fallSince == nil then
    if drop >= fallNeeded(latch.anchorV, main_power.FALL_START_VOLTS, main_power.FALL_START_RATIO) then
      latch.fallSince = now
      latch.fallLongWindow = longWindow
      latch.windowLowV = voltage
    end
    return
  end

  -- The arm state changed during the fall, so the window changed length. Its baseline was
  -- taken over the other window, so the fall starts over rather than be judged against it.
  if latch.fallLongWindow ~= longWindow then
    startStretch(latch, voltage, now)
    return
  end

  -- Inside the confirm window the lowest reading of it is what the fall is judged against.
  local confirmSeconds = main_power.CONFIRM_SECONDS
  if longWindow then confirmSeconds = main_power.CONFIRM_SECONDS_ARMED end
  if (now - latch.fallSince) < confirmSeconds then
    if voltage < latch.windowLowV then latch.windowLowV = voltage end
    return
  end

  -- Past the window: the fall goes on only if a reading lands more than NOISE_VOLTS below
  -- the lowest reading of the window (#2855). A step down that has settled by then, and a
  -- one-step wobble of it, does not pass this test. Such a reading is always a new lowest one, so
  -- the stall check above cannot end the fall that it confirms.
  if voltage < latch.windowLowV - main_power.NOISE_VOLTS
    and drop >= fallNeeded(latch.anchorV, main_power.FALL_CONFIRM_VOLTS, main_power.FALL_CONFIRM_RATIO) then
    latch.unplugged = true
    latch.fallSince = nil
    latch.windowLowV = nil
  end
end

-- voltage, bec, cellCount and current are numbers or nil; now is a clock in seconds; armed
-- is true, false, or nil when unknown (treated as armed).
-- Returns two booleans: whether the main power is lost, and whether it is about to be
-- (the unplug pattern is building up). Called with voltage, bec and latch only, it is the
-- 1.0 V test it always was.
function main_power.evaluate(voltage, bec, latch, cellCount, current, now, armed)
  if voltage == nil then return false, false end

  local cells = tonumber(cellCount)
  if cells ~= nil and cells <= 0 then cells = nil end
  if cells ~= latch.cells then
    latch.cells = cells
    latch.cellPackSeen = false
  end

  if voltage > main_power.THRESHOLD_VOLTS then latch.packSeen = true end
  if cells ~= nil and voltage >= cells * main_power.CELL_PACK_SEEN_VOLTS then
    latch.cellPackSeen = true
  end

  evaluateFall(voltage, current, now, armed, latch)

  if not latch.packSeen then return false, false end
  if bec == nil or bec <= 0 then return false, false end

  if voltage <= main_power.THRESHOLD_VOLTS then return true, false end
  if latch.cellPackSeen and voltage <= cells * main_power.CELL_THRESHOLD_VOLTS then
    return true, false
  end
  if latch.unplugged then return true, false end

  return false, latch.fallSince ~= nil
end

return main_power
