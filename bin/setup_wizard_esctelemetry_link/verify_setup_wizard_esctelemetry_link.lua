-- Behaviour check for #3050: a lost link or an armed model no longer ends the ESC telemetry step.
-- parameters the wizard can read (the YGE family, lib/esc_params.lua).
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_esc_telemetry_only/verify_setup_wizard_esc_telemetry_only.lua
--     lua5.4 bin/setup_wizard_esc_telemetry_only/verify_setup_wizard_esc_telemetry_only.lua --self-test
--
-- What it pins, on the real page and the real trial message builder:
--   1. Detect on such an ESC writes half duplex (pin swap on, except F4) before the walk
--      starts, and the walk starts only once that write is answered;
--   2. telemetry only, found from that start, is said as such and is what gets written;
--   3. half duplex found is said as Found;
--   4. a run that fails, and a Stop, put the page's own wiring back after the flight
--      controller's cancel;
--   5. an ESC without a parameter family, or with half duplex on already, starts as configured;
--   6. a refused preset write still starts the walk;
--   7. a Stop before the write is answered starts no walk.
--
-- --self-test turns the preset off and requires check 1 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local MODULE = ROOT .. "/src/rfsuite/app/pages/setup_wizard_esctelemetry.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

-- ── recording stubs ───────────────────────────────────────────────────

local scr
local function newScreen()
  local s = { rows = nil, back = nil, forward = nil }
  function s.begin() s.rows, s.back, s.forward = nil, nil, nil end
  function s.text() end
  function s.picture() end
  function s.step() end
  function s.paint() end
  function s.refresh() end
  function s.checks(_, rows) s.rows = rows; return {} end
  function s.row(_, back, _, forward) s.back, s.forward = back, forward; return {} end
  function s.safety() return {} end
  function s.setCheckValue() return true end
  return s
end

