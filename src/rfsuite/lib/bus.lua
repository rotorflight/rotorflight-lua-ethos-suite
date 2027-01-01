-- Minimal publish/subscribe message bus.
--
-- This is the ONLY channel the system tool, dashboard widget, and background
-- task are allowed to use to talk to each other. None of them may reach into
-- another subsystem's tables directly, and none of them may stash state on a
-- shared global.
--
-- Every subsystem loads this file the same way:
--   local bus = assert(loadfile("lib/bus.lua"))()
-- `loadfile` alone would produce a *new*, independent chunk (and therefore a
-- new, disconnected bus) on every call, since each subsystem is loaded from
-- its own separate file. To keep a single shared instance without resorting
-- to an ad hoc global, this module caches itself once under a namespaced key
-- in Lua's own module registry (`package.loaded`) -- the same mechanism
-- `require()` uses internally. That key holds exactly one thing: this bus
-- table. It is not a place to accumulate unrelated shared state.
--
-- Only selected topics are retained and replayed to new subscribers.
-- "session.update" is retained because late-opening widgets/pages need the
-- current connection/profile snapshot even if the aircraft is idle.
-- "task.status" is retained so the app can tell whether the background task
-- has ever run before it lets pilots open MSP-backed pages. "app.state" is
-- retained so a dashboard widget instantiated (or reloaded) while the
-- full-screen app/tool already happens to be open still learns that
-- immediately, instead of defaulting to "not running" until the next
-- open/close toggle. "tune_history.state" is retained so a Tune Advisor page
-- opened while a flight is still being read knows to wait for it. Transient
-- command topics such as "msp.request" must NOT be retained: those payloads carry
-- per-page callback closures, and retaining the last one would keep a closed
-- page alive after navigation.

local BUS_VERSION = 5

local cached = package.loaded["rfsuite.bus"]
if cached and cached._version == BUS_VERSION then
  return cached
end

local subscribers = {}
local lastPublished = {}
local retainedTopics = {
  ["session.update"] = true,
  ["task.status"] = true,
  ["app.state"] = true,
  ["tune_history.state"] = true,
}

-- Re-entrancy accounting for publish(). See docs/memory-and-module-lifecycle.md
-- section 11 for why this exists and what it does and does not prove.
--
-- A handler runs INSIDE the pcall() of its own publish()'s loop, and a
-- handler is allowed to publish again -- that is the normal case, and two or
-- three levels of it is ordinary (session.update handler -> battery.config.
-- saved -> its handler). A handler that publishes to a topic whose handler
-- publishes back to the first one is not ordinary: it recurses until
-- something stops it.
--
-- What stops it is not a Lua error. In the reference Lua VM every
-- Lua-to-Lua call is one C stack level, so that recursion consumes the
-- FreeRTOS stack of the task the radio happens to be running it on, and an
-- exhausted task stack writes into whatever sits below it in memory rather
-- than unwinding. On Ethos that is ioMutex. The result is a hardfault and a
-- watchdog reset, not a catchable error -- which is exactly why this has to
-- be prevented by construction rather than caught afterwards.
--
-- The limit is deliberately far above any legitimate nesting and far below
-- anything that could threaten a stack. Its job is to make the worst case
-- FINITE, not to be the last level before an overflow: the real budget is
-- still unknown, because what system.getMemoryUsage().mainStackAvailable
-- actually counts is an open question (raised with the Ethos firmware
-- author in rotorflight/rotorflight-lua-ethos-suite#2420). maxPublishDepth
-- publishes the deepest chain actually observed, so this constant can later
-- be set from a measurement instead of from a judgement.
local MAX_PUBLISH_DEPTH = 8

-- Both are plain numbers, not tables: read once per memory log line, and
-- nothing here should allocate to answer a question.
local publishDepth = 0
local maxPublishDepth = 0

-- Iteration copies, reused across publishes. A publish takes one from the pool and
-- gives it back when it returns. A table is never shared between two publishes
-- that are running at once, so recoverAfterStop() may reset the depth while a
-- callback is paused inside a publish: the paused frame keeps its own copy and
-- still walks every handler it started with. See publish() for why slots are
-- cleared as handlers run to prevent closure retention. A copy whose publish was
-- cut off is not returned and is collected.
local snapshotPool = {}
local snapshotPoolCount = 0

-- An owner's subscriptions, so that it can let go of them again
-- (tasks/background.lua's unloadTask, app/tool.lua's close): topic, handler,
-- owner, ... where owner is the module whose body made it (lib/require.lua says
-- which), or false for one the caller made itself. Coroutine-scoped by default;
-- the allCoroutines form is the system tool's open session, as in lib/require.lua.
local captures = {}
local running = coroutine and coroutine.running

-- Contexts record a capture list's token rather than the list itself:
-- detaching a session invalidates its token, so a wrapper that saved the token
-- before teardown cannot restore the retired list afterwards. A token lives
-- across a session's normal capture on/off cycles (a handler keeps its owner
-- between callbacks) and is replaced when the list is activated after detach.
local captureTokens = setmetatable({}, { __mode = "k" })
local function tokenFor(list)
  local token = captureTokens[list]
  if token and token.valid then return token end
  token = { list = list, valid = true }
  captureTokens[list] = token
  return token
