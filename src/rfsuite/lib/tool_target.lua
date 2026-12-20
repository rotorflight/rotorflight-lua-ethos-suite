-- Hands a jump target from the dashboard toolbar to the system tool.
--
-- The widget calls set() right before system.openPage(); the tool calls take()
-- once in create(). take() clears the target, so a later open of the tool from
-- the System menu starts at the root as before. Without this module the value
-- would travel as a global, which every other module can see and overwrite.

local M = {}

local pending = nil

-- target: { script = "app/pages/..." } or { menuId = "..." }, or nil for the root.
function M.set(target)
  pending = target
end

function M.take()
  local target = pending
  pending = nil
  return target
end

return M
