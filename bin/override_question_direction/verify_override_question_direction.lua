-- Behaviour check for Issue #2934: Yes to "disable" must not switch the servo override on
-- again when the override has ended by itself in the meantime.
--
-- Run it:
--     lua5.4 bin/override_question_direction/verify_override_question_direction.lua
--
-- What it drives, and why:
--   * The real app/pages/servos_pwm.lua and app/pages/servos_bus.lua, and the real
--     app/page_runtime.lua. Status, mixer and serial-config reads are stubs that the scenario
--     answers. The scenario runs once per page.
--   * The override is switched on from the list's question. The question to disable it is
--     asked while the override is on. The FC gives no answer for longer than the override's
--     timeout (API 12.10), so the keeper ends the override and the list's wakeup clears it.
--     Then Yes is pressed.
--   * The check is that Yes sends no write-all (command 196) at all, neither the override-off
--     write nor the centre value. Against the unfixed page Yes enables the override again.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  local last = 0
  for i = 1, #path do
    local ch = path:sub(i, i)
    if ch == "/" or ch == string.char(92) then last = i end
  end
  if last == 0 then return "." end
  return path:sub(1, last - 1)
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local function resolvePath(name)
  local f = io.open(name, "r")
  if f then f:close() return name end
  return SUITE .. "/" .. name
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then path = resolvePath(path) end
  if env ~= nil then return realLoadfile(path, mode, env)
  elseif mode ~= nil then return realLoadfile(path, mode)
  else return realLoadfile(path) end
end

local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk, err = loadfile(resolvePath(name))
  if not chunk then error(err) end
  local ok, result = pcall(chunk)
  if not ok then error(result) end
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

local function anything()
  local t = {}
  return setmetatable(t, {
    __index = function() return function() return anything() end end,
    __call = function() return anything() end,
  })
end

-- ---------------------------------------------------------------------------
-- Stubs
-- ---------------------------------------------------------------------------

lcd = anything()
lcd.getWindowSize = function() return 800, 480 end
system = anything()

