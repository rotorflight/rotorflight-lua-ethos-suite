-- Gate: a suite's background task lets go of what it loaded when another
-- suite's task takes over, and never while it is still running.
--
-- Run it from the repository root:
--     lua5.4 bin/suite_tasks/verify_suite_task_unload.lua
--
-- Every Lua script on the radio shares one heap. Ethos stops calling a task
-- when the pilot switches to a model that has it turned off, but what the task
-- loaded stays, so one switch between a Rotorflight and a Wingflight model held
-- both suites' tasks. Each suite's task has an entry in
-- package.loaded["ethos.suite.tasks"] under its own name, stamps `tick` on every
-- wakeup, and calls `unload` on any other entry whose tick is stale.
--
-- This runs the real main.lua and background task (bin/perf's harness counts
-- the instructions) next to a stand-in for another suite, and pins:
--   * the entry: name, tick stamped every wakeup, loaded once the task loads;
--   * another suite's task is unloaded once its tick is STALE_SECONDS old, and
--     never while it keeps ticking;
--   * unload is refused, changing nothing, while the tool is open;
--   * unload takes package.loaded and the bus subscriptions back to where they
--     were before the task first ran, gives back most of the heap the first
--     load took and nearly all a reload took, and says the task is not running
--     in the retained "task.status";
--   * a subscription made outside the task's callbacks survives it;
--   * a module the tool also asked for stays, with its subscription, and so
--     does what it loaded; reloading the task does not subscribe it twice;
--   * a wakeup after the unload starts the task again, and unload/reload
--     cycles do not grow the heap or the subscriptions;
--   * lib/require.lua and lib/bus.lua record only for the coroutine that turned
--     the capture on;
--   * no callback raises, and every one stays under MAX_SHARE of the limit.

local NS = "rfsuite"
local TASKS_KEY = "ethos.suite.tasks"
local STALE_SECONDS = 10
local MAX_SHARE = 0.6
-- Of what loading the task first took, what an unload must give back. Left
-- over: the retained bus payloads (the last session.update and
-- tune_history.state), the settings copy lib/settings_store.lua keeps for the
-- tool and the dashboard, and the room the first load made in Lua's own string
-- table and hash parts, which the collector keeps. That room depends on the Lua
-- build: 91% was given back on one, 88% on CI's lua5.4 5.4.6.
local MIN_FREED_SHARE = 0.8
-- Of what a reload took, the room already made: measured 97.9% to 100%. The
-- remainder is Lua's own string-table/hash room and the harness's live locals,
-- not capture bookkeeping: after the unload, lib/require.lua's loadedBy,
-- loadedOwner and shared are empty, and the only bus handler that still has a
-- context is the dashboard's own uncaptured one.
local MIN_RELOAD_FREED_SHARE = 0.97

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")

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

-- The harness keeps a line per module load (H.moduleLoads): not the suite's.
local harnessLoads
local function heapKB()
  if harnessLoads then
    for i = #H.moduleLoads, harnessLoads + 1, -1 do H.moduleLoads[i] = nil end
  end
  collectgarbage("collect")
  collectgarbage("collect")
  return collectgarbage("count")
end

