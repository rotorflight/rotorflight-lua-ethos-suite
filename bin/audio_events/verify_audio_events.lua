-- Behaviour check for the Settings -> Audio -> Events split (issue #2308) and
-- for the audio events the split's pages switch (#2310, #2311).
--
-- Run it:
--     lua5.4 bin/audio_events/verify_audio_events.lua
--
-- What it drives, and why:
--   * The real app/pages/settings_audio_events_*.lua pages and their shared
--     helper, loaded under an Ethos form stub, opened exactly the way
--     app/menu_container.lua opens them: page.open(opts) with the four
--     set*Handler setters, and the cleanup handler fired the way
--     app/tool.lua:close() fires it.
--   * The real lib/settings_store.lua is read for its DEFAULTS.events key
--     list, so "every event is still configurable" is checked against the
--     store itself rather than against a list this file also wrote.
--
-- Why a harness at all: nothing in the build or the package step can see a
-- page that stopped offering a setting. The failure mode that matters here is
-- quiet -- a key that no page edits any more simply loses its toggle, and the
-- pilot finds out in the air. So the load-bearing check is the coverage one:
-- every key in DEFAULTS.events is edited by exactly one category page.
--
-- Which cases go RED on a bad split:
--   1. a key is edited by no page                     -> case 1
--   2. a key is edited by two pages                   -> case 1
--   3. a page edits a key the store never had          -> case 1
--   4. a page builds another category's fields         -> case 2
--   5. a page's fields do not reach the store on save -> case 4
--   6. a page marks itself dirty / never re-arms Save -> case 4
--   7. a page keeps writing after it was left         -> case 3
--   8. the old monolithic page is still reachable     -> case 5
--   9. a menu entry points at a page that is not there -> case 5
--
-- and on the events those pages switch:
--  10. a link loss while disarmed is announced        -> case 8
--  11. a link coming back is announced without a loss -> case 8
--  12. a link loss while armed is not announced       -> case 8
--
-- A check that cannot fail proves nothing about the behaviour it passes, so
-- two of the load-bearing ones guard their own instruments:
--   * case 1 counts the add* call sites in the page sources and fails if its
--     own scanner did not see every one of them -- a partial read would
--     understate coverage and let a dropped key pass.
--   * case 4 ties each field widget to the key its source line names, by
--     matching the field's label against that line's i18n tag. If the two ever
--     stop lining up, the case fails instead of writing the wrong key and
--     reporting success.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end

local ROOT = scriptDir() .. "/../.."
local SUITE = (ROOT .. "/src/rfsuite"):gsub("\\", "/")

local checks, failures = 0, 0

-- The real print, held before _G.print is replaced below: the suite prints
-- through the same global and a silent stub must not swallow this file's own
-- output.
local out = print

local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    out(string.format("  ok    %s", label))
  else
    failures = failures + 1
    out(string.format("  FAIL  %s", label))
    if detail then out("        " .. tostring(detail)) end
  end
end

local function fileExists(path)
  local f = io.open(path, "rb")
  if not f then return false end
  f:close()
  return true
end

local function readFile(path)
  local f = assert(io.open(path, "rb"))
  local content = f:read("*a")
  f:close()
  -- CRLF to LF. This repository is worked on with core.autocrlf=true and has
  -- no .gitattributes, so the sources on this disk are CRLF -- and the patterns
  -- below anchor on "\n  }," and "\n    key =", which a stray CR would quietly
  -- stop matching. Reading raw would make this file pass or fail with the
  -- checkout settings of whoever ran it.
  return (content:gsub("\r\n", "\n"))
end

local function sortedKeys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

-- ── the categories, and the keys each one edits ─────────────────────────────

-- The category pages, in the order app/tool.lua's settings_audio_events_menu
-- lists them. Kept next to the file names on purpose: case 5 reads the menu back
-- out of tool.lua and compares, so a page added there without a row here is
-- caught there rather than silently untested.
--
-- Nine, not eight: #2880 gives the governor states and the rescue alerts their own pages.
-- Seven, not five: PR #2488 adds four settings.events keys for the FC status
-- callouts and gave them their own expansion panel, so they are a page here too,
-- and issue #2311 adds the telemetry lost/recovered pair as its own Link page.
local CATEGORIES = {
  {key = "voltage",      file = "settings_audio_events_voltage.lua"},
  {key = "esc",          file = "settings_audio_events_esc.lua"},
  {key = "fuel",         file = "settings_audio_events_fuel.lua"},
  {key = "governor",     file = "settings_audio_events_governor.lua"},
  {key = "state",        file = "settings_audio_events_state.lua"},
  {key = "status",       file = "settings_audio_events_status.lua"},
  {key = "link",         file = "settings_audio_events_link.lua"},
  {key = "rescue",       file = "settings_audio_events_rescue.lua"},
  {key = "connect",      file = "settings_audio_events_connect.lua"},
}

-- DEFAULTS.events, read out of the real settings store's source.
--
-- Its `events = {` block is a list of `name = <scalar>,` lines and ends at the
-- first line that is exactly `  },`. Anything else in that table (a nested table,
-- a computed value) would break the reading, so the block has to match before a
-- single key is trusted.
--
-- The raw assignment count is returned next to the key list, and case 1 requires
-- them to be equal. The block carries comment lines (PR #2488 added two), and a
-- scanner that half-read it would report a key count below the real one -- which
-- is precisely the direction that lets a dropped key pass. A duplicate name would
-- move the count the same way, so this catches that too.
local function readDefaultsEventKeys()
  local src = readFile(SUITE .. "/lib/settings_store.lua")
  local block = src:match("events%s*=%s*{(.-)\n  },\n")
  if not block then return nil, "no events block found in lib/settings_store.lua" end
  local keys, seen, raw = {}, {}, 0
  for name in block:gmatch("\n%s+([%a_][%w_]*)%s*=") do
    raw = raw + 1
    if not seen[name] then
      seen[name] = true
      keys[#keys + 1] = name
    end
  end
  table.sort(keys)
  return keys, nil, raw
end

-- The (label, key) pairs one category page declares, in source order, plus the
-- raw source so the caller can count call sites independently.
--
-- Every addBool/addNumber/addChoice call in these pages passes the label first
-- and the settings.events key second, which is what this pattern anchors on.
-- The i18n tag is kept verbatim: it is resolved by a build-time preprocessor
-- (.vscode/scripts/resolve_i18n_tags.py), so the page hands the literal tag
-- string to form.addLine at runtime. That is what lets case 4 line a field up
-- with its source line.
--
-- Only the tagged form is matched, and countAddCallSites() below has to agree
-- with the number of matches -- so a page that ever passes a literal label
-- instead of an i18n tag fails loudly rather than dropping that field out of
-- the coverage count.
local function readPageFields(file)
  local src = readFile(SUITE .. "/app/pages/" .. file)
  local declared = {}
  -- A label is one i18n tag, or several joined by spaces (the [RX] tag before a setting name).
  for label, key in src:gmatch('"(@i18n%b()@[^"]*)"%s*,%s*"([%w_]+)"') do
    declared[#declared + 1] = {label = label, key = key}
  end
  return declared, src
end

local function countAddCallSites(src)
  local n = 0
  for _ in src:gmatch("%f[%a]add[%a]+%s*%(") do n = n + 1 end
  return n
end

-- ── Ethos environment ──────────────────────────────────────────────────────

local SUITE_PREFIX = SUITE .. "/"
package.path = SUITE_PREFIX .. "?.lua;" .. package.path
_G.PREFIX = SUITE_PREFIX

local realLoadfile = loadfile

-- requireModule() calls loadfile() with a path that carries no directory part;
-- on the radio the working directory is src/rfsuite. Same redirect the
-- dialog_lifecycle and tool_ui harnesses use, for the same reason.
_G.loadfile = function(path, ...)
  if type(path) == "string" and path:match("%.lua$") then
    local absolute = path:sub(1, 1) == "/" and path or (SUITE_PREFIX .. path)
    return realLoadfile(absolute, ...)
  end
  return realLoadfile(path, ...)
end

_G.package = package
_G.package.loaded = package.loaded
_G.os = os
_G.math = math
_G.string = string
_G.table = table

_G.print = function() end
_G.lcd = {
  getWindowSize = function() return 480, 320 end,
  getTextSize = function(t) return #t, 12 end,
  drawRectangle = function() end,
  drawText = function() end,
  drawBitmap = function() end,
  setColor = function() end,
  font = function() return 1 end,
  color = function() end,
}
_G.model = { get = function() return 0 end, name = function() return "stub" end }
_G.system = {
  getVersion = function() return { simulation = false, radio = { name = "stub" } } end,
  getMemoryUsage = function() return {} end,
  formatBytes = function(n) return tostring(n) end,
}
_G.radio = { getActiveProfileId = function() return 1 end, getProfileId = function() return 1 end }

_G.TIME_LEFT = 1
_G.TEXT_LEFT = 2
_G.LEFT = 3
_G.CENTERED = 4
_G.RIGHT = 5
_G.TOP_LEFT = 6
_G.FONT_XS = 10
_G.FONT_S = 20
_G.FONT_M = 30
_G.FONT_L = 40
_G.FONT_XL = 50

_G.EVT_CLOSE = 0x01
_G.EVT_KEY = 0x02
_G.EVT_EXIT_BREAK = 0x03
_G.EVT_KEY_DOWN_BREAK = 0x04
_G.KEY_ENTER_LONG = 0x05
_G.KEY_RTN_BREAK = 0x06
_G.KEY_EXIT_BREAK = 0x07
_G.KEY_ENTER_BREAK = 0x08

-- ── Ethos form stub ─────────────────────────────────────────────────────────
--
-- Widget census. This is the instrument the whole "one category at a time" claim
-- rests on: every field handle is recorded in creation order, and form.clear()
-- starts a new page -- so the harness can say how many fields a page built and
-- what each one is, without inferring either from the source.

local fields = {}
local lines = {}
local dialogs = {}
local cleared = 0

local function slotsStub(count)
  local out = {}
  for i = 1, (count or 6) do
    out[i] = {x = (i - 1) * 80, y = 0, w = 80, h = 30}
  end
  return out
end

-- One table, built first and then given its methods, so enable/suffix/decimals
-- can write onto the handle they were handed rather than onto a name that is
-- only bound later.
local function widget(kind, label, get, set)
  local w = {kind = kind, label = label, get = get, set = set, enabled = nil}
  w.focus = function() end
  w.show = function() end
  w.hide = function() end
  w.enable = function(_, on) w.enabled = on end
  w.suffix = function(_, s) w.suffixText = s end
  w.decimals = function(_, d) w.decimalsCount = d end
  return w
end

local function addField(kind, line, get, set, extra)
  local w = widget(kind, line.label, get, set)
  for k, v in pairs(extra or {}) do w[k] = v end
  fields[#fields + 1] = w
  return w
end

-- Each of these mirrors how the pages call them: the label is the first
-- argument to addLine, and a field is handed its line, then nil for the layout.
-- Ethos takes them positionally, so the stubs below do too.
_G.form = {
  addLine = function(label)
    local line = {label = label, index = #lines + 1}
    lines[#lines + 1] = line
    return line
  end,
  clear = function()
    fields = {}
    lines = {}
    cleared = cleared + 1
  end,
  addBooleanField = function(line, _, get, set) return addField("bool", line, get, set) end,
  addNumberField = function(line, _, min, max, get, set)
    return addField("number", line, get, set, {min = min, max = max})
  end,
  addChoiceField = function(line, _, choices, get, set)
    return addField("choice", line, get, set, {choices = choices})
  end,
  addStaticText = function() return widget("text") end,
  addButton = function() return widget("button") end,
  addTextButton = function() return widget("textbutton") end,
  height = function() return 320 end,
  getFieldSlots = function(_, hints) return slotsStub(type(hints) == "table" and #hints or 6) end,
  openDialog = function(args)
    dialogs[#dialogs + 1] = args
    return {close = function() end}
  end,
}

-- ── header stub ─────────────────────────────────────────────────────────────
--
-- app/header.lua's real build() is replaced rather than stubbed field by field:
-- the pages under test only ever use the returned handle, and driving onSave
-- through the recorded opts is what puts a confirmation modal on screen the way
-- the pilot does.

local headerOpts = nil
local headerHandle = nil

local function headerStub()
  return {
    build = function(_, opts)
      headerOpts = opts
      headerHandle = {
        focusMenu = function() end,
        focusSave = function() end,
        focusReload = function() end,
        focusTool = function() end,
        setTitle = function() end,
        setSaveEnabled = function(on) headerHandle.saveEnabled = on end,
        setReloadEnabled = function() end,
      }
      return headerHandle
    end,
  }
end

-- ── settings store stub ─────────────────────────────────────────────────────
--
-- A real deep clone and a real deep compare, because the dirty check these pages
-- rely on is settingsStore.same(settings, original), and a stub that answered
-- "always equal" would make every save case pass without a save ever happening.

local DEFAULT_EVENTS = {}

local function deepCopy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[k] = deepCopy(v) end
  return out
end

local function deepSame(a, b)
  if type(a) ~= type(b) then return false end
  if type(a) ~= "table" then return a == b end
  for k, v in pairs(a) do
    if not deepSame(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

-- A fresh store per page open, so a snapshot left over from a previous page
-- cannot make the next case's dirty check lie.
--
-- loadedSnapshots holds every table load() has handed out. That is the sharp
-- instrument for case 3: a page that keeps its snapshot alive would write into
-- exactly that table, and the settings store would show nothing -- save() takes
-- its own deep copy, so a write into a released table is invisible from out
-- here unless the table itself is held on to.
local saves = 0
local published = {}
local snapshot = {events = {}}
local loadedSnapshots = {}

local function newStore()
  saves = 0
  published = {}
  snapshot = {events = deepCopy(DEFAULT_EVENTS)}
  loadedSnapshots = {}
  dialogs = {}
  headerOpts, headerHandle = nil, nil
end

package.loaded["rfsuite.lib.settings_store"] = {
  load = function()
    local t = deepCopy(snapshot)
    loadedSnapshots[#loadedSnapshots + 1] = t
    return t
  end,
  clone = function(t) return deepCopy(t) end,
  same = deepSame,
  -- The real store returns true when the INI file is written (lib/ini.lua
  -- save_ini_file, through atomicWrite.commit). The pages check that result
  -- since #2500, so the stub must return it too.
  save = function(t)
    saves = saves + 1
    snapshot = deepCopy(t)
    return true
  end,
  -- A page's Save: the table to publish and a copy for its baseline; nil when the write fails.
  commit = function(t)
    saves = saves + 1
    snapshot = deepCopy(t)
    return deepCopy(t), deepCopy(t)
  end,
  temperatureUnit = function(s)
    local general = type(s) == "table" and s.general or nil
    return (general and general.temperature_unit) or 0
  end,
}
package.loaded["rfsuite.lib.bus"] = {
  subscribe = function() return function() end end,
  unsubscribe = function() end,
  publish = function(topic, message)
    if topic == "settings.update" then published[#published + 1] = message end
  end,
}
package.loaded["rfsuite.app.header"] = headerStub()

-- ── helpers ────────────────────────────────────────────────────────────────

-- Builds the opts table app/menu_container.lua hands page.open(): onBack plus
-- the four set*Handler setters.
--
-- The setters stay on `opts` for the whole life of the page and record what
-- they were handed under `opts.installed`, which is how app/tool.lua's own
-- setCleanupHandler behaves (currentCleanupHandler = handler). Writing the
-- handler back over opts.setCleanupHandler -- the shorter shape another harness
-- in this tree uses -- would make a page's own "release the cleanup handler"
-- call re-enter the handler instead of clearing it, and case 3 below would then
-- be testing the stub rather than the page.
local function makeOpts()
  local installed = {}
  local opts = {backs = 0, installed = installed}
  local function setter(name)
    return function(handler) installed[name] = handler end
  end
  opts.setEventHandler = setter("setEventHandler")
  opts.setWakeupHandler = setter("setWakeupHandler")
  opts.setPaintHandler = setter("setPaintHandler")
  opts.setCleanupHandler = setter("setCleanupHandler")
  opts.onBack = function() opts.backs = opts.backs + 1 end
  return opts
end

-- Opens one category page the way menu_container's loadPage() does: re-read the
-- page file, run its module body, call open(opts). The shared helper stays
-- memoized underneath it, exactly as it does on the radio.
--
-- fresh == false keeps the settings store as it stands, which is what lets case
-- 4 re-open a page after a save and read back what was stored.
local function openCategory(category, fresh)
  if fresh ~= false then newStore() end
  local page = dofile(SUITE .. "/app/pages/" .. category.file)
  local opts = makeOpts()
  page.open(opts)
  return opts, fields, headerHandle, headerOpts
end

-- Every key the store holds, with its value, for the "did this reach the store"
-- comparisons.
local function storedEvents()
  return deepCopy(snapshot).events
end

-- ── setup: one key list, shared by every case ───────────────────────────────

local DEFAULT_KEYS, DEFAULT_ERR, DEFAULT_RAW = readDefaultsEventKeys()

out("Settings -> Audio -> Events category pages (issue #2308)")
out("")
if DEFAULT_KEYS then
  for _, k in ipairs(DEFAULT_KEYS) do DEFAULT_EVENTS[k] = 0 end
end

-- Keys the store keeps only so the one-time move into the model file can read them (issue #2880):
-- the BEC and RX alert switches and thresholds, and the ESC temperature warning level, are now set
-- per model in Setup > Power > Alerts. No Audio > Events page may offer them any more.
local LEGACY_KEYS = {bec_voltage = true, becalertvalue = true, rx_voltage = true, rxalertvalue = true,
  escalertvalue = true}
local legacyCount = 0
for _ in pairs(LEGACY_KEYS) do legacyCount = legacyCount + 1 end

-- ── case 1: coverage ───────────────────────────────────────────────────────

out("case 1: every settings.events key is edited by exactly one category page")
do
  check("the store's events block could be read", DEFAULT_KEYS ~= nil, DEFAULT_ERR)

  if DEFAULT_KEYS then
    out("        DEFAULTS.events has " .. #DEFAULT_KEYS .. " keys")
    check("every assignment in the store's events block was read",
      DEFAULT_RAW == #DEFAULT_KEYS,
      DEFAULT_RAW .. " assignments, " .. #DEFAULT_KEYS ..
      " distinct keys -- a half-read block would understate the key count")

    local editedBy = {}
    local scanComplete = true

    for _, category in ipairs(CATEGORIES) do
      local declared, src = readPageFields(category.file)
      local callSites = countAddCallSites(src)
      if #declared ~= callSites then
        scanComplete = false
        out(string.format("        %s: %d add* call sites but %d fields parsed",
          category.file, callSites, #declared))
      end
      for _, d in ipairs(declared) do
        editedBy[d.key] = editedBy[d.key] or {}
        table.insert(editedBy[d.key], category.key)
      end
    end

    check("every add* call site was parsed, so the coverage number is complete",
      scanComplete, "a missed call site would understate coverage and let a dropped key pass")

    local missing, doubled, extra, offeredLegacy = {}, {}, {}, {}
    for _, k in ipairs(DEFAULT_KEYS) do
      local owners = editedBy[k]
      if LEGACY_KEYS[k] then
        if owners and #owners > 0 then offeredLegacy[#offeredLegacy + 1] = k end
      elseif owners == nil or #owners == 0 then
        missing[#missing + 1] = k
      elseif #owners > 1 then
        doubled[#doubled + 1] = k .. " (" .. table.concat(owners, ", ") .. ")"
      end
    end
    for _, k in ipairs(sortedKeys(editedBy)) do
      if DEFAULT_EVENTS[k] == nil then
        extra[#extra + 1] = k .. " (" .. table.concat(editedBy[k], ", ") .. ")"
      end
    end

    check(string.format("no key lost its toggle (%d keys, all covered but %d legacy)", #DEFAULT_KEYS, legacyCount),
      #missing == 0, table.concat(missing, ", "))
    check("the legacy BEC/RX keys are offered on no Audio > Events page", #offeredLegacy == 0,
      table.concat(offeredLegacy, ", "))
    check("no key is offered on two pages", #doubled == 0, table.concat(doubled, ", "))
    check("no page edits a key the store does not have", #extra == 0, table.concat(extra, ", "))
  end
end

-- ── case 2: one category per open ──────────────────────────────────────────

out("")
out("case 2: a page builds only its own fields")
do
  local perPage = {}
  local total = 0
  local widths = {}

  for _, category in ipairs(CATEGORIES) do
    local _, built = openCategory(category)
    local declared = readPageFields(category.file)
    check(string.format("%s: %d fields built, %d fields declared", category.file, #built, #declared),
      #built == #declared,
      "a page building more than it declares is building another category's fields")
    perPage[#perPage + 1] = #built
    widths[#widths + 1] = #built
    total = total + #built
  end

  if DEFAULT_KEYS then
    check(string.format("the category pages together build exactly the store's key count (%d)", total),
      total == #DEFAULT_KEYS - legacyCount, "the split must neither drop a field nor duplicate one")
    local widest = 0
    for _, n in ipairs(widths) do if n > widest then widest = n end end
    check("no single page builds the whole set any more (widest: " .. widest .. ")",
      widest < #DEFAULT_KEYS, "per page: " .. table.concat(widths, ", "))
  end
end

-- ── case 3: dispose drops the snapshot ─────────────────────────────────────

out("")
out("case 3: a page that has been left keeps nothing and writes nothing")
do
  for _, category in ipairs(CATEGORIES) do
    local opts, built = openCategory(category)

    -- The tool is closed while this page is on screen: app/tool.lua:close()
    -- runs the cleanup handler and does not come back.
    local handler = opts.installed.setCleanupHandler
    check(string.format("%s: installed a cleanup handler", category.file), handler ~= nil)
    local ok, err = true, nil
    if handler then ok, err = pcall(handler) end
    check(string.format("%s: cleanup did not raise", category.file), ok, err)
    check(string.format("%s: cleanup released the cleanup handler", category.file),
      opts.installed.setCleanupHandler == nil,
      "the tool would keep calling into a disposed page")

    -- A field callback held past teardown would still be able to reach the
    -- snapshot it closed over. Drive every field after teardown, then look at
    -- the snapshot table itself rather than at the settings store: save() takes
    -- its own deep copy, so a write into a released snapshot is invisible from
    -- the store and only shows here. Comparing tables rather than whether the
    -- callback raised is what makes this a real check -- a setter that silently
    -- returns, or one whose guard was dropped along with its cleanup, is the
    -- failure, and the first does not raise at all.
    local pristine = {}
    for i, snap in ipairs(loadedSnapshots) do pristine[i] = deepCopy(snap) end
    local before = storedEvents()

    local raisedCount = 0
    for _, w in ipairs(built) do
      local probe = (w.kind == "bool") and (not (w.get() == true)) or 6
      if not pcall(w.set, probe) then raisedCount = raisedCount + 1 end
    end
    check(string.format("%s: no field raised after teardown", category.file), raisedCount == 0,
      raisedCount .. " field(s) raised")

    local mutated = {}
    for i, snap in ipairs(loadedSnapshots) do
      if not deepSame(pristine[i], snap) then mutated[#mutated + 1] = "snapshot " .. i end
    end
    check(string.format("%s: no field wrote into a snapshot the page had let go of", category.file),
      #mutated == 0, table.concat(mutated, ", "))
    check(string.format("%s: the settings store is untouched", category.file),
      deepSame(before, storedEvents()))
  end
end

-- ── case 4: the save round trip, field by field ────────────────────────────

out("")
out("case 4: every field a page builds reaches the store on save")
do
  for _, category in ipairs(CATEGORIES) do
    local opts, built, handle, hops = openCategory(category)
    local declared = readPageFields(category.file)

    check(string.format("%s: a freshly opened page is not dirty", category.file),
      handle.saveEnabled == false, "saveEnabled=" .. tostring(handle.saveEnabled))

    -- Tie each widget to the key its source line names. The label is the i18n
    -- tag both sides carry verbatim, so this is an identity check rather than a
    -- position assumption -- and it fails loudly if the two ever stop lining up.
    local aligned = #built == #declared
    for i = 1, math.min(#built, #declared) do
      if built[i].label ~= declared[i].label then
        aligned = false
        out(string.format("        %s: field %d is labelled %s but its source line says %s",
          category.file, i, tostring(built[i].label), tostring(declared[i].label)))
      end
    end
    check(string.format("%s: every field matches the source line that declares it", category.file),
      aligned, string.format("%d built, %d declared", #built, #declared))

    -- Drive each field with a value its own getter would not answer, so a setter
    -- that writes the wrong key cannot pass by coincidence.
    --
    -- The probe for a number field is 6, inside every range these pages declare
    -- -- 5..120 in seconds, 60..300 in degrees, 30..150 in tenths of a volt,
    -- 1..10 in repeats. It is deliberately not the same number as any default,
    -- so a setter that never runs leaves a visible difference.
    local probes = {}
    for i, w in ipairs(built) do
      local probe
      if w.kind == "bool" then
        probe = not (w.get() == true)
      elseif w.kind == "number" then
        probe = 6
      else
        probe = w.choices[#w.choices][2]
      end
      probes[i] = probe
      w.set(probe)
    end

    check(string.format("%s: editing every field arms Save", category.file),
      handle.saveEnabled == true, "saveEnabled=" .. tostring(handle.saveEnabled))

    hops.onSave()
    local modal = dialogs[#dialogs]
    check(string.format("%s: a dirty save asks first", category.file), modal ~= nil,
      "saving straight through would skip the confirmation the pilot relies on")
    if modal then
      modal.buttons[1].action()
      check(string.format("%s: OK wrote the settings store once", category.file), saves == 1,
        "saves=" .. saves)
      check(string.format("%s: settings.update was published once", category.file), #published == 1,
        "published=" .. #published)
      check(string.format("%s: Save is disarmed again after saving", category.file),
        handle.saveEnabled == false, "saveEnabled=" .. tostring(handle.saveEnabled))
    end

    -- What the pilot actually sees: leave, come back, and every field has to
    -- read back what was typed. Read through the page's own getter rather than
    -- against the store, because two of these fields store in different units
    -- than they display (the BEC and RX thresholds are held in volts and shown
    -- in tenths), and a harness that knew the scale would be a second place to
    -- get it wrong. This is also the check a wrong-key setter cannot pass.
    openCategory(category, false)
    local reopened = fields
    local wrong = {}
    for i = 1, math.min(#reopened, #declared) do
      local got = reopened[i].get()
      if got ~= probes[i] then
        wrong[#wrong + 1] = string.format("%s reads %s (typed %s)",
          declared[i].key, tostring(got), tostring(probes[i]))
      end
    end
    check(string.format("%s: all %d fields read back what was typed, after re-opening",
      category.file, #declared), #wrong == 0, table.concat(wrong, ", "))

    -- Going back must leave the tool's event handler behind too.
    hops.onBack()
    check(string.format("%s: going back pops the screen once", category.file), opts.backs == 1,
      "backs=" .. opts.backs)
  end
end

-- ── case 5: the menu reaches every category page ───────────────────────────

out("")
out("case 5: the menu in menu_data.lua reaches exactly these category pages")
do
  local tool = readFile(SUITE .. "/app/menu_data.lua")

  check("the monolithic page is gone from the menu",
    not tool:find('script = "app/pages/settings_audio_events.lua"', 1, true),
    "settings_audio_events.lua as a menu entry would be a second copy of every event")
  check("the monolithic page file is gone from the tree",
    not fileExists(SUITE .. "/app/pages/settings_audio_events.lua"),
    "a stale page file is what the next rename would silently resurrect")
  check("the Events tile is a menu now",
    tool:find('menuId = "settings_audio_events_menu"', 1, true) ~= nil)

  local block = tool:match("settings_audio_events_menu%s*=%s*{(.-)\n  },\n")
  check("settings_audio_events_menu is declared", block ~= nil)
  if block then
    local scripts = {}
    for s in block:gmatch('script = "([^"]+)"') do scripts[#scripts + 1] = s end
    check(string.format("the menu lists %d entries", #CATEGORIES), #scripts == #CATEGORIES,
      "found " .. #scripts .. " script entries")

    local reachable, orphans = {}, {}
    for i, category in ipairs(CATEGORIES) do
      local expected = "app/pages/" .. category.file
      check(category.file .. " is menu slot " .. i, scripts[i] == expected,
        "slot " .. i .. " holds " .. tostring(scripts[i]))
      check(category.file .. " exists", fileExists(SUITE .. "/" .. expected),
        "menu entry " .. expected .. " points at nothing")
      reachable[expected] = true
    end
    for _, category in ipairs(CATEGORIES) do
      local p = "app/pages/" .. category.file
      if not reachable[p] then orphans[#orphans + 1] = category.file end
    end
    check("no category page is orphaned", #orphans == 0, table.concat(orphans, ", "))
  end
end

-- ── case 6: unassigned number fields return scaled defaults ────────────────

out("")
out("case 6: unassigned number fields return within declared bounds")
do
  snapshot = {events = {}}
  for _, category in ipairs(CATEGORIES) do
    local _, built = openCategory(category, false)
    for _, w in ipairs(built) do
      if w.kind == "number" then
        local got = w.get()
        check(string.format("%s: '%s' default is within [%s, %s] (got %s)",
          category.file, tostring(w.label), tostring(w.min), tostring(w.max), tostring(got)),
          got ~= nil and got >= w.min and got <= w.max,
          string.format("got %s outside [%s, %s]", tostring(got), tostring(w.min), tostring(w.max)))
      end
    end
  end
end

do
-- ── case 7: the main-power alert (issue #2310) ─────────────────────────────
--
-- A pack that goes while the FC stays alive on a BEC or a backup battery.
-- Nothing in the build or the package step exercises tasks/audio_events.lua's
-- announceMainPowerLost(), and the failure is quiet: without the pack-seen
-- latch a model whose pack is simply not measured alarms on every flight, and
-- without the BEC guard a pack that goes on the ground does too.
--
-- The real task is loaded here with the bus, settings store, system audio and
-- os.clock stubbed, and driven one wakeup at a time against a controllable
-- clock. The pack the sound resolves from is stated to the task through an
-- io.open shim below: every packaged sound path is "SCRIPTS:/...", which does
-- not exist in a checkout, so a resolver that only plays files it can open
-- would otherwise be untestable here.
--
-- Pinned:
--   * a pack that has read a voltage and then goes, with a BEC still up,
--     fires the alert, speaks the BEC voltage and buzzes;
--   * with none of the loss sounds available, the BEC voltage and the haptic
--     still fire;
--   * a model whose pack is not measured at all stays silent, and so does one
--     with no BEC reading -- the two guards that keep this quiet;
--   * the alert repeats only after the repeat interval;
--   * the pack coming back speaks once, and only after a loss was announced;
--   * main_power_lost = false keeps it silent.
--
-- A check that cannot fail proves nothing, so the last check strips the
-- pack-seen latch from a copy of the task and requires a never-measured pack
-- to fire there. If that check ever stops turning red, the instrument has gone
-- blind.

local AUDIO_PATH = SUITE .. "/tasks/audio_events.lua"
-- io.open is answered for the "SCRIPTS:" paths in `scriptFiles` and left to the
-- real filesystem for everything else (the harness's own readFile() shares it).
-- The globals the rigs replace are put back once the case is done, so nothing
-- that runs after it -- today only the summary -- sees a stub.
local realIoOpen = io.open
local savedSystem = _G.system
local savedOsClock = os.clock
local savedRequire = package.loaded["rfsuite.lib.require"]
local savedUnitVolt = _G.UNIT_VOLT
local scriptFiles = {}
io.open = function(path, mode)
  if type(path) == "string" and path:sub(1, 8) == "SCRIPTS:" then
    if scriptFiles[path] then return {close = function() end} end
    return nil
  end
  return realIoOpen(path, mode)
end

-- The rig behind both event cases: the real tasks/audio_events.lua, driven one
-- wakeup at a time against a controllable clock. `events` is the settings.events
-- table the task reads, and `source` lets a can-fail case load a modified copy.
-- The main power test lives in lib/main_power.lua and the session publishes its result
-- (#2358); the rig loads the same module and derives the flag the way the session does.
local mainPowerLib = assert(loadfile("lib/main_power.lua"))()

local function newTaskRig(events, source, evaluate)
  local handlers = {}
  local played, spoken, haptics = {}, {}, {}

  -- The main-power fallbacks: every shipped pack carries these two, and the
  -- dedicated main-power words ship in none yet, so these are what a pack
  -- resolves to today. A scenario that declares mainpower.wav present overwrites
  -- this to prove the order, and one that wants a silent pack calls noSounds().
  scriptFiles = {
    ["SCRIPTS:/rfsuite/audio/en/default/status/alerts/lowbat.wav"] = true,
    ["SCRIPTS:/rfsuite/audio/en/default/events/alerts/battery.wav"] = true,
  }

  package.loaded["rfsuite.lib.require"] = function(name)
    if name == "lib/bus.lua" then
      return {
        subscribe = function(topic, fn) handlers[topic] = fn end,
        publish = function() end,
      }
    elseif name == "lib/settings_store.lua" then
      return {
        load = function() return {events = events} end,
        audioEvents = function(s) return s.events or {} end,
        audioTimer = function() return {} end,
      }
    elseif name == "lib/main_power.lua" then
      return assert(loadfile("lib/main_power.lua"))()
    elseif name == "lib/engine_type.lua" then
      return {isElectric = function() return true end}
    end
    return loadfile(name)()
  end

  _G.UNIT_VOLT = "V"
  _G.system = {
    playFile = function(path) played[#played + 1] = path end,
    playNumber = function(value, unit, decimals)
      spoken[#spoken + 1] = {value = value, unit = unit, decimals = decimals}
    end,
    playHaptic = function() haptics[#haptics + 1] = true end,
    getAudioVoice = function() return "en/default" end,
  }

  local clock = 0
  _G.os.clock = function() return clock end

  local audio = assert(load(source or readFile(AUDIO_PATH), "@" .. AUDIO_PATH))()

  local rig = {spoken = spoken, haptics = haptics}
  function rig.setClock(t) clock = t end
  -- One latch per connection, as in tasks/session.lua: a link that drops clears it.
  local latch = mainPowerLib.newLatch()
  local evaluateFlag = evaluate or mainPowerLib.evaluate
  function rig.step(snapshot)
    if snapshot.connected ~= true then
      latch.packSeen = false
      snapshot.mainPowerLost = false
    else
      snapshot.mainPowerLost = evaluateFlag(tonumber(snapshot.voltage), tonumber(snapshot.becVoltage), latch)
    end
    handlers["session.update"](snapshot)
    handlers["settings.update"]({events = events})
    audio.wakeup()
  end
  function rig.count(file)
    local n = 0
    for _, path in ipairs(played) do
      if path:find(file, 1, true) then n = n + 1 end
    end
    return n
  end
  function rig.lastPlayed() return played[#played] end
  -- A bus event the task subscribes to, such as tasks/tune_history.lua's "tune_history.saved"
  function rig.publish(topic, payload) handlers[topic](payload) end
  -- For the case where a pack carries none of the loss sounds.
  function rig.noSounds() scriptFiles = {} end
  return rig
end

local function mainPowerChecks()
  -- A pack that has read a voltage, then goes while the BEC stays up. The first
  -- wakeup only initializes the task, so the pack is seen on the second.
  do
    local rig = newTaskRig({main_power_lost = true})
    rig.setClock(0); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0}) -- seed
    rig.setClock(1); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0}) -- pack seen
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})    -- gone
    check("a pack that goes while the BEC stays up fires the main-power alert",
      rig.count("lowbat.wav") == 1, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
    check("the resolved fallback is the pack's own 'battery empty' word",
      (rig.lastPlayed() or ""):find("status/alerts/lowbat.wav", 1, true) ~= nil,
      tostring(rig.lastPlayed()))
    local n = rig.spoken[#rig.spoken]
    check("the alert speaks the BEC voltage (5.0 volts, one decimal)",
      n ~= nil and n.value == 5.0 and n.unit == "V" and n.decimals == 1,
      n and string.format("%s %s %s", n.value, tostring(n.unit), tostring(n.decimals)))
    check("the alert buzzes", #rig.haptics == 1, #rig.haptics .. " haptic(s)")
  end

  -- A pack that carries none of the loss sounds still gets the spoken BEC
  -- voltage and the haptic; only the sound is missing. The voice is the part
  -- that says how long is left, so it must not depend on a file resolving.
  do
    local rig = newTaskRig({main_power_lost = true})
    rig.noSounds()
    rig.setClock(0); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(1); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    check("with no loss sound available, no file is played",
      rig.count(".wav") == 0, rig.count(".wav") .. " file(s) played")
    local n = rig.spoken[#rig.spoken]
    check("with no loss sound available, the BEC voltage is still spoken",
      n ~= nil and n.value == 5.0 and n.decimals == 1,
      n and string.format("value=%s decimals=%s", tostring(n.value), tostring(n.decimals)))
    check("with no loss sound available, the alert still buzzes",
      #rig.haptics == 1, #rig.haptics .. " haptic(s)")
  end

  -- A dedicated mainpower.wav, once a pack carries it, is preferred over the
  -- fallback. Proves the candidate list is ordered rather than decorative.
  do
    local rig = newTaskRig({main_power_lost = true})
    scriptFiles["SCRIPTS:/rfsuite/audio/en/default/status/alerts/mainpower.wav"] = true
    rig.setClock(0); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(1); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    check("a pack that carries mainpower.wav plays it instead of the fallback",
      (rig.lastPlayed() or ""):find("status/alerts/mainpower.wav", 1, true) ~= nil,
      tostring(rig.lastPlayed()))
  end

  -- A model whose pack is never measured: a reading of 0 from the start must
  -- not be read as a pack that has gone, or every such model alarms.
  do
    local rig = newTaskRig({main_power_lost = true})
    rig.setClock(0); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    rig.setClock(1); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    check("a pack that has never read a voltage stays silent",
      rig.count("lowbat.wav") == 0, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
  end

  -- No BEC reading: there is no evidence anything is still powered.
  do
    local rig = newTaskRig({main_power_lost = true})
    rig.setClock(0); rig.step({connected = true, voltage = 22.2})
    rig.setClock(1); rig.step({connected = true, voltage = 22.2})
    rig.setClock(2); rig.step({connected = true, voltage = 0})
    check("a gone pack with no BEC reading stays silent",
      rig.count("lowbat.wav") == 0, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
  end

  -- The repeat interval still governs a pack that stays gone.
  do
    local rig = newTaskRig({main_power_lost = true})
    rig.setClock(0); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(1); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})   -- fire
    rig.setClock(6); rig.step({connected = true, voltage = 0, becVoltage = 5.0})   -- within 10s
    check("a pack that stays gone is not repeated before the interval",
      rig.count("lowbat.wav") == 1, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
    rig.setClock(12); rig.step({connected = true, voltage = 0, becVoltage = 5.0})  -- 10s after
    check("a pack that stays gone repeats after the interval",
      rig.count("lowbat.wav") == 2, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
  end

  -- The pack comes back: one recovery callout, and none if nothing was lost.
  do
    local rig = newTaskRig({main_power_lost = true})
    rig.setClock(0); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(1); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    rig.setClock(3); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0}) -- back
    check("the pack coming back plays one recovery callout",
      rig.count("battery.wav") == 1, "battery.wav played " .. rig.count("battery.wav") .. "x")
    local n = rig.spoken[#rig.spoken]
    check("the recovery speaks the pack total (22.2 volts, one decimal)",
      n ~= nil and n.value == 22.2 and n.unit == "V" and n.decimals == 1,
      n and string.format("%s %s %s", n.value, tostring(n.unit), tostring(n.decimals)))
    rig.setClock(4); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    check("a healthy pack that was never lost speaks no recovery",
      rig.count("battery.wav") == 1, "battery.wav played " .. rig.count("battery.wav") .. "x")
  end

  -- The setting off keeps the whole thing silent.
  do
    local rig = newTaskRig({main_power_lost = false})
    rig.setClock(0); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(1); rig.step({connected = true, voltage = 22.2, becVoltage = 5.0})
    rig.setClock(2); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
    check("main_power_lost = false keeps the alert silent",
      rig.count("lowbat.wav") == 0, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
  end

  -- Can-fail: strip the pack-seen latch from the shared test and require a
  -- never-measured pack to fire. If this stops turning red, the checks above prove
  -- nothing.
  local libSource = readFile(SUITE .. "/lib/main_power.lua")
  local strippedLib = libSource:gsub("if not latch.packSeen then return false, false end", "", 1)
  check("the pack-seen latch could be located in main_power.evaluate()", strippedLib ~= libSource)
  local strippedEvaluate = assert(load(strippedLib, "@main_power_stripped"))().evaluate
  local rig = newTaskRig({main_power_lost = true}, nil, strippedEvaluate)
  rig.setClock(0); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
  rig.setClock(1); rig.step({connected = true, voltage = 0, becVoltage = 5.0})
  check("without the pack-seen latch a never-measured pack fires (this check can go red)",
    rig.count("lowbat.wav") == 1, "lowbat.wav played " .. rig.count("lowbat.wav") .. "x")
end

out("")
out("case 7: the main-power alert")
mainPowerChecks()

-- ── case 8: the flight controller's silence, gated by the armed state (#2311, #2664) ─
--
-- The loss the radio cannot see: the RF link is up and the flight controller has
-- stopped sending. A lost RF link is the radio's own announcement and is not spoken
-- here. session.lua decides the silence (telemetryFcSilent) and publishes each edge;
-- this case feeds those edges in and checks what audio_events.lua says for them.
--
-- The silence itself (the 6 s, the frame stamps, the CRSF-only watch) is checked on
-- the real session in bin/fc_silence.
--
-- Pinned:
--   * a silent flight controller while armed is announced once, with the haptic, and
--     not again while the silence stands;
--   * the silence ending is announced once, and only for a silence that was announced;
--   * a silence while disarmed says nothing: the bench case the issue was filed about;
--   * a link that drops is not announced here, and a link that comes back is not a
--     recovery, because nothing was announced;
--   * a model that answers again after the recovery window gets no recovery;
--   * telemetry_lost = false keeps both halves silent.
--
-- Two checks strip a gate from a copy of the task and require the case to fire there.
-- If they stop turning red, the instrument has gone blind.

local TELEMETRY_LOST_FILE = "SCRIPTS:/rfsuite/audio/en/default/events/alerts/telemetrylost.wav"
local TELEMETRY_OK_FILE = "SCRIPTS:/rfsuite/audio/en/default/events/alerts/telemetryok.wav"

-- The store's real defaults for the repeat and vibrate keys (issue #2312). DEFAULT_EVENTS above
-- only lists the keys (its values are placeholders), so these are written out and checked against
-- the store source by the check below.
local STORE_DEFAULTS = {
  voltage_repeats = 0, voltage_haptic = false,
  rx_voltage_repeats = 0, rx_voltage_haptic = true,
  temp_esc_repeats = 0, temp_esc_haptic = true,
  telemetry_lost_haptic = true,
}

-- The store's defaults under the scenario's own values, as the store fills them on the radio.
local function withStoreDefaults(events)
  local merged = {}
  for key, value in pairs(DEFAULT_EVENTS) do merged[key] = value end
  for key, value in pairs(STORE_DEFAULTS) do merged[key] = value end
  for key, value in pairs(events or {}) do merged[key] = value end
  return merged
end

local function newLinkRig(events, source)
  -- The store fills every key the events do not set from its defaults. A rig gets the same
  -- defaults under the scenario's own values, so a key added with a default (the vibrate
  -- settings of #2312) behaves as it does on the radio.
  local merged = {}
  for key, value in pairs(DEFAULT_EVENTS) do merged[key] = value end
  for key, value in pairs(events or {}) do merged[key] = value end
  local rig = newTaskRig(merged, source)
  -- No pack carries either word yet.
  rig.noSounds()
  return rig
end

-- ---------------------------------------------------------------------------
-- Repeats per episode and the vibrate settings (issue #2312)
-- ---------------------------------------------------------------------------

-- The written-out defaults are the store's, line for line.
do
  local store = readFile(SUITE .. "/lib/settings_store.lua")
  local matches = 0
  for key, value in pairs(STORE_DEFAULTS) do
    local literal = tostring(value)
    if store:find(key .. " = " .. literal .. ",", 1, true) then matches = matches + 1 end
  end
  check("the repeat and vibrate defaults match lib/settings_store.lua",
    matches == 7, "matched " .. matches .. " of 7")
end

local function repeatChecks()
  local LOW = 9.0   -- 3.0 V per cell, under the 3.3 V warning
  local OK = 12.5   -- 4.17 V per cell, above it
  local batteryConfig = {cellCount = 3, vbatWarningCell = 3.3}
  local function at(voltage)
    return {connected = true, voltage = voltage, batteryConfig = batteryConfig}
  end
  -- The first wakeup only initializes the task, so every scenario starts with a healthy pack at
  -- t = 0 and the low readings come after it.
  local function start(rig)
    rig.setClock(0); rig.step(at(OK))
  end

  -- The limit: two announcements per episode, however long the pack stays low.
  do
    local rig = newTaskRig(withStoreDefaults({voltage = true, voltage_hold = 0, voltage_repeat_interval = 5,
      voltage_repeats = 2}))
    start(rig)
    for _, t in ipairs({1, 6, 11, 16}) do rig.setClock(t); rig.step(at(LOW)) end
    check("a limit of two repeats stops the low-voltage alert after two announcements",
      rig.count("lowvoltage.wav") == 2, "lowvoltage.wav played " .. rig.count("lowvoltage.wav") .. "x")
  end

  -- Without a limit (0, the default) the alert repeats as long as the pack stays low.
  do
    local rig = newTaskRig(withStoreDefaults({voltage = true, voltage_hold = 0, voltage_repeat_interval = 5}))
    start(rig)
    for _, t in ipairs({1, 6, 11, 16}) do rig.setClock(t); rig.step(at(LOW)) end
    check("with no limit the alert keeps repeating (as before the setting)",
      rig.count("lowvoltage.wav") == 4, "lowvoltage.wav played " .. rig.count("lowvoltage.wav") .. "x")
  end

  -- A new episode, after the pack has recovered, starts its count again.
  do
    local rig = newTaskRig(withStoreDefaults({voltage = true, voltage_hold = 0, voltage_repeat_interval = 5,
      voltage_repeats = 1}))
    start(rig)
    rig.setClock(1); rig.step(at(LOW))
    rig.setClock(6); rig.step(at(OK))
    rig.setClock(20); rig.step(at(LOW))
    check("a new episode after recovery is announced again, with its own count",
      rig.count("lowvoltage.wav") == 2, "lowvoltage.wav played " .. rig.count("lowvoltage.wav") .. "x")
  end

  -- The voltage alert did not vibrate before: its setting is off by default, and on when set.
  do
    local rig = newTaskRig(withStoreDefaults({voltage = true, voltage_hold = 0}))
    start(rig)
    rig.setClock(1); rig.step(at(LOW))
    check("the voltage alert does not vibrate by default", #rig.haptics == 0, #rig.haptics .. " haptic(s)")
  end
  do
    local rig = newTaskRig(withStoreDefaults({voltage = true, voltage_hold = 0, voltage_haptic = true}))
    start(rig)
    rig.setClock(1); rig.step(at(LOW))
    check("the voltage alert vibrates when its setting is on", #rig.haptics >= 1, #rig.haptics .. " haptic(s)")
  end

  -- ESC temperature (#2880, as EdgeTX): two levels per model. Warning speaks; Critical speaks and
  -- vibrates, and only when its setting is on. Recovering is silent. A level absent from the
  -- snapshot's powerAlerts falls back to 90 and 110 °C.
  local ESC_TEMP_FILE = "SCRIPTS:/rfsuite/audio/en/default/events/alerts/esctemp.wav"
  local function escTemp(rig, t, value, warn, critical)
    rig.setClock(t)
    rig.step({connected = true, tempEsc = value,
      powerAlerts = warn and {escTempWarn = warn, escTempCritical = critical} or nil})
  end
  -- The first connected tick only initializes the task (see wakeup), so each rig takes it at
  -- clock 0 and the scenarios run from clock 1.
  local function escRig(events)
    local rig = newTaskRig(withStoreDefaults(events))
    scriptFiles[ESC_TEMP_FILE] = true
    escTemp(rig, 0, 20)
    return rig
  end
  do
    local rig = escRig({temp_esc = true})
    for t = 1, 9 do escTemp(rig, t, 110) end
    check("ESC temperature vibrates at Critical by default", #rig.haptics >= 1,
      #rig.haptics .. " haptic(s)")
  end
  do
    local rig = escRig({temp_esc = true, temp_esc_haptic = false})
    for t = 1, 9 do escTemp(rig, t, 110) end
    check("ESC temperature stops vibrating at Critical when its setting is off", #rig.haptics == 0,
      #rig.haptics .. " haptic(s)")
  end
  do
    local rig = escRig({temp_esc = true})
    escTemp(rig, 1, 100)
    check("a Warning reading speaks and does not vibrate",
      rig.count("esctemp.wav") == 1 and #rig.haptics == 0,
      rig.count("esctemp.wav") .. " spoken, " .. #rig.haptics .. " haptic(s)")
  end
  do
    local rig = escRig({temp_esc = true, escalertvalue = 60})
    escTemp(rig, 1, 100, 120, 130)
    check("the model's Warning level is used, not the radio's old one", rig.count("esctemp.wav") == 0,
      rig.count("esctemp.wav") .. " spoken")
    local other = escRig({temp_esc = true, escalertvalue = 60})
    escTemp(other, 1, 125, 120, 130)
    check("a reading at the model's Warning level speaks", other.count("esctemp.wav") == 1,
      other.count("esctemp.wav") .. " spoken")
  end
  do
    local rig = escRig({temp_esc = true})
    escTemp(rig, 1, 100)
    escTemp(rig, 21, 50)
    check("recovering from Warning is silent", rig.count("esctemp.wav") == 1,
      rig.count("esctemp.wav") .. " spoken")
  end
  do
    local rig = escRig({temp_esc = true})
    escTemp(rig, 1, 100)
    escTemp(rig, 2, 130)
    check("a rise from Warning to Critical speaks at once and vibrates",
      rig.count("esctemp.wav") == 2 and #rig.haptics == 1,
      rig.count("esctemp.wav") .. " spoken, " .. #rig.haptics .. " haptic(s)")
  end
  do
    local rig = escRig({temp_esc = true})
    escTemp(rig, 1, 95, 100, 90)
    check("a Critical level below Warning is pulled up to it: 95 °C is no alert",
      rig.count("esctemp.wav") == 0 and #rig.haptics == 0,
      rig.count("esctemp.wav") .. " spoken, " .. #rig.haptics .. " haptic(s)")
  end
  -- A link that drops while the ESC is in the Warning band starts the next connection as a new
  -- episode: with temp_esc_repeats = 1 the still-hot ESC is announced again after the reconnect.
  do
    local rig = escRig({temp_esc = true, temp_esc_repeats = 1})
    escTemp(rig, 1, 100)
    rig.setClock(2); rig.step({connected = false})
    escTemp(rig, 3, 100)   -- the first connected tick after the drop only initializes the task
    escTemp(rig, 4, 100)
    check("after a reconnect, a still-hot ESC in the Warning band is announced again",
      rig.count("esctemp.wav") == 2,
      rig.count("esctemp.wav") .. " spoken")
  end
end

local function telemetryLinkChecks()
  -- Armed, and the flight controller goes quiet with the link up. The first wakeup
  -- only initializes the task.
  do
    local rig = newLinkRig({telemetry_lost = true})
    rig.setClock(0); rig.step({connected = true, isArmed = true})                      -- initialize
    rig.setClock(1); rig.step({connected = true, isArmed = true})                      -- armed tick
    rig.setClock(2); rig.step({connected = true, isArmed = true, telemetryFcSilent = true})
    check("a silent flight controller while armed buzzes",
      #rig.haptics == 1, #rig.haptics .. " haptic(s)")
    check("with no telemetrylost.wav in the pack, no file is played",
      rig.count(".wav") == 0, rig.count(".wav") .. " file(s) played")
    rig.setClock(3); rig.step({connected = true, isArmed = true, telemetryFcSilent = true})
    check("a silence that stands is not announced again",
      #rig.haptics == 1, #rig.haptics .. " haptic(s)")
  end

  -- A pack that carries the words plays them: the dedicated file on the way out, and
  -- its pair when the flight controller answers again.
  do
    local rig = newLinkRig({telemetry_lost = true})
    scriptFiles[TELEMETRY_LOST_FILE] = true
    scriptFiles[TELEMETRY_OK_FILE] = true
    rig.setClock(0); rig.step({connected = true, isArmed = true})
    rig.setClock(1); rig.step({connected = true, isArmed = true})
    rig.setClock(2); rig.step({connected = true, isArmed = true, telemetryFcSilent = true})
    check("a pack that carries telemetrylost.wav plays it",
      (rig.lastPlayed() or ""):find("telemetrylost.wav", 1, true) ~= nil,
      tostring(rig.lastPlayed()))
    rig.setClock(3); rig.step({connected = true, isArmed = true})
    check("the flight controller answering again plays telemetryok.wav",
      rig.count("telemetryok.wav") == 1, "telemetryok.wav played " .. rig.count("telemetryok.wav") .. "x")
    check("the recovery buzzes once",
      #rig.haptics == 2, #rig.haptics .. " haptic(s)")
    rig.setClock(4); rig.step({connected = true, isArmed = true})
    check("the recovery is not announced again",
      rig.count("telemetryok.wav") == 1, "telemetryok.wav played " .. rig.count("telemetryok.wav") .. "x")
  end

  -- The link drops while armed: the radio announces that itself. Nothing here, and
  -- the link coming back is no recovery, because nothing was announced.
  do
    local rig = newLinkRig({telemetry_lost = true})
    scriptFiles[TELEMETRY_LOST_FILE] = true
    scriptFiles[TELEMETRY_OK_FILE] = true
    rig.setClock(0); rig.step({connected = true, isArmed = true})
    rig.setClock(1); rig.step({connected = true, isArmed = true})
    rig.setClock(2); rig.step({connected = false})
    check("a link that drops while armed is not announced here",
      #rig.haptics == 0 and rig.count(".wav") == 0,
      #rig.haptics .. " haptic(s), " .. rig.count(".wav") .. " file(s)")
    rig.setClock(3); rig.step({connected = true, isArmed = true})
    check("a link that comes back is not announced as a recovery",
      rig.count("telemetryok.wav") == 0 and #rig.haptics == 0,
      #rig.haptics .. " haptic(s), " .. rig.count(".wav") .. " file(s)")
  end

  -- The bench case from the issue: disarmed, the flight controller goes quiet. Nothing
  -- at all, and no recovery when it answers again.
  do
    local rig = newLinkRig({telemetry_lost = true})
    scriptFiles[TELEMETRY_LOST_FILE] = true
    scriptFiles[TELEMETRY_OK_FILE] = true
    rig.setClock(0); rig.step({connected = true, isArmed = false})
    rig.setClock(1); rig.step({connected = true, isArmed = false})
    rig.setClock(2); rig.step({connected = true, isArmed = false, telemetryFcSilent = true})
    check("a silent flight controller while disarmed is silent",
      #rig.haptics == 0 and rig.count(".wav") == 0,
      #rig.haptics .. " haptic(s), " .. rig.count(".wav") .. " file(s)")
    rig.setClock(3); rig.step({connected = true, isArmed = false})
    check("a model that was never told it went quiet is not told it recovered",
      rig.count("telemetryok.wav") == 0 and #rig.haptics == 0,
      #rig.haptics .. " haptic(s), " .. rig.count(".wav") .. " file(s)")
  end

  -- The window: a flight controller that answers again long after the silence is a
  -- new flight.
  do
    local rig = newLinkRig({telemetry_lost = true})
    scriptFiles[TELEMETRY_LOST_FILE] = true
    scriptFiles[TELEMETRY_OK_FILE] = true
    rig.setClock(0); rig.step({connected = true, isArmed = true})
    rig.setClock(1); rig.step({connected = true, isArmed = true})
    rig.setClock(2); rig.step({connected = true, isArmed = true, telemetryFcSilent = true})
    rig.setClock(200); rig.step({connected = true, isArmed = true})
    check("an answer after the recovery window gets no recovery callout",
      rig.count("telemetryok.wav") == 0, "telemetryok.wav played " .. rig.count("telemetryok.wav") .. "x")
  end

  -- The setting off keeps both halves silent.
  do
    local rig = newLinkRig({telemetry_lost = false})
    rig.setClock(0); rig.step({connected = true, isArmed = true})
    rig.setClock(1); rig.step({connected = true, isArmed = true})
    rig.setClock(2); rig.step({connected = true, isArmed = true, telemetryFcSilent = true})
    check("telemetry_lost = false keeps the silence silent",
      #rig.haptics == 0, #rig.haptics .. " haptic(s)")
    rig.setClock(3); rig.step({connected = true, isArmed = true})
    check("telemetry_lost = false keeps the recovery silent",
      #rig.haptics == 0, #rig.haptics .. " haptic(s)")
  end

  -- Can-fail: strip the armed gate and require a disarmed silence to fire. If this
  -- stops turning red, the checks above prove nothing.
  local source = readFile(AUDIO_PATH)
  local stripped = source:gsub("if lastSeenArmed ~= true then return end", "", 1)
  check("the armed gate could be located in announceTelemetryLost()", stripped ~= source)
  local rig = newTaskRig(withStoreDefaults({telemetry_lost = true}), stripped)
  rig.setClock(0); rig.step({connected = true, isArmed = false})
  rig.setClock(1); rig.step({connected = true, isArmed = false})
  rig.setClock(2); rig.step({connected = true, isArmed = false, telemetryFcSilent = true})
  check("without the armed gate a disarmed silence fires (this check can go red)",
    #rig.haptics == 1, #rig.haptics .. " haptic(s)")
end

out("")
out("case 8: the telemetry link, gated by the armed state")
telemetryLinkChecks()
repeatChecks()

-- ---------------------------------------------------------------------------
-- "Tune data saved" after tasks/tune_history.lua writes a flight
-- ---------------------------------------------------------------------------

local TUNE_SAVED_FILE = "SCRIPTS:/rfsuite/audio/en/default/events/alerts/tunesaved.wav"

local function tuneSavedChecks()
  local function newRig(events, source)
    local rig = newTaskRig(withStoreDefaults(events), source)
    scriptFiles[TUNE_SAVED_FILE] = true
    return rig
  end

  -- The store's default: on
  do
    local savedStore = package.loaded["rfsuite.lib.settings_store"]
    package.loaded["rfsuite.lib.settings_store"] = nil
    local store = assert(loadfile("lib/settings_store.lua"))()
    package.loaded["rfsuite.lib.settings_store"] = savedStore
    check("tune_saved is on by default", store.audioEvents({events = {}}).tune_saved == true)
    check("tune_saved = false is kept", store.audioEvents({events = {tune_saved = false}}).tune_saved == false)
  end

  -- Saved while connected: spoken once on the next wakeup, never again
  do
    local rig = newRig({tune_saved = true})
    rig.setClock(0); rig.step({connected = true, isArmed = false})
    rig.publish("tune_history.saved", "mcu1")
    rig.setClock(1); rig.step({connected = true, isArmed = false})
    check("a saved flight says tunesaved.wav", rig.count("tunesaved.wav") == 1,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
    rig.setClock(5); rig.step({connected = true, isArmed = false})
    check("it is said once per save", rig.count("tunesaved.wav") == 1,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
    rig.publish("tune_history.saved", "mcu1")
    rig.setClock(9); rig.step({connected = true, isArmed = false})
    check("the next save is said again", rig.count("tunesaved.wav") == 2,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
  end

  -- Setting off: nothing, and nothing left over when it is turned back on
  do
    local events = withStoreDefaults({tune_saved = false})
    local rig = newTaskRig(events)
    scriptFiles[TUNE_SAVED_FILE] = true
    rig.setClock(0); rig.step({connected = true})
    rig.publish("tune_history.saved", "mcu1")
    rig.setClock(1); rig.step({connected = true})
    check("with the setting off a save says nothing", rig.count("tunesaved.wav") == 0,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
    events.tune_saved = true
    rig.setClock(2); rig.step({connected = true})
    check("a save made while it was off is not said later", rig.count("tunesaved.wav") == 0,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
  end

  -- Waits for the disarm callout to finish, then speaks
  do
    local rig = newRig({tune_saved = true, armflags = true})
    rig.setClock(0); rig.step({connected = true, isArmed = true})
    rig.setClock(1); rig.step({connected = true, isArmed = false})  -- "disarmed"
    rig.publish("tune_history.saved", "mcu1")
    rig.setClock(1.1); rig.step({connected = true, isArmed = false})
    check("it does not talk over the disarm callout", rig.count("tunesaved.wav") == 0,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
    rig.setClock(2); rig.step({connected = true, isArmed = false})
    check("it is said once the disarm callout is over", rig.count("tunesaved.wav") == 1,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
  end

  -- The link goes while the disarm callout still plays. A disconnect resets the
  -- speaking gate, but the callout queued before it is still playing: the save,
  -- told before or after the disconnect, waits for it all the same.
  for _, savedAfter in ipairs({false, true}) do
    local when = savedAfter and "saved after the disconnect" or "saved before the disconnect"
    local rig = newRig({tune_saved = true, armflags = true})
    rig.setClock(0); rig.step({connected = true, isArmed = true})
    rig.setClock(1); rig.step({connected = true, isArmed = false})  -- "disarmed", 0.45 s
    if not savedAfter then rig.publish("tune_history.saved", "mcu1") end
    rig.setClock(1.1); rig.step({connected = false})                 -- the gate is reset here
    if savedAfter then rig.publish("tune_history.saved", "mcu1") end
    rig.setClock(1.2); rig.step({connected = false})
    check(when .. ": it still waits for the disarm callout", rig.count("tunesaved.wav") == 0,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
    rig.setClock(1.5); rig.step({connected = false})
    check(when .. ": it is said once that is over", rig.count("tunesaved.wav") == 1,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
  end

  -- The pack unplugged right after the save: still said with the link down
  do
    local rig = newRig({tune_saved = true})
    rig.setClock(0); rig.step({connected = true})
    rig.publish("tune_history.saved", "mcu1")
    rig.setClock(1); rig.step({connected = false})
    check("a save is said even when the link has just gone", rig.count("tunesaved.wav") == 1,
      "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
  end

  -- Can-fail: without the setting test, the setting off still speaks
  do
    local source = readFile(AUDIO_PATH)
    local stripped = source:gsub("if not events%.tune_saved then", "if false then", 1)
    check("the setting test could be located in announceTuneSaved()", stripped ~= source)
    local rig = newTaskRig(withStoreDefaults({tune_saved = false}), stripped)
    scriptFiles[TUNE_SAVED_FILE] = true
    rig.setClock(0); rig.step({connected = true})
    rig.publish("tune_history.saved", "mcu1")
    rig.setClock(1); rig.step({connected = true})
    check("without the setting test a save is said with it off (this check can go red)",
      rig.count("tunesaved.wav") == 1, "tunesaved.wav played " .. rig.count("tunesaved.wav") .. "x")
  end
end

out("")
out("case 9: \"Tune data saved\" after a flight is written")
tuneSavedChecks()

-- On Connect (#2880) runs inside the same scope as the other rig cases, so it sees
-- newTaskRig and the file stubs. It runs before the globals are restored below.
-- ── On Connect: pack check, battery profile, SmartFuel start (#2880) ───────────

local PACK_FULL_FILE = "SCRIPTS:/rfsuite/audio/en/default/status/alerts/notfull.wav"

-- A connected snapshot with a 6S pack at 22.2 V and a full cell voltage of 4.10 V. A field given
-- as false is left out of the snapshot, as a flight controller that has not answered leaves it.
local function connectSnap(over)
  local snap = {connected = true, voltage = 22.2, batteryConfig = {cellCount = 6, vbatFullCell = 4.10}}
  for key, value in pairs(over or {}) do
    if value == false then snap[key] = nil else snap[key] = value end
  end
  return snap
end

local function connectRig(events)
  -- Every switch these checks rely on is given explicitly, so the store's defaults are not needed.
  local rig = newTaskRig(events)
  scriptFiles[PACK_FULL_FILE] = true
  return rig
end

local function spokenWith(rig, value)
  local n = 0
  for _, s in ipairs(rig.spoken) do
    if s.value == value then n = n + 1 end
  end
  return n
end

local function onConnectChecks()
  -- Pack Not Full: judged once per connection, after the connect has finished
  do
    local rig = connectRig({pack_not_full = true, pack_not_full_margin = 0, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap())
    rig.setClock(1); rig.step(connectSnap())
    rig.setClock(2); rig.step(connectSnap())
    rig.setClock(20); rig.step(connectSnap())
    check("a pack below full is announced once on connect", rig.count("notfull.wav") == 1,
      rig.count("notfull.wav") .. " announcements")
    local last = rig.spoken[#rig.spoken]
    check("and its voltage follows, 22.2 volts to one decimal",
      last ~= nil and last.value == 22.2 and last.decimals == 1, last and tostring(last.value) or "nothing")
  end
  do
    local rig = connectRig({pack_not_full = true, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({voltage = 25.2}))
    rig.setClock(1); rig.step(connectSnap({voltage = 25.2}))
    check("a pack at full (4.20 V per cell) stays silent", rig.count("notfull.wav") == 0,
      rig.count("notfull.wav") .. " announcements")
  end
  do
    -- 24.3 V is 4.05 V per cell: below full at no margin, within a 100 mV margin.
    local rig = connectRig({pack_not_full = true, pack_not_full_margin = 0, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({voltage = 24.3}))
    rig.setClock(1); rig.step(connectSnap({voltage = 24.3}))
    check("the margin at 0 mV counts 4.05 V per cell as not full", rig.count("notfull.wav") == 1,
      rig.count("notfull.wav") .. " announcements")
    local margin = connectRig({pack_not_full = true, pack_not_full_margin = 100, smartfuel = false, battery_profile = false})
    margin.setClock(0); margin.step(connectSnap({voltage = 24.3}))
    margin.setClock(1); margin.step(connectSnap({voltage = 24.3}))
    check("a 100 mV margin counts the same pack as full", margin.count("notfull.wav") == 0,
      margin.count("notfull.wav") .. " announcements")
  end
  do
    local rig = connectRig({pack_not_full = false, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap())
    rig.setClock(1); rig.step(connectSnap())
    check("with the check off, a pack below full stays silent", rig.count("notfull.wav") == 0,
      rig.count("notfull.wav") .. " announcements")
  end
  do
    -- No battery configuration yet: no verdict, then one as soon as it arrives.
    local rig = connectRig({pack_not_full = true, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({batteryConfig = false}))
    rig.setClock(1); rig.step(connectSnap({batteryConfig = false}))
    check("no verdict before the battery configuration arrives", rig.count("notfull.wav") == 0,
      rig.count("notfull.wav") .. " announcements")
    rig.setClock(2); rig.step(connectSnap())
    check("the verdict comes once it has", rig.count("notfull.wav") == 1, rig.count("notfull.wav") .. " announcements")
  end
  do
    -- Auto-detect (cell count 0): the count comes from telemetry, and with none there is no verdict.
    local rig = connectRig({pack_not_full = true, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({batteryConfig = {cellCount = 0, vbatFullCell = 4.10}, telemetryCellCount = 6}))
    rig.setClock(1); rig.step(connectSnap({batteryConfig = {cellCount = 0, vbatFullCell = 4.10}, telemetryCellCount = 6}))
    check("auto-detect takes the cell count from telemetry", rig.count("notfull.wav") == 1,
      rig.count("notfull.wav") .. " announcements")
    local none = connectRig({pack_not_full = true, smartfuel = false, battery_profile = false})
    none.setClock(0); none.step(connectSnap({batteryConfig = {cellCount = 0, vbatFullCell = 4.10}, telemetryCellCount = false}))
    none.setClock(1); none.step(connectSnap({batteryConfig = {cellCount = 0, vbatFullCell = 4.10}, telemetryCellCount = false}))
    check("auto-detect with no telemetry count gives no verdict", none.count("notfull.wav") == 0,
      none.count("notfull.wav") .. " announcements")
  end
  do
    -- A reconnect judges again: the verdict of the last connection does not carry over.
    local rig = connectRig({pack_not_full = true, smartfuel = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap())
    rig.setClock(1); rig.step(connectSnap())
    rig.setClock(2); rig.step({connected = false})
    rig.setClock(3); rig.step(connectSnap({voltage = 25.2}))
    rig.setClock(4); rig.step(connectSnap({voltage = 25.2}))
    check("after a reconnect at full, nothing more is said", rig.count("notfull.wav") == 1,
      rig.count("notfull.wav") .. " announcements")
    rig.setClock(5); rig.step({connected = false})
    rig.setClock(6); rig.step(connectSnap())
    rig.setClock(7); rig.step(connectSnap())
    check("the next connection, not full, is judged and announced again", rig.count("notfull.wav") == 2,
      rig.count("notfull.wav") .. " announcements")
  end

  -- Battery capacity on connect: the connected pack's profile once, then changes only
  do
    local profiles = {[0] = 2200, [1] = 4000}
    local rig = connectRig({battery_profile = true, pack_not_full = false, smartfuel = false, initial_fuel = false})
    rig.setClock(0); rig.step(connectSnap({batteryProfile = 0, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    rig.setClock(1); rig.step(connectSnap({batteryProfile = 0, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    rig.setClock(2); rig.step(connectSnap({batteryProfile = 0, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    check("the pack's capacity is announced once on connect", rig.count("battery.wav") == 1 and spokenWith(rig, 2200) == 1,
      rig.count("battery.wav") .. " battery, " .. spokenWith(rig, 2200) .. " capacity")
    -- The connect announcement speaks until about 4.1 s (2.1 s of speech from clock 2), so the
    -- change is stepped at 5 s, after the window. A change inside it is held, not dropped.
    rig.setClock(5); rig.step(connectSnap({batteryProfile = 1, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    check("a change of pack is still announced", rig.count("battery.wav") == 2 and spokenWith(rig, 4000) == 1,
      rig.count("battery.wav") .. " battery")
    rig.setClock(6); rig.step({connected = false})
    rig.setClock(8); rig.step(connectSnap({batteryProfile = 1, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    rig.setClock(9); rig.step(connectSnap({batteryProfile = 1, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    check("the next connection announces its pack again", rig.count("battery.wav") == 3,
      rig.count("battery.wav") .. " battery")
  end
  do
    local rig = connectRig({battery_profile = false, pack_not_full = false, smartfuel = false, initial_fuel = false})
    local profiles = {[0] = 2200}
    rig.setClock(0); rig.step(connectSnap({batteryProfile = 0, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    rig.setClock(1); rig.step(connectSnap({batteryProfile = 0, batteryConfig = {cellCount = 6, vbatFullCell = 4.10, profiles = profiles}}))
    check("with the switch off the capacity is not announced on connect", rig.count("battery.wav") == 0,
      rig.count("battery.wav") .. " battery")
  end

  -- SmartFuel once after connecting: the first reading above zero, or after the wait
  do
    local rig = connectRig({initial_fuel = true, smartfuel = false, pack_not_full = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({fuelPercent = 0}))
    rig.setClock(1); rig.step(connectSnap({fuelPercent = 0}))
    rig.setClock(2); rig.step(connectSnap({fuelPercent = 72}))
    rig.setClock(3); rig.step(connectSnap({fuelPercent = 60}))
    check("the SmartFuel level is spoken once, on the first reading above zero",
      spokenWith(rig, 72) == 1 and spokenWith(rig, 60) == 0, spokenWith(rig, 72) .. " at 72, " .. spokenWith(rig, 60) .. " at 60")
  end
  do
    local rig = connectRig({initial_fuel = true, smartfuel = false, pack_not_full = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({fuelPercent = 0}))
    for t = 1, 12 do rig.setClock(t); rig.step(connectSnap({fuelPercent = 0})) end
    check("with no reading above zero, the level is spoken once the wait is over", spokenWith(rig, 0) == 1,
      spokenWith(rig, 0) .. " spoken")
  end
  do
    local rig = connectRig({initial_fuel = false, smartfuel = false, pack_not_full = false, battery_profile = false})
    rig.setClock(0); rig.step(connectSnap({fuelPercent = 72}))
    rig.setClock(1); rig.step(connectSnap({fuelPercent = 72}))
    check("with the SmartFuel start off, nothing is spoken", spokenWith(rig, 72) == 0, spokenWith(rig, 72) .. " spoken")
  end
end

onConnectChecks()

-- Put the globals the rigs replaced back, so nothing after this case -- the
-- summary today, anything added later -- runs against a stub.
io.open = realIoOpen
_G.system = savedSystem
os.clock = savedOsClock
package.loaded["rfsuite.lib.require"] = savedRequire
_G.UNIT_VOLT = savedUnitVolt

end

do
local savedSystem, savedOsClock = _G.system, os.clock
local savedRequire = package.loaded["rfsuite.lib.require"]
local savedUnitVolt = _G.UNIT_VOLT
-- ── case 8: the low-voltage hold filter and spoken callout (issue #2309) ────
--
-- This behaviour lives in tasks/audio_events.lua's announceVoltage(), which
-- neither the build nor the package step exercises. The failure is quiet and
-- the pilot finds out in the air: either the alarm sounds on a momentary 3D
-- voltage sag, or it stops speaking the reading it used to. So the real task
-- is loaded here with the bus, settings store, system audio and os.clock
-- stubbed, and driven one wakeup at a time against a controllable clock.
--
-- Pinned:
--   * a reading below the threshold that has not held for events.voltage_hold
--     seconds stays silent, and a recovery restarts the hold;
--   * once it has held, the alarm fires, and repeats only after the repeat
--     interval;
--   * voltage_callout speaks the pack total (one decimal), the average cell
--     (two decimals) or nothing, per its value.
--
-- A check that cannot fail proves nothing, so the last check loads a copy of
-- the task with the hold guard stripped and requires the sag to fire there.
-- If that check ever stops turning red, the instrument has gone blind.

local AUDIO_PATH = SUITE .. "/tasks/audio_events.lua"

-- A fresh rig per scenario: the task's own upvalues (the hold start and the
-- last-alert clock) must not carry between them. `source` overrides the file
-- the module is loaded from, which is what the can-fail check uses.
local function newVoltageRig(events, source)
  local handlers = {}
  local played, spoken = {}, {}

  package.loaded["rfsuite.lib.require"] = function(name)
    if name == "lib/bus.lua" then
      return {
        subscribe = function(topic, fn) handlers[topic] = fn end,
        publish = function() end,
      }
    elseif name == "lib/settings_store.lua" then
      return {
        load = function() return {events = events} end,
        audioEvents = function(s) return s.events or {} end,
        audioTimer = function() return {} end,
      }
    elseif name == "lib/main_power.lua" then
      return assert(loadfile("lib/main_power.lua"))()
    elseif name == "lib/engine_type.lua" then
      return {isElectric = function() return true end}
    end
    return loadfile(name)()
  end

  _G.UNIT_VOLT = "V"
  _G.system = {
    playFile = function(path) played[#played + 1] = path end,
    playNumber = function(value, unit, decimals)
      spoken[#spoken + 1] = {value = value, unit = unit, decimals = decimals}
    end,
    playHaptic = function() end,
    getAudioVoice = function() return "en/default" end,
  }

  local clock = 0
  _G.os.clock = function() return clock end

  local audio = assert(load(source or readFile(AUDIO_PATH), "@" .. AUDIO_PATH))()

  local rig = {spoken = spoken, played = played}
  function rig.setClock(t) clock = t end
  -- Publishes a session snapshot as it is, without the step's defaults, and runs one wakeup.
  function rig.publish(snapshot)
    handlers["session.update"](snapshot)
    handlers["settings.update"]({events = events})
    audio.wakeup()
  end
  -- 20.4 V over 6 cells is 3.40 V/cell, below the 3.50 V warning threshold;
  -- 22.2 V is 3.70, above it. The first step after connecting only seeds the
  -- module's state, so each scenario steps once at clock 0 before measuring.
  function rig.step(voltage, config, newEvents)
    if newEvents ~= nil then events = newEvents end
    local batt = {cellCount = 6, vbatWarningCell = 3.5}
    if config == false then
      batt = nil
    elseif type(config) == "table" then
      batt = config
    end
    handlers["session.update"]({
      connected = true,
      voltage = voltage,
      batteryConfig = batt,
    })
    handlers["settings.update"]({events = events})
    audio.wakeup()
  end
  function rig.countLow()
    local n = 0
    for _, path in ipairs(played) do
      if path:find("lowvoltage.wav", 1, true) then n = n + 1 end
    end
    return n
  end
  return rig
end

-- The reset margin (#2880, voltage_reset, as the EdgeTX suite). A sounding low-voltage alert clears
-- only once the cell is voltage_reset millivolts above the warning line. The rig's warning cell is
-- 3.50 V: 21.3 V over 6 cells is 3.55 V (inside a 100 mV margin, so the alert holds), 21.7 V is
-- 3.617 V (past it, so the alert clears).
local function voltageResetChecks()
  local rig = newVoltageRig({voltage = true, voltage_hold = 2.0, voltage_callout = 0,
    voltage_repeat_interval = 10, voltage_reset = 100})
  rig.setClock(0); rig.step(20.4)   -- seed
  rig.setClock(1); rig.step(20.4)   -- hold starts
  rig.setClock(3); rig.step(20.4)   -- held 2 s -> fires
  check("the low voltage alert fires before the reset check", rig.countLow() == 1,
    "lowvoltage.wav played " .. rig.countLow() .. "x")

  rig.setClock(4); rig.step(21.3)   -- 3.55 V/cell: back over the line, inside the margin
  rig.setClock(14); rig.step(21.3)  -- still inside the margin, repeat interval long past
  -- A cleared alert would fire again at once after the hold. A sounding one waits for its repeat
  -- interval (10 s after the first call-out at 3 s), so the dip at 5 s stays silent at 7.5 s.
  rig.setClock(5); rig.step(20.4)   -- dips again, hold starts
  rig.setClock(7.5); rig.step(20.4) -- held 2.5 s, but only 4.5 s since the call-out
  check("inside the reset margin the alert has not cleared, so a new dip waits for the repeat interval",
    rig.countLow() == 1, "lowvoltage.wav played " .. rig.countLow() .. "x")
  rig.setClock(14); rig.step(20.4)  -- 11 s since the call-out: the repeat is due
  check("the repeat fires once the repeat interval has passed", rig.countLow() == 2,
    "lowvoltage.wav played " .. rig.countLow() .. "x")

  rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 0,
    voltage_repeat_interval = 10, voltage_reset = 100})
  rig.setClock(0); rig.step(20.4)   -- seed
  rig.setClock(1); rig.step(20.4)   -- fires (no hold)
  rig.setClock(2); rig.step(21.7)   -- 3.617 V/cell: past the margin -> clears
  rig.setClock(3); rig.step(20.4)   -- a dip straight after: a new episode, fires at once
  check("past the reset margin the alert clears and a new dip fires at once",
    rig.countLow() == 2, "lowvoltage.wav played " .. rig.countLow() .. "x")
end

-- A link that drops while a repeat-limited low-voltage alert is sounding starts the next
-- connection as a new episode: voltage_repeats = 1 allows one call-out per episode, so the
-- still-low pack is called out again after the reconnect.
local function reconnectEpisodeChecks()
  local rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 0,
    voltage_repeat_interval = 10, voltage_repeats = 1})
  rig.setClock(0); rig.step(20.4)   -- seed
  rig.setClock(1); rig.step(20.4)   -- fires (no hold)
  check("the low voltage alert fires once before the link drops", rig.countLow() == 1,
    "lowvoltage.wav played " .. rig.countLow() .. "x")
  rig.setClock(2); rig.publish({connected = false})
  rig.setClock(3); rig.step(20.4)   -- the first connected tick after the drop only initializes
  rig.setClock(4); rig.step(20.4)   -- still low: a new episode, called out again
  check("after a reconnect, a still-low pack is called out again", rig.countLow() == 2,
    "lowvoltage.wav played " .. rig.countLow() .. "x")
end

-- Rescue (#2880): spoken on the two edges only, and only under the switch of that edge.
local function rescueChecks()
  local function playedWith(rig, name)
    local n = 0
    for _, path in ipairs(rig.played) do
      if path:find(name, 1, true) then n = n + 1 end
    end
    return n
  end

  do
    local rig = newVoltageRig({voltage = true, rescue_active = true, rescue_off = true})
    rig.setClock(0); rig.publish({connected = true, systemStatus = {rescueState = 0}})  -- seeds the task after connect
    rig.setClock(1); rig.publish({connected = true, systemStatus = {rescueState = 0}})  -- first reading: recorded
    check("the first reading after a connect is not announced", playedWith(rig, "rescue_") == 0)
    rig.setClock(2); rig.publish({connected = true, systemStatus = {rescueState = 3}})  -- rescue starts
    check("a rescue starting is announced once", playedWith(rig, "rescue_on.wav") == 1,
      "rescue_on.wav played " .. playedWith(rig, "rescue_on.wav") .. "x")
    rig.setClock(4); rig.publish({connected = true, systemStatus = {rescueState = 4}})  -- phase change
    rig.setClock(6); rig.publish({connected = true, systemStatus = {rescueState = 5}})  -- exit phase
    check("the phases in between are not announced",
      playedWith(rig, "rescue_on.wav") == 1 and playedWith(rig, "rescue_off.wav") == 0)
    rig.setClock(8); rig.publish({connected = true, systemStatus = {rescueState = 0}})  -- rescue ends
    check("a rescue ending is announced once", playedWith(rig, "rescue_off.wav") == 1,
      "rescue_off.wav played " .. playedWith(rig, "rescue_off.wav") .. "x")
    rig.setClock(20); rig.publish({connected = true, systemStatus = {rescueState = 0}})
    check("a standing state is not repeated", playedWith(rig, "rescue_") == 2)
  end

  do
    local rig = newVoltageRig({voltage = true, rescue_active = false, rescue_off = true})
    rig.setClock(0); rig.publish({connected = true, systemStatus = {rescueState = 0}})
    rig.setClock(1); rig.publish({connected = true, systemStatus = {rescueState = 0}})
    rig.setClock(2); rig.publish({connected = true, systemStatus = {rescueState = 3}})
    rig.setClock(4); rig.publish({connected = true, systemStatus = {rescueState = 0}})
    check("with the start switch off, only the end is announced",
      playedWith(rig, "rescue_on.wav") == 0 and playedWith(rig, "rescue_off.wav") == 1)
  end

  do
    local rig = newVoltageRig({voltage = true, rescue_active = true, rescue_off = true})
    rig.setClock(0); rig.publish({connected = true, rescueSensor = 0})  -- seeds the task after connect
    rig.setClock(1); rig.publish({connected = true, rescueSensor = 0})  -- no System Status: the sensor
    rig.setClock(2); rig.publish({connected = true, rescueSensor = 2})
    check("without System Status the rescue sensor is read", playedWith(rig, "rescue_on.wav") == 1)
  end
end

local function voltageChecks()
  -- The sag: below the threshold but not yet held -> silent; then a reading
  -- that holds -> fires.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)   -- hold starts, 0 < 2
    rig.setClock(2.9); rig.step(20.6) -- 1.9 < 2
    check("a low reading held for less than the hold time stays silent",
      rig.countLow() == 0, "lowvoltage.wav played " .. rig.countLow() .. "x")
    rig.setClock(3.0); rig.step(20.4) -- 2.0 >= 2 -> fire
    check("a low reading held for the hold time fires", rig.countLow() == 1,
      "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  -- A recovery between two dips restarts the hold.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)   -- hold starts
    rig.setClock(1.5); rig.step(22.2) -- recovered -> hold cleared
    check("a recovery between two dips does not fire", rig.countLow() == 0)
    rig.setClock(3); rig.step(20.4)   -- hold restarts at 3, 0 < 2
    rig.setClock(4); rig.step(20.4)   -- 1 < 2
    check("a fresh dip after a recovery still waits out the hold",
      rig.countLow() == 0, "lowvoltage.wav played " .. rig.countLow() .. "x")
    rig.setClock(5); rig.step(20.4)   -- 2 >= 2 -> fire
    check("the fresh dip fires once it has held", rig.countLow() == 1,
      "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  -- A missing voltage reading or missing battery configuration during a dip clears the hold.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)   -- hold starts
    rig.setClock(1.5); rig.step(nil)  -- telemetry dropout (voltage = nil) -> hold cleared
    check("telemetry dropout during dip does not fire", rig.countLow() == 0)
    rig.setClock(3.0); rig.step(20.4) -- dip resumes; hold restarts at 3.0 (0 < 2)
    rig.setClock(4.0); rig.step(20.4) -- 1.0 < 2
    check("dip after telemetry dropout still waits out the full hold",
      rig.countLow() == 0, "lowvoltage.wav played " .. rig.countLow() .. "x")
    rig.setClock(5.0); rig.step(20.4) -- 2.0 >= 2 -> fires
    check("dip after telemetry dropout fires once hold elapsed",
      rig.countLow() == 1, "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)   -- hold starts
    rig.setClock(1.5); rig.step(20.4, false) -- missing batteryConfig -> hold cleared
    check("missing batteryConfig during dip does not fire", rig.countLow() == 0)
    rig.setClock(3.0); rig.step(20.4) -- dip resumes; hold restarts at 3.0 (0 < 2)
    rig.setClock(4.0); rig.step(20.4) -- 1.0 < 2
    check("dip after missing batteryConfig still waits out the full hold",
      rig.countLow() == 0, "lowvoltage.wav played " .. rig.countLow() .. "x")
    rig.setClock(5.0); rig.step(20.4) -- 2.0 >= 2 -> fires
    check("dip after missing batteryConfig fires once hold elapsed",
      rig.countLow() == 1, "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  -- Disabling and re-enabling the alert clears any partial hold.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)   -- hold starts
    rig.setClock(1.5); rig.step(20.4, nil, {voltage = false, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10})
    check("disabled alert does not fire", rig.countLow() == 0)
    rig.setClock(3.0); rig.step(20.4, nil, {voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10}) -- re-enabled, hold restarts at 3.0
    rig.setClock(4.0); rig.step(20.4) -- 1.0 < 2
    check("re-enabled alert still waits out full hold",
      rig.countLow() == 0, "lowvoltage.wav played " .. rig.countLow() .. "x")
    rig.setClock(5.0); rig.step(20.4) -- 2.0 >= 2 -> fires
    check("re-enabled alert fires once hold elapsed",
      rig.countLow() == 1, "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  -- hold = 0 disables the filter and fires on the first low reading.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)
    check("hold = 0 fires on the first low reading", rig.countLow() == 1,
      "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  -- The callout: pack total, average cell, or nothing.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 1, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)
    rig.setClock(1); rig.step(20.4)
    local n = rig.spoken[#rig.spoken]
    check("callout = 1 speaks the pack total (20.4 volts, one decimal)",
      n ~= nil and n.value == 20.4 and n.unit == "V" and n.decimals == 1,
      n and string.format("%s %s %s", n.value, tostring(n.unit), tostring(n.decimals)))
  end
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 2, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)
    rig.setClock(1); rig.step(20.4)
    local n = rig.spoken[#rig.spoken]
    check("callout = 2 speaks the average cell (3.40 volts, two decimals)",
      n ~= nil and n.value == 3.4 and n.unit == "V" and n.decimals == 2,
      n and string.format("%s %s %s", n.value, tostring(n.unit), tostring(n.decimals)))
  end
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)
    rig.setClock(1); rig.step(20.4)
    check("callout = 0 speaks nothing", #rig.spoken == 0,
      #rig.spoken .. " number(s) spoken")
  end

  -- The repeat interval still governs a standing low reading.
  do
    local rig = newVoltageRig({voltage = true, voltage_hold = 0, voltage_callout = 0, voltage_repeat_interval = 10})
    rig.setClock(0); rig.step(20.4)   -- seed
    rig.setClock(1); rig.step(20.4)   -- fire
    rig.setClock(5); rig.step(20.4)   -- within 10s
    check("a standing low reading is not repeated before the interval",
      rig.countLow() == 1, "lowvoltage.wav played " .. rig.countLow() .. "x")
    rig.setClock(11); rig.step(20.4)  -- 10s after the first
    check("a standing low reading repeats after the interval",
      rig.countLow() == 2, "lowvoltage.wav played " .. rig.countLow() .. "x")
  end

  -- Settings normalization clamps stored voltage_hold to 0..10 and voltage_callout to 0..2.
  do
    local savedStore = package.loaded["rfsuite.lib.settings_store"]
    package.loaded["rfsuite.lib.settings_store"] = nil
    local store = assert(loadfile("lib/settings_store.lua"))()
    package.loaded["rfsuite.lib.settings_store"] = savedStore

    local lower = store.audioEvents({events = {voltage_hold = -5, voltage_callout = -2}})
    check("negative voltage_hold is clamped to 0", lower.voltage_hold == 0,
      "got " .. tostring(lower.voltage_hold))
    check("negative voltage_callout is clamped to 0", lower.voltage_callout == 0,
      "got " .. tostring(lower.voltage_callout))

    local upper = store.audioEvents({events = {voltage_hold = 25, voltage_callout = 99}})
    check("voltage_hold > 10 is clamped to 10", upper.voltage_hold == 10,
      "got " .. tostring(upper.voltage_hold))
    check("voltage_callout > 2 is clamped to 2", upper.voltage_callout == 2,
      "got " .. tostring(upper.voltage_callout))
  end

  -- Can-fail: strip the hold guard and require the sag to fire.
  local source = readFile(AUDIO_PATH)
  local stripped = source:gsub("if %(now %- lowVoltageHoldStart%) < hold then return end", "", 1)
  check("the hold guard could be located in announceVoltage()", stripped ~= source)
  local rig = newVoltageRig(
    {voltage = true, voltage_hold = 2.0, voltage_callout = 0, voltage_repeat_interval = 10}, stripped)
  rig.setClock(0); rig.step(20.4)
  rig.setClock(1); rig.step(20.4)
  check("without the hold guard the sag fires (this check can go red)",
    rig.countLow() == 1, "lowvoltage.wav played " .. rig.countLow() .. "x")
end

local function mcuAndEscLoadLimitChecks()
  local function countOf(rig, name)
    local n = 0
    for _, path in ipairs(rig.played) do
      if path:find(name, 1, true) then n = n + 1 end
    end
    return n
  end

  -- A critical MCU line below the warning line is no level: the warning is spoken, nothing vibrates.
  do
    local haptics = 0
    local rig = newVoltageRig({mcu_temperature = true, mcu_threshold = 80, mcu_critical = 60, mcu_repeats = 0})
    _G.system.playHaptic = function() haptics = haptics + 1 end
    rig.setClock(0); rig.publish({connected = true, tempMcu = 85})  -- the first reading after a connect only seeds the state
    rig.setClock(1); rig.publish({connected = true, tempMcu = 85})
    check("MCU warning is spoken when the critical line is below it", countOf(rig, "mcu.wav") == 1,
      countOf(rig, "mcu.wav") .. " announcements")
    check("a critical MCU line below the warning line does not vibrate", haptics == 0, haptics .. " vibrations")
  end

  -- With the critical line above the warning line, the warning alone does not vibrate; the critical does.
  do
    local haptics = 0
    local rig = newVoltageRig({mcu_temperature = true, mcu_threshold = 80, mcu_critical = 90, mcu_repeats = 0})
    _G.system.playHaptic = function() haptics = haptics + 1 end
    rig.setClock(0); rig.publish({connected = true, tempMcu = 85})  -- seeds the state
    rig.setClock(1); rig.publish({connected = true, tempMcu = 85})
    check("an MCU warning below critical does not vibrate", countOf(rig, "mcu.wav") == 1 and haptics == 0,
      countOf(rig, "mcu.wav") .. " announcements, " .. haptics .. " vibrations")
    rig.setClock(20); rig.publish({connected = true, tempMcu = 100})
    check("an MCU reading at critical vibrates", haptics == 1, haptics .. " vibrations")
  end

  -- ESC load: a critical line below the warning line is no level, so 90 % speaks the warning and does not vibrate.
  do
    local haptics = 0
    local rig = newVoltageRig({esc_load = true, esc_load_warn = 80, esc_load_critical = 60, esc_load_hold = 5})
    _G.system.playHaptic = function() haptics = haptics + 1 end
    rig.setClock(0); rig.publish({connected = true, isArmed = true, current = 90, escCurrentLimit = 100})  -- seeds the state
    rig.setClock(1); rig.publish({connected = true, isArmed = true, current = 90, escCurrentLimit = 100})
    rig.setClock(7); rig.publish({connected = true, isArmed = true, current = 90, escCurrentLimit = 100})
    check("ESC load warning is spoken when the critical line is below it", countOf(rig, "esc_load.wav") == 1,
      countOf(rig, "esc_load.wav") .. " announcements")
    check("ESC load with a critical line below the warning does not vibrate", haptics == 0, haptics .. " vibrations")
  end

  local escCfg = {esc_load = true, esc_load_warn = 80, esc_load_critical = 100, esc_load_hold = 5}
  local function escSnap(current) return {connected = true, isArmed = true, current = current, escCurrentLimit = 100} end

  -- Critical clears only 5 points below its own line: 97 % (inside the margin) keeps the level,
  -- so the return to 101 % does not speak it again.
  do
    local haptics = 0
    local rig = newVoltageRig(escCfg)
    _G.system.playHaptic = function() haptics = haptics + 1 end
    rig.setClock(0); rig.publish(escSnap(50))
    rig.setClock(1); rig.publish(escSnap(101))
    rig.setClock(7); rig.publish(escSnap(101))
    check("ESC load critical is spoken once the hold has run", countOf(rig, "esc_load.wav") == 1 and haptics == 1,
      countOf(rig, "esc_load.wav") .. " announcements, " .. haptics .. " vibrations")
    rig.setClock(30); rig.publish(escSnap(97))
    rig.setClock(40); rig.publish(escSnap(101))
    rig.setClock(46); rig.publish(escSnap(101))  -- past the hold a re-rise would need
    check("ESC load critical is not spoken again inside its clearing margin",
      countOf(rig, "esc_load.wav") == 1 and haptics == 1,
      countOf(rig, "esc_load.wav") .. " announcements, " .. haptics .. " vibrations")
  end

  -- The hold belongs to the level it was started for: a warning rise that turns into a critical
  -- one starts the critical hold again, so critical is not spoken at once after the warning's hold.
  do
    local haptics = 0
    local rig = newVoltageRig(escCfg)
    _G.system.playHaptic = function() haptics = haptics + 1 end
    rig.setClock(0); rig.publish(escSnap(50))
    rig.setClock(1); rig.publish(escSnap(90))
    rig.setClock(4); rig.publish(escSnap(101))
    rig.setClock(6); rig.publish(escSnap(101))
    check("a critical load does not speak on the warning's hold", countOf(rig, "esc_load.wav") == 0 and haptics == 0,
      countOf(rig, "esc_load.wav") .. " announcements, " .. haptics .. " vibrations")
    rig.setClock(9); rig.publish(escSnap(101))
    check("the critical hold runs its own five seconds", countOf(rig, "esc_load.wav") == 1 and haptics == 1,
      countOf(rig, "esc_load.wav") .. " announcements, " .. haptics .. " vibrations")
  end

  -- A link that drops while the load is at critical starts the next connection without that
  -- level: the first load after the reconnect is a new episode with its own hold.
  do
    local haptics = 0
    local rig = newVoltageRig(escCfg)
    _G.system.playHaptic = function() haptics = haptics + 1 end
    rig.setClock(0); rig.publish(escSnap(50))
    rig.setClock(1); rig.publish(escSnap(101))
    rig.setClock(7); rig.publish(escSnap(101))
    rig.setClock(10); rig.publish({connected = false})
    rig.setClock(11); rig.publish(escSnap(101))
    rig.setClock(12); rig.publish(escSnap(101))
    rig.setClock(18); rig.publish(escSnap(101))
    check("after a reconnect at critical load, critical is spoken again after its hold",
      countOf(rig, "esc_load.wav") == 2 and haptics == 2,
      countOf(rig, "esc_load.wav") .. " announcements, " .. haptics .. " vibrations")
  end
end

out("")
out("case 8: the low-voltage hold filter and spoken callout")
voltageChecks()
voltageResetChecks()
reconnectEpisodeChecks()
rescueChecks()
mcuAndEscLoadLimitChecks()


_G.system, os.clock = savedSystem, savedOsClock
package.loaded["rfsuite.lib.require"] = savedRequire
_G.UNIT_VOLT = savedUnitVolt
end

out("")
out(string.rep("-", 60))

out(string.format("checks: %d   failures: %d", checks, failures))
out("form.clear() calls: " .. cleared)
if failures > 0 then
  out("")
  out("FAILED")
  os.exit(1)
end
out("ALL CHECKS PASSED")