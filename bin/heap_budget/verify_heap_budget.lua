-- Gate: how much Lua heap the suite holds in the scenes a pilot is in, and what is left behind.
--
-- Run it from the repository root:
--     lua5.4 bin/heap_budget/verify_heap_budget.lua [--report] [--self-test]
--
-- The Lua RAM all Lua scripts of a radio share is 2048 kB (read on an X18RS, Ethos 26.2.1, see #2973).
-- bin/tool_ui/verify_tool_lifecycle_retention.lua
-- watches open and close with one ESC page, and other checks watch single modules. This one watches the
-- total, and every page (#2295, #2965).
-- This boots the real main.lua against bin/perf/instruction_harness.lua's stubs, connects through the
-- codecs' simulator replies, paints the dashboard, opens the tool, presses every tile of every menu,
-- leaves again and closes the tool. After each scene it collects and reads the heap.
--
-- What the figures are NOT: a radio's. A 64-bit desktop Lua holds about a fifth more than Ethos's
-- 32-bit one, bitmaps and Ethos's own objects are not in them, and what Ethos keeps alive is not
-- either. They are for comparing one commit with the next, and for the two rules that hold anywhere:
-- opening the same thing again must not add anything, and closing must give it back.
-- Each page is therefore opened seven times in a row, and the last four visits may not add anything:
-- a small cache fills within the first three, a leak goes on. What a page keeps once, on its first
-- visit, only shows in the totals.
--
-- BUDGET is what this commit needs plus a margin. Raising a line is a decision, made in the diff.

local BUDGET = { -- kB, lua5.4 64 bit
  ["background task, connected"] = 870,
  ["dashboard"] = 1260,
  ["tool opened over the dashboard"] = 1405,
  ["highest page"] = 2340,
  ["menu after every page"] = 2150,
  ["tool closed after every page"] = 1545,
}
local MAX_GROWTH_SECOND_TOUR = 3 -- kB; the first tour fills caches, a second one finds them filled
local MAX_GROWTH_PER_PAGE = 1     -- kB over the last four of seven visits in a row
local MAX_GROWTH_REOPEN = 2      -- kB; ten times open and close, nothing visited

local REPORT, SELF_TEST = false, false
for _, a in ipairs(arg or {}) do
  REPORT = REPORT or a == "--report"
  SELF_TEST = SELF_TEST or a == "--self-test"
end

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")
local out = H.print

H.settings = {general = {user_level = "advanced"}}
local getVersion = system.getVersion
system.getVersion = function()
  local v = getVersion()
  v.simulation, v.major, v.minor, v.revision, v.version = true, 26, 2, 2, "26.2.2"
  return v
end

-- One object stands for everything Ethos hands back as userdata, so the stubs weigh nothing.
local shared = setmetatable({}, {__index = function() return H.noop end})
rawset(shared, "value", function() return H.sensorValue end)
rawset(shared, "state", function() return H.linkUp end)
rawset(shared, "name", function() return "src" end)
for _, k in ipairs({"unit", "decimals"}) do rawset(shared, k, function() return 0 end) end
for _, k in ipairs({"width", "height"}) do rawset(shared, k, function() return 64 end) end
rawset(shared, "addLine", function() return shared end)
local function giveShared() return shared end
system.getSource, lcd.loadMask, lcd.loadBitmap, lcd.loadImage = giveShared, giveShared, giveShared, giveShared

-- form: Ethos holds the callbacks of the widgets on screen until form.clear(), and not longer (26.2.2)
local held, buttons, clears, height = {}, {}, 0, 0
local function keep(...)
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    if v ~= shared and (type(v) == "function" or type(v) == "table") then held[#held + 1] = v end
  end
  return shared
end
form = setmetatable({
  clear = function() clears, height = clears + 1, 0 held, buttons = {}, {} end,
  height = function() return height end,
  addLine = function() height = height + 40 return shared end,
  getFieldSlots = function(_, hints)
    local slots = {}
    for i = 1, type(hints) == "table" and #hints or 1 do slots[i] = {x = i * 90, y = 0, w = 90, h = 38} end
    return slots
  end,
  addButton = function(_, _, o) buttons[#buttons + 1] = o or {} return keep(o) end,
  addTextButton = function(_, _, _, press) buttons[#buttons + 1] = {press = press} return keep(press) end,
}, {__index = function(self, k)
  local f = (k:match("^add") or k:match("^open")) and keep or H.noop
  rawset(self, k, f)
  return f
end})

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  out(string.format("  %s  %-44s %s", ok and "ok  " or "FAIL", label, detail or ""))
end

local errors = 0
local function call(fn, ...)
  H.moduleLoads = {} -- the harness's own record of every loadfile() would read as growth
  local ok, err = pcall(fn, ...)
  if not ok then errors = errors + 1 if errors <= 5 then out("  ERROR " .. tostring(err)) end end
end
local function heap()
  for _ = 1, 3 do collectgarbage("collect") end
  return collectgarbage("count")
end

-- The meter first: a planted table of a known size has to be seen.
local before = heap()
local planted = {}
for i = 1, 4096 do planted[i] = i end
local seen = heap() - before
planted = nil
check("a planted 64 kB table is seen", math.abs(seen - 64) < 1, string.format("%.1f kB", seen))
local base = heap()

assert(loadfile("main.lua"))().init()
local task, tool = H.registered.tasks[1], H.registered.tools[1]
local def
for _, w in ipairs(H.registered.widgets) do if w.paint and w.create then def = def or w end end
local bus = package.loaded["rfsuite.lib.bus"]
local connected = false

local widget
local function ticks(n, toolOpen)
  for _ = 1, n do
    H.advance(0.05)
    call(task.wakeup)
    if widget then call(def.wakeup, widget) end
    if toolOpen then call(tool.wakeup, {}) call(tool.paint, {}) elseif widget then call(def.paint, widget) end
  end
end

local results = {}
local function scene(name)
  local kb = heap() - base
  results[name] = kb
  if BUDGET[name] then
    if REPORT then out(string.format("        %-46s %7.1f kB", name, kb))
    else check(name, kb <= BUDGET[name], string.format("%7.1f of %d kB", kb, BUDGET[name])) end
  end
  return kb
end

call(task.init)
ticks(60)
bus.subscribe("session.update", function(s) connected = s and s.connected == true end)
ticks(200)
check("the session connected", connected)
scene("background task, connected")
widget = def.create()
ticks(300)
scene("dashboard")
call(tool.create)
ticks(20, true)
scene("tool opened over the dashboard")

local function visible(entries)
  local list = {}
  for _, e in ipairs(entries) do if not e.visibleWhen or e.visibleWhen() == true then list[#list + 1] = e end end
  return list
end
local highest, highestPage, opened, refused = 0, "", 0, 0
-- Every page the tour does not open has to be listed here, with its reason, or the gate fails.
-- A page that drops out of the menu is noticed the same way (#2965 review, point 4).
-- The keys are the page's script, or "menu <id>" for a submenu.
local EXPECTED_REFUSED = {
  -- needs a servo bus reported by the flight controller (requiresServoBus); the stubs do not report one
  ["app/pages/servos_bus.lua"] = true,
}
local EXPECTED_HIDDEN = {
  -- shown only with developer mode on (visibleWhen menu_data.developerModeEnabled); the stubs leave it off
  ["menu developer_menu"] = true,
}
local refusedSeen, hiddenSeen = {}, {}
local function keyOf(e) return e.script or ("menu " .. tostring(e.menuId)) end
local LEAK
local growing = {} -- pages that go on leaving more behind
local perVisit = false
local function visit(entries, menus)
  for _, e in ipairs(entries) do
    if e.visibleWhen and e.visibleWhen() ~= true then hiddenSeen[keyOf(e)] = true end
  end
  local list = visible(entries)
  for i, e in ipairs(list) do
    local c, b = clears, buttons[#buttons - #list + i]
    if b and b.press then call(b.press) end
    if clears == c then
      refused = refused + 1 -- its menu guard says no with the simulator's replies
      refusedSeen[keyOf(e)] = true
    else
      if e.menuId then
        ticks(3, true)
        visit(menus[e.menuId].entries, menus)
      else
        opened = opened + 1
        ticks(60, true)
        local kb = heap() - base
        if kb > highest then highest, highestPage = kb, e.script end
        if SELF_TEST and e.script:find("pids", 1, true) then
          LEAK = LEAK or {}
          for k = 1, 10 do LEAK[#LEAK + 1] = {k} end -- about 1 kB a visit, one page
        end
      end
      call(tool.event, {}, EVT_CLOSE, 0, 0, 0)
      ticks(3, true)
      if perVisit and e.script then
        local after
        for n = 1, 6 do
          local now, entry = visible(entries), nil
          for j, x in ipairs(now) do if x == e then entry = buttons[#buttons - #now + j] end end
          if not (entry and entry.press) then break end
          call(entry.press)
          ticks(60, true)
          if SELF_TEST and e.script:find("pids", 1, true) then for k = 1, 10 do LEAK[#LEAK + 1] = {k} end end
          call(tool.event, {}, EVT_CLOSE, 0, 0, 0)
          ticks(3, true)
          if n == 2 then after = heap()
          elseif n == 6 and heap() - after > MAX_GROWTH_PER_PAGE then
            growing[#growing + 1] = string.format("%s %+.1f kB", e.script, heap() - after)
          end
        end
      end
    end
  end
end
local function tour()
  local data = package.loaded["rfsuite.app.menu_data"]
  visit(data.ROOT_ENTRIES, data.MENUS)
end

tour()
local function unlisted(seen, expected)
  local keys = {}
  for k in pairs(seen) do if not expected[k] then keys[#keys + 1] = k end end
  table.sort(keys)
  return keys
end
local function countOf(set) local n = 0 for _ in pairs(set) do n = n + 1 end return n end
local newRefused, newHidden = unlisted(refusedSeen, EXPECTED_REFUSED), unlisted(hiddenSeen, EXPECTED_HIDDEN)
local detail
if #newRefused + #newHidden == 0 then
  detail = string.format("%d opened, %d refused and %d hidden, all listed", opened, countOf(refusedSeen), countOf(hiddenSeen))
else
  detail = (#newRefused > 0 and ("not opened: " .. table.concat(newRefused, ", ")) or "")
    .. (#newHidden > 0 and ("  hidden: " .. table.concat(newHidden, ", ")) or "")
end
check("every page is opened or listed", #newRefused + #newHidden == 0, detail)
results["highest page"] = highest
if REPORT then out(string.format("        %-46s %7.1f kB  %s", "highest page", highest, highestPage))
else check("highest page", highest <= BUDGET["highest page"], string.format("%7.1f of %d kB  %s", highest, BUDGET["highest page"], highestPage)) end
scene("menu after every page")
local function closeTool() call(tool.close, {}) form.clear() ticks(300) end
closeTool()
local first = scene("tool closed after every page")

call(tool.create)
ticks(20, true)
perVisit = true
tour()
closeTool()
check("no page leaves more behind on every visit", #growing == 0,
  #growing > 0 and table.concat(growing, ", ") or string.format("each opened seven times, allowed %d kB", MAX_GROWTH_PER_PAGE))
local second = heap() - base
check("a second tour adds nothing", second - first <= MAX_GROWTH_SECOND_TOUR,
  string.format("%+.1f kB, allowed %d", second - first, MAX_GROWTH_SECOND_TOUR))

local from = heap()
for _ = 1, 10 do call(tool.create) ticks(10, true) call(tool.close, {}) form.clear() ticks(60) end
local growth = heap() - from
check("ten times open and close add nothing", growth <= MAX_GROWTH_REOPEN, string.format("%+.1f kB, allowed %d", growth, MAX_GROWTH_REOPEN))
check("no Lua error on the way", errors == 0, tostring(errors))

if SELF_TEST then
  -- one page that keeps ten small tables a visit has to be named, or this gate sees nothing
  local caught = #growing == 1 and growing[1]:find("pids", 1, true) ~= nil
  out(caught and "self-test: the planted leak was caught (the FAIL line above is meant to be there)" or "self-test: the planted leak was NOT caught")
  os.exit(caught and 0 or 1)
end
out(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
