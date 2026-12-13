-- Keeps a servo or mixer override alive from a page, and lets the FC drop it by itself when the
-- page is gone.
--
-- An override sent without a timeout holds until something switches it off. A page does that on
-- close, but not when Ethos kills Lua ("Lua has used too much RAM") or the link goes away: the
-- FC then held the servos until it restarted. From API 12.10 the override carries a timeout and
-- is re-sent every second while the page keeps it. Older firmware has no timeout, and gets the
-- one persistent write it always got.
--
-- The caller supplies send(timeoutMs, onWritten, onError, validUntil), which publishes the override
-- with timeoutMs (nil: persistent) and passes the callbacks on to the last message it sends. Each
-- message carries validUntil: without it the MSP queue could still send one, and switch the
-- override on again, after the page took it for lost. Switching the override off stays with the
-- caller, next to stop().

if package.loaded["rfsuite.lib.override_keeper"] then
  return package.loaded["rfsuite.lib.override_keeper"]
end

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")

local M = {}

M.TIMEOUT_MS = 3000
M.REFRESH_S = 1.0
local TIMEOUT_S = M.TIMEOUT_MS / 1000
local TIMED_API_MINOR = 10

-- nil while the version is not known. "session.update" is retained by the bus and replayed to a
-- new subscriber.
local function apiMinor()
  local minor = nil
  local function read(session)
    minor = type(session) == "table" and tonumber(session.apiVersionMinor) or nil
  end
  bus.subscribe("session.update", read)
  bus.unsubscribe("session.update", read)
  return minor
end

function M.new(send)
  local self = {}
  local active, timed, waiting, known = false, false, false, false
  -- heldFrom is when the last acknowledged override was sent. The FC accepted it no earlier, so
  -- its timeout never ends before the one counted here.
  local sentAt, heldFrom = 0, 0

  local function onError()
    waiting = false
  end

  local function refresh(now)
    sentAt = now
    waiting = timed
    send(timed and M.TIMEOUT_MS or nil, function()
      waiting = false
      if now > heldFrom then heldFrom = now end
    end, onError, timed and heldFrom + TIMEOUT_S or nil)
  end

  local function readVersion()
    local minor = apiMinor()
    known = minor ~= nil
    timed = known and minor >= TIMED_API_MINOR
  end

  function self:start()
    readVersion()
    active = true
    local now = os.clock()
    heldFrom = now
    refresh(now)
  end

  function self:stop()
    active = false
  end

  -- Call from wakeup. Returns false once, when the FC has not answered for the whole timeout: it
  -- has dropped the override, and re-sending it would move the servos unasked.
  function self:tick()
    if not active or (known and not timed) then return true end
    local now = os.clock()
    if not known then
      -- Started before the version was read: that override has no timeout, so give it one.
      if now - sentAt < M.REFRESH_S then return true end
      sentAt = now
      readVersion()
      if not timed then return true end
      heldFrom = now
      refresh(now)
      return true
    end
    if now - heldFrom >= TIMEOUT_S then
      active = false
      return false
    end
    if not waiting and now - sentAt >= M.REFRESH_S then refresh(now) end
    return true
  end

  return self
end

package.loaded["rfsuite.lib.override_keeper"] = M
return M
