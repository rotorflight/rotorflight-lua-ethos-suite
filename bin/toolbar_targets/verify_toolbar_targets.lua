-- Checks for the toolbar's target list: the default layout, the fallback for a
-- bad or missing slot value, the item fields the widget reads, and the hand-off
-- of a jump target to the tool.
-- Run from the repository root: lua bin/toolbar_targets/verify_toolbar_targets.lua

package.path = "src/rfsuite/lib/?.lua;" .. package.path
local targets = require("toolbar_targets")
local handoff = require("tool_target")

local checks, failures = 0, 0
local function check(name, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  print(string.format("  %s  %s%s", ok and "ok" or "FAIL", name, (not ok and detail) and (" -- " .. tostring(detail)) or ""))
end

local function ids(items)
  local out = {}
  for i, item in ipairs(items) do out[i] = item.id end
  return table.concat(out, ", ")
end

-- 1. The default layout is the five tiles the toolbar has always shown.
local defaults = targets.resolve(nil)
check("five slots without settings", #defaults == 5, #defaults)
check("default layout is reset, erase, battery, info, main menu",
  ids(defaults) == "reset_flight, erase_blackbox, battery_profile, info_panel, main_menu", ids(defaults))
check("the Setup tile opens the whole tool", defaults[5].action == "launch_app")

-- 2. Every slot holds a valid target; a bad value falls back to the default for that slot.
local bad = targets.resolve({ toolbar_slot_1 = "no_such_target", toolbar_slot_2 = 42, toolbar_slot_3 = "pids" })
check("an unknown id falls back to the default for its slot", bad[1].id == "reset_flight", bad[1].id)
check("a non-string value falls back to the default", bad[2].id == "erase_blackbox", bad[2].id)
check("a valid id is used as chosen", bad[3].id == "pids", bad[3].id)
check("a missing slot keeps its default", bad[4].id == "info_panel", bad[4].id)

-- 3. A page target carries its script and is locked while armed, like the menu entry.
local pids = targets.resolve({ toolbar_slot_1 = "pids" })[1]
check("a page target opens its script", pids.action == "open_target" and pids.target.script == "app/pages/pids.lua")
check("a page target is blocked while armed", pids.blockedWhileArmed == true)
-- 3b. Every target has a toolbar icon file, so a tile is never drawn without one.
local function fileExists(path)
  local f = io.open("src/rfsuite/" .. path, "rb")
  if f then f:close() end
  return f ~= nil
end
for _, id in ipairs(targets.ORDER) do
  local icon = targets.TARGETS[id].icon
  check("target '" .. id .. "' has its toolbar icon", fileExists(icon), icon)
end

-- 4. Every target in the order list exists, and every target is in the order list.
local inOrder = {}
for _, id in ipairs(targets.ORDER) do
  inOrder[id] = true
  check("order entry '" .. id .. "' has a definition", targets.TARGETS[id] ~= nil)
end
local missingFromOrder = {}
for id in pairs(targets.TARGETS) do
  if not inOrder[id] then missingFromOrder[#missingFromOrder + 1] = id end
end
check("every target is offered in the order list", #missingFromOrder == 0, table.concat(missingFromOrder, ", "))

-- 5. Each open_target item has either a script or a menuId, never neither.
for _, id in ipairs(targets.ORDER) do
  local def = targets.TARGETS[id]
  if def.action == "open_target" then
    check("'" .. id .. "' opens a script or a menu", def.target and (def.target.script or def.target.menuId) ~= nil)
  end
end

-- 5b. A page tile is greyed out without a connected flight controller, as its menu
--     entry is (only the settings subtree is offline). A missing flag lets the tile
--     stay enabled and the tap fall back to the main menu with an alert.
for _, id in ipairs(targets.ORDER) do
  local def = targets.TARGETS[id]
  if def.action == "open_target" then
    check("'" .. id .. "' is greyed out without a connected flight controller", def.isConnected == true)
  end
end

-- 5c. Two tiles must not share a title, or the pilot cannot tell them apart.
local titles = {}
local duplicateTitle = nil
for _, id in ipairs(targets.ORDER) do
  local t = targets.TARGETS[id].title
  if titles[t] then duplicateTitle = (titles[t] .. " / " .. id) end
  titles[t] = id
end
check("every tile has its own title", duplicateTitle == nil, duplicateTitle)

-- 6. The hand-off: a set target is taken once, then the slot is empty.
handoff.set({ script = "app/pages/pids.lua" })
local taken = handoff.take()
check("the tool receives the target", taken and taken.script == "app/pages/pids.lua")
check("a second take finds nothing", handoff.take() == nil)
handoff.set(nil)
check("setting nil leaves nothing to take", handoff.take() == nil)

-- 6b. The freed mark: the widget sets it on the tap, the tool's create() takes it
-- once (#2999), and a new set() clears a mark nobody took.
handoff.set({ script = "app/pages/pids.lua" })
handoff.setFreed()
check("the tool sees the dashboard freed by the tap", handoff.takeFreed() == true)
check("the freed mark is taken once", handoff.takeFreed() == false)
handoff.setFreed()
handoff.set({ script = "app/pages/rates.lua" })
check("a new set() clears an untaken freed mark", handoff.takeFreed() == false)

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
