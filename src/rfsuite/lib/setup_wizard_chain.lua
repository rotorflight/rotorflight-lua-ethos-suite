-- The Setup Wizard's FC chains. A chain is a list of steps; each step sends a message and calls
-- its `next` from the reply, and a step that fails stops the chain.
--
-- Two chains on the FC at once interleave their selects and writes, and a profile then gets
-- another one's values (#2995, #3048). So every chain that starts from a step's own logic goes
-- through run(): one queue for the whole wizard, so the steps and their Discards, and every
-- step instance, take turns. A step that waits for its own reply inside a running chain uses
-- chain() directly instead: run() from inside a step would wait for the chain it is part of.

if package.loaded["rfsuite.lib.setup_wizard_chain"] then
  return package.loaded["rfsuite.lib.setup_wizard_chain"]
end

local M = {}

-- Runs the steps one after another. done(ok) runs at the end.
local function chain(steps, done)
  local i = 0
  local function nextStep(ok)
    if ok == false then
      if done then done(false) end
      return
    end
    i = i + 1
    local step = steps[i]
    if not step then
      if done then done(true) end
      return
    end
    step(nextStep)
  end
  nextStep(true)
end
M.chain = chain

-- A chain whose reply never comes would hold the queue for good: the Ethos callback ends at its
-- instruction limit, and the chain does not go on. When a step has not moved for STALL_S seconds
-- and a new run() asks for its turn, the chain is taken as lost: its done(false) runs, and its
-- late replies are dropped, so they cannot interleave with the chain that follows (#3048 review).
local STALL_S = 30

local waiting, running = {}, false
local current = nil -- the chain that runs: {steps=, done=, movedAt=}

local function moved(c)
  c.movedAt = os.clock()
end

-- Each step, and each reply it hands on, belongs to the chain that started it.
local function guarded(c, step)
  return function(nextFn)
    if current ~= c then return end
    moved(c)
    step(function(ok)
      if current ~= c then return end
      moved(c)
      nextFn(ok)
    end)
  end
end

local runNext
runNext = function()
  local c = table.remove(waiting, 1)
  running = c ~= nil
  if not c then
    current = nil
    return
  end
  current = c
  moved(c)
  local steps = {}
  for i, step in ipairs(c.steps) do steps[i] = guarded(c, step) end
  chain(steps, function(ok)
    if current ~= c then return end
    -- Still running while done() runs: a chain started from here waits its turn behind this one.
    current = nil
    if c.done then c.done(ok) end
    runNext()
  end)
end

-- Gives up the chain that has stalled: its done(false) runs, and the next chain in the queue starts.
local function abandon()
  local c = current
  current = nil
  if c.done then c.done(false) end
  runNext()
end

-- Queues the chain behind the ones running or waiting, and runs it when its turn comes.
function M.run(steps, done)
  waiting[#waiting + 1] = {steps = steps, done = done}
  if running and current and os.clock() - current.movedAt > STALL_S then
    abandon()
    return
  end
  if not running then runNext() end
end

package.loaded["rfsuite.lib.setup_wizard_chain"] = M
return M