end
local function invalidateToken(list)
  local token = captureTokens[list]
  if token then
    token.valid = false
    captureTokens[list] = nil
  end
end
local function validContext(context)
  if context == nil or context == false then return context end
  if context.valid then return context end
  return false
end

-- A handler's registrations belong to the subsystem that registered it, not to
-- whichever capture happens to be active when it runs: a task handler invoked
-- by a tool page's publish must not be attributed to the tool session. Each
-- handler keeps the require and bus capture lists that were active when it
-- subscribed, or false when it was deliberately registered outside every
-- capture (dashboard/ActiveLook widget handlers). No entry keeps the
-- pre-existing active-capture behaviour.
local handlerRequire = {}
local handlerBus = {}
local handlerRefs = {}
-- Set while a handler runs (see callHandler): that handler's owner context,
-- keyed by the running coroutine so a paused callback cannot leak its owner
-- into another callback. Weak keys let a finished coroutine's entry go with it.
local contexts = setmetatable({}, { __mode = "k" })
local noCoroutineKey = {}

local function contextKey()
  if running then
    local current = running()
    if current ~= nil then return current end
  end
  return noCoroutineKey
end

local function activeCapture()
  local context = contexts[contextKey()]
  if context ~= nil then
    if context and context.valid then return context.list end
    return nil
  end
  if not running then
    local n = #captures
    return n > 0 and captures[n].list or nil
  end
  local current = running()
  -- The coroutine's own capture wins over an all-coroutines one added later:
  -- Ethos can pause a task callback and open the tool before it resumes, and
  -- the resumed task's subscriptions must still belong to the task.
  for i = #captures, 1, -1 do
    local entry = captures[i]
    if not entry.all and entry.owner == current then
      return entry.list
    end
  end
  for i = #captures, 1, -1 do
    local entry = captures[i]
    if entry.all then
      return entry.list
    end
  end
  return nil
end
local function capture(list, allCoroutines)
  if list then
    -- Adding the all-coroutines capture is idempotent: it is the tool's one
    -- session, and a retried open after an interrupted activation or close
    -- must not stack a second entry for the same list.
    if allCoroutines then
      for i = #captures, 1, -1 do
        if captures[i].all and captures[i].list == list then return end
      end
    end
    tokenFor(list)
    captures[#captures + 1] = {
      list = list,
      owner = (not allCoroutines) and running and running() or nil,
      all = allCoroutines == true,
    }
    return
  end
  local current = running and running() or nil
  if allCoroutines then
    -- Remove every all-coroutines entry: only the tool uses this form, and a
    -- retried close after an interrupted deactivation must leave none behind.
    for i = #captures, 1, -1 do
      if captures[i].all then table.remove(captures, i) end
    end
    return
  end
  for i = #captures, 1, -1 do
    local entry = captures[i]
    if not entry.all and (not running or entry.owner == current) then
      table.remove(captures, i)
      return
    end
  end
end

