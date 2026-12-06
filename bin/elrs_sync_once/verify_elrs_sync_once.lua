-- Behaviour check for issue #2838: one "ELRS -> RF" tap on Diagnostics > ELRS Telemetry writes the
-- flight controller's telemetry config and saves its EEPROM once.
--
-- Run it:
--     lua5.4 bin/elrs_sync_once/verify_elrs_sync_once.lua
--     lua5.4 bin/elrs_sync_once/verify_elrs_sync_once.lua --self-test
--
-- What it drives, and why:
--   * The real src/rfsuite/lib/elrslink_task.lua, on a controllable clock, one wakeup every 0.1 s.
--   * An emulated ExpressLRS module behind crsf.getSensor(): it answers a ping with Device Info and
--     each parameter read at the next wakeup, unchunked. Packet rate and telemetry ratio are
--     fields 1 and 2, followed by EXTRA fields the task does not use.
--   * An emulated flight controller behind the "msp.request" bus topic: it answers one request at a
--     time, in order, LAT wakeups after the request reaches the front of the queue (the MSP queue
--     keeps one message in flight). msp_telemetry_config and msp_eeprom are stubbed to hand their
--     callbacks to it.
--   * The task used to call finalize() again for every further module parameter, and on every
--     wakeup once the 8 s read deadline had passed, while its FC re-read waited in the queue; each
--     call queued another read, write and EEPROM save. The issue's table: 20 further fields with
--     MSP 5 wakeups late gave 5 writes and 5 saves.
--
-- Pinned, for every row of the issue's table and for a reply slower than the read deadline:
--   * exactly one FC config write and one EEPROM save, and the FC ends with the module's rate and
--     ratio;
--   * the task does not report done before that save;
--   * a late duplicate Device Info frame while the FC read waits does not start a second sync;
--   * a reset while the FC read waits (the page or card left) writes nothing.
--
-- Can-fail: --self-test loads a copy without the state change and without the run check; the
-- write and save counts must then go above one and the reset case must write.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SRC = ROOT .. "/src/rfsuite"
local MODULE_PATH = SRC .. "/lib/elrslink_task.lua"
local MODULE_KEY = "rfsuite.lib.elrslink_task"
local REQUIRE_KEY = "rfsuite.lib.require"

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. detail .. ")") or ""))
end

local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

-- ---------------------------------------------------------------------------
-- The emulated world. One instance per run; reset by newWorld().
-- ---------------------------------------------------------------------------
local W

local CRSF_DEVICE_PING, CRSF_DEVICE_INFO = 0x28, 0x29
local CRSF_ENTRY, CRSF_READ = 0x2B, 0x2C
local RATE_OPTIONS = "50Hz(-115dBm);100Hz(-112dBm);150Hz(-112dBm);250Hz(-108dBm);333Hz(-105dBm);500Hz(-105dBm)"
local RATIO_OPTIONS = "Std;Off;1:128;1:64;1:32;1:16;1:8;1:4;1:2;Race"