local function suiteKeys()
  local keys, n = {}, 0
  for key in pairs(package.loaded) do
    if type(key) == "string" and key:sub(1, #NS + 1) == NS .. "." then
      keys[key] = true
      n = n + 1
    end
  end
  return keys, n
end

local function keyDiff(a, b)
  local extra = {}
  for key in pairs(b) do if not a[key] then extra[#extra + 1] = key end end
  table.sort(extra)
  return extra
end

assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
local bus = assert(package.loaded[NS .. ".bus"], "bus not loaded")

-- Every handler on the bus, read from lib/bus.lua's own table of them.
local realSubscribe = bus.subscribe
local subscribers
for i = 1, 64 do
  local name, value = debug.getupvalue(realSubscribe, i)
  if name == nil then break end
  if name == "subscribers" then subscribers = value end
end
assert(type(subscribers) == "table", "lib/bus.lua's subscribers table not found")
local function handlerCount()
  local n = 0
  for _, list in pairs(subscribers) do n = n + #list end
  return n
end

local lastStatus
realSubscribe("task.status", function(status) lastStatus = status end)

local peak = 0
local raised = nil
-- H.measure() swallows an error, so it is caught here first.
local function run(fn, ...)
  local args = table.pack(...)
  local cost = H.measure(function()
    local ok, err = pcall(fn, table.unpack(args, 1, args.n))
    if not ok then raised = raised or tostring(err) end
  end)
  if cost > peak then peak = cost end
  return cost
end
local function ticks(n, seconds)
  for _ = 1, n do
    H.advance(seconds or 0.05)
    run(task.wakeup)
  end
end

local budget = math.floor(H.LIMIT * MAX_SHARE)
H.start()
H.linkUp = true

-- Before the task ever runs: what an unload has to come back to.
local keysBefore = suiteKeys()
local sharedBefore = {
  require = package.loaded[NS .. ".lib.require"],
  settings = package.loaded[NS .. ".lib.settings_store"],
}
harnessLoads = #H.moduleLoads
local heapBefore = heapKB()
local netBefore = handlerCount()

local tasks = package.loaded[TASKS_KEY]
check("the task has an entry in the shared table under its own name",
  type(tasks) == "table" and type(tasks[NS]) == "table" and type(tasks[NS].unload) == "function")
local entry = tasks and tasks[NS] or {}
check("an entry that never ran is not loaded", entry.loaded == false and entry.tick == nil)

run(task.init)
ticks(200)
check("the task starts and says it is running", lastStatus and lastStatus.running == true)
check("its entry is loaded and ticked by the last wakeup", entry.loaded == true and entry.tick == H.now,
  tostring(entry.tick) .. " vs " .. tostring(H.now))

-- Read after keysLoaded is built: the harness's own tables count in both readings.
local keysLoaded = suiteKeys()
local heapLoaded = heapKB()
local netLoaded = handlerCount()
check("loading the task takes heap (it is worth unloading)", heapLoaded - heapBefore > 50,
  string.format("%.1f KB", heapLoaded - heapBefore))

-- Another suite's task, standing in for Wingflight or Gripora.
local otherUnloads = 0
local other = {tick = H.now, loaded = true, unload = function()
  otherUnloads = otherUnloads + 1
  return true
end}
tasks.othersuite = other

-- It keeps ticking: never unloaded.
for _ = 1, 40 do
  other.tick = H.now
  ticks(10, 0.1)
end
check("a suite whose task keeps ticking is never unloaded", otherUnloads == 0, otherUnloads)

-- It stops: not before STALE_SECONDS, then once.
local stoppedAt = H.now
while H.now - stoppedAt < STALE_SECONDS - 1 do ticks(1, 0.5) end
check("a suite whose task stopped is not unloaded before " .. STALE_SECONDS .. " s", otherUnloads == 0,
  otherUnloads)
while H.now - stoppedAt < STALE_SECONDS + 3 do ticks(1, 0.5) end
check("then it is unloaded", otherUnloads >= 1, otherUnloads)
other.loaded = false
local after = otherUnloads
ticks(40, 0.5)
check("an unloaded suite is not unloaded again", otherUnloads == after, otherUnloads)

-- An unload that raises does not take this task down with it.
tasks.brokensuite = {tick = H.now - 100, loaded = true, unload = function() error("broken") end}
H.watchPrint("brokensuite")
ticks(60, 0.1)
check("another suite's failing unload is reported, not raised", raised == nil and H.watched("brokensuite") > 0,
  raised)
tasks.brokensuite = nil
tasks.othersuite = nil

-- A subscription of the tool's, made between the task's callbacks.
local toolHeard = 0
local function toolHandler() toolHeard = toolHeard + 1 end
bus.subscribe("session.update", toolHandler)

-- Not while the tool is open.
bus.publish("app.state", {running = true})
local refused = entry.unload()
check("unload is refused while the tool is open", refused == false and entry.loaded == true, refused)
ticks(20)
check("and the task carries on", lastStatus and lastStatus.running == true)
bus.publish("app.state", {running = false})

-- The task stops being called: another suite unloads it.
local cost = run(function() check("unload reports that it unloaded", entry.unload() == true) end)
check("an unload stays under " .. budget .. " instructions", cost < budget, cost)
check("the retained task.status says the task is not running", lastStatus and lastStatus.running == false)
check("its entry is no longer loaded", entry.loaded == false)

-- Read before the harness builds its key lists for the checks below.
local heapAfter = heapKB()
local keysAfter = suiteKeys()
local left = keyDiff(keysBefore, keysAfter)
check("package.loaded is back to what it was before the task ran", #left == 0, table.concat(left, ", "))
check("the bus, the loader and the settings store are the same objects as before",
  package.loaded[NS .. ".bus"] == bus
    and package.loaded[NS .. ".lib.require"] == sharedBefore.require
    and package.loaded[NS .. ".lib.settings_store"] == sharedBefore.settings)
local unloaded = keyDiff(keysAfter, keysLoaded)
check("the task's own modules left package.loaded", #unloaded >= 10, #unloaded .. " keys")
-- The tool's handler is the one subscription left over.
check("the bus subscriptions are back to what they were, less the tool's", handlerCount() == netBefore + 1,
  string.format("%d, expected %d", handlerCount(), netBefore + 1))
check(string.format("the unload gives back at least %d%% of what the task took", MIN_FREED_SHARE * 100),
  (heapLoaded - heapAfter) >= MIN_FREED_SHARE * (heapLoaded - heapBefore),
  string.format("before %.1f KB, loaded %.1f KB, after unload %.1f KB", heapBefore, heapLoaded, heapAfter))
toolHeard = 0
bus.publish("session.update", {connected = false})
check("the tool's own subscription survives the unload", toolHeard == 1, toolHeard)
bus.unsubscribe("session.update", toolHandler)
local netUnloaded = handlerCount()

-- Ethos calls it again (the pilot switched back): it starts from nothing.
local cycleHeap = {}
for cycle = 1, 3 do
  run(task.init)
  ticks(200)
  check("cycle " .. cycle .. ": the task starts again and says it is running",
    lastStatus and lastStatus.running == true and entry.loaded == true)
  check("cycle " .. cycle .. ": with the same subscriptions as the first time, no more",
    handlerCount() == netLoaded, string.format("%d vs %d", handlerCount(), netLoaded))
  local cycleLoaded = heapKB()
  run(entry.unload)
  cycleHeap[cycle] = heapKB()
  if cycle == 1 then
    check(string.format("an unload after a reload gives back at least %d%% of what the reload took",
        MIN_RELOAD_FREED_SHARE * 100),
      (cycleLoaded - cycleHeap[1]) >= MIN_RELOAD_FREED_SHARE * (cycleLoaded - heapAfter),
      string.format("before %.1f KB, loaded %.1f KB, after unload %.1f KB", heapAfter, cycleLoaded, cycleHeap[1]))
  end
end
check("unload/reload cycles do not grow the heap", cycleHeap[3] - cycleHeap[1] < 4,
  string.format("%.1f, %.1f, %.1f KB", cycleHeap[1], cycleHeap[2], cycleHeap[3]))

-- Called without an init first (unloaded while Ethos still calls it).
ticks(200)
check("a wakeup after an unload, without init, starts the task again",
  lastStatus and lastStatus.running == true and handlerCount() == netLoaded, handlerCount())

-- The tool asks for a module the task loaded (lib/debug_log.lua, which
-- subscribes to "settings.update"): it is shared now, and stays.
local requireModule = package.loaded[NS .. ".lib.require"]
local debugLogKey = NS .. ".lib.debug_log"
local taskDebugLog = package.loaded[debugLogKey]
check("the task loaded lib/debug_log.lua", taskDebugLog ~= nil)
local toolDebugLog = requireModule("lib/debug_log.lua")
run(entry.unload)
check("a module the tool asked for too stays after the unload, the same object",
  toolDebugLog == taskDebugLog and package.loaded[debugLogKey] == toolDebugLog)
check("and so does its subscription, nothing else of the task's",
  handlerCount() == netUnloaded + 1, string.format("%d, expected %d", handlerCount(), netUnloaded + 1))
run(task.init)
ticks(200)
check("loading the task again does not subscribe the shared module twice",
  handlerCount() == netLoaded and package.loaded[debugLogKey] == toolDebugLog,
  string.format("%d vs %d", handlerCount(), netLoaded))
run(entry.unload)
check("nor does unloading it again take the shared module away",
  handlerCount() == netUnloaded + 1 and package.loaded[debugLogKey] == toolDebugLog, handlerCount())

check("no callback raised", raised == nil, raised)
check("every callback stayed under " .. budget .. " instructions", peak < budget, peak)
H.stop()

-- The capture is the calling coroutine's only.
do
  local capture = assert(package.loaded[NS .. ".lib.require_capture"], "require capture missing")
  local list = {}
  capture.set(list)
  package.loaded[NS .. ".lib.table_clone"] = nil
  coroutine.wrap(function() requireModule("lib/table_clone.lua") end)()
  local fromOther = #list
  package.loaded[NS .. ".lib.table_clone"] = nil
  requireModule("lib/table_clone.lua")
  capture.set(nil)
  check("lib/require.lua records the capturing coroutine's loads, not another's",
    fromOther == 0 and #list == 1 and list[1] == NS .. ".lib.table_clone", table.concat(list, ", "))

  local subs = {}
  local function h() end
  realSubscribe("capture.probe", h)
  bus.capture(subs)
  coroutine.wrap(function() realSubscribe("capture.probe", h) end)()
  local fromOtherSubs = #subs
  realSubscribe("capture.probe", h)
  bus.capture(nil)
  realSubscribe("capture.probe", h)
  check("lib/bus.lua records the capturing coroutine's subscriptions, not another's, and stops",
    fromOtherSubs == 0 and #subs == 3 and subs[1] == "capture.probe" and subs[2] == h and subs[3] == false,
    #subs)

  -- lib/system_alerts.lua loads lib/system_status.lua as it loads: once the
  -- tool asks for system_alerts, what it loaded is shared too.
  local alertsKey, statusKey = NS .. ".lib.system_alerts", NS .. ".lib.system_status"
  package.loaded[alertsKey], package.loaded[statusKey] = nil, nil
  local loaded = {}
  capture.set(loaded)
  requireModule("lib/system_alerts.lua")
  capture.set(nil)
  local before = capture.isShared(alertsKey) or capture.isShared(statusKey)
  requireModule("lib/system_alerts.lua")
  check("what a shared module loaded is shared too, and neither was before",
    #loaded == 2 and not before and capture.isShared(alertsKey) and capture.isShared(statusKey),
    table.concat(loaded, ", "))
end

-- A coroutine's own capture keeps priority over an all-coroutines capture added
-- later (Ethos can pause a task callback and open the tool before it resumes),
-- and a bus handler's loads/subscriptions stay with the owner that registered
-- it, including subscriptions deliberately outside every capture (widgets).
do
  local capture = assert(package.loaded[NS .. ".lib.require_capture"], "require capture missing")
  local realUnsubscribe = bus.unsubscribe
  local realPublish = bus.publish

  local function freshModule(path)
    local key = NS .. "." .. path:gsub("%.lua$", ""):gsub("/", ".")
    package.loaded[key] = nil
    capture.forget(key)
    return key
  end

  local function resume(co)
    local ok, err = coroutine.resume(co)
    assert(ok, err)
  end

  -- require capture: a coroutine-scoped entry older than the all-coroutines
  -- tool capture still wins when that coroutine resumes.
  local taskKeys, toolKeys = {}, {}
  local cloneKey = freshModule("lib/table_clone.lua")
  local co = coroutine.create(function()
    capture.set(taskKeys)
    coroutine.yield()
    requireModule("lib/table_clone.lua")
    capture.set(nil)
  end)
  resume(co)
  capture.set(toolKeys, true)
  resume(co)
  capture.set(nil, true)
  check("a coroutine's own capture wins over a later all-coroutines capture",
    #toolKeys == 0 and #taskKeys == 1 and taskKeys[1] == cloneKey,
    string.format("task=%d tool=%d", #taskKeys, #toolKeys))

  -- bus capture: the same priority rule for subscriptions.
  local taskSubs, toolSubs = {}, {}
  local priorityTopic = "capture.priority.probe"
  local function priorityHandler() end
  local co2 = coroutine.create(function()
    bus.capture(taskSubs)
    coroutine.yield()
    realSubscribe(priorityTopic, priorityHandler)
    bus.capture(nil)
  end)
  resume(co2)
  bus.capture(toolSubs, true)
  resume(co2)
  bus.capture(nil, true)
  realUnsubscribe(priorityTopic, priorityHandler)
  check("lib/bus.lua prefers the coroutine's capture over a later all-coroutines capture",
    #toolSubs == 0 and #taskSubs == 3,
    string.format("task=%d tool=%d", #taskSubs, #toolSubs))

  -- A task handler running during a tool page's publish keeps its own require
  -- and subscription capture: a cached tool-loaded module becomes shared, a
  -- fresh load belongs to the task, and its subscription goes to the task.
  local ownerKeys, ownerSubs = {}, {}
  local ownerTopic = "capture.owner.probe"
  local ownerToken = "capture.owner.child"
  local function ownerChild() end
  local ownerHandler
  capture.set(ownerKeys)
  bus.capture(ownerSubs)
  ownerHandler = function()
    requireModule("lib/system_status.lua")
    realSubscribe(ownerToken, ownerChild)
  end
  realSubscribe(ownerTopic, ownerHandler)
  bus.capture(nil)
  capture.set(nil)
  for i = #ownerSubs, 1, -1 do ownerSubs[i] = nil end

  local appKeys, appSubs = {}, {}
  capture.set(appKeys, true)
  bus.capture(appSubs, true)
  local statusKey = freshModule("lib/system_status.lua")
  requireModule("lib/system_status.lua")
  realPublish(ownerTopic, {})
  check("a handler keeps its owner's module capture during a tool session",
    capture.isShared(statusKey) and #appKeys == 1 and #ownerKeys == 0
      and #ownerSubs == 3 and ownerSubs[1] == ownerToken and ownerSubs[2] == ownerChild,
    string.format("shared=%s appKeys=%d ownerKeys=%d ownerSubs=%d",
      tostring(capture.isShared(statusKey)), #appKeys, #ownerKeys, #ownerSubs))

  local freshKey = freshModule("lib/table_clone.lua")
  local freshTopic = "capture.owner.fresh"
  local freshHandler = function() requireModule("lib/table_clone.lua") end
  capture.set(ownerKeys)
  bus.capture(ownerSubs)
  realSubscribe(freshTopic, freshHandler)
  bus.capture(nil)
  capture.set(nil)
  local ownerKeysBefore = #ownerKeys
  realPublish(freshTopic, {})
  check("a fresh module loaded by an owner's handler belongs to that owner, not the tool",
    package.loaded[freshKey] ~= nil and #ownerKeys == ownerKeysBefore + 1
      and ownerKeys[#ownerKeys] == freshKey and #appKeys == 1,
    string.format("ownerKeys=%s appKeys=%d", table.concat(ownerKeys, ","), #appKeys))
  realUnsubscribe(ownerTopic, ownerHandler)
  realUnsubscribe(freshTopic, freshHandler)
  realUnsubscribe(ownerToken, ownerChild)
  capture.set(nil, true)
  bus.capture(nil, true)

  -- An uncaptured widget registration is neither recorded in the tool's
  -- capture nor attributed to it, and survives the tool's own unsubscriptions.
  local widgetKeys, widgetSubs = {}, {}
  local widgetTopic = "capture.widget.probe"
  local widgetLoadKey = freshModule("lib/table_clone.lua")
  local widgetHandler = function() requireModule("lib/table_clone.lua") end
  local toolSessionKeys, toolSessionSubs = {}, {}
  capture.set(toolSessionKeys, true)
  bus.capture(toolSessionSubs, true)
  local widgetCtxKeys, widgetCtxSubs = {}, {}
  capture.set(widgetCtxKeys)
  bus.capture(widgetCtxSubs)
  realSubscribe(widgetTopic, widgetHandler, true)
  check("an uncaptured subscription is not recorded in the active capture",
    #toolSessionSubs == 0 and #widgetCtxSubs == 0,
    string.format("tool=%d widget=%d", #toolSessionSubs, #widgetCtxSubs))
  bus.capture(nil)
  capture.set(nil)
  realPublish(widgetTopic, {})
  check("an uncaptured handler's module load is not attributed to the tool session",
    package.loaded[widgetLoadKey] ~= nil and #toolSessionKeys == 0 and #widgetCtxKeys == 0,
    string.format("tool=%d widget=%d", #toolSessionKeys, #widgetCtxKeys))
  local heard = 0
  local surviveTopic = "capture.widget.survive"
  local function surviveHandler() heard = heard + 1 end
  realSubscribe(surviveTopic, surviveHandler, true)
  for i = 1, #toolSessionSubs, 3 do
    realUnsubscribe(toolSessionSubs[i], toolSessionSubs[i + 1])
  end
  realPublish(surviveTopic, {})
  check("an uncaptured widget subscription survives a tool close", heard == 1 and #toolSessionSubs == 0,
    string.format("heard=%d toolSubs=%d", heard, #toolSessionSubs))
  realUnsubscribe(widgetTopic, widgetHandler)
  realUnsubscribe(surviveTopic, surviveHandler)
  capture.set(nil, true)
  bus.capture(nil, true)

  -- Widget-owned priming runs outside the tool capture via withoutCapture().
  local widgetPrimeKeys, widgetPrimeSubs = {}, {}
  local widgetPrimeTopic = "capture.widget.prime"
  local function widgetPrimeHandler() end
  local widgetPrimeLoadKey = freshModule("lib/table_clone.lua")
  capture.set(widgetPrimeKeys, true)
  bus.capture(widgetPrimeSubs, true)
  capture.withoutCapture(function()
    requireModule("lib/table_clone.lua")
    realSubscribe(widgetPrimeTopic, widgetPrimeHandler)
  end)
  capture.set(nil, true)
  bus.capture(nil, true)
  realUnsubscribe(widgetPrimeTopic, widgetPrimeHandler)
  check("withoutCapture keeps a widget priming load and subscription out of the tool capture",
    package.loaded[widgetPrimeLoadKey] ~= nil and #widgetPrimeKeys == 0 and #widgetPrimeSubs == 0,
    string.format("tool=%d subs=%d", #widgetPrimeKeys, #widgetPrimeSubs))

  -- A bus transition that raises inside withoutCapture() must still restore
  -- both contexts, including the bus context written before the raise.
  local outerKeys = {}
  capture.set(outerKeys)
  local previousBus = {}
  bus.enterContext(previousBus)
  local savedEnter = bus.enterContext
  bus.enterContext = function(value)
    savedEnter(value)
    error("forced bus enter failure", 0)
  end
  local withoutOk, withoutErr = pcall(capture.withoutCapture, function() end)
  bus.enterContext = savedEnter
  local activeAfterFailure = capture.active()
  local busAfterFailureToken = bus.context()
  local busAfterFailure = busAfterFailureToken and busAfterFailureToken.list
    or busAfterFailureToken
  local innerLoadKey = freshModule("lib/table_clone.lua")
  requireModule("lib/table_clone.lua")
  check("withoutCapture restores both contexts when bus setup fails",
    not withoutOk and tostring(withoutErr):find("forced bus enter failure", 1, true) ~= nil
      and activeAfterFailure == outerKeys and busAfterFailure == previousBus
      and #outerKeys == 1 and outerKeys[1] == innerLoadKey,
    string.format("ok=%s active=%s bus=%s keys=%d",
      tostring(withoutOk), tostring(activeAfterFailure == outerKeys),
      tostring(busAfterFailure == previousBus), #outerKeys))
  bus.leaveContext(nil)
  capture.set(nil)

  -- Repeated all-coroutines activation followed by one clear must leave none
  -- active: a retried open/close cannot stack entries or strand one behind.
  local dupKeys = {}
  capture.set(dupKeys, true)
  capture.set(dupKeys, true)
  capture.set(nil, true)
  local dupLoadKey = freshModule("lib/table_clone.lua")
  requireModule("lib/table_clone.lua")
  local dupSubs = {}
  local dupTopic = "capture.idempotent"
  local function dupHandler() end
  bus.capture(dupSubs, true)
  bus.capture(dupSubs, true)
  bus.capture(nil, true)
  realSubscribe(dupTopic, dupHandler)
  check("all-coroutines capture set/clear is idempotent",
    package.loaded[dupLoadKey] ~= nil and #dupKeys == 0 and #dupSubs == 0,
    string.format("keys=%d subs=%d", #dupKeys, #dupSubs))
  realUnsubscribe(dupTopic, dupHandler)

  -- A handler subscribed outside any capture and then under one keeps its
  -- owner context until its last registration is unsubscribed.
  local mixKeys, mixSubs = {}, {}
  local mixTopicA, mixTopicB = "capture.mix.a", "capture.mix.b"
  local mixLoadKey = freshModule("lib/table_clone.lua")
  local function mixHandler() requireModule("lib/table_clone.lua") end
  realSubscribe(mixTopicA, mixHandler)
  capture.set(mixKeys)
  bus.capture(mixSubs)
  realSubscribe(mixTopicB, mixHandler)
  bus.capture(nil)
  capture.set(nil)
  realUnsubscribe(mixTopicA, mixHandler)
  realPublish(mixTopicB, {})
  check("unsubscribing an uncaptured registration keeps a handler's owner context",
    package.loaded[mixLoadKey] ~= nil and #mixKeys == 1 and mixKeys[1] == mixLoadKey,
    string.format("keys=%d loaded=%s", #mixKeys, tostring(package.loaded[mixLoadKey] ~= nil)))
  realUnsubscribe(mixTopicB, mixHandler)

  -- A handler kept after its capture is released is rebound to no capture, so
  -- what it loads later is not booked to the old list that the next session
  -- reuses.
  local keptKeys, keptSubs = {}, {}
  local keptTopic = "capture.kept.detach"
  local keptLoadKey = freshModule("lib/table_clone.lua")
  local function keptHandler() requireModule("lib/table_clone.lua") end
  capture.set(keptKeys)
  bus.capture(keptSubs)
  realSubscribe(keptTopic, keptHandler)
  bus.capture(nil)
  capture.set(nil)
  bus.detachCapture(keptSubs, keptKeys)
  for i = #keptSubs, 1, -1 do keptSubs[i] = nil end
  for i = #keptKeys, 1, -1 do keptKeys[i] = nil end
  realPublish(keptTopic, {})
  check("a handler kept after its capture is released is not booked to the reused list",
    package.loaded[keptLoadKey] ~= nil and #keptKeys == 0,
    string.format("keys=%d", #keptKeys))
  realUnsubscribe(keptTopic, keptHandler)

  -- A handler paused inside its owner context (Ethos can pause a callback and
  -- run another one) must not leak that context into the other coroutine.
  local pausedKeys, pausedSubs = {}, {}
  local appPausedKeys, appPausedSubs = {}, {}
  local pausedLoadKey = freshModule("lib/table_clone.lua")
  local pausedTopic = "capture.paused.handler"
  local pausedTaskTopic = "capture.paused.task"
  local function pausedTaskHandler() end
  local function pausedHandler() coroutine.yield() end
  capture.set(appPausedKeys, true)
  bus.capture(appPausedSubs, true)
  realSubscribe(pausedTopic, pausedHandler)
  local publisher = coroutine.create(function() realPublish(pausedTopic, {}) end)
  local ok, err = coroutine.resume(publisher)
  assert(ok, err)
  local task = coroutine.create(function()
    capture.set(pausedKeys)
    bus.capture(pausedSubs)
    requireModule("lib/table_clone.lua")
    realSubscribe(pausedTaskTopic, pausedTaskHandler)
    bus.capture(nil)
    capture.set(nil)
  end)
  local taskOk, taskErr = coroutine.resume(task)
  assert(taskOk, taskErr)
  local resumeOk, resumeErr = coroutine.resume(publisher)
  assert(resumeOk, resumeErr)
  check("a paused handler's context does not leak into another coroutine",
    #appPausedKeys == 0 and #pausedKeys == 1 and pausedKeys[1] == pausedLoadKey
      and #pausedSubs == 3 and pausedSubs[1] == pausedTaskTopic
      and pausedSubs[2] == pausedTaskHandler,
    string.format("app=%d task=%d taskSubs=%d", #appPausedKeys, #pausedKeys, #pausedSubs))
  realUnsubscribe(pausedTopic, pausedHandler)
  realUnsubscribe(pausedTaskTopic, pausedTaskHandler)
  capture.set(nil, true)
  bus.capture(nil, true)

  -- A handler paused inside its capture when that capture is detached must be
  -- rebound too, so resuming it cannot book into the released list reused by
  -- the next session.
  local detachPausedKeys, detachPausedSubs = {}, {}
  local detachPausedTopic = "capture.paused.detach"
  local detachResumeTopic = "capture.paused.detach.resume"
  local detachPausedLoadKey = freshModule("lib/table_clone.lua")
  local function detachPausedChild() end
  local detachReady = false
  local function detachPausedHandler()
    coroutine.yield()
    detachReady = true
    requireModule("lib/table_clone.lua")
    realSubscribe(detachResumeTopic, detachPausedChild)
  end
  capture.set(detachPausedKeys, true)
  bus.capture(detachPausedSubs, true)
  realSubscribe(detachPausedTopic, detachPausedHandler)
  local detachPublisher = coroutine.create(function() realPublish(detachPausedTopic, {}) end)
  local detachOk, detachErr = coroutine.resume(detachPublisher)
  assert(detachOk, detachErr)
  bus.detachCapture(detachPausedSubs, detachPausedKeys)
  for i = #detachPausedSubs, 1, -1 do detachPausedSubs[i] = nil end
  for i = #detachPausedKeys, 1, -1 do detachPausedKeys[i] = nil end
  local detachResumeOk, detachResumeErr = coroutine.resume(detachPublisher)
  assert(detachResumeOk, detachResumeErr)
  check("detaching a capture also clears a paused handler's context",
    detachReady and package.loaded[detachPausedLoadKey] ~= nil
      and #detachPausedKeys == 0 and #detachPausedSubs == 0,
    string.format("keys=%d subs=%d", #detachPausedKeys, #detachPausedSubs))
  realUnsubscribe(detachPausedTopic, detachPausedHandler)
  realUnsubscribe(detachResumeTopic, detachPausedChild)
  capture.set(nil, true)
  bus.capture(nil, true)

  -- A wrapper that saved the session context before teardown must not restore
  -- it after the capture is detached.
  local nestedKeys, nestedSubs = {}, {}
  local nestedTopic = "capture.nested.outer"
  local nestedInnerTopic = "capture.nested.inner"
  local nestedResumeTopic = "capture.nested.resume"
  local nestedLoadKey = freshModule("lib/table_clone.lua")
  local function nestedChild() end
  local nestedRan = false
  local function nestedInner()
    capture.set(nil, true)
    bus.capture(nil, true)
    bus.detachCapture(nestedSubs, nestedKeys)
    for i = #nestedSubs, 1, -1 do nestedSubs[i] = nil end
    for i = #nestedKeys, 1, -1 do nestedKeys[i] = nil end
  end
  local function nestedHandler()
    realPublish(nestedInnerTopic, {})
    requireModule("lib/table_clone.lua")
    realSubscribe(nestedResumeTopic, nestedChild)
    nestedRan = true
  end
  capture.set(nestedKeys, true)
  bus.capture(nestedSubs, true)
  realSubscribe(nestedTopic, nestedHandler)
  realSubscribe(nestedInnerTopic, nestedInner)
  realPublish(nestedTopic, {})
  check("a saved context cannot restore a detached capture",
    nestedRan and package.loaded[nestedLoadKey] ~= nil
      and #nestedKeys == 0 and #nestedSubs == 0,
    string.format("ran=%s keys=%d subs=%d",
      tostring(nestedRan), #nestedKeys, #nestedSubs))
  realUnsubscribe(nestedTopic, nestedHandler)
  realUnsubscribe(nestedInnerTopic, nestedInner)
  realUnsubscribe(nestedResumeTopic, nestedChild)
  capture.set(nil, true)
  bus.capture(nil, true)

  -- An error escaping handler setup (an instruction-budget abort before the
  -- handler pcall) must still restore the owner context.
  local setupKeys, setupSubs = {}, {}
  local setupTopic = "capture.error.setup"
  local function setupHandler() end
  capture.set(setupKeys)
  bus.capture(setupSubs)
  realSubscribe(setupTopic, setupHandler)
  bus.capture(nil)
  capture.set(nil)
  local originalEnter = capture.enter
  capture.enter = function() error("forced enter failure", 0) end
  local savedPrint = _G.print
  _G.print = function() end
  local setupOk = pcall(realPublish, setupTopic, {})
  _G.print = savedPrint
  capture.enter = originalEnter
  local afterSetupKey = freshModule("lib/table_clone.lua")
  requireModule("lib/table_clone.lua")
  check("a raised handler context setup is caught and does not leak",
    setupOk and package.loaded[afterSetupKey] ~= nil and #setupKeys == 0,
    string.format("setupOk=%s keys=%d", tostring(setupOk), #setupKeys))
  realUnsubscribe(setupTopic, setupHandler)

  -- A competing load in another capture must mark the reused module shared
  -- before ownership is reassigned, so tool close cannot evict it.
  local function competingProbe(path, selfCaching)
    local key = NS .. "." .. path:gsub("%.lua$", ""):gsub("/", ".")
    package.loaded[key] = nil
    capture.forget(key)
    local taskResult = {owner = "task", selfCached = selfCaching}
    local toolResult = {owner = "tool", selfCached = selfCaching}
    local loads = 0
    local savedLoadfile = _G.loadfile
    _G.loadfile = function(p, ...)
      if p == path then
        loads = loads + 1
        if loads == 1 then
          return function()
            coroutine.yield()
            if selfCaching then package.loaded[key] = toolResult end
            return toolResult
          end
        end
        return function()
          if selfCaching then package.loaded[key] = taskResult end
          return taskResult
        end
      end
      return savedLoadfile(p, ...)
    end
    local toolKeys, taskKeys = {}, {}
    local toolLoaded, taskLoaded
    local toolCo = coroutine.create(function()
      capture.set(toolKeys)
      toolLoaded = requireModule(path)
      capture.set(nil)
    end)
    local ok, err = coroutine.resume(toolCo)
    assert(ok, err)
    local taskCo = coroutine.create(function()
      capture.set(taskKeys)
      taskLoaded = requireModule(path)
      capture.set(nil)
    end)
    local taskOk, taskErr = coroutine.resume(taskCo)
    assert(taskOk, taskErr)
    local resumeOk, resumeErr = coroutine.resume(toolCo)
    assert(resumeOk, resumeErr)
    _G.loadfile = savedLoadfile
    local winning = package.loaded[key]
    local loadedMatches = winning == taskResult
    local resultsMatch = toolLoaded == winning and taskLoaded == winning
    local isShared = capture.isShared(key)
    local keysOk = #toolKeys == 0
    local detail = string.format("loaded=%s results=%s shared=%s toolKeys=%d",
      tostring(loadedMatches), tostring(resultsMatch), tostring(isShared), #toolKeys)
    package.loaded[key] = nil
    capture.forget(key)
    return loadedMatches and resultsMatch and isShared and keysOk, detail
  end
  local sameOk, sameDetail = competingProbe("lib/capture_competing_same.lua", true)
  check("a competing self-cached load marks the reused module shared",
    sameOk, sameDetail)
  local diffOk, diffDetail = competingProbe("lib/capture_competing_diff.lua", false)
  check("a competing distinct load marks the reused module shared",
    diffOk, diffDetail)
end

H.print(string.format("%s: %d checks, %d failure(s)", failures == 0 and "PASSED" or "FAILED", checks, failures))
os.exit(failures == 0 and 0 or 1)