-- Removes every entry of this list (not the all-coroutines one). Repeating it finds nothing more to
-- remove, so a removal that a stop cut off is finished by the next one (#3017). capture(nil) removes
-- one entry per call.
local function releaseCapture(list)
  for i = #captures, 1, -1 do
    if captures[i].list == list and not captures[i].all then table.remove(captures, i) end
  end
end

-- Saved/restored by requireCapture.withoutCapture() so work run inside it is
-- outside this module's captures too. false suspends every capture for the
-- current coroutine, the same value an uncaptured handler carries.
local function enterContext(owner)
  local key = contextKey()
  local previous = contexts[key]
  contexts[key] = owner and tokenFor(owner) or false
  return previous
end

local function leaveContext(previous)
  contexts[contextKey()] = validContext(previous)
end

-- Read-only accessor for the running coroutine's saved context, so callers
-- that transition it (requireCapture.withoutCapture) can restore what was
-- there even if the transition raises after writing.
local function currentContext()
  return contexts[contextKey()]
end

-- Clear a capture's bindings from handlers that are still subscribed (a
-- subscription kept because its module is shared or kept), and from any
-- coroutine context still holding the released list (a handler paused inside
-- callHandler()). The capture lists are cleared in place and reused by the
-- next session, so a kept handler must not keep booking its later loads and
-- subscriptions to them.
local function detachCapture(list, requireList)
  if list ~= nil then
    invalidateToken(list)
    for handler, owner in pairs(handlerBus) do
      if owner == list then handlerBus[handler] = false end
    end
    for key, owner in pairs(contexts) do
      if owner == list or (owner and owner.list == list) then contexts[key] = false end
    end
  end
  if requireList ~= nil then
    for handler, owner in pairs(handlerRequire) do
      if owner == requireList then handlerRequire[handler] = false end
    end
    local requireCapture = package.loaded["rfsuite.lib.require_capture"]
    if requireCapture and requireCapture.detach then
      requireCapture.detach(requireList)
    end
  end
end

-- Runs the handler with its owner contexts installed. Separate from
-- callHandler so the whole setup/handler/restore sequence is protected:
-- Ethos's instruction limit can fire on any instruction, including the setup
-- or restore lines, not only inside the handler.
local function runHandler(handler, payload, requireCapture, requireOwner, busOwner, key, previousBus)
  if busOwner ~= nil then
    contexts[key] = busOwner and tokenFor(busOwner) or false
  end
  local requirePrevious
  if requireOwner ~= nil and requireCapture then
    requirePrevious = requireCapture.enter(requireOwner)
  end
  local ok, err = pcall(handler, payload)
  if requireOwner ~= nil and requireCapture then
    requireCapture.leave(requirePrevious)
  end
  contexts[key] = validContext(previousBus)
  return ok, err
end

-- Recursively call a handler under its own capture context. Returns pcall's
-- results; the caller reports any error. Nested publishes restore each context
-- on the way out. No closure or table is built per call.
local function callHandler(handler, payload)
  local requireOwner = handlerRequire[handler]
  local busOwner = handlerBus[handler]
  if requireOwner == nil and busOwner == nil then
    return pcall(handler, payload)
  end
  local requireCapture = package.loaded["rfsuite.lib.require_capture"]
  local key = contextKey()
  local previousBus = contexts[key]
  local previousRequire
  if requireOwner ~= nil and requireCapture then
    previousRequire = requireCapture.context()
  end
  local completed, handlerOk, handlerErr =
    pcall(runHandler, handler, payload, requireCapture, requireOwner, busOwner, key, previousBus)
  if completed then
    return handlerOk, handlerErr
  end
  -- An error escaped runHandler before it could restore. Put both contexts
  -- back so later callbacks do not inherit this handler's owner.
  contexts[key] = validContext(previousBus)
  if requireOwner ~= nil and requireCapture then
    requireCapture.leave(previousRequire)
  end
  return false, handlerOk
end

