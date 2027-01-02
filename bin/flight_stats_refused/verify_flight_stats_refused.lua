-- Flight stats with a refused model-preferences write, through the real flush.
--
-- Run it (from the repository root):
--     lua5.4 bin/flight_stats_refused/verify_flight_stats_refused.lua
--
-- tasks/session.lua counts a flight into pendingFlightStats and flushes it into the
-- model's preferences file on every wakeup (updateFlightTimer). Before #2923 the flush
-- added the flight to memory and cleared the pending stats whether or not the file was
-- written, so a refused write lost the flight. This pins:
--   * a refused write keeps the flight pending and leaves the stats in memory unchanged;
--   * the next accepted write adds the flight once, not twice (no double count);
--   * a flight whose write went through is not counted again by later flushes.
--
-- The harness boots the real main.lua and background task, identifies the controller
-- through the fake link, and drives the armed state. Only the ini reader/writer is
-- stubbed (as in bin/perf/instruction_harness.lua): the writer refuses with `false` when
-- the test says so, which is what model_preferences.save reports for a refused write.

local NS = "rfsuite"

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local DIR = scriptDir()
local H = dofile(DIR .. "/../perf/instruction_harness.lua")


local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    H.print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    H.print(string.format("  FAIL  %s", label))
    if detail then H.print("        " .. tostring(detail)) end
  end
end

-- The first upvalue called `name` reachable from the functions in `roots`.
local function upvalueFrom(roots, name)
  local seen = {}
  local function walk(fn, depth)
    if depth > 6 or seen[fn] then return nil end
    seen[fn] = true
    for i = 1, 255 do
      local n, v = debug.getupvalue(fn, i)
      if not n then break end
      if n == name then return v end
      if type(v) == "function" then
        local found = walk(v, depth + 1)
        if found then return found end
      end
    end
  end
  for _, fn in pairs(roots) do
    if type(fn) == "function" then
      local found = walk(fn, 0)
      if found then return found end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Boot, as bin/session_churn does, and identify the controller.
-- ---------------------------------------------------------------------------
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
H.linkUp = true
task.init()
for _ = 1, 300 do H.advance(0.05); H.sensorValue = 12.0; task.wakeup() end

-- The background task holds the session module (its functions); the module's own `session`
-- upvalue is the state table that carries mcuId, handshake and the model preferences.
local sessionModule = upvalueFrom(task, "session")
assert(type(sessionModule) == "table", "session module not reachable")
local state = upvalueFrom(sessionModule, "session")
assert(type(state) == "table" and type(state.handshake) == "table", "session state not reachable")
local pendingFlightStats = assert(upvalueFrom(sessionModule, "pendingFlightStats"),
  "pendingFlightStats not reachable")
-- The fake link does not answer the UID read, so the identity is set as loadModelPreferences()
-- would leave it after a UID answer: the handshake marks the UID as read, the preferences of
-- that controller are loaded into the session.
-- The same module the session loads: lib/require.lua returns the cached instance.
local requireModule = assert(package.loaded[NS .. ".lib.require"], "lib/require.lua not loaded")
local modelPreferences = requireModule("lib/model_preferences.lua")
assert(type(modelPreferences.stats) == "function" and type(modelPreferences.setStats) == "function",
  "model_preferences module has no stats API")
local MCU_ID = "HARNESS0001"
state.handshake.mcuId = true
state.mcuId = MCU_ID
state.modelPreferences, state.modelPreferencesFile = modelPreferences.load(MCU_ID)
state.modelPreferencesMcuId = MCU_ID
check("the controller is identified and its preferences are loaded",
  state.mcuId == MCU_ID and state.modelPreferences ~= nil and state.modelPreferencesFile ~= nil,
  "mcuId " .. tostring(state.mcuId) .. ", file " .. tostring(state.modelPreferencesFile))

-- ---------------------------------------------------------------------------
-- The ini writer: counts model writes, refuses with false while the test says so.
-- ---------------------------------------------------------------------------
local ini = assert(package.loaded["rfsuite.lib.ini"], "ini not loaded")
local refuse = false
local modelWrites, refused = 0, 0
ini.save_ini_file = function(path, data)
  if path:find("models", 1, true) then
    modelWrites = modelWrites + 1
    if refuse then
      refused = refused + 1
      return false
    end
  end
  return true
end

-- The connected model's stats, as the session holds them in memory.
local function statsCount()
  local stats = modelPreferences.stats(state.modelPreferences)
  return tonumber(stats and stats.flightcount) or 0
end

local function pendingCount()
  local total = 0
  for _, pending in pairs(pendingFlightStats) do total = total + (pending.flightcount or 0) end
  return total
end

