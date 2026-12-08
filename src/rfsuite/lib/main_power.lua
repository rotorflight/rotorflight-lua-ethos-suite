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
-- FALL_START_* below the highest reading of the stretch makes it `falling`; it is confirmed
-- as main power lost once it has reached FALL_CONFIRM_* and a new lowest reading arrives at
-- least CONFIRM_SECONDS after the fall started.
-- No new lowest reading for STALL_SECONDS ends a fall that is not confirmed yet: a
-- discharging capacitor keeps going down, a load sag levels out. A confirmed loss ends when
-- the voltage comes back RETURN_VOLTS above the lowest reading since, i.e. a pack is
-- plugged in again.
main_power.IDLE_AMPS = 1.0
main_power.NOISE_VOLTS = 0.15
main_power.FALL_START_VOLTS = 0.3
main_power.FALL_START_RATIO = 0.02
main_power.FALL_CONFIRM_VOLTS = 0.5
main_power.FALL_CONFIRM_RATIO = 0.05
main_power.CONFIRM_SECONDS = 1.0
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
  -- read, the lowest since and when, when the fall started, and whether it is confirmed.
  latch.anchorV = nil
  latch.anchorT = nil
  latch.lowV = nil
  latch.lowT = nil
  latch.fallSince = nil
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

local function startStretch(latch, voltage, now)
  latch.anchorV = voltage
  latch.anchorT = now
  latch.lowV = voltage
  latch.lowT = now
  latch.fallSince = nil
end

local function fallNeeded(anchor, volts, ratio)
  local relative = anchor * ratio
  if relative > volts then return relative end
  return volts
end

-- The unplug pattern, fed one reading at a time. Returns nothing; it updates
-- latch.unplugged and latch.fallSince.
local function evaluateFall(voltage, current, now, armed, latch)
  if latch.unplugged then
    -- Confirmed: only a pack coming back ends it, whatever the current reads.
    if voltage < latch.lowV then
      latch.lowV = voltage
      latch.lowT = now
    elseif voltage >= latch.lowV + main_power.RETURN_VOLTS then
      latch.unplugged = false
      startStretch(latch, voltage, now)
    end
    return
  end

  if current ~= nil and current > main_power.IDLE_AMPS then latch.currentSeen = true end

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
  if latch.fallSince == nil then
    if drop >= fallNeeded(latch.anchorV, main_power.FALL_START_VOLTS, main_power.FALL_START_RATIO) then
      latch.fallSince = now
    end
    return
  end

  -- Still falling CONFIRM_SECONDS after the fall started: a new lowest reading that late.
  -- A step down that then stays flat (a sag whose current reading lags) never gets here.
  if (latch.lowT - latch.fallSince) >= main_power.CONFIRM_SECONDS
    and drop >= fallNeeded(latch.anchorV, main_power.FALL_CONFIRM_VOLTS, main_power.FALL_CONFIRM_RATIO) then
    latch.unplugged = true
    latch.fallSince = nil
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