-- uncaptured: registration belongs to the caller's own lifecycle (a widget,
-- not the tool session), even when the tool's all-coroutines capture is active.
local function subscribe(topic, handler, uncaptured)
  local list = subscribers[topic]
  if not list then
    list = {}
    subscribers[topic] = list
  end
  list[#list + 1] = handler
  local requireCapture = package.loaded["rfsuite.lib.require_capture"]
  local captureList = not uncaptured and activeCapture() or nil
  local requireList = not uncaptured and requireCapture and requireCapture.active() or nil
  if captureList then
    local n = #captureList
    captureList[n + 1] = topic
    captureList[n + 2] = handler
    captureList[n + 3] = requireCapture and requireCapture.loading() or false
  end
  -- Count every registration, not only a captured one: a handler subscribed
  -- first outside any capture and later under one has two entries, and
  -- unsubscribing the first must not drop its owner context while the second
  -- remains.
  local refs = handlerRefs[handler]
  if refs then
    handlerRefs[handler] = refs + 1
  else
    handlerRefs[handler] = 1
  end
  if (uncaptured or captureList or requireList)
      and handlerBus[handler] == nil and handlerRequire[handler] == nil then
    if uncaptured then
      handlerBus[handler] = false
      handlerRequire[handler] = false
    else
      handlerBus[handler] = captureList
      handlerRequire[handler] = requireList
    end
  end

  local last = retainedTopics[topic] and lastPublished[topic] or nil
  if last ~= nil then
    local replayKey = contextKey()
    local replayBus = contexts[replayKey]
    local replayRequire
    if requireCapture then replayRequire = requireCapture.context() end
    local called, ok, err = pcall(callHandler, handler, last)
    contexts[replayKey] = validContext(replayBus)
    if requireCapture then requireCapture.leave(replayRequire) end
    if not called then
      ok, err = false, ok
    end
    if not ok then
      print("[bus] handler error replaying last '" .. topic .. "' to new subscriber: " .. tostring(err))
    end
  end

  return handler
end

local function unsubscribe(topic, handler)
  local list = subscribers[topic]
  if list then
    local removed = 0
    for i = #list, 1, -1 do
      if list[i] == handler then
        table.remove(list, i)
        removed = removed + 1
      end
    end
    if removed > 0 then
      local refs = handlerRefs[handler]
      if refs then
        refs = refs - removed
        if refs <= 0 then
          handlerRefs[handler] = nil
          handlerRequire[handler] = nil
          handlerBus[handler] = nil
        else
          handlerRefs[handler] = refs
        end
      end
    end
  end
  -- Drop the capture records last: if teardown is interrupted before the live
  -- handler is removed, the capture list still carries this subscription for
  -- close()/unload to finish on the next pass. Removing the records only after
  -- the live removal keeps that recovery path available, and retrying after a
  -- live removal still clears a record that was left behind.
  for c = 1, #captures do
    local captured = captures[c].list
    for i = #captured - 2, 1, -3 do
      if captured[i] == topic and captured[i + 1] == handler then
        table.remove(captured, i + 2)
        table.remove(captured, i + 1)
        table.remove(captured, i)
      end
    end
  end
end

-- One publish()'s handler loop; see publish() for why it is a separate
-- function run under pcall. Module-level so no closure is built per publish.
local function dispatch(snapshot, count, topic, payload)
  for i = 1, count do
    local handler = snapshot[i]
    snapshot[i] = nil
    if handler then
      local ok, err = callHandler(handler, payload)
      if not ok then
        print("[bus] handler error on '" .. topic .. "': " .. tostring(err))
      end
    end
  end
end

-- Runs one publish level under the same pcall as dispatch: the depth increment
-- and max-depth update must be inside the protected call, or an instruction
-- limit on one of those lines leaks a depth level with no outer publish to
-- restore it.
local function runPublishLevel(depth, snapshot, count, topic, payload)
  publishDepth = depth + 1
  if publishDepth > maxPublishDepth then
    maxPublishDepth = publishDepth
  end
  return dispatch(snapshot, count, topic, payload)
end

local function publish(topic, payload)
  if retainedTopics[topic] then
    lastPublished[topic] = payload
  else
    lastPublished[topic] = nil
  end

  local list = subscribers[topic]
  if not list then
    return
  end
  -- Iterate a copy so a handler unsubscribing mid-publish can't skip entries.
  -- The copy is pooled rather than built per publish: this runs at up to 20 Hz
  -- for session.update, and a fresh table every time was the single largest
  -- allocation on that path. Each copy is filled from scratch on every publish, so
  -- the set of handlers a publish sees is
  -- still the one that was subscribed when it started -- a handler
  -- unsubscribing mid-publish keeps its turn in that publish and stops
  -- receiving the next one, exactly as before.
  --
  -- Only indices 1..count are read while filling and iterating. Each slot is
  -- cleared back to nil upon retrieval so the snapshot pool does not retain
  -- closures (and their upvalues, e.g. closed PageRuntime instances) after
  -- publish finishes or subscribers unsubscribe.
  --
  -- In PUC-Rio Lua, assigning nil to table array slots does NOT shrink the
  -- allocated C array (sizearray remains unchanged without a rehash), so
  -- writing 1..count on subsequent publishes still allocates 0.0 bytes.
  --
  -- Each publish walks its own copy, taken from the pool, so a handler that
  -- publishes to another topic cannot overwrite the copy the outer loop is walking.

  -- Checked before the increment, so the trip raises with the counter still
  -- balanced. The error unwinds exactly ONE level -- into the pcall() of the
  -- publish() that invoked the offending handler -- so the cycle is cut, that
  -- publish()'s existing handler-error branch reports it through the print
  -- below, and every publish() still decrements on the way back out. It is
  -- loud on purpose: a silently dropped publish is indistinguishable from a
  -- bus that works.
  if publishDepth >= MAX_PUBLISH_DEPTH then
    error("bus.publish recursion limit reached (" .. MAX_PUBLISH_DEPTH ..
      ") while publishing '" .. tostring(topic) .. "'", 0)
  end

  local count = #list
  local snapshot
  local poolN = snapshotPoolCount
  if poolN > 0 then
    -- The count goes down first. A stop between the two lines then loses one table and
    -- leaves no slot below the count empty; the other order left a nil to pop (#3017).
    snapshotPoolCount = poolN - 1
    snapshot = snapshotPool[poolN]
    snapshotPool[poolN] = nil
  else
    snapshot = {}
  end
  for i = 1, count do
    snapshot[i] = list[i]
  end

  -- The loop (including the depth increment and max-depth update) runs under
  -- pcall and the depth is restored by assignment, not decremented, because an
  -- error can be raised outside every handler's own pcall: Ethos's "Max
  -- instructions count reached" fires on whichever instruction crosses the
  -- limit, including this loop's own between handlers. A plain decrement after
  -- the loop would then be skipped, and after MAX_PUBLISH_DEPTH such aborts
  -- every publish -- msp.request included -- would fail until the script
  -- reloaded. Restoring the saved depth also undoes anything a nested publish
  -- leaked. Read the context before the protected call so the only unprotected
  -- window has no side effect on publishDepth.
  local requireCapture = package.loaded["rfsuite.lib.require_capture"]
  local publishKey = contextKey()
  local publishBus = contexts[publishKey]
  local publishRequire
  if requireCapture then publishRequire = requireCapture.context() end
  local depth = publishDepth
  local ok, err = pcall(runPublishLevel, depth, snapshot, count, topic, payload)
  publishDepth = depth
  contexts[publishKey] = validContext(publishBus)
  if requireCapture then requireCapture.leave(publishRequire) end
  if not ok then
    for i = 1, count do snapshot[i] = nil end
  end
  -- Returned after the restore above, so a cut-off restore never hands out a copy
  -- that is still in use. dispatch() has cleared every slot it read.
  -- The slot is written before the count goes up: a stop in between leaves an unused slot above the count.
  local pushN = snapshotPoolCount + 1
  snapshotPool[pushN] = snapshot
  snapshotPoolCount = pushN
  if not ok then error(err, 0) end
end

-- The deepest publish() nesting actually observed, in frames. 0 before
-- anything has been published. Exposed as a function so the counter has
-- exactly one home: a mirrored field on the table would be a second copy
-- that can drift from the one the guard reads.
local function observedMaxPublishDepth()
  return maxPublishDepth
end

-- Called at the start of a callback after an earlier one was cut off at the
-- instruction limit (#3017). The cut-off code can stop before it puts the nesting
-- depth and the owner back, so the next publish would be refused at the recursion
-- limit, and the next load would be attributed to the wrong owner.
-- stoppedKey is callbackKey() read in the cut-off callback: contexts are keyed by
-- coroutine, and the owner was set in that one, not in the one running now.
-- Frames still suspended elsewhere restore their own saved values when they finish,
-- and their snapshot is not shared with later publishes (see publish()), so the
-- depth reset does not corrupt a paused publish.
local function recoverAfterStop(stoppedKey)
  publishDepth = 0
  contexts[noCoroutineKey] = nil
  contexts[stoppedKey or contextKey()] = nil
end

-- The key of the running callback, for recoverAfterStop() on the next tick.
local function callbackKey()
  return contextKey()
end

local bus = {
  _version = BUS_VERSION,
  subscribe = subscribe,
  unsubscribe = unsubscribe,
  publish = publish,
  maxPublishDepth = observedMaxPublishDepth,
  capture = capture,
  releaseCapture = releaseCapture,
  context = currentContext,
  enterContext = enterContext,
  leaveContext = leaveContext,
  detachCapture = detachCapture,
  recoverAfterStop = recoverAfterStop,
  callbackKey = callbackKey,
}

package.loaded["rfsuite.bus"] = bus

return bus
