-- Behaviour check for Issue #2934 on the mixer pages: Yes to "disable" must not switch the
-- override on again when the override has ended by itself in the meantime.
--
-- Run it:
--     lua5.4 bin/override_question_direction/verify_override_question_direction_mixer.lua
--
-- What it drives, and why:
--   * The real app/pages/mixer_tail.lua, mixer_trims.lua and mixer_geometry.lua, the real
--     app/page_runtime.lua and the real MSP override and keeper modules. The mixer, input and
--     tail reads are stubs that the scenario answers.
--   * The override is switched on from the page's question. The question to disable it is
--     asked while the override is on. The FC gives no answer for longer than the override's
--     timeout, so the keeper ends the override, and Yes is pressed.
--   * The check is that Yes sends no override write (command 191) after the timeout. Against
--     the unfixed pages Yes switches the override on again.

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
    -- rect() can return nil: the pages handle that (the bin/ harness stubs do the same).
    __index = function(_, key)
      if key == "rect" then return function() return nil end end
      return function() return anything() end
    end,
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

-- The reads the pages send: each kind is answered by the scenario.
local sent = {}
local bus = requireModule("lib/bus.lua")
bus.subscribe("msp.request", function(m) sent[#sent + 1] = m end)

local function readStub(kind)
  return function(onData, onError)
    return {kind = kind, onData = onData, onError = onError}
  end
end

do
  local mixerConfig = requireModule("lib/msp_mixer_config.lua")
  mixerConfig.buildReadMessage = readStub("mixerRead")
end

do
  local mixerInput = requireModule("lib/msp_mixer_input.lua")
  for _, name in ipairs({"yaw", "pitch", "roll", "collective"}) do
    local real = mixerInput[name]
    mixerInput[name] = function()
      local module = real()
      module.buildReadMessage = readStub(name .. "Read")
      return module
    end
  end
end

do
  local tailOutput = requireModule("lib/msp_tail_motor_output.lua")
  tailOutput.buildReadMessage = readStub("tailRead")
end

local currentWake = nil
local function runWakeups(n)
  for _ = 1, n do if currentWake then currentWake() end end
end

-- Answers every read the page has sent and not yet had an answer to.
local FIXTURES = {
  mixerRead = {swash_type = 0, tail_rotor_mode = 0, tail_center_trim = 0, tail_motor_idle = 0,
    swash_geo_correction = 0, swash_phase = 0},
  yawRead = {rate_stabilized_yaw = 0, min_stabilized_yaw = 0, max_stabilized_yaw = 0},
  pitchRead = {rate_stabilized_pitch = 0, max_stabilized_pitch = 0, min_stabilized_pitch = 0},
  rollRead = {rate_stabilized_roll = 0, max_stabilized_roll = 0, min_stabilized_roll = 0},
  collectiveRead = {rate_stabilized_collective = 0, max_stabilized_collective = 0, min_stabilized_collective = 0},
  tailRead = {},
}
local function answerReads()
  local answered = 0
  for _, m in ipairs(sent) do
    if FIXTURES[m.kind] and not m.answered then
      m.answered = true
      answered = answered + 1
      m.onData(FIXTURES[m.kind])
    end
  end
  return answered
end

-- A clock the test moves: the keeper reads os.clock for its timeout. The real clock is put
-- back at the end, so nothing that runs after this file sees the fake one.
local realClock = os.clock
local fakeClock = 100
os.clock = function() return fakeClock end

local function overrideWriteCount()
  local n = 0
  for _, m in ipairs(sent) do
    if m.command == 191 and m.isWrite then n = n + 1 end
  end
  return n
end

-- The titles the pages give their question (the i18n keys, as the source has them).
local ENABLE_TITLE = "@i18n(app.modules.trim.enable_mixer_override)@"
local DISABLE_TITLE = "@i18n(app.modules.trim.disable_mixer_override)@"

local SCENARIOS = {
  {path = "app/pages/mixer_tail.lua", enable = ENABLE_TITLE, disable = DISABLE_TITLE},
  {path = "app/pages/mixer_trims.lua", enable = ENABLE_TITLE, disable = DISABLE_TITLE},
  {path = "app/pages/mixer_geometry.lua",
    enable = "@i18n(app.modules.mixer.enable_swash_override)@",
    disable = "@i18n(app.modules.mixer.disable_swash_override)@"},
}

local function openPage(page)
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
    setEventHandler = function() end,
  })
  for _ = 1, 10 do
    if answerReads() == 0 then break end
    runWakeups(1)
  end
  runWakeups(2)
end

-- Opens the page's question and returns its dialog.
local function askOverride()
  local before = #dialogs
  lastHeaderOpts.onTool(function() end)
  assert(#dialogs == before + 1, "no dialog")
  return dialogs[#dialogs]
end

for _, scenario in ipairs(SCENARIOS) do
  print(scenario.path)
  -- A fresh page module for each scenario: the page's state does not carry over.
  package.loaded["rfsuite.app.pages." .. scenario.path:match("([^/]+)%.lua$")] = nil
  local page = requireModule(scenario.path)
  fakeClock = 100

  openPage(page)
  local ask = askOverride()
  check("the first question opens as 'enable'", ask.title == scenario.enable, ask.title)
  ask.buttons[1].action()     -- Yes: switch the override on
  runWakeups(2)
  local onNow = overrideWriteCount()
  check("the override is on after Yes to enable", onNow > 0, "override writes sent: " .. onNow)

  -- Now the question to disable, asked while the override is on.
  local question = askOverride()
  check("the question opens as 'disable'", question.title == scenario.disable, question.title)

  -- The FC gives no answer for longer than the timeout: the override ends by itself.
  fakeClock = fakeClock + 10
  runWakeups(2)
  local afterTimeout = overrideWriteCount()

  -- Yes to the question, which was asked to disable the override.
  question.buttons[1].action()
  runWakeups(2)
  local yesWrites = overrideWriteCount() - afterTimeout
  check("Yes to disable sends no override write",
    yesWrites == 0,
    "override writes sent on Yes: " .. yesWrites)
end

os.clock = realClock
print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
