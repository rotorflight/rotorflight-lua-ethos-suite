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

local waiting, running = {}, false
local runNext
runNext = function()
  local c = table.remove(waiting, 1)
  running = c ~= nil
  if not c then return end
  chain(c.steps, function(ok)
    -- Still running while done() runs: a chain started from here waits its turn behind this one.
    if c.done then c.done(ok) end
    runNext()
  end)
end

-- Queues the chain behind the ones running or waiting, and runs it when its turn comes.
function M.run(steps, done)
  waiting[#waiting + 1] = {steps = steps, done = done}
  if not running then runNext() end
end

package.loaded["rfsuite.lib.setup_wizard_chain"] = M
return M
