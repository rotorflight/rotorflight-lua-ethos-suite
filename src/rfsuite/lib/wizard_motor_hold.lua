-- The Setup Wizard's motor hold (lib/wizard_motor_hold.lua, #3049).
--
-- A running value is sent once and refreshed from the wizard's wakeup with the value the wizard
-- holds now. The queue (tasks/msp/queue.lua) does not repeat it: a repeat would wait in line
-- behind the zero from Stop, and the motor would run on for seconds after the pilot stopped it.
-- At most one running write is live at a time. A new one cancels the last one first: a cancelled
-- write that has not gone out yet is dropped by the queue when its turn comes (validUntil in the
-- past, error "expired"), so it never reaches the link and never waits for the radio. A write
-- that was already sent runs out on its own retry window. The next running write is therefore
-- never queued behind a stale one, and Stop cancels the running write that is still queued, so
-- the zero does not wait for it. Every write is noLateHold (a late copy of a bare acknowledgement
-- must not hold back the next write), and a zero keeps the queue's repeats. The Motor Override
-- page uses the same rule for its running writes (#2964, #3041).
--
-- What this does not cover: requests that the wizard queued before Stop (its own reads, other
-- overrides) stay in the queue and go first. Each one that is lost holds the queue for about a
-- second, so the zero can be late by that much for each of them.
--
-- The tracker keeps the time and the hold. The caller passes the message builder and the sender:
--   opts.build(index, value, onWritten, onError) -> message   (lib/msp_motor_override.lua)
--   opts.send(message)                                        (the bus)
--   opts.off                                                  the override's zero value
--   opts.clock                                                os.clock by default

if package.loaded["rfsuite.lib.wizard_motor_hold"] then
  return package.loaded["rfsuite.lib.wizard_motor_hold"]
end

local M = {}

M.REFRESH_S = 0.25
M.GIVE_UP_S = 1.0

function M.new(opts)
  local build, send, off = opts.build, opts.send, opts.off
  local clock = opts.clock or os.clock
  local self = {held = nil}
  local seq = 0            -- running writes so far; an answer to an older one does not clear the flag
  local inFlight = false
  local lastWriteAt = 0
  local running = nil      -- the running write last sent to the queue

  -- The queue drops a message whose validUntil is in the past, unless it was already sent.
  local function cancelRunning()
    if running then running.validUntil = -1 end
    running = nil
  end

  local function sendRunning(index, value)
    cancelRunning()
    seq = seq + 1
    local mine = seq
    inFlight = true
    lastWriteAt = clock()
    local function done()
      if mine == seq then inFlight = false end
    end
    local msg = build(index, value, done, done)
    msg.maxRetries = 0
    msg.noLateHold = true
    running = msg
    send(msg)
  end

  local function sendOff(index)
    local msg = build(index, off)
    msg.noLateHold = true
    send(msg)
  end

  --- Runs motor `index` at `value` (per mille) for at most `seconds`.
  function self:start(index, value, seconds)
    local rounded = math.floor(value + 0.5)
    self.held = {index = index, value = rounded, untilAt = clock() + (seconds or 5)}
    sendRunning(index, rounded)
  end

  --- Stops the hold and sends the zero.
  function self:release()
    local held = self.held
    if not held then return end
    self.held = nil
    cancelRunning()
    sendOff(held.index)
  end

  function self:isHeld()
    return self.held ~= nil
  end

  --- Called from the wizard's wakeup. `keep` is false when the page has moved on or the link is
  --- gone. Returns "released" when this call ended the hold.
  function self:tick(keep)
    local held = self.held
    if not held then return nil end
    local now = clock()
    if now >= held.untilAt or not keep then
      self:release()
      return "released"
    end
    if inFlight and now - lastWriteAt < M.GIVE_UP_S then return nil end
    if now - lastWriteAt < M.REFRESH_S then return nil end
    sendRunning(held.index, held.value)
    return nil
  end

  return self
end

package.loaded["rfsuite.lib.wizard_motor_hold"] = M
return M
