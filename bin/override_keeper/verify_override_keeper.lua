-- An override must not outlive the page that set it.
--
-- Run it (from the repository root):
--     lua5.4 bin/override_keeper/verify_override_keeper.lua
--     lua5.4 bin/override_keeper/verify_override_keeper.lua --self-test
--
-- Ethos killed Lua for using too much RAM while a servo override was on, and the FC went on
-- holding the servo: the override had no timeout, and nothing was left to switch it off. This
-- drives the real src/rfsuite/lib/override_keeper.lua and lib/msp_servo_override.lua with a fake
-- clock and a fake FC that counts the timeout down.

local here = (debug.getinfo(1, "S").source:sub(2):gsub("\\", "/"):match("^(.*)/[^/]*$")) or "."
local SUITE = here .. "/../../src/rfsuite/"
local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    print("FAIL  " .. label .. (detail and ("  -- " .. tostring(detail)) or ""))
  end
end

local now = 100
os.clock = function() return now end

local session = {}
local subscribers = 0
package.loaded["rfsuite.lib.bus"] = {
  subscribe = function(_, handler) subscribers = subscribers + 1; handler(session) end,
  unsubscribe = function() subscribers = subscribers - 1 end,
}
package.loaded["rfsuite.lib.require"] = function(path)
  local key = "rfsuite." .. path:gsub("%.lua$", ""):gsub("/", ".")
  if package.loaded[key] == nil then package.loaded[key] = assert(loadfile(SUITE .. path))() end
  return package.loaded[key]
end
local requireModule = package.loaded["rfsuite.lib.require"]
local servoOverride = requireModule("lib/msp_servo_override.lua")

local file = assert(io.open(SUITE .. "lib/override_keeper.lua", "rb"))
local source = file:read("a"):gsub("\r\n", "\n")
file:close()
if SELF_TEST then
  local n
  source, n = source:gsub("send%(timed and M%.TIMEOUT_MS or nil,", "send(nil,")
  if n ~= 1 then print("FAIL  self-test: the send line was not found once; update this harness") os.exit(1) end
end
local overrideKeeper = assert(load(source, "@override_keeper.lua", "t"))()

-- The FC: an override with a timeout lapses, one without holds.
local linkUp, fcUntil, sent = true, nil, 0
local function fcHolds() return fcUntil ~= nil and now < fcUntil end
local lastValidUntil
local function send(timeoutMs, onWritten, onError, validUntil)
  lastValidUntil = validUntil
  sent = sent + 1
  local message = servoOverride.buildWriteMessage(0, servoOverride.OVERRIDE_CENTER, onWritten, onError, timeoutMs)
  if not linkUp then return end
  local p = message.payload
  fcUntil = #p == 5 and now + (p[4] + p[5] * 256) / 1000 or math.huge
  message.processReply()
end

local function run(keeper, seconds)
  for _ = 1, seconds * 20 do
    now = now + 0.05
    if not keeper:tick() then return false end
  end
  return true
end

-- 1. A page that stays open keeps the override, at about one message a second.
session = {apiVersionMinor = 10}
local keeper = overrideKeeper.new(send)
keeper:start()
check("1a. the override stays on while the page is open", run(keeper, 20) and fcHolds())
check("1b. it is re-sent about once a second", sent >= 18 and sent <= 22, sent)
check("1c. nothing stays subscribed", subscribers == 0, subscribers)

-- 2. The page is gone without switching it off.
now = now + 3.1
check("2. the FC drops the override by itself", not fcHolds())

-- 3. The link goes away for longer than the timeout: reported once, and not switched on again.
keeper = overrideKeeper.new(send)
keeper:start()
linkUp = false
check("3a. a lost override is reported", run(keeper, 5) == false)
linkUp = true
fcUntil, sent = nil, 0
check("3b. ... and not sent again when the link is back", run(keeper, 5) and sent == 0 and not fcHolds(), sent)

-- 4. stop() ends the refresh.
keeper = overrideKeeper.new(send)
keeper:start()
keeper:stop()
sent = 0
run(keeper, 5)
check("4. a stopped override is not sent again", sent == 0, sent)

-- 5. Older firmware refuses the longer payload: one persistent write, as before.
session = {apiVersionMinor = 9}
keeper = overrideKeeper.new(send)
sent = 0
keeper:start()
check("5. API 12.09 gets a single write without a timeout",
  run(keeper, 5) and sent == 1 and fcUntil == math.huge, sent)

-- 6. The all-servos write carries the timeout too.
check("6. the all-servos write appends the timeout",
  #servoOverride.buildWriteAllMessage(0, nil, nil, 3000).payload == 4
  and #servoOverride.buildWriteAllMessage(0).payload == 2)

-- 7. Switched on before the API version was read: it gets its timeout once the version is known.
session = {}
keeper = overrideKeeper.new(send)
sent = 0
keeper:start()
check("7a. without a version a single write without a timeout", run(keeper, 3) and sent == 1 and fcUntil == math.huge, sent)
session = {apiVersionMinor = 10}
check("7b. ... which becomes a timed one when the version is known", run(keeper, 5) and fcUntil < math.huge and fcHolds())

-- 8. A renewal stuck in the MSP queue is not sent once the page has taken the override for lost.
keeper = overrideKeeper.new(send)
keeper:start()
local startedAt = now
linkUp = false
local lostAt
while keeper:tick() do now = now + 0.05 end
lostAt = now
check("8a. the renewal is valid no longer than the page holds the override",
  lastValidUntil <= lostAt + 0.001 and lastValidUntil > startedAt, lastValidUntil)

package.loaded["rfsuite.lib.debug_log"] = {msp = function() end, print = function() end,
  mspEnabled = function() return false end, enabled = function() return false end}
_G.system = {getVersion = function() return {simulation = false} end}
local Queue = assert(loadfile(SUITE .. "tasks/msp/queue.lua"))()
local sends = 0
local common = setmetatable({
  mspSendRequest = function() sends = sends + 1; return true end,
  mspRxBreakInfo = function() return 0, 0, 0, 0, 0 end,
  mspRxInProgress = function() return false end,
  mspPollReply = function() return nil end,
}, {__index = function() return function() return 0 end end})
local queue = Queue.new(common)
local reason
local message = servoOverride.buildWriteMessage(0, 0, nil, function(why) reason = why end, 3000, now + 2)
queue:add(message)
local limit = now + 2
local sendsAtLimit
for _ = 1, 100 do
  queue:processQueue()
  now = now + 0.05
  if now < limit then sendsAtLimit = sends end
end
check("8b. the queue sends it again while it is valid", sendsAtLimit and sendsAtLimit > 1, sendsAtLimit)
check("8c. ... and not after", sends == sendsAtLimit and reason == "expired", tostring(sends) .. " " .. tostring(reason))

if SELF_TEST then
  if failures > 0 then print("OK  self-test: an override without a timeout goes red") os.exit(0) end
  print("FAIL  self-test: an override without a timeout passed")
  os.exit(1)
end
if failures > 0 then os.exit(1) end
print("OK  override keeper (" .. checks .. " checks)")
