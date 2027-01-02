-- A finished bytecode pass is let go of (#2977).
--
-- Run from the repository root:
--     lua5.4 bin/luac_release/verify_luac_release.lua
--
-- The pass holds the path of every source, and lib/luac_pass.lua and lib/luac_precompile.lua stay
-- loaded with it. Once it has nothing left to do, tasks/background.lua keeps its last state only, for
-- the restart notice. The real background task, listing and pass run here against a card in memory,
-- and weak references show what is still held. Each case runs in its own process:
--   fresh      every bytecode is there: nothing is compiled, the pass is gone, no notice;
--   compile    no bytecode: every source is compiled, then the pass is gone, and the restart notice
--              goes on every five seconds with the same figures;
--   armed      an arming in the middle: the pass stays and goes on behind the disarm;
--   unread     the folder cannot be listed: nothing is compiled or stored, and the pass is gone too;
--   cut        Ethos' instruction limit ends the callback in the middle of the release: the next
--              wakeup does the rest;
--   unload     the task is unloaded behind a pass that compiled, and started again: a new pass runs,
--              is gone as well, and the restart notice is still there;
--   shared     another owner requires lib/luac_pass.lua too: the release keeps it loaded.

local function say(line) io.stdout:write(line, "\n") end
local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local CASE = arg and arg[1]
if not CASE then
  -- The parent run: each case in a child process, then the verdict.
  local IS_WINDOWS = package.config:sub(1, 1) == "\\"
  local function shellQuote(s)
    if IS_WINDOWS then return '"' .. s .. '"' end
    return "'" .. s:gsub("'", "'\\''") .. "'"
  end
  local first = -1
  while arg[first - 1] ~= nil do first = first - 1 end
  local script = debug.getinfo(1, "S").source:sub(2)
  local cases = {"fresh", "compile", "armed", "unread", "cut", "unload", "shared"}
  local failures = 0
  for _, case in ipairs(cases) do
    local command = table.concat({shellQuote(arg[first] or "lua5.4"), shellQuote(script), case}, " ")
    -- cmd.exe drops the first and the last quote of a line that has more than two.
    if IS_WINDOWS then command = '"' .. command .. '"' end
    local ok = os.execute(command)
    local good = ok == true or ok == 0
    say(string.format("%s  %s", good and "ok  " or "FAIL", case))
    if not good then failures = failures + 1 end
  end
  say(string.format("%d case(s), %d failed", #cases, failures))
  os.exit(failures == 0 and 0 or 1)
end

local H = dofile(scriptDir() .. "/../perf/instruction_harness.lua")
local failures = 0
local function check(name, ok, detail)
  say(string.format("%s  %s", ok and "ok  " or "FAIL", name))
  if not ok then
    failures = failures + 1
    if detail then say("        " .. tostring(detail)) end
  end
end

-- The card: about as many sources as the suite has, in folders, and what the pass writes.
local FOLDERS, FILES = 10, 47
local SUITE, USER = "SCRIPTS:/rfsuite", "SCRIPTS:/rfsuite.user/"
local card, compiled, writes = {}, 0, 0
local function folder(n) return "folder" .. n end
system.listFiles = function(path)
  if CASE == "unread" then return nil end
  local names = {}
  if path == SUITE then
    for n = 1, FOLDERS do names[n] = folder(n) end
    return names
  end
  for n = 1, FILES do names[n] = "a_source_with_a_usual_name_" .. n .. ".lua" end
  return names
end
if CASE == "fresh" or CASE == "cut" or CASE == "shared" then
  card[USER .. "luac_identity.txt"] = "bytecode-pass-1\n"
  for n = 1, FOLDERS do
    for f = 1, FILES do card[SUITE .. "/" .. folder(n) .. "/a_source_with_a_usual_name_" .. f .. ".luac"] = "\27Lua" end
  end
end
system.compile = function(path)
  compiled = compiled + 1
  card[path .. "c"] = "\27Lua"
  return true
end
local harnessOpen = io.open
io.open = function(path, mode)
  local text = type(path) == "string" and card[path]
  if not text then return harnessOpen(path, mode) end
  local at = 1
  return {
    close = function() end,
    read = function(_, what)
      if at > #text then return nil end
      if what == 4 then return text:sub(1, 4) end
      local line = text:match("^[^\n]*\n?", at)
      at = at + #line
      return line
    end,
  }
end

-- What the pass is made of, held weakly. Every construction of a listing and of a pass is counted,
-- so a restart can be seen to start a new one and not only to compile nothing.
local parts = setmetatable({}, {__mode = "v"})
local listings, passes = 0, 0
table.insert(H.chunkWrappers, function(path, chunk)
  if type(path) ~= "string" then return chunk end
  if path:match("tasks/session%.lua$") then
    return function() return {wakeup = H.noop, setTelemetrySensors = H.noop, onModelSwitch = H.noop} end
  end
  if path:match("lib/luac_pass%.lua$") or path:match("lib/luac_precompile%.lua$") then
    return function(...)
      local module = chunk(...)
      parts[path:match("([%w_]+)%.lua$")] = module
      if module.newListing then
        local newListing, new = module.newListing, module.new
        module.newListing = function() listings = listings + 1 local walk = newListing() parts.listing = walk return walk end
        module.new = function(...) passes = passes + 1 local pass = new(...) parts.pass = pass return pass end
      end
      return module
    end
  end
  return chunk
end)
H.watchPrint("[scheduler]")
H.watchPrint("[bus]")

H.settings = {general = {telemetry_logging = false}}
H.useCrsf()
H.linkUp = false
assert(loadfile("main.lua"))().init()
local task = assert(H.registered.tasks[1], "background task did not register")
task.init()
H.start()

-- The module is there already: lib/ini.lua, which the harness loads, asks for it.
assert(package.loaded["rfsuite.lib.atomic_write"], "atomic_write not loaded").write = function(file, text)
  writes = writes + 1
  card[file] = text
  return true
end

local raised = nil
local function seconds(n)
  for _ = 1, math.floor(n / 0.05 + 0.5) do
    H.advance(0.05)
    H.measure(function()
      local ok, err = pcall(task.wakeup)
      if not ok then raised = raised or tostring(err) end
    end)
  end
end
local bus = assert(package.loaded["rfsuite.lib.bus"], "bus not loaded")
local states = {}
bus.subscribe("luac.progress", function(state) states[#states + 1] = state end)
local function session(armed) bus.publish("session.update", {connected = true, isArmed = armed, handshake = {}}) end
local function held()
  for _ = 1, 3 do collectgarbage("collect") end
  local names = {}
  for _, name in ipairs({"luac_pass", "luac_precompile", "listing", "pass"}) do
    if parts[name] ~= nil or package.loaded["rfsuite.lib." .. name] ~= nil then names[#names + 1] = name end
  end
  return table.concat(names, " ")
end
local TOTAL = FOLDERS * FILES

if CASE == "fresh" then
  session(false)
  seconds(5)
  check("the pass is under way, and held", held() == "luac_pass luac_precompile listing pass", held())
  seconds(60)
  check("nothing is compiled", compiled == 0, compiled .. " compiled")
  check("the pass, its list and both modules are gone", held() == "", held())
  check("the last state says done, without a notice",
    #states == 1 and states[1].processed == TOTAL and states[1].total == TOTAL and states[1].notice == nil, #states .. " states")
elseif CASE == "compile" then
  session(false)
  seconds(200)
  check("every source is compiled, once", compiled == TOTAL, compiled .. " of " .. TOTAL)
  check("the pass, its list and both modules are gone", held() == "", held())
  local before = #states
  seconds(30)
  local last = states[#states] or {}
  check("the restart notice goes on every five seconds", #states - before >= 5 and #states - before <= 7, (#states - before) .. " in 30 s")
  check("with the figures of the pass", last.notice == "restart" and last.restartNeeded == true and last.running == false
    and last.processed == TOTAL and last.total == TOTAL, tostring(last.notice) .. " " .. tostring(last.processed))
elseif CASE == "armed" then
  session(false)
  seconds(20)
  session(true)
  seconds(1)
  local at = compiled
  seconds(60)
  check("armed in the middle: nothing is compiled, and the pass stays", at > 0 and at < TOTAL and compiled == at
    and held() == "luac_pass luac_precompile listing pass", compiled .. " compiled, held: " .. held())
  session(false)
  seconds(200)
  check("behind the disarm it goes on to the end", compiled == TOTAL, compiled .. " of " .. TOTAL)
  check("and is gone", held() == "", held())
elseif CASE == "cut" then
  -- The release asks for the capture's forget() once for each module: the first call is the place.
  local capture = assert(package.loaded["rfsuite.lib.require_capture"], "no capture")
  local burn = assert(load("for _ = 1, ... do end", "@./src/rfsuite/planted.lua"))
  local forget, cuts = capture.forget, 0
  capture.forget = function(key)
    if key == "rfsuite.lib.luac_precompile" and cuts == 0 then
      cuts = 1
      H.enforceLimit("sticky")
      burn(30000)
    end
    return forget(key)
  end
  session(false)
  seconds(60)
  check("the callback was ended in the release", cuts == 1 and tostring(raised):find("Max instructions", 1, true) ~= nil, tostring(raised))
  raised = nil
  check("and the rest is gone all the same", held() == "", held())
  check("the last state was said once", #states == 1 and states[1].processed == TOTAL, #states .. " states")
elseif CASE == "shared" then
  -- Another owner requires lib/luac_pass.lua too: it is shared, so the release keeps it in
  -- package.loaded (the unload path already does, #3073). The other module is released as usual.
  local capture = assert(package.loaded["rfsuite.lib.require_capture"], "no capture")
  local isShared = capture.isShared
  capture.isShared = function(key) return key == "rfsuite.lib.luac_pass" or isShared(key) end
  session(false)
  seconds(60)
  check("the pass is done and released", held() == "" or held() == "luac_pass", held())
  check("the shared module stays loaded for its other owner", package.loaded["rfsuite.lib.luac_pass"] ~= nil)
  check("the module that is not shared is released", package.loaded["rfsuite.lib.luac_precompile"] == nil)
  capture.isShared = isShared
elseif CASE == "unread" then
  session(false)
  seconds(30)
  check("nothing is compiled, stored or said", compiled == 0 and writes == 0 and #states == 0,
    compiled .. " compiled, " .. writes .. " writes, " .. #states .. " states")
  check("the pass and both modules are gone", held() == "", held())
elseif CASE == "unload" then
  session(false)
  seconds(200)
  check("the task can be unloaded", package.loaded["ethos.suite.tasks"].rfsuite.unload() == true)
  local before = #states
  local listingsBefore, passesBefore = listings, passes
  seconds(100)
  check("a new listing and a new pass were made after the restart",
    listings > listingsBefore and passes > passesBefore, listings - listingsBefore .. " listings, "
      .. passes - passesBefore .. " passes")
  check("the new pass finds the bytecode in place", compiled == TOTAL, compiled .. " of " .. TOTAL)
  check("it is gone as well", held() == "", held())
  check("and the restart notice is still there", #states > before and states[#states].notice == "restart", #states - before)
end
check("no error in the task, one of its jobs or a bus handler",
  raised == nil and H.watched("[scheduler]") == 0 and H.watched("[bus]") == 0, raised)
os.exit(failures == 0 and 0 or 1)
