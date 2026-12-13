-- Keeps a servo or mixer override alive from a page, and lets the FC drop it by itself when the
-- page is gone.
--
-- An override sent without a timeout holds until something switches it off. A page does that on
-- close, but not when Ethos kills Lua ("Lua has used too much RAM") or the link goes away: the
-- FC then held the servos until it restarted. From API 12.10 the override carries a timeout and
-- is re-sent every second while the page keeps it. Older firmware has no timeout, and gets the
-- one persistent write it always got.
--
-- The caller supplies send(timeoutMs, onWritten, onError), which publishes the override with
-- timeoutMs (nil: persistent) and passes the callbacks on to the last message it sends. Switching
-- the override off stays with the caller, next to stop().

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

-- "session.update" is retained by the bus and replayed to a new subscriber.
local function apiMinor()
  local minor = nil
  local function read(session)
    minor = type(session) == "table" and tonumber(session.apiVersionMinor) or nil
  end
  bus.subscribe("session.update", read)
  bus.unsubscribe("session.update", read)
  return minor or 0
end

function M.new(send)
  local self = {}
  local active, timed, waiting = false, false, false
  local sentAt, answeredAt = 0, 0

  local function onWritten()
    waiting = false
    answeredAt = os.clock()
  end

  local function onError()
    waiting = false
  end

  local function refresh(now)
    sentAt = now
    waiting = timed
    send(timed and M.TIMEOUT_MS or nil, onWritten, onError)
  end

  function self:start()
    timed = apiMinor() >= TIMED_API_MINOR
    active = true
    local now = os.clock()
    answeredAt = now
    refresh(now)
  end

  function self:stop()
    active = false
  end

  -- Call from wakeup. Returns false once, when the FC has not answered for the whole timeout: it
  -- has dropped the override, and re-sending it would move the servos unasked.
  function self:tick()
    if not active or not timed then return true end
    local now = os.clock()
    if now - answeredAt >= TIMEOUT_S then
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
