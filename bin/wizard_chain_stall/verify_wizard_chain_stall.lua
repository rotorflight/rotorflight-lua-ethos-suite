-- Behaviour check for the Setup Wizard's chain queue (#3048 review): a chain whose reply never
-- comes does not hold the queue for good, and its late reply does not run on into the next chain.
--
-- Run it (from the repository root):
--     lua5.4 bin/wizard_chain_stall/verify_wizard_chain_stall.lua
--     lua5.4 bin/wizard_chain_stall/verify_wizard_chain_stall.lua --self-test
--
-- Drives the real lib/setup_wizard_chain.lua. The steps hand back their reply by hand, so the
-- check decides when a reply comes, and os.clock is a clock the check moves on.
--
-- It pins:
--   1. a chain starts when the chain before it has replied to its last step;
--   2. a chain that has not moved for 30 s is given up when a new run() asks for its turn: its
--      done(false) runs, and the next chain starts;
--   3. a late reply of the given-up chain does not run its next step, nor its done again;
--   4. a chain that has moved within 30 s is not given up.
-- --self-test takes the give-up out of run() and requires check 2 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  local bs = string.char(92)
  local sep = "[/" .. bs .. "]"
  return (path:match("^(.*)" .. sep .. "[^/" .. bs .. "]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local MODULE_PATH = ROOT .. "/src/rfsuite/lib/setup_wizard_chain.lua"

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print("  ok    " .. label)
  else
    failures = failures + 1
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("a")
  f:close()
  return s
end

-- The clock the module's timestamps and the check's moves share.
local clock = 0
os.clock = function() return clock end

local function freshModule(source)
  package.loaded["rfsuite.lib.setup_wizard_chain"] = nil
  if source then return assert(load(source, "@" .. MODULE_PATH))() end
  return assert(loadfile(MODULE_PATH))()
end

-- A step that waits for its reply: it stores the reply function, and the check answers it.
local function waitingStep(log, name)
  local step = {}
  step.fn = function(nextFn)
    log[#log + 1] = name
    step.reply = nextFn
  end
  return step
end

local function runChecks(source)
  local results = {}
  local M = freshModule(source)
  local log = {}
  local doneA, doneB = {}, {}

  -- 1. B waits behind A until A has replied to its last step.
  local a1, a2 = waitingStep(log, "a1"), waitingStep(log, "a2")
  local b1 = waitingStep(log, "b1")
  clock = 0
  M.run({a1.fn, a2.fn}, function(ok) doneA[#doneA + 1] = ok end)
  M.run({b1.fn}, function(ok) doneB[#doneB + 1] = ok end)
  a1.reply(true)
  a2.reply(true)                                   -- A's last reply: A is done, B starts
  results.orderKept = table.concat(log, ",") == "a1,a2,b1" and #doneA == 1 and doneA[1] == true
  check("a chain starts when the chain before it has replied to its last step",
    results.orderKept, "log=" .. table.concat(log, ",") .. " doneA=" .. #doneA)
  b1.reply(true)

  -- 2. and 3. A chain that never replies is given up, and its late reply is dropped.
  log, doneA, doneB = {}, {}, {}
  local c1, c2 = waitingStep(log, "c1"), waitingStep(log, "c2")
  local d1 = waitingStep(log, "d1")
  clock = 100
  M.run({c1.fn, c2.fn}, function(ok) doneA[#doneA + 1] = ok end)
  clock = 110                                      -- 10 s without a reply: not yet lost
  M.run({d1.fn}, function(ok) doneB[#doneB + 1] = ok end)
  results.waitsWithin30 = table.concat(log, ",") == "c1" and #doneA == 0
  check("a chain that has moved within 30 s is not given up", results.waitsWithin30,
    "log=" .. table.concat(log, ",") .. " doneA=" .. #doneA)

  clock = 140                                      -- 40 s without a reply: lost
  local e1 = waitingStep(log, "e1")
  M.run({e1.fn}, function() end)                   -- a new request asks for its turn
  results.givenUp = #doneA == 1 and doneA[1] == false and table.concat(log, ",") == "c1,d1"
  check("a stalled chain is given up: done(false) runs, the next chain starts",
    results.givenUp, "log=" .. table.concat(log, ",") .. " doneA=" .. #doneA)

  -- A late reply of the given-up chain: its next step and its done do not run again.
  c1.reply(true)
  results.lateDropped = table.concat(log, ",") == "c1,d1" and #doneA == 1
  check("a late reply of the given-up chain runs nothing", results.lateDropped,
    "log=" .. table.concat(log, ",") .. " doneA=" .. #doneA)

  return results
end

print("Setup Wizard chain queue, a stalled chain (#3048 review)")
runChecks(nil)

local selfTest = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then selfTest = true end end
if selfTest then
  print()
  print("--self-test: the give-up out of run(), and the stalled-chain checks must go red")
  local source = readFile(MODULE_PATH)
  local noGiveUp, n = source:gsub("    abandon%(%)\r?\n    return\r?\n", "    return\n")
  check("self-test: the give-up splice applies", n == 1, "applied " .. n)
  local before = failures
  local results = runChecks(noGiveUp)
  failures = before
  check("self-test: the stalled-chain check goes red without the give-up",
    results.givenUp == false)
end

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
