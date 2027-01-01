-- The page files that several pages share go when their page is left (#2975).
--
-- Run from the repository root:
--     lua5.4 bin/page_builders/verify_page_builders.lua
--
-- app/page_modules.lua lets go of them, each in front of the codecs in its list. The real tool, menu and
-- pages run here on stubs for Ethos, the background task answers the reads with the codecs' simulator
-- replies, and weak references to the modules' tables show which are still held. For one page or more of
-- each shared file:
--   1. opened, and left with Back: the shared file and the codecs in its list are gone, not only their names;
--   2. opened again at once: the page builds as many widgets as the first time, with one copy of each;
--   3. left before its first answer: gone as well, and opened again in the same moment: as in 2. An ESC
--      page with an ESC selection still asks how many ESCs there are then. Beepers and Blackbox wait
--      behind their loading dialog and are not left.
-- Before Ethos 26.2.2 the shared files stay, because Ethos can keep a callback there, and with it the file
-- it was made in: looked at behind two visits each to Beepers and AM32.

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
local REVISION = 2
local getVersion = system.getVersion
system.getVersion = function()
  local v = getVersion()
  v.simulation, v.major, v.minor, v.revision, v.version = true, 26, 2, REVISION, "26.2." .. REVISION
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

local errors = {}
local function call(fn, ...)
  H.moduleLoads = {} -- the harness's own record holds every chunk's path, not the chunk
  local ok, err = pcall(fn, ...)
  if not ok then errors[#errors + 1] = tostring(err) end
end

-- Every copy of a watched module that was ever made and is still held by somebody.
local copies = {}
table.insert(H.chunkWrappers, function(path, chunk)
  if type(path) ~= "string" then return chunk end
  local key = path:gsub("%.lua$", "")
  if not copies[key] then return chunk end
  return function(...)
    local module = chunk(...)
    if module then copies[key][module] = true end
    return module
  end
end)
local function alive(key)
  local n = 0
  for _ in pairs(copies[key]) do n = n + 1 end
  return n
end

assert(loadfile("main.lua"))().init()
local task, tool = H.registered.tasks[1], H.registered.tools[1]
local toolOpen = false
local function ticks(n)
  for _ = 1, n do
    H.advance(0.05)
    call(task.wakeup)
    if toolOpen then call(tool.wakeup, {}) call(tool.paint, {}) end
  end
end
call(task.init)
ticks(260)
call(tool.create)
toolOpen = true
ticks(20)

local data = assert(package.loaded["rfsuite.app.menu_data"], "no menu")
local function visible(entries)
  local list = {}
  for _, e in ipairs(entries) do if not e.visibleWhen or e.visibleWhen() == true then list[#list + 1] = e end end
  return list
end
local function press(entries, entry)
  local list = visible(entries)
  for i, e in ipairs(list) do
    if e == entry then return call(assert(buttons[#buttons - #list + i], "no button").press) end
  end
  error("not in the menu: " .. tostring(entry.script or entry.menuId))
end
local function back() call(tool.event, {}, EVT_CLOSE, 0, 0, 0) end
local function find(entries, script, trail)
  for _, e in ipairs(visible(entries)) do
    trail[#trail + 1] = {entries, e}
    if e.script == script or e.menuId and find(data.MENUS[e.menuId].entries, script, trail) then return true end
    trail[#trail] = nil
  end
  return false
end

local LOAD = 60 -- wakeups until a page is built
local ERROR_WIDGETS = 6 -- an editor has more than that on top of its loading form, an error form has not
local ESC = {"app/pages/esc_forward_vendor", "app/esc_error", "lib/msp_4wif_esc_fwd_prog"}
local FOUR_WAY = {"app/pages/esc_forward_vendor", "app/pages/esc_forward_4way", "app/esc_error",
  "lib/msp_4wif_esc_fwd_prog", "lib/msp_motor_config"}
local function with(list, ...)
  local out = {table.unpack(list)}
  for _, key in ipairs({...}) do out[#out + 1] = key end
  return out
end
local BLACKBOX = {"app/pages/blackbox_edit_page", "lib/msp_blackbox_config", "lib/msp_feature_config", "lib/msp_sdcard_summary"}
-- page, what has to go with it, whether it stays while it loads; editor: it opens one behind its answers
local PAGES = {
  {"beepers_configuration", {"app/pages/beepers_page", "lib/msp_beeper_config"}, true},
  {"blackbox_configuration", BLACKBOX, true},
  {"blackbox_logging", BLACKBOX, true},
  {"esc_forward_hw5", ESC, editor = true},
  {"esc_forward_am32", with(FOUR_WAY, "lib/msp_esc_parameters_am32"), editor = true},
  {"esc_forward_goosky", with(FOUR_WAY, "app/pages/esc_forward_am32", "lib/msp_esc_parameters_am32"), editor = true},
  {"esc_forward_blheli_s", with(FOUR_WAY, "lib/msp_esc_parameters_blheli_s"), editor = true},
  {"esc_forward_bluejay", with(FOUR_WAY, "lib/msp_esc_parameters_bluejay"), editor = true},
  {"settings_general", {"app/settings_page"}},
  {"settings_activelook_preflight", {"app/pages/settings_activelook_mode", "app/pages/settings_activelook_common"}},
  {"settings_audio_events_voltage", {"app/pages/settings_audio_events_common"}},
  {"diagnostics_rfstatus", {"app/diagnostics_common"}},
  {"flight_log", {"app/diagnostics_common"}},
}
for _, page in ipairs(PAGES) do
  for _, key in ipairs(page[2]) do copies[key] = copies[key] or setmetatable({}, {__mode = "k"}) end
end

-- keys whose count of live copies is not `n`, or whose name is not (or still) in package.loaded
local function wrong(keys, n)
  for _ = 1, 3 do collectgarbage("collect") end
  local list = {}
  for _, key in ipairs(keys) do
    local named = package.loaded["rfsuite." .. key:gsub("/", ".")] ~= nil
    if alive(key) ~= n or named ~= (n > 0) then
      list[#list + 1] = string.format("%s %d live%s", key, alive(key), named and ", named" or "")
    end
  end
  return table.concat(list, "; ")
end

for _, page in ipairs(PAGES) do
  local name, keys, stays = page[1], page[2], page[3]
  local trail = {}
  assert(find(data.ROOT_ENTRIES, "app/pages/" .. name .. ".lua", trail), name)
  for i = 1, #trail - 1 do press(trail[i][1], trail[i][2]) ticks(3) end
  local function open() press(trail[#trail][1], trail[#trail][2]) end
  local menu = #widgets

  local function leave(which, wait)
    back()
    ticks(wait or 3)
    check(name .. ": left " .. which .. ", they are gone", #widgets == menu and wrong(keys, 0) == "",
      #widgets .. " widgets, " .. wrong(keys, 0))
  end

  open()
  local loading = #widgets
  ticks(LOAD)
  local first = #widgets
  local function samePage(which)
    ticks(LOAD)
    check(name .. ": opened " .. which .. ", the same page", #widgets == first and wrong(keys, 1) == "",
      #widgets .. " of " .. first .. " widgets, " .. wrong(keys, 1))
  end
  check(name .. ": opens, with one copy of each module", wrong(keys, 1) == "" and (first > loading + ERROR_WIDGETS or not page.editor),
    first .. " widgets, " .. loading .. " while it loads, " .. wrong(keys, 1))
  leave("once")
  open()
  samePage("again at once")
  leave("twice")
  open()
  if stays then
    back()
    check(name .. ": not left while it loads", #widgets ~= menu, #widgets .. " widgets")
  else
    leave("before the first answer", 0)
    open()
  end
  samePage("once more")
  leave("at last")
  for _ = 1, #trail - 1 do back() ticks(3) end
end

REVISION = 1
for name, keys in pairs({beepers_configuration = PAGES[1][2], esc_forward_am32 = FOUR_WAY}) do
  local trail = {}
  assert(find(data.ROOT_ENTRIES, "app/pages/" .. name .. ".lua", trail), name)
  for i = 1, #trail - 1 do press(trail[i][1], trail[i][2]) ticks(3) end
  for _ = 1, 2 do press(trail[#trail][1], trail[#trail][2]) ticks(LOAD) back() ticks(3) end
  check(name .. ": Ethos 26.2.1, visited twice, one copy of each stays", wrong(keys, 1) == "", wrong(keys, 1))
  for _ = 1, #trail - 1 do back() ticks(3) end
end
check("no error on the way", #errors == 0, errors[1])

H.print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
