-- Check the Setup Wizard's ELRS link card (Receiver step, #2801): it is there only with a CRSF
-- receiver, shows both sides in a table with one result, and Set on both writes the module first,
-- reads each value back, and only then lets the FC take them; a value the module does not take
-- stops there and leaves the FC alone.
--
-- Run it (from the repository root):
--     lua5.4 bin/setup_wizard_elrs_link/verify_setup_wizard_elrs_link.lua
--     lua5.4 bin/setup_wizard_elrs_link/verify_setup_wizard_elrs_link.lua --self-test
--
-- The real page, lib/elrslink_task.lua (the protocol code Diagnostics > ELRS Telemetry uses) and
-- the MSP codecs run here. The screen, the bus and the wizard shell are stubs. The transmitter
-- module is emulated behind crsf.getSensor(): it answers the CRSF device ping and parameter reads
-- with a packet rate and a telemetry ratio field, and takes parameter writes, unless told to
-- refuse one. The FC answers MSP_TELEMETRY_CONFIG and records its writes and EEPROM saves.
--
-- It pins:
--   1. without a CRSF receiver, Next on the link card goes to the channel order (no ELRS card);
--   2. with one, Next opens the ELRS card, both sides are read, and the table says they differ;
--   3. Set on both writes the module's rate, reads it back, then its ratio, reads it back, and
--      only then writes the FC (rate and ratio of the module) and saves it;
--   4. when the module does not take the ratio, Set on both stops with the module's refusal named,
--      and the FC is not written or saved;
--   5. "FC takes module values" writes the FC from the module.
--
-- --self-test makes the read-back check always pass, and requires check 4 to go red.

local function scriptDir()
  local src = debug.getinfo(1, "S").source
  local path = src:sub(1, 1) == "@" and src:sub(2) or src
  return (path:match("^(.*)[/\\][^/\\]*$")) or "."
end
local SRC = scriptDir() .. "/../../src/rfsuite/"

local SELF_TEST = false
for _, a in ipairs(arg or {}) do if a == "--self-test" then SELF_TEST = true end end

-- The page loads "lib/x.lua" relative to the suite's folder, as on the radio. The self-test swaps
-- the page's source for a mutant.
local realLoadfile = loadfile
local pageOverride = nil
loadfile = function(path, ...)
  if pageOverride and path == "app/pages/setup_wizard_receiver.lua" then
    return load(pageOverride, "@" .. SRC .. path)
  end
  if type(path) == "string" and not path:match("^/") and not path:match("^%a:") then
    path = SRC .. path
  end
  return realLoadfile(path, ...)
end

local clock = 0
os.clock = function() return clock end
system = {getVersion = function() return {simulation = false} end, getSource = function() return nil end}

-- ---------------------------------------------------------------------------
-- The transmitter module, over CRSF's parameter protocol.
-- ---------------------------------------------------------------------------
local RATES = {"50Hz(-115dBm)", "100Hz Full(-112dBm)", "150Hz(-112dBm)", "250Hz(-108dBm)",
  "333Hz Full(-105dBm)", "500Hz(-105dBm)"}
local RATIOS = {"Std", "Off", "1:128", "1:64", "1:32", "1:16", "1:8", "1:4", "1:2", "Race"}
local module, frames, moduleWrites
local log   -- what the module and the FC were sent, in order
local function resetModule()
  -- Field 1 the packet rate (500 Hz), field 2 the telemetry ratio (1:128).
  module = {fields = {{name = "Packet Rate", options = RATES, value = 5},
    {name = "Telem Ratio", options = RATIOS, value = 2}}, refuse = {}}
  frames, moduleWrites = {}, {}
end
resetModule()

