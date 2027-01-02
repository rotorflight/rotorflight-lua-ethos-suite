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
  -- Every line but the last lowered by 40 (#2976): the Tune Advisor capture is loaded only behind a
  -- flight, and only the last scene has one. The background task fell by 74, about 32 of them the
  -- step below taken back.
  -- Raised from 910 (#2973): one step of Lua's string table, not a leak. The new names and
  -- constants in widgets/dashboard.lua push the count of distinct strings over a power of two,
  -- and the table doubles (about 32 kB on 64-bit Lua, half of it on the radio's 32-bit Lua).
  -- master alone takes the same step with 250 unused unique strings added (904.5 -> 936.5 kB)
  -- and not with 120. #2986 is about making the checks independent of these steps.
  -- Raised from 950 (#3006). The scene measures 939.0 kB with the change; 906.4 kB without the
  -- change to app/tool.lua. Not isolated: removing the two new names alone, the new require alone,
  -- or the rewritten keep check alone did not bring the scene back, and a single extra function
  -- without new names did not raise it either. Master's step with 20 unused strings (906.0 -> 938.0
  -- kB) is a similar size but not the same cause. 970 left 31 kB of room, not 11 (930 since #2976, see above).
  ["background task, connected"] = 930,
  -- Raised from 1295 (#2973): the measured 1294.5 kB left no margin; the splash state on the
  -- widget and the rebuild code add about 3 kB.
  -- Raised from 1260 and 1095 (the measured values on master were 1264.4 and 1096.4 kB, both over
  -- their limits before this change): about 10 kB of margin each, as for the scene behind a flight.
  ["dashboard"] = 1274,
  ["tool opened over the dashboard"] = 1106,
  -- Lowered from 2020 and 1820 (#2975): the page files that several pages share go with their page.
  ["highest page"] = 1860,
  ["menu after every page"] = 1590,
  ["tool closed after every page"] = 1540,
  -- With the capture and what it loads: 1396.9 kB, and 1394.6 kB before #2976.
  -- Raised from 1405 (#2997): the theme contract adds about 8 kB behind a flight (1405.1 kB measured
  -- with it, 1397.1 kB without it), and the limit had no room for that. Margin 10 kB.
  -- Raised from 1415 (#2976): the voice announcements are loaded with the first connection and
  -- add about 5.6 kB behind a flight (1416.2 kB measured, 1412.1 kB on master without them).
  -- Margin about 10 kB.
  ["dashboard behind a flight"] = 1428,
}
local MAX_GROWTH_SECOND_TOUR = 8 -- kB; the first tour fills caches, a second one finds them filled (see docs/heap-budget.md)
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
-- Lua counts strings it has not yet collected, and the string table doubles in one step. Steps first
-- let those strings go, then three full collections measure what is left (#2982 review, point 1).
local function heap()
  for _ = 1, 8 do collectgarbage("step") end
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

local function keyOf(e) return e.script or ("menu " .. tostring(e.menuId)) end
local refusedSeen, hiddenSeen, openedSeen = {}, {}, {}
-- The entries a menu shows. visibleWhen is evaluated only here, and an entry it hides is recorded as hidden.
local function visible(entries)
  local list = {}
  for _, e in ipairs(entries) do
    if e.visibleWhen and e.visibleWhen() ~= true then hiddenSeen[keyOf(e)] = true
    else list[#list + 1] = e end
  end
  return list
end
local highest, highestPage, opened, refused = 0, "", 0, 0
-- Every page file the tour does not open has to be listed here, with its reason, or the gate fails.
-- A page that drops out of the menu is noticed the same way (#2965 review, point 4).
-- The keys are the page's script, or "menu <id>" for a submenu. An entry the tour no longer matches
-- is reported too, so these lists cannot go stale.
local EXPECTED_REFUSED = {
  -- needs a servo bus reported by the flight controller (requiresServoBus); the stubs do not report one
  ["app/pages/servos_bus.lua"] = true,
}
local EXPECTED_HIDDEN = {
  -- none: the tour turns developer mode on, so the Developer menu and its pages are opened (see tour())
}
-- Page files that no menu entry names, with the way they are reached instead.
local NOT_IN_MENU = {
  ["app/pages/beepers_page.lua"] = "base of beepers_configuration and beepers_dshot",
  ["app/pages/blackbox_edit_page.lua"] = "base of blackbox_configuration and blackbox_logging",
  ["app/pages/esc_forward_4way.lua"] = "base of the esc_forward_* pages",
  ["app/pages/esc_forward_vendor.lua"] = "base of the esc_forward_* pages",
  ["app/pages/info.lua"] = "opened by the header's info button (app/menu_container.lua INFO_PAGE)",
  ["app/pages/settings_activelook_common.lua"] = "base of the settings_activelook_* pages",
  ["app/pages/settings_activelook_mode.lua"] = "base of settings_activelook_inflight, _postflight and _preflight",
  ["app/pages/settings_audio_events_common.lua"] = "base of the settings_audio_events_* pages",
  ["app/pages/settings_placeholder.lua"] = "shared placeholder for Settings sections whose editor is still to be built",
}
-- The setup wizard loads its steps by name (app/pages/setup_wizard.lua, STEPS), not from the menu.
local NOT_IN_MENU_PREFIX = {"app/pages/setup_wizard_"}
local function notInMenu(script)
  if NOT_IN_MENU[script] then return true end
  for _, p in ipairs(NOT_IN_MENU_PREFIX) do if script:sub(1, #p) == p then return true end end
  return false
end
-- Every page file. Lua has no directory listing, so the shell lists app/pages.
local PAGES_DIR = scriptDir() .. "/../../src/rfsuite/app/pages"
local function pageFiles()
  local windows = package.config:sub(1, 1) == "\\"
  local p = io.popen(windows and ('dir /b "' .. PAGES_DIR .. '\\*.lua" 2>nul') or ("ls " .. PAGES_DIR .. "/*.lua 2>/dev/null"))
  local files = {}
  if not p then return files end
  for line in p:lines() do
    local name = line:match("([^/\\]+%.lua)%s*$")
    if name then files[#files + 1] = "app/pages/" .. name end
  end
  p:close()
  return files
end
local LEAK
local growing = {} -- page -> what it went on leaving behind
local lost = {} -- page -> set when its button could not be found again on a later visit
local function sortedKeys(set)
  local keys = {}
  for k in pairs(set) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end
local perVisit = false
local function visit(entries, menus)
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
        openedSeen[e.script] = true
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
        -- Visits 3 to 7 may add at most MAX_GROWTH_PER_PAGE. A cache that fills slowly settles,
        -- a leak goes on (#2986): when a page grows there, four more visits decide. On Lua 5.4.8
        -- one page settles one window later than on 5.4.6 (+1.1 kB, then +0.1, then 0).
        local after, firstWindow
        local last, n = 6, 0
        while n < last do
          n = n + 1
          local now, entry = visible(entries), nil
          for j, x in ipairs(now) do if x == e then entry = buttons[#buttons - #now + j] end end
          if not (entry and entry.press) then
            lost[e.script] = true
            break
          end
          call(entry.press)
          ticks(60, true)
          if SELF_TEST and e.script:find("pids", 1, true) then for k = 1, 10 do LEAK[#LEAK + 1] = {k} end end
          call(tool.event, {}, EVT_CLOSE, 0, 0, 0)
          ticks(3, true)
          if n == 2 then after = heap()
          elseif n == 6 then
            local grown = heap() - after
            if grown > MAX_GROWTH_PER_PAGE then firstWindow, after, last = grown, heap(), 10 end
          elseif n == 10 then
            local grown = heap() - after
            if grown > MAX_GROWTH_PER_PAGE then
              growing[e.script] = string.format("%s %+.1f kB, then %+.1f kB", e.script, firstWindow, grown)
            end
          end
        end
      end
    end
  end
end
local function tour()
  local data = package.loaded["rfsuite.app.menu_data"]
  data.developerModeEnabled = true -- the Developer menu shows only with developer mode; the tour opens it too
  visit(data.ROOT_ENTRIES, data.MENUS)
end

tour()
local function countPages(set)
  local n = 0
  for k in pairs(set) do if k:sub(1, 10) == "app/pages/" then n = n + 1 end end
  return n
end
local function sorted(list) table.sort(list) return list end
local pages = pageFiles()
local present = {}
for _, s in ipairs(pages) do present[s] = true end

check("the page files are listed", #pages > 0, string.format("%d files in app/pages", #pages))
check("the tour opens pages", countPages(openedSeen) > 0, string.format("%d opened", countPages(openedSeen)))

-- A page file the tour did not open, refuse or hide, and that no list excuses.
local missing = {}
for _, s in ipairs(pages) do
  if not (openedSeen[s] or refusedSeen[s] or hiddenSeen[s] or notInMenu(s)) then missing[#missing + 1] = s end
end
check("every page is opened or listed", #missing == 0,
  #missing > 0 and ("not opened or listed: " .. table.concat(sorted(missing), ", "))
  or string.format("%d files: %d opened, %d refused, %d hidden, the rest listed",
    #pages, countPages(openedSeen), countPages(refusedSeen), countPages(hiddenSeen)))

-- A list entry that no longer matches the tour: the page opens now, is hidden, or is gone.
local stale = {}
for s in pairs(EXPECTED_REFUSED) do if not refusedSeen[s] then stale[#stale + 1] = "refused " .. s end end
for s in pairs(EXPECTED_HIDDEN) do if not hiddenSeen[s] then stale[#stale + 1] = "hidden " .. s end end
-- What was refused or hidden on the tour and no list excuses: the gate fails on it (CodeRabbit, PR #2983).
for s in pairs(refusedSeen) do if not EXPECTED_REFUSED[s] then stale[#stale + 1] = "unlisted refused " .. s end end
for s in pairs(hiddenSeen) do if not EXPECTED_HIDDEN[s] then stale[#stale + 1] = "unlisted hidden " .. s end end
for s in pairs(NOT_IN_MENU) do
  if openedSeen[s] or refusedSeen[s] or hiddenSeen[s] or not present[s] then stale[#stale + 1] = "not in menu " .. s end
end
check("every listed page matches the tour", #stale == 0,
  #stale > 0 and ("no longer matches: " .. table.concat(sorted(stale), ", ")) or "all lists match")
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
local lostPages = sortedKeys(lost)
check("each page is found again on every visit", #lostPages == 0,
  #lostPages > 0 and ("not found again: " .. table.concat(lostPages, ", ")) or "every page's button is there each time")
local growingLines = {}
for _, s in ipairs(sortedKeys(growing)) do growingLines[#growingLines + 1] = growing[s] end
check("no page leaves more behind on every visit", #growingLines == 0,
  #growingLines > 0 and table.concat(growingLines, ", ") or string.format("each opened seven times, allowed %d kB", MAX_GROWTH_PER_PAGE))
local second = heap() - base
-- The second tour can refuse or hide a page that the first did not (CodeRabbit, #2983): the same
-- lists must name it, or the gate fails.
do
  local later = {}
  for s2 in pairs(refusedSeen) do if not EXPECTED_REFUSED[s2] then later[#later + 1] = "unlisted refused " .. s2 end end
  for s2 in pairs(hiddenSeen) do if not EXPECTED_HIDDEN[s2] then later[#later + 1] = "unlisted hidden " .. s2 end end
  check("the second tour refuses or hides no unlisted page", #later == 0,
    #later > 0 and table.concat(sorted(later), ", ") or "no page refused or hidden beyond the lists")
end
check("a second tour adds nothing", second - first <= MAX_GROWTH_SECOND_TOUR,
  string.format("%+.1f kB, allowed %d", second - first, MAX_GROWTH_SECOND_TOUR))

local from = heap()
for _ = 1, 10 do call(tool.create) ticks(10, true) call(tool.close, {}) form.clear() ticks(60) end
local growth = heap() - from
check("ten times open and close add nothing", growth <= MAX_GROWTH_REOPEN, string.format("%+.1f kB, allowed %d", growth, MAX_GROWTH_REOPEN))

-- One flight, last, so that what it loads is in no scene above: the Tune Advisor capture, its codec
-- and the history store stay loaded behind it (#2976).
do
  -- There is no card here: the flight is taken as written.
  table.insert(H.chunkWrappers, function(path, chunk)
    if type(path) ~= "string" or not path:match("lib/tune_history%.lua$") then return chunk end
    return function(...)
      local history = chunk(...)
      history.save = function() return true, "date", false end
      return history
    end
  end)
  local last
  local function keep(s) last = s end
  bus.subscribe("session.update", keep)
  bus.unsubscribe("session.update", keep)
  local function fly(armed)
    local s = {}
    for k, v in pairs(last) do s[k] = v end
    s.isArmed = armed
    bus.publish("session.update", s)
  end
  local saved, state = false, nil
  bus.subscribe("tune_history.saved", function() saved = true end)
  bus.subscribe("tune_history.state", function(s) state = s end)
  fly(true)
  ticks(100)
  fly(false)
  ticks(900)
  check("the flight's tune data are saved", saved and state == "idle", tostring(state))
  scene("dashboard behind a flight")
end
check("no Lua error on the way", errors == 0, tostring(errors))

if SELF_TEST then
  -- one page that keeps ten small tables a visit has to be named, or this gate sees nothing
  local names = sortedKeys(growing)
  local caught = #names == 1 and names[1] == "app/pages/pids.lua"
  out(caught and "self-test: the planted leak was caught (the FAIL line above is meant to be there)" or "self-test: the planted leak was NOT caught")
  os.exit(caught and 0 or 1)
end
out(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
