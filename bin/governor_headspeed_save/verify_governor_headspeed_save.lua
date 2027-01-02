-- Behaviour check for #3075: a Save right behind a headspeed change must not store before the
-- headspeed has reached the flight controller.
--
-- Run it (from the repository root):
--     lua5.4 bin/governor_headspeed_save/verify_governor_headspeed_save.lua
--     lua5.4 bin/governor_headspeed_save/verify_governor_headspeed_save.lua --self-test
--
-- A headspeed change goes to the FC as a chain: select the profile, write it, select the active
-- one again. The shell's Save sends the EEPROM write after the staged commits, so a Save that starts
-- during the chain stores the old headspeed. The governor step reports the chain as writing(), and
-- the shell holds the save until that is false.
--
-- What it drives:
--   1. the real src/rfsuite/app/pages/setup_wizard_governor.lua, with the UI and the MSP builders
--      replaced by stand-ins. The replies are sent by this script, one at a time, as the queue would;
--   2. the headspeed change: writing() is true until the chain has its last reply;
--   3. the chain's order on the wire: select, write with the new headspeed, select the active one;
--   4. a refused write, or a write the codec cannot build, ends the chain, and writing() goes false;
--   5. the shell (app/pages/setup_wizard.lua) holds a save request while the step writes. The shell
--      is not run here, so this check reads its source.
--
-- --self-test takes writing() out of the step (always false) and the hold out of the shell, and
-- requires the matching checks to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local ROOT = scriptDir() .. "/../.."
local GOVERNOR = ROOT .. "/src/rfsuite/app/pages/setup_wizard_governor.lua"
local SHELL = ROOT .. "/src/rfsuite/app/pages/setup_wizard.lua"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

local function readFile(path)
  local f = assert(io.open(path, "rb"), "cannot open " .. path .. " (run from the repository root)")
  local s = f:read("a")
  f:close()
  return (s:gsub("\r\n", "\n"))
end

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then
    failures = failures + 1
    print("FAIL  " .. label .. (detail and ("  -- " .. detail) or ""))
  end
end

-- ── stubs ─────────────────────────────────────────────────────────────

local scr
local function newScreen()
  local s = {rows = nil, back = nil, forward = nil, start = nil}
  function s.begin() s.rows, s.back, s.forward, s.start = nil, nil, nil, nil end
  function s.text() end
  function s.step() end
  function s.picture() end
  function s.paint() end
  function s.refresh() end
  function s.checks(_, rows) s.rows = rows; return {} end
  function s.row(_, back, _, forward) s.back, s.forward = back, forward; return {} end
  function s.safety(_, _, _, _, startPress) s.start = startPress; return {} end
  return setmetatable(s, {__index = function() return function() end end})
end

local function anyObject()
  return setmetatable({}, {__index = function() return function() end end})
end

-- The MSP builders return the message; the script answers it later through msg.ok / msg.fail.
local unencodable = false   -- set by check 4: the codec cannot build the write (a field is missing)
local sent = {}   -- messages in the order the step sent them, not yet answered
local order = {}  -- the kinds, in the order they were sent
local function message(kind, fields)
  fields.kind = kind
  return fields
end
local stubs = {
  ["app/setup_wizard_ui.lua"] = {new = function() scr = newScreen(); return scr end},
  ["app/setup_wizard_art.lua"] = setmetatable({}, {__index = function() return function() return anyObject() end end}),
  ["lib/msp_governor_profile.lua"] = {
    buildReadMessage = function(ok, fail) return message("profileRead", {ok = ok, fail = fail}) end,
    buildWriteMessage = function(data, ok, fail)
      if unencodable then return nil, "governor_gain" end
      local copy = {}
      for k, v in pairs(data) do copy[k] = v end
      return message("profileWrite", {data = copy, ok = ok, fail = fail})
    end,
  },
  ["lib/msp_select_profile.lua"] = {
    buildWriteMessage = function(index, ok, fail) return message("select", {index = index, ok = ok, fail = fail}) end,
  },
  ["lib/msp_status.lua"] = {
    buildReadMessage = function(ok, fail) return message("status", {ok = ok, fail = fail}) end,
  },
}
package.loaded["rfsuite.lib.require"] = function(path)
  local s = stubs[path]
  if not s then error("unexpected require: " .. tostring(path)) end
  return s
end