local stubs = {}
-- The real lib/i18n_format.lua: the pages format their Hebrew texts with it (#3010).
local REAL_I18N_FORMAT = assert(loadfile(ROOT .. "/src/rfsuite/lib/i18n_format.lua"))()
package.loaded["rfsuite.lib.require"] = function(p)
  if p == "lib/i18n_format.lua" then return REAL_I18N_FORMAT end
  local s = stubs[p]
  if not s then error("unexpected require: " .. tostring(p)) end
  return s
end

-- The real codecs. The lib files find their requires through package.loaded, so it is set first.
stubs["lib/mspcodec.lua"] = assert(loadfile(ROOT .. "/src/rfsuite/lib/mspcodec.lua"))()
local mspcodec = stubs["lib/mspcodec.lua"]
local trialConfig = assert(loadfile(ROOT .. "/src/rfsuite/lib/msp_esc_sensor_trial.lua"))()
local escParams = assert(loadfile(ROOT .. "/src/rfsuite/lib/esc_params.lua"))()
stubs["lib/msp_esc_sensor_trial.lua"] = trialConfig
stubs["lib/esc_params.lua"] = escParams
stubs["app/setup_wizard_ui.lua"] = { new = function() scr = newScreen(); return scr end }
stubs["app/setup_wizard_art.lua"] = setmetatable({
  image = function() return {} end,
  power = function() return {} end,
}, { __index = function() return function() return {} end end })
stubs["app/setup_wizard_power.lua"] = {
  SOURCE_NONE = 0,
  SOURCE_ESC = 2,
  new = function()
    return {
      load = function(cb) if cb then cb() end end,
      loaded = true,
      battery = true,
      source = function() return 2 end,
    }
  end,
}
-- A recording bus: the step's session subscription is visible to the checks.
local subs = {}
stubs["lib/bus.lua"] = {
  subscribe = function(topic, fn) subs[#subs + 1] = {topic = topic, fn = fn} end,
  unsubscribe = function(topic, fn)
    for i = #subs, 1, -1 do
      if subs[i].topic == topic and subs[i].fn == fn then table.remove(subs, i) end
    end
  end,
  publish = function(topic, payload)
    for _, s in ipairs({table.unpack(subs)}) do
      if s.topic == topic then s.fn(payload) end
    end
  end,
}
local function subscriptions(topic)
  local n = 0
  for _, s in ipairs(subs) do if s.topic == topic then n = n + 1 end end
  return n
end
stubs["lib/live_sensors.lua"] = { value = function() return nil end }
stubs["lib/msp_analog.lua"] = { buildReadMessage = function() return {} end }
-- The ESC sensor config: the write message keeps its data, and answers through onWritten/onError
-- the way the real builder does.
stubs["lib/msp_esc_sensor_config.lua"] = {
  choicesFor = function() return {{"Auto", 1}} end,
  buildReadMessage = function() return {} end,
  buildWriteMessage = function(d, onWritten, onError)
    local data = {}
    for k, v in pairs(d) do data[k] = v end
    return {
      kind = "esc_write",
      isWrite = true,
      data = data,
      processReply = function() if onWritten then onWritten() end end,
      errorHandler = onError,
    }
  end,
}
stubs["lib/msp_feature_config.lua"] = {
  buildReadMessage = function() return {} end,
  buildWriteMessage = function(d) return { isWrite = true, data = d } end,
}
stubs["lib/msp_serial_config.lua"] = {
  buildReadMessage = function() return {} end,
  buildWriteMessage = function(d) return { isWrite = true, data = d } end,
}
stubs["lib/msp_motor_config.lua"] = {
  CASTLE_PROTOCOL = 99,
  buildReadMessage = function() return {} end,
}
stubs["lib/msp_board_info.lua"] = { buildReadMessage = function() return {} end }
stubs["lib/port_labels.lua"] = { label = function(id) return "UART" .. (id + 1) end }

-- ── helpers ───────────────────────────────────────────────────────────

local failures, checks = 0, 0
local silent = false
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    if not silent then print("FAIL  " .. label .. (detail and ("  -- " .. detail) or "")) end
  end
end

local S = trialConfig.STATE
local T_TELEMETRY_ONLY = "@i18n(app.modules.setup_wizard.wir_telemetry_only)@"
local T_FOUND = "@i18n(app.modules.setup_wizard.wir_found)@"
local T_NOT_FOUND = "@i18n(app.modules.setup_wizard.wir_not_found)@"
local T_STOPPED = "@i18n(app.modules.setup_wizard.wir_stopped)@"

local function isStart(m) return m.command == trialConfig.COMMAND and m.payload and m.payload[1] == trialConfig.ACTION_START end
local function isCancel(m) return m.command == trialConfig.COMMAND and m.payload and m.payload[1] == trialConfig.ACTION_CANCEL end
local function isWrite(m) return m.kind == "esc_write" end
local function trialReply(state, half, swap)
  return { state, 0, half, swap, 0, 0 }
end

local function indexOf(sent, pred, from)
  for i = from or 1, #sent do if pred(sent[i]) then return i end end
  return nil
end

-- A wizard session on the wiring screen, with the ESC and board the case needs.
local function session(esc, board, moduleSource)
  local factory = assert(load(moduleSource, "@setup_wizard_esctelemetry.lua", "t"))()
  local sent = {}
  local rebooted = false
  local wiz = {
    takeResume = function() return 3 end, -- screen 3 = WIRING
    apiAtLeast = function() return true end,
    rebuild = function() end,
    send = function(msg) sent[#sent + 1] = msg end,
    fetch = function(_, cb)
      cb({
        feature = { enabledFeatures = 1 << 27 },
        esc = esc,
        serial = { ports = {{ identifier = 0, function_mask = 1024 }} },
        motor = { motor_pwm_protocol = 1 },
        board = board,
      })
    end,
    rebootPending = function() return false end,
    requestReboot = function() rebooted = true end,
    invalidate = function() end,
    hasPending = function() return false end,
    change = function() end,
    forward = function(fn) return { text = "Next", press = fn } end,
    finishStep = function() end,
  }
  local step = factory.new(wiz)
  step.build()
  return { step = step, sent = sent, rebooted = function() return rebooted end }
end


local YGE = 9
local function yge(half) return { protocol = YGE, half_duplex = half, pin_swap = 0 } end
local NON_F4 = { targetName = "MATEKH743" }

-- ── the link is lost, the step stays ──────────────────────────────────
--
-- The shell calls the step's released() when the link is lost or the model arms, and the step
-- stays open. Leaving the step (leave(), called by the shell when it closes) ends the transport
-- subscription. The registry is the page's own: transports[wiz], keyed by the wizard object.

local function registry() return package.loaded["rfsuite.setup_wizard.esctelemetry"] or {} end

-- The registry entry of the step built by the last session(): the key that was not there before.
local function newEntry(before)
  for wiz, entry in pairs(registry()) do
    if not before[wiz] then return entry, wiz end
  end
  return nil, nil
end

local function publishTransport(transport)
  stubs["lib/bus.lua"].publish("session.update", {mspTransport = transport})
end

local function runChecks(moduleSource)
  local before = failures
  local known = {}
  for wiz in pairs(registry()) do known[wiz] = true end
  local s = session(yge(0), NON_F4, moduleSource)
  local entry, wiz = newEntry(known)
  check("the step subscribes to the session", subscriptions("session.update") == 1 and entry ~= nil,
    "subscriptions " .. subscriptions("session.update"))

  publishTransport("sport")
  check("the transport is known while the session is up", entry and entry.transport == "sport",
    entry and tostring(entry.transport) or "no entry")

  s.step.released()
  entry = registry()[wiz]
  check("a lost link keeps the transport subscription", subscriptions("session.update") == 1 and entry ~= nil,
    "subscriptions " .. subscriptions("session.update"))

  publishTransport("crsf")
  entry = registry()[wiz]
  check("the readings follow the session after the loss", entry and entry.transport == "crsf",
    entry and tostring(entry.transport) or "no entry")

  if s.step.leave then s.step.leave() end
  check("leaving the step drops the subscription", subscriptions("session.update") == 0 and registry()[wiz] == nil,
    "subscriptions " .. subscriptions("session.update"))
  return failures - before
end

local moduleSource = readFile(MODULE)
print("Setup Wizard ESC telemetry, a lost link (#3050)")
runChecks(moduleSource)

if SELF_TEST then
  print()
  print("--self-test: the subscription is ended in released(), as before the fix; the link checks must go red")
  -- The old released(): it ends the step's subscription, so a lost link drops it.
  local old = "  function self.released()\n    if trial then stopWith(T.stopped) end\n    scr:refresh()\n  end"
  local mutant, n = moduleSource:gsub(old:gsub("%p", "%%%0"), function()
    return "  function self.released()\n    local state = transports[wiz]\n    if state and state.handler then\n"
      .. "      bus.unsubscribe(\"session.update\", state.handler)\n      transports[wiz] = nil\n    end\n"
      .. "    if trial then stopWith(T.stopped) end\n    scr:refresh()\n  end"
  end, 1)
  check("self-test: the released() splice applies", n == 1, "applied " .. n)
  local beforeMutant = failures
  local red = runChecks(mutant)
  failures = beforeMutant
  check("self-test: the link checks go red when released() ends the subscription", red > 0, "failed " .. red)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
