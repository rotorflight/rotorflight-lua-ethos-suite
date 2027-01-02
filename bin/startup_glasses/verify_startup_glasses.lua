-- lua5.4 bin/startup_glasses/verify_startup_glasses.lua
-- Exercise the real reader, compare it with the full INI/settings reader,
-- and drive the real main.init with unrelated subsystems replaced by recorders.
local source = debug.getinfo(1, "S").source:sub(2)
local root = (source:match("^(.*)[/\\][^/\\]+$") or ".") .. "/../../src/rfsuite/"
local checks = 0
local function check(label, ok)
  checks = checks + 1
  assert(ok, label)
end

local fixture, opens, reads, closes = nil, 0, 0, 0
local fault, warnings = nil, 0
local fileMethods = {}
function fileMethods:read(mode)
  assert(mode == "L" and not self.closed)
  reads = reads + 1
  if self.pos > #self.text then
    if fault == "read-throw" then error("injected SD read error") end
    if fault == "read-return" then return nil, "injected SD read error" end
    return nil
  end
  local last = self.text:find("\n", self.pos, true) or #self.text
  local line = self.text:sub(self.pos, last)
  self.pos = last + 1
  return line
end
function fileMethods:close()
  assert(not self.closed)
  self.closed = true
  closes = closes + 1
  if fault == "close-throw" then error("injected SD close error") end
  if fault == "close-return" then return nil, "injected SD close error" end
  if fault == "close-void" then return end
  return true
