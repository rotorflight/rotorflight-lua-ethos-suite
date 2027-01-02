-- Behaviour and drift check for app/page_modules.lua, the release every page uses
-- when it is left (#2975).
--
-- Run it:
--     lua5.4 bin/page_modules/verify_page_modules.lua
--
-- What it checks, and why:
--   1. HELD_BY against the sources. A module that is loaded through requireModule and
--      requires a codec at file level holds that codec in an upvalue while it is loaded.
--      If a page releases the codec's key then, the next visit parses a second copy
--      beside the held one. Every such pair must be in HELD_BY, unless the holder always
--      goes with its page, or goes in every list that names the codec. A list that names
--      both has the holder in front. The holder of every HELD_BY entry must still require
--      the key at file level. A lazy holder (a require inside a function, like tasks/session.lua's
--      ensureGovernorConfig) is not visible here; lib/require.lua marks those shared
--      at run time, and check 2 covers that path.
--   2. release(): drops a plain key, keeps a key lib/require.lua marks shared, and
--      keeps a HELD_BY key while its holder is loaded.
--   3. Leaving a page before its editor opened releases what the page file loaded:
--      servos_bus (Back while loading), mixer_trims (Back while MIXER_CONFIG loads)
--      and diagnostics_info (Back, and the cleanup handler).

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  local last = 0
  for i = 1, #path do
    local ch = path:sub(i, i)
    if ch == "/" or ch == string.char(92) then last = i end
  end
  if last == 0 then return "." end
  return path:sub(1, last - 1)
end

local ROOT = scriptDir() .. "/../.."
local SUITE = ROOT .. "/src/rfsuite"

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then print(string.format("  ok    %s", label))
  else
    failures = failures + 1
    print(string.format("  FAIL  %s", label))
    if detail then print("        " .. tostring(detail)) end
  end
end

local function readFile(rel)
  local f = io.open(SUITE .. "/" .. rel, "rb")
  if not f then return nil end
  local s = f:read("a")
  f:close()
  return s
end

local function keyOf(path)
  return "rfsuite." .. path:gsub("%.lua$", ""):gsub("/", ".")
end

-- ---------------------------------------------------------------------------
-- 1. HELD_BY against the sources
-- ---------------------------------------------------------------------------

local function listSources()
  local isWindows = package.config:sub(1, 1) == "\\"
  local cmd
  if isWindows then
    cmd = 'cd /d "' .. SUITE:gsub("/", "\\") .. '" && dir /s /b /a-d *.lua'
  else
    cmd = 'cd "' .. SUITE .. '" && find app lib tasks widgets -name "*.lua"'
  end
  local files = {}
  local p = assert(io.popen(cmd))
  for line in p:lines() do
    line = line:gsub("\r$", ""):gsub("\\", "/")
    local rel = line:match("/src/rfsuite/(.+)$") or line
    if rel:match("^app/") or rel:match("^lib/") or rel:match("^tasks/") or rel:match("^widgets/") then
      files[#files + 1] = rel
    end
  end
  p:close()
  table.sort(files)
  return files
end

-- Files that hold a page's release lists: the pages, and the shared code that
-- releases on their behalf.
local function isReleaseSite(rel)
  return rel:match("^app/pages/") ~= nil
    or rel == "app/page_runtime.lua"
    or rel == "app/setup_wizard_ui.lua"
    or rel == "app/diagnostics_common.lua"
end

local function derivePairs()
  local files = listSources()
  local src = {}
  for _, rel in ipairs(files) do src[rel] = readFile(rel) end

  -- app/tool.lua's KEEP_APP_MODULES: never released by anyone.
  local keep = {}
  local block = (src["app/tool.lua"] or ""):match("local KEEP_APP_MODULES = (%b{})") or ""
  for key in block:gmatch('%["(rfsuite%.[%w_.]+)"%]') do keep[key] = true end

  -- The release lists: each table of names in a release site, in its order, and every name that
  -- stands by itself as a list of its own. A file's own key alone is its self-cache guard. What goes
  -- through releaseShared() stays loaded before Ethos 26.2.2: `named` are the modules that always go.
  local lists, named = {}, {}
  for _, rel in ipairs(files) do
    if isReleaseSite(rel) then
      local own, text = keyOf(rel), src[rel]
      local rest = text:gsub("([%w_]*)( = ){([^{}]*)}", function(name, equals, inner)
        local list = {shared = text:find("releaseShared(" .. name .. ")", 1, true) ~= nil}
        for key in inner:gmatch('"(rfsuite%.[%w_.]+)"') do list[#list + 1] = key end
        if #list == 0 then return nil end
        lists[#lists + 1] = list
        return name .. equals
      end)
      for key in rest:gmatch('"(rfsuite%.[%w_.]+)"') do
        if key ~= own then lists[#lists + 1] = {key} end
      end
    end
  end
  for _, list in ipairs(lists) do
    if not list.shared then for _, key in ipairs(list) do named[key] = true end end
  end
  local function placeOf(list, key)
    for i, name in ipairs(list) do if name == key then return i end end
  end
  -- Whether a list lets go of `key` and not of `holder`, which may stay loaded then.
  local function releasedWithout(key, holder)
    for _, list in ipairs(lists) do
      if placeOf(list, key) and not placeOf(list, holder) then return true end
    end
    return false
  end

  -- Modules loaded through requireModule stay in package.loaded.
  local cached = {}
  for _, rel in ipairs(files) do
    for path in src[rel]:gmatch('requireModule%("([^"]+)"%)') do cached[path] = true end
  end

  local pairsFound = {}
  for _, rel in ipairs(files) do
    local holder = keyOf(rel)
    if cached[rel] and not named[holder] then
      for path in src[rel]:gmatch('\nlocal [%w_]+ = requireModule%("([^"]+)"%)') do
        local key = keyOf(path)
        if releasedWithout(key, holder) and not keep[key] and key ~= "rfsuite.lib.require" then
          pairsFound[#pairsFound + 1] = {key = key, holder = holder}
        end
      end
    end
  end
  return pairsFound, src, lists, placeOf
end

package.loaded["rfsuite.lib.require_capture"] = nil
local pageModules = assert(loadfile(SUITE .. "/app/page_modules.lua"))()
local HELD_BY = pageModules.HELD_BY

print("HELD_BY against the sources")
local found, src, lists, placeOf = derivePairs()
check("the derivation finds a known holder (blackbox_edit_page -> msp_feature_config)",
  (function()
    for _, p in ipairs(found) do
      if p.key == "rfsuite.lib.msp_feature_config" and p.holder == "rfsuite.app.pages.blackbox_edit_page" then return true end
    end
    return false
  end)())

local holdersOf = {}
for _, p in ipairs(found) do
  holdersOf[p.key] = holdersOf[p.key] or {}
  holdersOf[p.key][#holdersOf[p.key] + 1] = p.holder
end
for key, holders in pairs(holdersOf) do
  check(key .. " is in HELD_BY with its holder",
    #holders == 1 and HELD_BY[key] == holders[1],
    "held by " .. table.concat(holders, ", ") .. "; HELD_BY says " .. tostring(HELD_BY[key]))
end
-- A list that lets go of both has the holder in front: release() keeps a HELD_BY key while its
-- holder is loaded, and any other key would go before the file that holds it.
local early = {}
for _, list in ipairs(lists) do
  for holderAt, holder in ipairs(list) do
    local text = src[holder:gsub("^rfsuite%.", ""):gsub("%.", "/") .. ".lua"] or ""
    for path in text:gmatch('\nlocal [%w_]+ = requireModule%("([^"]+)"%)') do
      local key = keyOf(path)
      local at = placeOf(list, key)
      if at and at < holderAt then early[#early + 1] = key .. " before " .. holder end
    end
  end
end
check("every list names a holder before the codecs it holds", #early == 0, table.concat(early, "; "))
for key, holder in pairs(HELD_BY) do
  local rel = holder:gsub("^rfsuite%.", ""):gsub("%.", "/") .. ".lua"
  local path = key:gsub("^rfsuite%.", ""):gsub("%.", "/") .. ".lua"
  local text = src[rel] or ""
  local escaped = path:gsub("[%.%-]", "%%%0")
  check("HELD_BY " .. key .. ": " .. holder .. " still requires it at file level",
    text:match('\nlocal [%w_]+ = requireModule%("' .. escaped .. '"%)') ~= nil,
    rel .. " does not require " .. path .. " at file level")
end

-- ---------------------------------------------------------------------------
-- 2. release()
-- ---------------------------------------------------------------------------

print("release()")
local sharedKeys = {}
package.loaded["rfsuite.lib.require_capture"] = {isShared = function(key) return sharedKeys[key] == true end}

package.loaded["rfsuite.lib.test_plain"] = {}
package.loaded["rfsuite.lib.test_shared"] = {}
sharedKeys["rfsuite.lib.test_shared"] = true
local heldKey = "rfsuite.lib.msp_serial_config"
local holderKey = HELD_BY[heldKey]
package.loaded[heldKey] = {}
package.loaded[holderKey] = {}

pageModules.release({"rfsuite.lib.test_plain", "rfsuite.lib.test_shared", heldKey})
check("a plain key is released", package.loaded["rfsuite.lib.test_plain"] == nil)
check("a key lib/require.lua marks shared is kept", package.loaded["rfsuite.lib.test_shared"] ~= nil)
check("a HELD_BY key is kept while its holder is loaded", package.loaded[heldKey] ~= nil)
package.loaded[holderKey] = nil
pageModules.release({heldKey})
check("a HELD_BY key is released once its holder is gone", package.loaded[heldKey] == nil)
-- field_layout is held by esc_forward_vendor (#3006). No release list names it today: tool close releases it
-- from Ethos 26.2.2 on (app/tool.lua). If a page list ever names it, the holder keeps it, as for any key here.
local layoutKey = "rfsuite.app.field_layout"
local layoutHolder = HELD_BY[layoutKey]
package.loaded[layoutKey] = {}
package.loaded[layoutHolder] = {}
pageModules.release({layoutKey})
check("field_layout is kept while esc_forward_vendor holds it", package.loaded[layoutKey] ~= nil)
package.loaded[layoutHolder] = nil
pageModules.release({layoutKey})
check("field_layout is released once esc_forward_vendor is gone", package.loaded[layoutKey] == nil)
pageModules.release(nil)
check("release(nil) does nothing", true)
package.loaded["rfsuite.lib.test_shared"] = nil
package.loaded["rfsuite.lib.require_capture"] = nil

-- ---------------------------------------------------------------------------
-- 3. Leaving a page before its editor opened
-- ---------------------------------------------------------------------------

local function anything()
  return setmetatable({}, {
    __index = function() return function() return anything() end end,
    __call = function() return anything() end,
  })
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then
    local f = io.open(path, "r")
    if f then f:close() else path = SUITE .. "/" .. path end
  end
  if env ~= nil then return realLoadfile(path, mode, env)
  elseif mode ~= nil then return realLoadfile(path, mode)
  else return realLoadfile(path) end
end

local function requireModule(name)
  local key = keyOf(name)
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk = assert(loadfile(name))
  local result = chunk()
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule
package.loaded["rfsuite.app.page_modules"] = pageModules

lcd = anything()
system = anything()
form = anything()

local lastHeader = nil
local function installStubs(pageKeys)
  for _, key in ipairs(pageKeys) do package.loaded[key] = anything() end
  package.loaded["rfsuite.lib.bus"] = anything()
  package.loaded["rfsuite.app.header"] = {build = function(_, opts) lastHeader = opts; return anything() end}
  package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return false end}
  for _, key in ipairs({
    "rfsuite.app.field_layout", "rfsuite.app.page_runtime", "rfsuite.app.tile_grid",
    "rfsuite.app.progress_dialog", "rfsuite.lib.msp_eeprom", "rfsuite.lib.msp_status",
    "rfsuite.lib.build_info", "rfsuite.lib.memstats", "rfsuite.lib.debug_log",
  }) do
    package.loaded[key] = anything()
  end
  package.loaded["rfsuite.app.diagnostics_common"] = nil
  -- The BUS servo page reads its scale fields from the serial config at load: give it the two.
  local servoConfigStub = anything()
  rawset(servoConfigStub, "FIELD_META", {
    rneg = {min = 50, max = 1000, default = 500},
    rpos = {min = 50, max = 1000, default = 500},
  })
  package.loaded["rfsuite.lib.msp_servo_config"] = servoConfigStub
end

local function stillLoaded(keys)
  local names = {}
  for _, key in ipairs(keys) do
    if package.loaded[key] ~= nil then names[#names + 1] = key end
  end
  return names
end

-- Opens a page with stubs for everything else, then leaves it through `leave`.
local function openAndLeave(label, script, keys, leave)
  print(label)
  installStubs(keys)
  lastHeader = nil
  local cleanup = nil
  local page = assert(loadfile(script))()
  local ok, err = pcall(page.open, {
    onBack = function() end,
    setEventHandler = function() end,
    setWakeupHandler = function() end,
    setPaintHandler = function() end,
    setCleanupHandler = function(fn) cleanup = fn end,
  })
  check("the page opens", ok, err)
  check("every page module is loaded before the leave", #stillLoaded(keys) == #keys)
  local how = leave(lastHeader, cleanup)
  check(how .. " releases every module the page file loaded",
    #stillLoaded(keys) == 0,
    "still loaded: " .. table.concat(stillLoaded(keys), ", "))
end

local function viaBack(header)
  if header and header.onBack then header.onBack() end
  return "Back"
end

local function viaCleanup(_, cleanup)
  if cleanup then cleanup() end
  return "the cleanup handler"
end

openAndLeave("servos_bus: Back while the list loads", "app/pages/servos_bus.lua", {
  "rfsuite.lib.msp_servo_center", "rfsuite.lib.msp_servo_config", "rfsuite.lib.msp_servo_override",
  "rfsuite.lib.msp_mixer_config", "rfsuite.lib.override_keeper",
}, viaBack)

openAndLeave("mixer_trims: Back while MIXER_CONFIG loads", "app/pages/mixer_trims.lua", {
  "rfsuite.lib.msp_mixer_config", "rfsuite.lib.msp_mixer_override", "rfsuite.lib.override_keeper",
}, viaBack)

openAndLeave("mixer_trims: tool closed while MIXER_CONFIG loads", "app/pages/mixer_trims.lua", {
  "rfsuite.lib.msp_mixer_config", "rfsuite.lib.msp_mixer_override", "rfsuite.lib.override_keeper",
}, viaCleanup)

openAndLeave("diagnostics_info: Back", "app/pages/diagnostics_info.lua", {
  "rfsuite.lib.bgtask_status",
}, viaBack)

openAndLeave("diagnostics_info: tool closed", "app/pages/diagnostics_info.lua", {
  "rfsuite.lib.bgtask_status",
}, viaCleanup)

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
