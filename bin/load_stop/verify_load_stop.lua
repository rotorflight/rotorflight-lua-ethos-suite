-- A stop while a module loads does not keep a page or the tool from closing (#3047).
--
-- Run from the repository root:
--     lua5.4 bin/load_stop/verify_load_stop.lua
--
-- Where Ethos ends a callback inside a module's body, lib/require.lua keeps that module's name as the one
-- that is being loaded. The next load of it can then be noted as loaded by itself, and isShared(), which
-- follows these notes, has to end all the same. The real tool, menu and page run on stubs for Ethos, and
-- a callback ends for good at 20000 instructions, as from Ethos 26.2 on:
--   page   the tap on Rates is ended in lib/msp_rc_tuning.lua, the next tap opens the page: Back leads to
--          the menu, and the page's module is let go of;
--   tool   the opening of the tool is ended in app/menu_data.lua, and it is opened again: it closes, and
--          its menu is let go of.
-- Many modules loaded since can hang on such a note, so only the first look at it may be a long one, or
-- the close of a tool that has seen many pages is too long again.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")

local checks, failures = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if not ok then failures = failures + 1 end
  H.print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, ok and "" or ": " .. tostring(detail)))
end

H.settings = {general = {user_level = "advanced"}}
local getVersion = system.getVersion
system.getVersion = function()
  local v = getVersion()
  v.simulation, v.major, v.minor, v.revision, v.version = true, 26, 2, 2, "26.2.2"
  return v
end

-- One object stands for everything Ethos hands back as userdata.
local shared = setmetatable({}, {__index = function() return H.noop end})
rawset(shared, "value", function() return H.sensorValue end)
rawset(shared, "state", function() return H.linkUp end)
rawset(shared, "name", function() return "src" end)
for _, k in ipairs({"unit", "decimals"}) do rawset(shared, k, function() return 0 end) end
for _, k in ipairs({"width", "height"}) do rawset(shared, k, function() return 64 end) end
rawset(shared, "addLine", function() return shared end)
local function giveShared() return shared end
system.getSource, lcd.loadMask, lcd.loadBitmap, lcd.loadImage = giveShared, giveShared, giveShared, giveShared

-- Ethos holds the callbacks of the widgets on screen until form.clear().
local widgets, buttons, height = {}, {}, 0
local function keep(...)
  widgets[#widgets + 1] = {...}
  return shared
end
form = setmetatable({
  clear = function() widgets, buttons, height = {}, {}, 0 end,
  height = function() return height end,
  addLine = function() height = height + 40 return shared end,
  getFieldSlots = function(_, hints)
    local slots = {}
    for i = 1, type(hints) == "table" and #hints or 1 do slots[i] = {x = i * 90, y = 0, w = 90, h = 38} end
    return slots
  end,
  addButton = function(_, _, options) buttons[#buttons + 1] = options or {} return keep(options) end,
  addTextButton = function(_, _, _, press) buttons[#buttons + 1] = {press = press} return keep(press) end,
}, {__index = function(self, k)
  local f = (k:match("^add") or k:match("^open")) and keep or H.noop
  rawset(self, k, f)
  return f
end})

assert(loadfile("main.lua"))().init()
local task, tool = H.registered.tasks[1], H.registered.tools[1]

-- One Ethos callback: nothing of it runs on behind the instruction limit. Returns the error that ended it.
local function callback(fn, ...)
  H.moduleLoads = {}
  local args, raised = {...}, nil
  H.measure(function()
    local ok, err = pcall(fn, table.unpack(args))
    if not ok then raised = tostring(err) end
  end)
  return raised
end
local function ticks(n, toolOpen)
  for _ = 1, n do
    H.advance(0.05)
    callback(task.wakeup)
    if toolOpen then callback(tool.wakeup, {}) callback(tool.paint, {}) end
  end
end

-- Uses up the callback's instructions in the body of `stopIn`, once.
local stopIn = nil
local burn = assert(load("for _ = 1, 30000 do end", "@./src/rfsuite/planted.lua"))
table.insert(H.chunkWrappers, function(path, chunk)
  if path ~= stopIn then return chunk end
  stopIn = nil
  return burn
end)
local function ended(err) return err ~= nil and err:find("Max instructions", 1, true) ~= nil end
local function loaded(name) return package.loaded["rfsuite." .. name] ~= nil end

H.start()
H.enforceLimit("sticky")
callback(task.init)
ticks(260)

-- tool
stopIn = "app/menu_data.lua"
check("the opening of the tool is ended in a load", ended(callback(tool.create)))
check("opened again, it shows its menu", callback(tool.create) == nil and #buttons > 0, #buttons .. " buttons")
ticks(20, true)
local err = callback(tool.close, {})
check("it closes", err == nil, err)
check("and its menu is let go of", not loaded("app.menu_data"))
form.clear()
ticks(20)

-- page
callback(tool.create)
ticks(20, true)
local data = package.loaded["rfsuite.app.menu_data"]
local function visible(entries)
  local list = {}
  for _, e in ipairs(entries) do if not e.visibleWhen or e.visibleWhen() == true then list[#list + 1] = e end end
  return list
end
local function find(entries, trail)
  for _, e in ipairs(visible(entries)) do
    trail[#trail + 1] = {entries, e}
    if e.script == "app/pages/rates.lua" or e.menuId and find(data.MENUS[e.menuId].entries, trail) then return true end
    trail[#trail] = nil
  end
  return false
end
local function tap(step)
  local list = visible(step[1])
  for i, e in ipairs(list) do if e == step[2] then return callback(buttons[#buttons - #list + i].press) end end
  error("not on the screen: " .. tostring(step[2].script or step[2].menuId))
end
local trail = {}
assert(find(data.ROOT_ENTRIES, trail), "Rates is not in the menu")
for i = 1, #trail - 1 do tap(trail[i]) ticks(3, true) end
local menu = #widgets
stopIn = "lib/msp_rc_tuning.lua"
check("the tap on Rates is ended in a load", ended(tap(trail[#trail])))
ticks(3, true)
check("the next tap opens the page", tap(trail[#trail]) == nil and loaded("lib.msp_rc_tuning"))
ticks(60, true)
err = callback(tool.event, {}, EVT_CLOSE, 0, 0, 0)
ticks(3, true)
check("Back leads to the menu", err == nil and #widgets == menu, tostring(err) .. ", " .. #widgets .. " of " .. menu .. " widgets")
check("and the page's module is let go of", not loaded("lib.msp_rc_tuning"))
if #widgets == menu then tap(trail[#trail]) ticks(60, true) end
local isShared = package.loaded["rfsuite.lib.require_capture"].isShared
local function look() return H.measure(isShared, "rfsuite.lib.msp_rc_tuning") end
local firstLook, secondLook = look(), look()
check("opened once more, only the first look at it is a long one", firstLook > 100 and secondLook < 30,
  firstLook .. " and " .. secondLook .. " instructions")

H.stop()
H.print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