local dialogs = {}
local tiles = {}
form = anything()
form.clear = function() end
form.invalidate = function() end
form.height = function() return 0 end
form.openDialog = function(opts) dialogs[#dialogs + 1] = opts end
form.addButton = function(_, _, opts)
  tiles[#tiles + 1] = opts
  return anything()
end

local lastHeaderOpts = nil
package.loaded["rfsuite.app.header"] = {
  build = function(_, opts) lastHeaderOpts = opts; return anything() end,
}
package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return true end}
package.loaded["rfsuite.app.progress_dialog"] = {
  SPEED = {DEFAULT = 1},
  open = function() return {value = function() end, close = function() end} end,
}
package.loaded["rfsuite.app.tile_grid"] = {
  metrics = function() return 3, 120, 90, 4, 0 end,
  fitLabel = function(text) return text end,
}
package.loaded["rfsuite.lib.memstats"] = {print = function() end}
package.loaded["rfsuite.lib.debug_log"] = anything()
package.loaded["rfsuite.lib.settings_store"] = {
  load = function() return {} end,
  saveConfirmEnabled = function() return false end,
  clone = function(t) return t end,
  save = function() return true end,
}

-- Status and mixer: stubs with recorded reads, answered by the scenario.
package.loaded["rfsuite.lib.msp_status"] = {
  buildReadMessage = function(onData, onError)
    return {kind = "statusRead", onData = onData, onError = onError}
  end,
}
package.loaded["rfsuite.lib.msp_mixer_config"] = {
  buildReadMessage = function(onData, onError)
    return {kind = "mixerRead", onData = onData, onError = onError}
  end,
  buildWriteMessage = function() return {kind = "mixerWrite"} end,
}

-- Serial config: the real module, with its read builder replaced so the scenario
-- answers the ports read. The guard reads the same module.
do
  local serialConfig = requireModule("lib/msp_serial_config.lua")
  serialConfig.buildReadMessage = function(onData, onError)
    return {kind = "serialRead", onData = onData, onError = onError}
  end
end

local sent = {}
local bus = requireModule("lib/bus.lua")
bus.subscribe("msp.request", function(m) sent[#sent + 1] = m end)

-- The page under test, set by each scenario below.
local page = nil

-- The pages that have the same override question: the PWM and the bus servo lists.
local PAGES = {"app/pages/servos_pwm.lua", "app/pages/servos_bus.lua"}

-- ---------------------------------------------------------------------------
-- Scenario driver
-- ---------------------------------------------------------------------------

local function answerReads(kinds, fixtureFor)
  local answered = 0
  for _, m in ipairs(sent) do
    if kinds[m.kind] and not m.answered then
      m.answered = true
      answered = answered + 1
      m.onData(fixtureFor(m.kind))
    end
  end
  return answered
end

local currentWake = nil
local function runWakeups(n)
  for _ = 1, n do if currentWake then currentWake() end end
end

-- A clock the test moves: the keeper reads os.clock for its timeout. The real clock is put
-- back at the end, so nothing that runs after this file sees the fake one.
local realClock = os.clock
local fakeClock = 100
os.clock = function() return fakeClock end

local function writeAllCount()
  local n = 0
  for _, m in ipairs(sent) do
    if m.command == 196 and m.isWrite then n = n + 1 end
  end
  return n
end

local function openList()
  sent, tiles, dialogs, lastHeaderOpts, currentWake = {}, {}, {}, nil, nil
  -- A confirmed board is connected (#2869): the page saves only to an identified board.
  assert(loadfile("lib/bus.lua"))().publish("session.update", {
    connected = true, mcuId = "TEST-MCU", handshake = {mcuId = true, apiVersion = true},
    apiVersionMinor = 10,
  })
  page.open({
    onBack = function() end,
    setWakeupHandler = function(fn) currentWake = fn end,
    setCleanupHandler = function() end,
  })
  answerReads({statusRead = true, mixerRead = true, serialRead = true}, function(kind)
    if kind == "statusRead" then return {servo_count = 2} end
    if kind == "mixerRead" then return {swash_type = 0, tail_rotor_mode = 0} end
    return {ports = {{function_mask = 0}}}
  end)
  runWakeups(1)
end

-- Opens the list's override question and returns its dialog.
local function askOverride()
  local before = #dialogs
  lastHeaderOpts.onTool(function() end)
  assert(#dialogs == before + 1, "no dialog")
  return dialogs[#dialogs]
end

-- The titles the page gives its question (the i18n keys, as the source has them).
local ENABLE_TITLE = "@i18n(app.modules.servos.enable_servo_override)@"
local DISABLE_TITLE = "@i18n(app.modules.servos.disable_servo_override)@"

for _, pagePath in ipairs(PAGES) do
  print(pagePath)
  -- A fresh page module for each scenario: the list's state does not carry over.
  package.loaded["rfsuite.app.pages." .. pagePath:match("([^/]+)%.lua$")] = nil
  page = requireModule(pagePath)
  fakeClock = 100

  openList()
  local ask = askOverride()
  check("the first question opens as 'enable'", ask.title == ENABLE_TITLE, ask.title)
  ask.buttons[1].action()     -- Yes: switch the override on
  runWakeups(2)
  local onNow = writeAllCount()
  check("the override is on after Yes to enable", onNow > 0, "write-all sent: " .. onNow)

  -- Now the question to disable, asked while the override is on.
  local question = askOverride()
  check("the question opens as 'disable'", question.title == DISABLE_TITLE, question.title)

  -- The FC gives no answer for longer than the timeout: the override ends by itself.
  fakeClock = fakeClock + 10
  runWakeups(2)
  local afterTimeout = writeAllCount()

  -- Yes to the question, which was asked to disable the override.
  question.buttons[1].action()
  runWakeups(2)
  local yesWrites = writeAllCount() - afterTimeout
  check("Yes to disable sends no write-all",
    yesWrites == 0,
    "write-all sent on Yes: " .. yesWrites)
end

os.clock = realClock
print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