-- Drive one flight: armed for 30 s (counted after 25 s), then disarmed for a second.
-- The arm state comes from the armflags sensor (session.lua updateArmState): bit 0 set is armed.
-- H.sensorValue is what every sensor reads in this harness, so 1 arms and 0 disarms.
local function flyOnce()
  H.sensorValue = 1
  for _ = 1, 600 do H.advance(0.05); task.wakeup() end
  H.sensorValue = 0
  for _ = 1, 20 do H.advance(0.05); task.wakeup() end
  H.sensorValue = 12.0
end

H.watchPrint("flight stats not saved")

-- ---------------------------------------------------------------------------
-- 1. An accepted write counts the flight once.
-- ---------------------------------------------------------------------------
local base = statsCount()
flyOnce()
check("an accepted write adds one flight", statsCount() == base + 1,
  "count " .. statsCount() .. ", expected " .. (base + 1) .. ", pending " .. pendingCount())
check("and leaves nothing pending", pendingCount() == 0, "pending " .. pendingCount())

-- ---------------------------------------------------------------------------
-- 2. A refused write keeps the flight pending and the stats in memory unchanged.
-- ---------------------------------------------------------------------------
local before = statsCount()
refuse = true
local refusedBefore = refused
flyOnce()
for _ = 1, 5 do H.advance(0.05); task.wakeup() end
check("the refused write was attempted", refused > refusedBefore, "refused " .. refused)
check("the flight stays pending", pendingCount() == 1, "pending " .. pendingCount())
check("the count in memory does not change", statsCount() == before,
  "count " .. statsCount() .. ", expected " .. before)
check("the refusal is reported", H.watched("flight stats not saved") >= 1,
  "reported " .. H.watched("flight stats not saved"))

-- ---------------------------------------------------------------------------
-- 3. The next accepted write adds the pending flight once, not twice.
-- ---------------------------------------------------------------------------
refuse = false
-- The refused write waits for its retry deadline (FLIGHT_STATS_RETRY_S, 5 s) before it is tried again.
for _ = 1, 120 do H.advance(0.05); task.wakeup() end
check("the next accepted write adds the flight once", statsCount() == before + 1,
  "count " .. statsCount() .. ", expected " .. (before + 1))
check("and clears the pending flight", pendingCount() == 0, "pending " .. pendingCount())
for _ = 1, 40 do H.advance(0.05); task.wakeup() end
check("later flushes do not count it again", statsCount() == before + 1,
  "count " .. statsCount() .. ", expected " .. (before + 1))

-- ---------------------------------------------------------------------------
-- 4. A flight refused before a reconnect is still written after it (#2923 review).
--    The UID of its connection must survive the reconnect, or the flight is discarded.
-- ---------------------------------------------------------------------------
local uidByEpoch = assert(upvalueFrom(sessionModule, "flightOwnerMcuIdByConnectionEpoch"),
  "flightOwnerMcuIdByConnectionEpoch not reachable")
local beforeReconnect = statsCount()
refuse = true
flyOnce()
for _ = 1, 5 do H.advance(0.05); task.wakeup() end
check("a flight is refused again before the reconnect", pendingCount() == 1, "pending " .. pendingCount())
-- A refused write waits for its deadline: five seconds of ticks give at most two attempts, and the
-- refusal is reported once for this failure (not on every attempt).
local refusedAtStart, reportedAtStart = refused, H.watched("flight stats not saved")
for _ = 1, 100 do H.advance(0.05); task.wakeup() end
local attempts = refused - refusedAtStart
check("a refused write is retried only at its deadline", attempts >= 1 and attempts <= 2,
  "attempts in 5 s: " .. attempts)
check("and the refusal is reported once", H.watched("flight stats not saved") - reportedAtStart == 0
  and reportedAtStart >= 1, "reports in 5 s: " .. (H.watched("flight stats not saved") - reportedAtStart))
H.linkUp = false
for _ = 1, 20 do H.advance(0.05); task.wakeup() end
H.linkUp = true
for _ = 1, 20 do H.advance(0.05); task.wakeup() end
local keptUid = false
for _, uid in pairs(uidByEpoch) do if uid == MCU_ID then keptUid = true end end
check("the UID of the pending flight survives the reconnect", keptUid and pendingCount() == 1,
  "pending " .. pendingCount() .. ", uid kept " .. tostring(keptUid))
-- The reconnect identifies the controller again, as the start did: its preferences are loaded.
state.handshake.mcuId = true
state.mcuId = MCU_ID
state.modelPreferences, state.modelPreferencesFile = modelPreferences.load(MCU_ID)
state.modelPreferencesMcuId = MCU_ID
beforeReconnect = statsCount()
refuse = false
for _ = 1, 120 do H.advance(0.05); task.wakeup() end
check("the write after the reconnect counts the flight once", statsCount() == beforeReconnect + 1,
  "count " .. statsCount() .. ", expected " .. (beforeReconnect + 1) .. ", pending " .. pendingCount())
check("and nothing stays pending", pendingCount() == 0, "pending " .. pendingCount())

H.print(string.format("%s: %d checks, %d failure(s)", failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