local FEATURE_GOVERNOR = 2 ^ 26
local function newWiz()
  local config = {gov_mode = 3, gov_throttle_type = 0}
  local w = {
    governorMode = function() return config.gov_mode end,
    governorConfig = function() return config end,
    send = function(msg)
      if not msg then return end   -- a message the builder could not make is not sent
      sent[#sent + 1] = msg
      order[#order + 1] = msg.kind .. (msg.kind == "select" and (" " .. tostring(msg.index)) or "")
    end,
    change = function() end,
    requestReboot = function() end,
    setFeature = function() end,
    editGovernor = function(fn) fn(config) end,
  }
  return setmetatable(w, {__index = function() return function() end end})
end

-- The shell's side of the queue: answers the next message in the order it was sent.
local function answerNext(outcome)
  local msg = table.remove(sent, 1)
  if not msg then return false end
  if outcome == "fail" and msg.kind == "profileWrite" then
    if msg.fail then msg.fail() end
    return true
  end
  if msg.kind == "status" then
    msg.ok({current_pid_profile_index = 0, pid_profile_count = 1})
  elseif msg.kind == "profileRead" then
    msg.ok({governor_headspeed = 1000})
  elseif msg.ok then
    msg.ok()
  end
  return true
end
local function answerAll()
  while answerNext() do end
end

-- ── drive the step ────────────────────────────────────────────────────

-- The real chain queue the governor's writes go through (lib/setup_wizard_chain.lua, #3071). A new
-- queue for every run: a chain that a run leaves unanswered must not hold back the next run.
local function freshChainQueue()
  -- The module returns the instance cached in package.loaded: drop it so the file makes a new one.
  package.loaded["rfsuite.lib.setup_wizard_chain"] = nil
  return assert(loadfile(ROOT .. "/src/rfsuite/lib/setup_wizard_chain.lua"))()
end

local function runStep(source)
  sent, order = {}, {}
  stubs["lib/setup_wizard_chain.lua"] = freshChainQueue()
  local wiz = newWiz()
  local factory = assert(load(source, "@setup_wizard_governor.lua", "t"))()
  local step = factory.new(wiz)
  step.build()            -- prepare
  scr.start()             -- Start: to the mode screen
  step.build()
  scr.forward.press()     -- Next: to the headspeed screen
  step.build()            -- loads the profiles
  answerAll()
  step.build()            -- rows for the profiles
  return step, wiz
end

local function setHeadspeed(step, value)
  step.build()
  local row = assert(scr.rows and scr.rows[1], "no profile row")
  row.number[4](value)
end

local function writing(step)
  return step.writing and step.writing() or false
end

local function runChecks(source)
  local results = {}

  -- 1, 2, 3: a change of the headspeed, answered one reply at a time.
  local step = runStep(source)
  order = {}
  setHeadspeed(step, 2000)
  results.writingAtOnce = writing(step)
  check("a headspeed change is writing at once", results.writingAtOnce)

  answerNext()            -- select: the chain goes on, the write is sent next
  local write = sent[1]
  check("the write carries the new headspeed", write and write.kind == "profileWrite"
    and write.data.governor_headspeed == 2000, write and tostring(write.kind) .. " "
      .. tostring(write.data and write.data.governor_headspeed))
  results.writingMid = writing(step)
  check("it is still writing before the chain's last reply", results.writingMid)

  answerNext()            -- the write with the new headspeed
  answerNext()            -- select the active profile again
  results.writingAfter = writing(step)
  check("it stops once the chain is through", not results.writingAfter)

  local expected = {"select 0", "profileWrite", "select 0"}
  local got = {}
  for i = 1, #order do got[#got + 1] = order[i] end
  local same = #got == #expected
  if same then for i = 1, #expected do if got[i] ~= expected[i] then same = false end end end
  results.order = same
  check("the chain goes select, write, select on the wire", same, table.concat(got, ", "))

  -- 4: a refused write ends the chain, and the step stops writing.
  local failing = runStep(source)
  setHeadspeed(failing, 2500)
  answerNext()            -- select
  answerNext("fail")      -- the write is refused
  results.failEnds = not writing(failing)
  check("a refused write ends the chain and the step stops writing", results.failEnds)

  -- 4 (cont.): a write the codec cannot build sends nothing, so the chain must end there, not wait.
  local unbuilt = runStep(source)
  unencodable = true
  setHeadspeed(unbuilt, 2600)
  answerNext()            -- select; the write cannot be built after it
  unencodable = false
  results.unbuiltEnds = not writing(unbuilt)
  check("a write that cannot be built ends the chain and the step stops writing", results.unbuiltEnds)

  return results
end

print("Setup Wizard governor, headspeed save (#3075)")
local governorSource = readFile(GOVERNOR)
runChecks(governorSource)

-- 5. The shell holds a save request while the step writes. Read from the source (see the header).
local function checkShellHold(source)
  local at = source:find("if saveRequest", 1, true)
  local ok = at ~= nil and source:sub(at, at + 160):find("step.writing()", 1, true) ~= nil
  check("the shell holds a save while the step is writing", ok)
end
local shellSource = readFile(SHELL)
checkShellHold(shellSource)

if SELF_TEST then
  print()
  print("--self-test: writing() always false, and the hold out of the shell; the checks must go red")
  local before = failures
  local mutant = governorSource:gsub("function self%.writing%(%) return busy end", "function self.writing() return false end", 1)
  check("self-test: the writing() splice applies", mutant ~= governorSource)
  local mutantFailures = failures
  runChecks(mutant)
  local red = failures - mutantFailures
  failures = before
  check("self-test: the chain checks go red without writing()", red > 0, "failed " .. red)

  local mutantShell = shellSource:gsub("if saveRequest and not %(step and step%.writing and step%.writing%(%)%) then",
    "if saveRequest then", 1)
  check("self-test: the shell hold splice applies", mutantShell ~= shellSource)
  local beforeShell = failures
  checkShellHold(mutantShell)
  local shellRed = failures - beforeShell
  failures = beforeShell
  check("self-test: the shell check goes red without the hold", shellRed > 0)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
