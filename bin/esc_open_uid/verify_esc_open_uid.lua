-- Behaviour check for #2869: an ESC editor opened before its flight controller's
-- UID is confirmed does not read yet, and binds the data it reads to that board.
--
-- Run it:
--     lua5.4 bin/esc_open_uid/verify_esc_open_uid.lua
--
-- What it drives: the real src/rfsuite/app/pages/esc_forward_vendor.lua open() with
-- stubs for its modules. The bus replays the last session.update to a new subscriber,
-- as lib/bus.lua does, so the editor sees the session as it is when it opens.
--
-- What it pins:
--   * a board confirmed when the editor opens: the read goes out at once, and the
--     editor is bound to that board;
--   * a board not yet confirmed when the editor opens: no read is sent until the
--     board confirms, and the editor is bound to the board that confirmed;
--   * a confirmed handshake without an mcuId does not start the read;
--   * a board that confirms after the read went out does not replace the bound id;
--   * leaving the editor before any board confirms sends no read and drops the
--     session subscription.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")
local SUITE_PREFIX = SUITE .. "/"

local checks, failures = 0, 0
local out = print

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    out(string.format("  ok    %s", label))
  else
    failures = failures + 1
    out(string.format("  FAIL  %s", label))
    if detail then out("        " .. tostring(detail)) end
  end
end

local A_MCU, B_MCU = "AAAA", "BBBB"
local ESC_SIGNATURE = 7

-- ── module stubs ───────────────────────────────────────────────────────

local subscribers, lastUpdate, queue, built

local function resetRadio()
  subscribers, lastUpdate, queue, built = {}, nil, {}, {}
end

-- lib/bus.lua: subscribe replays the last retained session.update at once.
local bus = {}
function bus.subscribe(topic, handler)
  subscribers[topic] = subscribers[topic] or {}
  table.insert(subscribers[topic], handler)
  if topic == "session.update" and lastUpdate ~= nil then
    handler(lastUpdate)
  end
  return handler
end
function bus.unsubscribe(topic, handler)
  local list = subscribers[topic] or {}
  for i = #list, 1, -1 do
    if list[i] == handler then table.remove(list, i) end
  end
end
function bus.publish(topic, payload)
  if topic == "msp.request" then
    queue[#queue + 1] = payload
    return
  end
  if topic == "session.update" then
    lastUpdate = payload
    local snapshot = {}
    for i, h in ipairs(subscribers[topic] or {}) do snapshot[i] = h end
    for _, h in ipairs(snapshot) do h(payload) end
  end
end

local function sessionCount()
  return #(subscribers["session.update"] or {})
end

package.loaded["rfsuite.lib.bus"] = bus
package.loaded["rfsuite.lib.require"] = function(path)
  local modules = {
    ["app/page_runtime.lua"] = {
      new = function(cfg)
        local rt = { cfg = cfg, loadedInitial = false, disposed = false }
        function rt.buildChrome() end
        function rt.loadInitial() rt.loadedInitial = true end
        function rt.dispose() rt.disposed = true end
        function rt.goBack() end
        built[#built + 1] = rt
        return rt
      end,
    },
    ["app/field_layout.lua"] = { buildSingle = function() end },
    ["lib/msp_4wif_esc_fwd_prog.lua"] = { buildWriteMessage = function() return {} end },
    ["lib/bus.lua"] = bus,
    ["app/close_key.lua"] = { shouldHandleClose = function() return false end },
    ["app/header.lua"] = { build = function() end },
    ["app/esc_error.lua"] = { addLines = function() end, addTextLine = function() end },
    ["app/progress_dialog.lua"] = {
      SPEED = { DEFAULT = 1.0, SLOW = 0.5 },
      open = function() return { value = function() end, close = function() end } end,
    },
  }
  local m = modules[path]
  assert(m, "unexpected module " .. tostring(path))
  return m
end

_G.form = {
  clear = function() end,
  addLine = function() end,
  addExpansionPanel = function() return { open = function() end } end,
}

local mspModule = {
  EXPECTED_SIGNATURE = ESC_SIGNATURE,
  FIELD_META = {},
  buildReadMessage = function(onData, onError)
    return { command = "esc_read", onData = onData, onError = onError }
  end,
}

local esc = dofile(SUITE_PREFIX .. "app/pages/esc_forward_vendor.lua")

-- Opens the editor the way the page does and returns the handlers it registered.
local function openEditor()
  local opts = {}
  opts.onBack = function() end
  opts.setEventHandler = function() end
  opts.setWakeupHandler = function(fn) opts.wakeup = fn end
  opts.setPaintHandler = function() end
  opts.setCleanupHandler = function(fn) opts.cleanup = fn end
  local config = {
    mspModule = mspModule,
    fields = {},
    pageTitle = "ESC",
  }
  esc.open(opts, config)
  return opts
end

local function session(confirmed, mcu)
  return { handshake = { mcuId = confirmed }, mcuId = mcu }
end

-- The read the editor published, answered as the FC would.
local function answerRead(data)
  local message = table.remove(queue, 1)
  assert(message, "no read on the queue")
  message.onData(data or { esc_signature = ESC_SIGNATURE })
end

-- ── cases ──────────────────────────────────────────────────────────────

out("A board confirmed when the editor opens: the read goes out at once")
do
  resetRadio()
  bus.publish("session.update", session(true, A_MCU))
  local opts = openEditor()
  check("one read is sent at once", #queue == 1, "queued " .. #queue)
  answerRead()
  opts.wakeup()
  check("the editor is built", #built == 1)
  check("the editor is bound to board A", built[1] and built[1].cfg.initialMcuId == A_MCU,
    tostring(built[1] and built[1].cfg.initialMcuId))
  if opts.cleanup then opts.cleanup() end
end

out("A board not yet confirmed when the editor opens: the read waits for it")
do
  resetRadio()
  bus.publish("session.update", session(false, nil))
  local opts = openEditor()
  check("no read is sent before the UID is confirmed", #queue == 0, "queued " .. #queue)
  bus.publish("session.update", session(false, nil))
  check("still no read while the handshake is pending", #queue == 0, "queued " .. #queue)
  bus.publish("session.update", session(true, nil))
  check("no read while the handshake has no mcuId", #queue == 0, "queued " .. #queue)
  bus.publish("session.update", session(true, A_MCU))
  check("the read goes out once board A confirms", #queue == 1, "queued " .. #queue)
  bus.publish("session.update", session(true, B_MCU))
  check("a later board does not start a second read", #queue == 1, "queued " .. #queue)
  answerRead()
  opts.wakeup()
  check("the editor is built", #built == 1)
  check("the editor is bound to board A, not to B",
    built[1] and built[1].cfg.initialMcuId == A_MCU, tostring(built[1] and built[1].cfg.initialMcuId))
  if opts.cleanup then opts.cleanup() end
end

out("Leaving the editor before any board confirms")
do
  resetRadio()
  bus.publish("session.update", session(false, nil))
  local opts = openEditor()
  check("the editor holds a session subscription while it waits", sessionCount() == 1,
    "subscriptions " .. sessionCount())
  opts.cleanup()
  check("the session subscription is dropped on leaving", sessionCount() == 0,
    "subscriptions " .. sessionCount())
  bus.publish("session.update", session(true, A_MCU))
  check("no read is sent after the editor was left", #queue == 0, "queued " .. #queue)
end

out(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