local function bytes(out, text)
  for i = 1, #text do out[#out + 1] = text:byte(i) end
  out[#out + 1] = 0
end

local sensor = {
  popFrame = function()
    local f = table.remove(frames, 1)
    if not f then return nil end
    return f[1], f[2]
  end,
  pushFrame = function(_, command, payload)
    if command == 0x28 then
      local data = {0xEA, 0xEE}
      bytes(data, "ExpressLRS TX")
      for _, b in ipairs({0x45, 0x4C, 0x52, 0x53, 0, 0, 0, 0, 0, 0, 0, 0}) do data[#data + 1] = b end
      data[#data + 1] = #module.fields
      data[#data + 1] = 0
      frames[#frames + 1] = {0x29, data}
    elseif command == 0x2C then
      local field = module.fields[payload[3]]
      if field then
        local data = {0xEA, 0xEE, payload[3], 0, 0, 9}
        bytes(data, field.name)
        bytes(data, table.concat(field.options, ";"))
        for _, b in ipairs({field.value, 0, #field.options - 1, 0}) do data[#data + 1] = b end
        data[#data + 1] = 0
        frames[#frames + 1] = {0x2B, data}
      end
    elseif command == 0x2D then
      moduleWrites[#moduleWrites + 1] = {field = payload[3], value = payload[4]}
      if log then log[#log + 1] = "module_write" end
      local field = module.fields[payload[3]]
      if field and not module.refuse[payload[3]] then field.value = payload[4] end
    end
  end,
}
crsf = {getSensor = function() return sensor end}

-- ---------------------------------------------------------------------------
-- The FC: MSP_TELEMETRY_CONFIG and the EEPROM. Everything sent is logged in order.
-- ---------------------------------------------------------------------------
local fc
local function resetFc()
  fc = {telemetry_inverted = 0, halfDuplex = 0, enableSensors = 0, pinSwap = 0, crsf_telemetry_mode = 1,
    crsf_telemetry_link_rate = 250, crsf_telemetry_link_ratio = 64, slots = {}}
  log = {}
end
resetFc()

local retained = {}
local handlers = {}
local codec   -- lib/msp_telemetry_config.lua, loaded with the page
package.loaded["rfsuite.lib.bus"] = {
  publish = function(topic, m)
    if topic == "session.update" then
      retained[topic] = m
      for _, h in ipairs(handlers[topic] or {}) do h(m) end
      return
    end
    if topic ~= "msp.request" then return end
    if m.command == 73 then
      log[#log + 1] = "fc_read"
      m.processReply(nil, codec.encodeFull(fc))
    elseif m.command == 74 then
      log[#log + 1] = "fc_write"
      local buf = {}
      for i, b in ipairs(m.payload) do buf[i] = b end
      fc = codec.decodeFull(buf)
      m.processReply(nil, {})
    elseif m.command == 250 then
      log[#log + 1] = "fc_save"
      m.processReply(nil, {})
    end
  end,
  subscribe = function(topic, h)
    handlers[topic] = handlers[topic] or {}
    table.insert(handlers[topic], h)
    if retained[topic] then h(retained[topic]) end
    return h
  end,
  unsubscribe = function() end,
}
package.loaded["rfsuite.lib.bus"].publish("session.update", {connected = true, isArmed = false, mspTransport = "crsf"})

-- The screen: what build() puts on it.
local shown
local Screen = {}
Screen.__index = Screen
function Screen:begin() shown = {checks = {}} end
function Screen:text(title, body, accent) shown.title, shown.body, shown.accent = title, body, accent end
function Screen:checks(list) shown.checks = list end
function Screen:draw(fn) shown.draw = fn end
function Screen:row(back, specs, forward) shown.back, shown.forward = back, forward end
setmetatable(Screen, {__index = function() return function() end end})
package.loaded["rfsuite.app.setup_wizard_ui"] = {
  new = function() return setmetatable({}, Screen) end,
  notLoaded = function(keys) return keys end,
  fit = function(s) return s end,
  gauge = function() end,
}
package.loaded["rfsuite.app.setup_wizard_art"] = {image = function() return {} end}

local T = function(key) return "@i18n(app.modules.setup_wizard." .. key .. ")@" end

-- The card's table and status are drawn by paint: an lcd that records the text drawn.
local drawn = {}
lcd = setmetatable({getTextSize = function() return 10, 10 end, getWindowSize = function() return 480, 320 end,
  drawText = function(_, _, text) drawn[#drawn + 1] = text end}, {__index = function() return function() end end})
FONT_S, LEFT = 0, 0
local function drawnTexts()
  for k in pairs(drawn) do drawn[k] = nil end
  if shown.draw then shown.draw(0, 0, 200, 400, setmetatable({}, {__index = function() return 0 end})) end
  local has = {}
  for _, text in ipairs(drawn) do has[text] = true end
  return has
end

local function run(provider)
  local failures, checks = 0, 0
  local function check(label, ok, detail)
    checks = checks + 1
    if not ok then failures = failures + 1 end
    print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. tostring(detail) .. ")") or ""))
  end

  for k in pairs(package.loaded) do
    if type(k) == "string" and k:match("^rfsuite%.") and not k:match("bus$") and not k:match("setup_wizard_ui$")
        and not k:match("setup_wizard_art$") then
      package.loaded[k] = nil
    end
  end
  codec = assert(loadfile("lib/msp_telemetry_config.lua"))()
  resetModule()
  resetFc()

  local page = assert(loadfile("app/pages/setup_wizard_receiver.lua"))()
  local step
  local wiz = setmetatable({
    takeResume = function() return "link" end,
    rebuild = function() if step then step.build() end end,
    canMove = function() return true end,
    armed = function() return false end,
    apiAtLeast = function() return true end,
    hasPending = function() return false end,
    saveThen = function(fn) fn() end,
    wrapLines = function(text) return {text} end,
    fetch = function(specs, done)
      local results = {}
      for key, build in pairs(specs) do
        local m = build(function(data) results[key] = data end)
        local reply = {}
        for i, b in ipairs(m.simulatorResponse) do reply[i] = b end
        -- The receiver: the protocol asked for, the serial receiver feature (bit 3) on.
        if key == "rx" then reply[1] = provider end
        if key == "feature" then reply[1] = 8 end
        m.processReply(nil, reply)
      end
      done(results, false)
    end,
  }, {__index = function() return function() end end})

  step = page.new(wiz)
  step.build()
  local function settle(limit)
    for _ = 1, limit or 400 do
      clock = clock + 0.1
      step.wakeup(clock)
    end
  end
  local function button(answer)
    for _, c in ipairs(shown.checks) do
      if c.answer == answer then return c end
    end
    return nil
  end
  local function choice(label)
    for _, c in ipairs(shown.checks) do
      if c.label == label and c.choice then return c.choice end
    end
    return nil
  end
  local function optionIndex(list, label)
    for i, v in ipairs(list) do if v == label then return i - 1 end end
  end
  local function count(entry)
    local n = 0
    for _, e in ipairs(log) do if e == entry then n = n + 1 end end
    return n
  end

  if provider ~= 9 then
    print("a receiver that is not CRSF")
    shown.forward.press()
    check("1. Next on the link card goes to the channel order", shown.title == T("rcv_order_title"), shown.title)
    return failures, checks
  end

  print("the ELRS link card")
  shown.forward.press()
  check("2a. Next on the link card opens the ELRS card", shown.title == T("rcv_elrs_title"), shown.title)
  settle()
  check("2b. the module was read", module.fields[1].value == 5 and #moduleWrites == 0)
  local has = drawnTexts()
  check("2c. the table shows FC 250 Hz 1:64 and the module 500 Hz 1:128, and that they differ",
    has[T("rcv_elrs_differ")] and has["250 Hz"] and has["1:64"] and has["500 Hz"] and has["1:128"],
    table.concat(drawn, " | "))

  print("Set on both")
  button(T("rcv_elrs_other")).press()
  check("3a. Other values opens the Set on both card", shown.title == T("rcv_elrs_set_both"), shown.title)
  choice(T("rcv_elrs_rate")).set(optionIndex(RATES, "333Hz Full(-105dBm)"))
  choice(T("rcv_elrs_ratio")).set(optionIndex(RATIOS, "1:32"))
  button(T("rcv_elrs_set_both")).press()
  check("3b. Set on both asks first", shown.title == T("rcv_elrs_title") and button(T("rcv_elrs_set_both")) ~= nil,
    shown.title)
  log = {}
  button(T("rcv_elrs_set_both")).press()
  settle()
  check("3c. the module took the rate, then the ratio, one at a time",
    #moduleWrites == 2 and moduleWrites[1].field == 1 and moduleWrites[1].value == 4
    and moduleWrites[2].field == 2 and moduleWrites[2].value == 4, #moduleWrites .. " module writes")
  check("3d. then the FC took the module's values and saved them",
    fc.crsf_telemetry_link_rate == 333 and fc.crsf_telemetry_link_ratio == 32 and count("fc_write") == 1
    and count("fc_save") == 1, fc.crsf_telemetry_link_rate .. " Hz 1:" .. fc.crsf_telemetry_link_ratio)
  local order = {}
  for _, e in ipairs(log) do if e ~= "fc_read" then order[#order + 1] = e end end
  check("3e. in that order: the module, then the FC", table.concat(order, ",") ==
    "module_write,module_write,fc_write,fc_save", table.concat(order, ","))
  check("3f. the card says both are set", drawnTexts()[T("rcv_elrs_both_done")] == true, table.concat(drawn, " | "))

  print("a value the module does not take")
  resetFc()
  module.refuse[2] = true
  moduleWrites = {}
  button(T("rcv_elrs_other")).press()
  choice(T("rcv_elrs_rate")).set(optionIndex(RATES, "250Hz(-108dBm)"))
  choice(T("rcv_elrs_ratio")).set(optionIndex(RATIOS, "1:16"))
  button(T("rcv_elrs_set_both")).press()
  button(T("rcv_elrs_set_both")).press()
  settle()
  check("4a. the module was asked for the rate and the ratio", #moduleWrites == 2, #moduleWrites .. " module writes")
  check("4b. the module kept its ratio", module.fields[2].value == 4)
  check("4c. the FC was not written or saved", count("fc_write") == 0 and count("fc_save") == 0
    and fc.crsf_telemetry_link_rate == 250 and fc.crsf_telemetry_link_ratio == 64,
    count("fc_write") .. " FC writes, " .. count("fc_save") .. " saves")
  check("4d. the card says the module did not take a value", drawnTexts()[T("rcv_elrs_both_failed")] == true,
    table.concat(drawn, " | "))
  module.refuse[2] = nil

  print("FC takes module values")
  resetFc()
  button(T("rcv_elrs_use_module")).press()
  check("5a. it asks first", shown.title == T("rcv_elrs_title") and button(T("rcv_elrs_use_module")) ~= nil)
  button(T("rcv_elrs_use_module")).press()
  settle()
  -- The module: 250 Hz (taken in 4) and 1:32 (kept).
  check("5b. the FC took the module's rate and ratio and saved them",
    fc.crsf_telemetry_link_rate == 250 and fc.crsf_telemetry_link_ratio == 32 and count("fc_save") == 1,
    fc.crsf_telemetry_link_rate .. " Hz 1:" .. fc.crsf_telemetry_link_ratio)

  print("leaving the card")
  shown.forward.press()
  check("6. Next on the ELRS card goes to the channel order", shown.title == T("rcv_order_title"), shown.title)
  return failures, checks
end

local function runAll()
  local f1, c1 = run(0)
  local f2, c2 = run(9)
  return f1 + f2, c1 + c2
end

if SELF_TEST then
  local f = assert(io.open(SRC .. "app/pages/setup_wizard_receiver.lua", "rb"))
  local source = f:read("a")
  f:close()
  local mutant, n = source:gsub("if not field or field%.selectedIndex ~= step%.index then", "if false then", 1)
  if n ~= 1 then
    print("self-test: the read-back check was not found in the page")
    os.exit(1)
  end
  pageOverride = mutant
  print("--self-test: without the read-back check the FC must be written after a refusal")
  local failures = runAll()
  if failures == 0 then
    print("self-test: the mutant passed, so the checks cannot go red")
    os.exit(1)
  end
  print(string.format("OK  self-test: %d check(s) went red without the read-back check", failures))
  os.exit(0)
end

local failures, checks = runAll()
print()
print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