end
local env = setmetatable({
  package = {loaded = {}},
  os = {clock = os.clock}, -- no directory creation or settings writes
  print = function(message)
    assert(message:find("[boot]", 1, true))
    if message:find("glasses registration skipped", 1, true) then warnings = warnings + 1 end
  end,
  collectgarbage = function() end,
  io = {
    open = function(path, mode)
      -- load() looks for a staged save once the file is missing, to tell a new
      -- install from an interrupted save (issue #2898). Never there, not counted.
      if path == "SCRIPTS:/rfsuite.user/settings.ini.tmp" and mode == "rb" then
        return nil, "No such file or directory", 2
      end
      assert(path == "SCRIPTS:/rfsuite.user/settings.ini" and mode == "rb")
      opens = opens + 1
      -- The Ethos simulator (and a WebAssembly build) reports a missing file as errno 44 with
      -- the same message; it must count as missing, like errno 2.
      if fault == "missing-44" then return nil, "No such file or directory", 44 end
      if fault == "open-throw" then error("injected SD open error") end
      if fault == "open-denied" then return nil, "Permission denied", 13 end
      if fault == "open-io" then return nil, "Input/output error", 5 end
      if fault == "open-unknown" then return nil end
      if fixture == nil then return nil, "No such file or directory", 2 end
      return setmetatable({text = fixture, pos = 1, closed = false}, {__index = fileMethods})
    end,
    read = function() error("io.read(file, ...) is not standard Lua") end,
    close = function(file) return file:close() end,
  },
}, {__index = _G})

local function requireModule(path)
  local key = "rfsuite." .. path:gsub("%.lua$", ""):gsub("/", ".")
  if env.package.loaded[key] == nil then
    env.package.loaded[key] = assert(loadfile(root .. path, "t", env))()
  end
  return env.package.loaded[key]
end
env.package.loaded["rfsuite.lib.require"] = requireModule
local store = requireModule("lib/settings_store.lua")

local function readerCase(label, text, expected)
  fixture = text
  -- The store reads the file once; another file needs a new store.
  env.package.loaded["rfsuite.lib.settings_store"] = nil
  store = requireModule("lib/settings_store.lua")
  local beforeOpen, beforeClose = opens, closes
  local result = store.startupGlassesEnabled()
  check(label, result == expected)
  check(label .. ": one open attempt", opens == beforeOpen + 1)
  check(label .. ": file closed", closes == beforeClose + (text ~= nil and 1 or 0))
  -- This runs ini.lua's actual parseLine and the normal schema coercion.
  -- Neither reader is replaced with a table-returning stub.
  check(label .. ": same as full reader", result == store.load().activelook.register_glasses)
end

readerCase("missing file defaults off", nil, false)
readerCase("empty file defaults off", "", false)
readerCase("missing key defaults off", "[activelook]\nenabled=true\n", false)
readerCase("another section does not enable", "[general]\nregister_glasses=true\n", false)
readerCase("key before section is ignored", "register_glasses=true\n", false)
readerCase("another section does not override", "[activelook]\nregister_glasses=true\n[general]\nregister_glasses=false\n", true)
readerCase("last duplicate disables", "[activelook]\nregister_glasses=true\nregister_glasses=false\n", false)
readerCase("last duplicate enables", "[activelook]\nregister_glasses=false\nregister_glasses=true\n", true)
readerCase("repeated section", "[activelook]\nregister_glasses=false\n[other]\nregister_glasses=false\n[activelook]\nregister_glasses=true", true)
for _, value in ipairs({"true", "false", "1", "0", "1.0", "garbage", ""}) do
  local expected = value == "true" or value == "1" or value == "1.0"
  readerCase("value " .. value, "[activelook]\nregister_glasses=" .. value .. "\n", expected)
end
readerCase("garbage overrides earlier true", "[activelook]\nregister_glasses=true\nregister_glasses=garbage\n", false)
readerCase("comments and CRLF", "; comment\r\n [ activelook ] \r\n ;register_glasses=false\r\n register_glasses=true \r\n", true)
-- Preserve existing parser behavior: spaces before '=' are allowed, a space
-- after '=' remains part of a nonnumeric value, while tonumber accepts it.
readerCase("space before equals", "[activelook]\nregister_glasses =true\n", true)
readerCase("space after equals with text", "[activelook]\nregister_glasses = true\n", false)
readerCase("spaces with numeric value", "[activelook]\nregister_glasses = 1 \n", true)
-- Missing file reported as errno 44 (simulator): defaults off, not an error.
fixture, fault = nil, "missing-44"
check("missing file with errno 44 defaults off", store.startupGlassesEnabled() == false)
fault = nil
-- The second value is the Rotorflight ActiveLook switch, read from the same section (#2985).
do
  local function both(text)
    fixture = text
    env.package.loaded["rfsuite.lib.settings_store"] = nil
    store = requireModule("lib/settings_store.lua")
    return store.startupGlassesEnabled()
  end
  local menu, widget = both("[activelook]\nregister_glasses=false\nenabled=true\n")
  check("two switches: menu off, suite switch on", menu == false and widget == true, tostring(menu) .. "/" .. tostring(widget))
  menu, widget = both("[activelook]\nregister_glasses=true\nenabled=false\n")
  check("two switches: menu on, suite switch off", menu == true and widget == false, tostring(menu) .. "/" .. tostring(widget))
  menu, widget = both("[other]\nenabled=true\n")
  check("two switches: enabled in another section is ignored", menu == false and widget == false, tostring(menu) .. "/" .. tostring(widget))
  menu, widget = both(nil)
  check("two switches: missing file, both off", menu == false and widget == false, tostring(menu) .. "/" .. tostring(widget))
end

local readerCalls, registrations, subsystemCalls, widgetCalls = 0, 0, 0, 0
local startupStore = {
  startupGlassesEnabled = function()
    readerCalls = readerCalls + 1
    return store.startupGlassesEnabled()
  end,
  load = function() error("main.init must not load the full settings schema") end,
}
env.package.loaded["rfsuite.lib.require"] = function(path)
  if path == "lib/settings_store.lua" then return startupStore end
  -- lib/luac_loader.lua: main.lua loads the bytecode loader at boot (#2977). It does nothing here.
  if path == "lib/luac_loader.lua" then return {installFromCard = function() return false end} end
  -- The real module: the widget gate reads the Ethos version through system.getVersion().
  if path == "lib/ethos_version.lua" then return requireModule(path) end
  assert(path == "tasks/background.lua" or path == "app/tool.lua"
    or path == "widgets/dashboard.lua" or path == "widgets/activelook.lua", path)
  return {init = function()
    if path == "widgets/activelook.lua" then widgetCalls = widgetCalls + 1
    else subsystemCalls = subsystemCalls + 1 end
  end}
end

-- The definitions main.lua's stub registered in the last startupCase().
local stubs = {}

-- `failure` is a fault main.init reports (warning, widget kept), except a missing file
-- reported as errno 44, which is a normal "no preference" start. `version` is the Ethos
-- version; the ETHOS Glasses menu switch exists from 26.2.0 with the registration API.
-- `enabledOn` is the Rotorflight ActiveLook switch (enabled=true in the file): it loads the widget too.
local function startupCase(label, api, text, shouldRegister, widgetApi, failure, version, enabledOn)
  version = version or {26, 2, 0}
  local reported = failure ~= nil and failure ~= "close-void" and failure ~= "missing-44"
  local menuOffered = api and (version[1] > 26 or (version[1] == 26 and version[2] >= 2))
  fixture, fault, warnings = text, failure, 0
  readerCalls, registrations, subsystemCalls, widgetCalls = 0, 0, 0, 0
  env.system = {getVersion = function() return {major = version[1], minor = version[2], revision = version[3]} end}
  if api then
    env.system.registerGlasses = function(...)
      check(label .. ": registration takes no arguments", select("#", ...) == 0)
      registrations = registrations + 1
    end
  end
  stubs = {}
  -- widgets/activelook.lua is a recorder here, so only main.lua's stub reaches this.
  if widgetApi then env.system.registerGlassesWidget = function(def) stubs[#stubs + 1] = def end end
  local beforeOpen, beforeRead, beforeClose = opens, reads, closes
  local main = assert(loadfile(root .. "main.lua", "t", env))()
  check(label .. ": no read at chunk load", opens == beforeOpen and readerCalls == 0)
  check(label .. ": no registration at chunk load", registrations == 0)
  main.init()
  check(label .. ": first registration", registrations == (shouldRegister and 1 or 0))
  check(label .. ": reader called only with API", readerCalls == (api and 1 or 0))
  check(label .. ": file opened only with API", opens == beforeOpen + (api and 1 or 0))
  if not api then check(label .. ": no file reads", reads == beforeRead) end
  check(label .. ": diagnostic on failure only", warnings == (api and reported and 1 or 0))
  check(label .. ": close on read failure", closes == beforeClose + (api and text ~= nil and not (failure and failure:match("^open%-")) and 1 or 0))
  local opened, read = opens, reads
  -- A UI save in this lifetime must not change the startup decision.
  fixture = "[activelook]\nregister_glasses=" .. (shouldRegister and "false" or "true") .. "\n"
  main.init()
  check(label .. ": no second read", opens == opened and reads == read and readerCalls == (api and 1 or 0))
  check(label .. ": at most one registration", registrations == (shouldRegister and 1 or 0))
  check(label .. ": warning not repeated", warnings == (api and reported and 1 or 0))
  check(label .. ": other subsystems unchanged", subsystemCalls == 6)
  -- The widget loads unless the pilot has glasses switched off in an offered ETHOS Glasses menu:
  -- without the registration API, or on ETHOS before 26.2.0, nothing restricts it (old behaviour).
  -- An unreadable preference loads it too.
  local widgetWanted = (not api) or (not menuOffered) or shouldRegister or reported or enabledOn
  check(label .. ": widget loaded only when wanted", widgetCalls == (widgetApi and widgetWanted and 2 or 0))
  -- Left out, its key must still be registered, or Ethos reports the widget missing on every
  -- model that has it on a glasses screen.
  check(label .. ": stub registered only when the widget is left out", #stubs == (widgetApi and not widgetWanted and 2 or 0))
end

for _, widgetApi in ipairs({false, true}) do
  startupCase("enabled", true, "[activelook]\nregister_glasses=true\n", true, widgetApi)
  startupCase("disabled", true, "[activelook]\nregister_glasses=false\n", false, widgetApi)
  startupCase("missing file", true, nil, false, widgetApi)
  startupCase("API absent", false, "[activelook]\nregister_glasses=true\n", false, widgetApi)
  startupCase("missing file, errno 44", true, nil, false, widgetApi, "missing-44")
  startupCase("ETHOS before 26.2, glasses off", true, "[activelook]\nregister_glasses=false\n", false, widgetApi, nil, {26, 1, 9})
  startupCase("ETHOS before 26.2, glasses on", true, "[activelook]\nregister_glasses=true\n", true, widgetApi, nil, {26, 1, 9})
end
for _, failure in ipairs({"open-throw", "open-denied", "open-io", "open-unknown", "read-throw", "read-return", "close-throw", "close-return"}) do
  startupCase(failure, true, "[activelook]\nregister_glasses=true\n", false, true, failure)
  startupCase(failure .. " without API", false, "[activelook]\nregister_glasses=true\n", false, true, failure)
end
startupCase("ETHOS void close", true, "[activelook]\nregister_glasses=true\n", true, true, "close-void")
-- The Rotorflight ActiveLook switch alone loads the widget, not the menu registration (#2985).
for _, widgetApi in ipairs({false, true}) do
  startupCase("menu off, suite switch on", true, "[activelook]\nregister_glasses=false\nenabled=true\n", false, widgetApi, nil, nil, true)
  startupCase("menu off, suite switch off", true, "[activelook]\nregister_glasses=false\nenabled=false\n", false, widgetApi, nil, nil, false)
  startupCase("no menu key, suite switch on", true, "[activelook]\nenabled=true\n", false, widgetApi, nil, nil, true)
end
-- The stub stands in for the real widget: same key and name, and every callback is callable.
do
  startupCase("stub", true, "[activelook]\nenabled=false\n", false, true)
  local stub, real = stubs[1], nil
  env.system.registerGlassesWidget = function(def) real = def end
  env.package.loaded["rfsuite.lib.require"] = requireModule
  requireModule("widgets/activelook.lua").init()
  check("stub has the real widget's key and name", stub.key == real.key and stub.name == real.name)
  for name, value in pairs(real) do
    check("stub has the field " .. name, type(stub[name]) == type(value))
  end
  -- It draws nothing: any use of the drawing APIs is an error.
  local noDrawing = setmetatable({}, {__index = function(_, name) error("the stub used the drawing function " .. name) end})
  env.glasses, env.lcd = noDrawing, noDrawing
  local widget = stub.create()
  check("stub create returns a widget", type(widget) == "table")
  stub.build(widget)
  stub.wakeup(widget)
  stub.close(widget)
  env.glasses, env.lcd = nil, nil
end
fault = nil
-- Independent standard-Lua check with an actual file handle, without the mock.
local nativePath = os.tmpname()
local nativeFile = assert(io.open(nativePath, "wb"))
assert(nativeFile:write("[activelook]\nregister_glasses=true\n"))
assert(nativeFile:close())
local mockIo = env.io
local nativeOk, nativeErr = pcall(function()
  env.io = {open = function(_, mode) return io.open(nativePath, mode) end, close = io.close}
  check("native file startup reader", store.startupGlassesEnabled() == true)
  check("native file INI reader", store.load().activelook.register_glasses == true)
  check("native file whole-file reader", requireModule("lib/ini.lua").load_file_as_string("settings") == "[activelook]\nregister_glasses=true\n")
end)
env.io = mockIo
assert(os.remove(nativePath))
assert(nativeOk, nativeErr)
print(string.format("Glasses startup: %d checks passed", checks))