local function bytes(text, into)
  for i = 1, #text do into[#into + 1] = text:byte(i) end
  into[#into + 1] = 0
  return into
end

local function newWorld(extra, lat)
  W = {
    t = 0, extra = extra, lat = lat,
    frames = {},           -- {at, command, data} the module has sent
    msp = {},              -- FIFO of {kind, ok, err, data}
    headSince = nil,       -- wakeup index the head reached the front
    wakeups = 0,
    reads = 0, writes = 0, saves = 0,
    lastSaveWakeup = nil, doneWakeup = nil,
    fc = {crsf_telemetry_mode = 1, crsf_telemetry_link_rate = 250, crsf_telemetry_link_ratio = 8},
    sessionHandler = nil,
  }
end

local function moduleSend(command, data)
  W.frames[#W.frames + 1] = {at = W.t + 0.1, command = command, data = data}
end

local function moduleField(id)
  -- {dest, origin, field, chunksRemain, parent, type, name..., options..., selected}
  local data = {0xEA, 0xEE, id, 0, 0, 9}
  if id == 1 then
    bytes("Packet Rate", data); bytes(RATE_OPTIONS, data); data[#data + 1] = 5   -- 500Hz
  elseif id == 2 then
    bytes("Telem Ratio", data); bytes(RATIO_OPTIONS, data); data[#data + 1] = 7  -- 1:4
  else
    bytes("Other " .. id, data); bytes("On;Off", data); data[#data + 1] = 0
  end
  return data
end

local function deviceInfo()
  local data = {0xEA, 0xEE}
  bytes("ExpressLRS TX", data)
  for _, b in ipairs({0x45, 0x4C, 0x52, 0x53, 0, 0, 0, 0, 0, 0, 0, 0}) do data[#data + 1] = b end
  data[#data + 1] = 2 + W.extra -- field count
  data[#data + 1] = 0
  return data
end

local sensor = {
  pushFrame = function(_, command, payload)
    if command == CRSF_DEVICE_PING then
      moduleSend(CRSF_DEVICE_INFO, deviceInfo())
    elseif command == CRSF_READ and payload[3] <= 2 + W.extra then
      moduleSend(CRSF_ENTRY, moduleField(payload[3]))
    end
  end,
  popFrame = function()
    for i, f in ipairs(W.frames) do
      if f.at <= W.t + 1e-9 then
        table.remove(W.frames, i)
        return f.command, f.data
      end
    end
    return nil
  end,
}

local function copy(t)
  local c = {}
  for k, v in pairs(t) do c[k] = v end
  return c
end

-- Serves the head of the MSP queue once it has waited LAT wakeups at the front.
local function serveMsp()
  local head = W.msp[1]
  if not head then return end
  if W.headSince == nil then W.headSince = W.wakeups end
  if W.wakeups - W.headSince < W.lat then return end
  table.remove(W.msp, 1)
  W.headSince = nil
  if head.kind == "read" then
    W.reads = W.reads + 1
    head.ok(copy(W.fc))
  elseif head.kind == "write" then
    W.writes = W.writes + 1
    W.fc = copy(head.data)
    head.ok()
  elseif head.kind == "eeprom" then
    W.saves = W.saves + 1
    W.lastSaveWakeup = W.wakeups
    head.ok()
  end
  -- A request answered at once lets the next one start in the same wakeup.
  if W.lat == 0 then serveMsp() end
end

-- ---------------------------------------------------------------------------
-- Stubs and globals
-- ---------------------------------------------------------------------------
local stubs = {
  ["lib/bus.lua"] = {
    publish = function(topic, msg)
      if topic == "msp.request" then W.msp[#W.msp + 1] = msg end
    end,
    subscribe = function(topic, fn)
      if topic == "session.update" then W.sessionHandler = fn end
    end,
    unsubscribe = function() end,
  },
  ["lib/msp_telemetry_config.lua"] = {
    buildReadConfigMessage = function(ok, err) return {kind = "read", ok = ok, err = err} end,
    buildWriteMessage = function(data, ok, err) return {kind = "write", data = copy(data), ok = ok, err = err} end,
  },
  ["lib/msp_eeprom.lua"] = {buildWriteMessage = function(ok, err) return {kind = "eeprom", ok = ok, err = err} end},
  ["lib/debug_log.lua"] = {print = function() end, format = function() end, msp = function() end},
}
package.loaded[REQUIRE_KEY] = function(name)
  if stubs[name] then return stubs[name] end
  return assert(loadfile(SRC .. "/" .. name))()
end
_G.system = {getVersion = function() return {simulation = false} end}
_G.crsf = {getSensor = function() return sensor end}
os.clock = function() return W.t end

local function loadTask(source)
  package.loaded[MODULE_KEY] = nil
  local task = assert(load(source, "@" .. MODULE_PATH))()
  W.sessionHandler({connected = true, isArmed = false, mspTransport = "crsf"})
  return task
end

-- One wakeup: the task, then the FC.
local function step(task)
  W.wakeups = W.wakeups + 1
  W.t = W.wakeups * 0.1
  task.wakeup()
  serveMsp()
  if W.doneWakeup == nil and not task.isRunning() then W.doneWakeup = W.wakeups end
end

-- Runs one "ELRS -> RF" start. `during(task)` runs once, on the first wakeup the FC re-read is
-- queued (the task's second read request).
local function run(source, extra, lat, during)
  newWorld(extra, lat)
  local task = loadTask(source)
  task.start(task.MODE_ELRS_TO_ROTORFLIGHT)
  local fired = false
  for _ = 1, 3000 do
    step(task)
    if during and not fired then
      local readsQueued = W.reads
      for _, m in ipairs(W.msp) do if m.kind == "read" then readsQueued = readsQueued + 1 end end
      if readsQueued >= 2 then fired = true; during(task) end
    end
    if not task.isRunning() and #W.msp == 0 and #W.frames == 0 then break end
  end
  -- Keep wakeups going a while: a stray re-entry would queue more.
  for _ = 1, 200 do step(task) end
  return task
end

local function describe()
  return string.format("reads %d, writes %d, saves %d, done at %s, last save at %s",
    W.reads, W.writes, W.saves, tostring(W.doneWakeup), tostring(W.lastSaveWakeup))
end

-- ---------------------------------------------------------------------------
-- Scenarios
-- ---------------------------------------------------------------------------
local ROWS = {{0, 3}, {20, 0}, {20, 1}, {5, 3}, {20, 3}, {20, 5}, {0, 90}}

local function runScenarios(source, prefix)
  local results = {}
  for _, row in ipairs(ROWS) do
    local extra, lat = row[1], row[2]
    run(source, extra, lat)
    local name = string.format("%s%2d further fields, MSP %2d wakeups late", prefix, extra, lat)
    results[#results + 1] = {writes = W.writes, saves = W.saves}
    check(name .. ": one write and one EEPROM save", W.writes == 1 and W.saves == 1, describe())
    check(name .. ": the FC ends with the module's 500 Hz 1:4",
      W.fc.crsf_telemetry_link_rate == 500 and W.fc.crsf_telemetry_link_ratio == 4,
      string.format("FC %s 1:%s", tostring(W.fc.crsf_telemetry_link_rate), tostring(W.fc.crsf_telemetry_link_ratio)))
    check(name .. ": the task reports done no earlier than the save",
      W.doneWakeup ~= nil and W.lastSaveWakeup ~= nil and W.doneWakeup >= W.lastSaveWakeup, describe())
  end

  run(source, 0, 5, function()
    W.frames[#W.frames + 1] = {at = W.t, command = CRSF_DEVICE_INFO, data = deviceInfo()}
  end)
  check(prefix .. "a late Device Info while the FC read waits: still one write and one save",
    W.writes == 1 and W.saves == 1, describe())

  run(source, 0, 5, function(task) task.reset() end)
  check(prefix .. "a reset while the FC read waits: nothing is written or saved",
    W.writes == 0 and W.saves == 0, describe())
  return results
end

print("One ELRS -> RF tap writes and saves the FC once (#2838)")
local SOURCE = readFile(MODULE_PATH)
runScenarios(SOURCE, "")

-- ---------------------------------------------------------------------------
-- self-test: without the state change and the run check, the counts must go up.
-- ---------------------------------------------------------------------------
local selfTest = false
for _, a in ipairs(arg or {}) do
  if a == "--self-test" then selfTest = true end
end

if selfTest then
  print()
  print("--self-test: the copy without the fix must repeat the write and the save")
  local mutated, n1 = SOURCE:gsub('\n%s*state = "fc"\r?\n', "\n", 1)
  local n2
  mutated, n2 = mutated:gsub("if run ~= runId then return end", "", 10)
  check("self-test: the state change and the run checks were found", n1 == 1 and n2 >= 1,
    string.format("state change %d, run checks %d", n1, n2))
  local savedCheck = check
  local maxWrites, maxSaves = 0, 0
  check = function() end
  local results = runScenarios(mutated, "self-test: ")
  for _, r in ipairs(results) do
    if r.writes > maxWrites then maxWrites = r.writes end
    if r.saves > maxSaves then maxSaves = r.saves end
  end
  run(mutated, 0, 5, function(task) task.reset() end)
  local resetWrites = W.writes
  check = savedCheck
  check("self-test: without the fix one tap writes and saves more than once",
    maxWrites > 1 and maxSaves > 1, string.format("most writes %d, saves %d", maxWrites, maxSaves))
  check("self-test: without the fix a reset while the read waits still writes",
    resetWrites > 0, "writes " .. resetWrites)
end

print()
print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
