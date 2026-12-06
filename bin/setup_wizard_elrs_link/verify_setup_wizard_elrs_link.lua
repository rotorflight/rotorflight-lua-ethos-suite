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
-- Every check runs twice: with the FC answering inside publish and the module holding only the two
-- fields, and again as on a radio, with 20 more module parameters after the ratio and MSP answered
-- one request at a time, in order, 0.3 s after the previous one (tasks/msp/queue.lua keeps one
-- message in flight). The second setup is where one tap used to read, write and save the FC many
-- times (13), and where leaving the card while the FC read was out still wrote the FC (16).
--
-- --self-test makes the read-back check always pass, and requires check 4 to go red; then removes
-- each review fix in turn (the task's run guard, the Race ratio of Set on both, the DVDA rate match,
-- the owed save cleared on disconnect) and requires its check to go red.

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
local pageOverride, taskOverride = nil, nil
loadfile = function(path, ...)
  if pageOverride and path == "app/pages/setup_wizard_receiver.lua" then
    return load(pageOverride, "@" .. SRC .. path)
  end
  if taskOverride and path == "lib/elrslink_task.lua" then
    return load(taskOverride, "@" .. SRC .. path)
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
local reconnectAt = nil   -- the link comes back at this clock (a write dropped it)
local log   -- what the module and the FC were sent, in order
local moduleExtra = 0     -- further parameters the module reports after the ratio
local function resetModule()
  -- Field 1 the packet rate (500 Hz), field 2 the telemetry ratio (1:128).
  module = {fields = {{name = "Packet Rate", options = RATES, value = 5},
    {name = "Telem Ratio", options = RATIOS, value = 2}}, refuse = {}}
  for i = 1, moduleExtra do
    module.fields[#module.fields + 1] = {name = "Other " .. i, options = {"On", "Off"}, value = 0}
  end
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
        if log then log[#log + 1] = "module_read:" .. payload[3] .. "=" .. field.value end
        local data = {0xEA, 0xEE, payload[3], 0, 0, field.hidden and (9 + 128) or 9}
        bytes(data, field.name)
        bytes(data, table.concat(field.options, ";"))
        for _, b in ipairs({field.value, 0, #field.options - 1, 0}) do data[#data + 1] = b end
        data[#data + 1] = 0
        frames[#frames + 1] = {0x2B, data}
      end
    elseif command == 0x2D then
      moduleWrites[#moduleWrites + 1] = {field = payload[3], value = payload[4]}
      if log then log[#log + 1] = "module_write:" .. payload[3] .. "=" .. payload[4] end
      local field = module.fields[payload[3]]
      if field and not module.refuse[payload[3]] then field.value = payload[4] end
      -- A rate the module then hides from its parameter list (its read-back finds no rate field).
      if field and module.hideAfterWrite == payload[3] then field.hidden = true end
      -- The link drops with the write, and comes back a few seconds later (settle()).
      if module.dropOnWrite then
        module.dropOnWrite = false
        reconnectAt = clock + 3
        package.loaded["rfsuite.lib.bus"].publish("session.update", {connected = false, isArmed = false, mspTransport = "crsf"})
      end
    end
  end,
}
crsf = {getSensor = function() return sensor end}

-- ---------------------------------------------------------------------------
-- The FC: MSP_TELEMETRY_CONFIG and the EEPROM. Everything sent is logged in order.
-- ---------------------------------------------------------------------------
local fc
local fcFailSave = false
local readBackOrder
local pending = false     -- the wizard's unsaved changes
local failedLabels = {}   -- the checks that failed, by their number ("4c")
local function resetFc()
  fc = {telemetry_inverted = 0, halfDuplex = 0, enableSensors = 0, pinSwap = 0, crsf_telemetry_mode = 1,
    crsf_telemetry_link_rate = 250, crsf_telemetry_link_ratio = 64, slots = {}}
  log = {}
end
resetFc()

local retained = {}
local handlers = {}
local codec   -- lib/msp_telemetry_config.lua, loaded with the page
-- MSP: answered inside publish (mspDelay 0), or queued and answered one at a time, in order,
-- mspDelay seconds after the previous one (serveMsp(), from settle()).
local mspDelay = 0
local mspQueue, mspHeadAt = {}, nil
local function answerMsp(m)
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
    if fcFailSave then
      if m.errorHandler then m.errorHandler("nack") end
    else
      m.processReply(nil, {})
    end
  end
end
local function serveMsp()
  local head = mspQueue[1]
  if not head then return end
  if not mspHeadAt then mspHeadAt = clock + mspDelay end
  if clock + 1e-9 < mspHeadAt then return end
  table.remove(mspQueue, 1)
  mspHeadAt = nil
  answerMsp(head)
end
local function mspQueued(command)
  for _, m in ipairs(mspQueue) do if m.command == command then return true end end
  return false
end
package.loaded["rfsuite.lib.bus"] = {
  publish = function(topic, m)
    if topic == "session.update" then
      retained[topic] = m
      for _, h in ipairs(handlers[topic] or {}) do h(m) end
      return
    end
    if topic ~= "msp.request" then return end
    if mspDelay > 0 then
      mspQueue[#mspQueue + 1] = m
    else
      answerMsp(m)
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

local DVDA_RATES = {"50Hz(-115dBm)", "D250(-104dBm)", "250Hz(-108dBm)", "D500(-104dBm)", "500Hz(-105dBm)",
  "F1000(-104dBm)"}

-- slow: the module reports 20 more parameters and MSP is answered 0.3 s late, one at a time.
local function run(provider, slow)
  local failures, checks = 0, 0
  local function check(label, ok, detail)
    checks = checks + 1
    if not ok then
      failures = failures + 1
      failedLabels[label:match("^(%S+)%.") or label] = true
    end
    print(string.format("  %s  %s%s", ok and "ok  " or "FAIL", label, (not ok and detail) and ("  (" .. tostring(detail) .. ")") or ""))
  end

  for k in pairs(package.loaded) do
    if type(k) == "string" and k:match("^rfsuite%.") and not k:match("bus$") and not k:match("setup_wizard_ui$")
        and not k:match("setup_wizard_art$") then
      package.loaded[k] = nil
    end
  end
  codec = assert(loadfile("lib/msp_telemetry_config.lua"))()
  moduleExtra, mspDelay = slow and 20 or 0, slow and 0.3 or 0
  mspQueue, mspHeadAt = {}, nil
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
    hasPending = function() return pending end,
    saveThen = function(fn)
      if pending then log[#log + 1] = "wizard_save" end
      pending = false
      fn()
    end,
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
  local function tick()
    clock = clock + 0.1
    if reconnectAt and clock >= reconnectAt then
      reconnectAt = nil
      package.loaded["rfsuite.lib.bus"].publish("session.update", {connected = true, isArmed = false, mspTransport = "crsf"})
    end
    step.wakeup(clock)
    serveMsp()
  end
  local function settle(limit)
    for _ = 1, limit or 400 do tick() end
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
  local function status(key) return drawnTexts()[T(key)] == true end
  local function reenter()
    shown.back()
    shown.forward.press()
    settle()
  end
  -- The entries appear in the log in this order (others may come between them).
  readBackOrder = function(want)
    local at = 1
    for _, e in ipairs(log) do
      if e == want[at] then at = at + 1 end
      if at > #want then return true end
    end
    return false
  end
  local function index(entry)
    for i, e in ipairs(log) do if e == entry then return i end end
    return nil
  end
  local function setBoth(rate, ratio)
    button(T("rcv_elrs_other")).press()
    if rate then choice(T("rcv_elrs_rate")).set(optionIndex(RATES, rate)) end
    if ratio then choice(T("rcv_elrs_ratio")).set(optionIndex(RATIOS, ratio)) end
    button(T("rcv_elrs_set_both")).press()
    button(T("rcv_elrs_set_both")).press()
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

  print(slow and "the ELRS link card, 20 more module parameters, MSP 0.3 s late" or "the ELRS link card")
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
  check("3e. each module value is read back before the next write, the FC's included",
    readBackOrder({"module_write:1=4", "module_read:1=4", "module_write:2=4", "module_read:2=4", "fc_write", "fc_save"}),
    table.concat(log, ","))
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

  print("the FC read fresh when the card opens, and before Module takes FC values")
  resetModule()
  resetFc()
  reenter()
  -- Changed elsewhere since (another page, the Configurator), the link kept.
  fc.crsf_telemetry_link_rate, fc.crsf_telemetry_link_ratio = 150, 16
  reenter()
  local fresh = drawnTexts()
  check("7a. reopened, the card shows the FC's values as they are now", fresh["150 Hz"] and fresh["1:16"],
    table.concat(drawn, " | "))
  fc.crsf_telemetry_link_rate, fc.crsf_telemetry_link_ratio = 100, 8
  log = {}
  button(T("rcv_elrs_use_fc")).press()
  button(T("rcv_elrs_use_fc")).press()
  settle()
  check("7b. Module takes FC values reads the FC first and copies those values",
    module.fields[1].value == optionIndex(RATES, "100Hz Full(-112dBm)") and module.fields[2].value == optionIndex(RATIOS, "1:8")
    and (index("fc_read") or 99) < (index("module_write:2=" .. optionIndex(RATIOS, "1:8")) or 0),
    table.concat(log, ","))

  print("unsaved wizard changes")
  resetModule()
  resetFc()
  reenter()
  pending, log = true, {}
  button(T("rcv_elrs_use_fc")).press()
  button(T("rcv_elrs_use_fc")).press()
  settle()
  check("8a. Module takes FC values saves nothing of the wizard (the FC is not written)", count("wizard_save") == 0
    and pending == true, table.concat(log, ","))
  module.refuse[2] = true
  log = {}
  setBoth("250Hz(-108dBm)", "1:16")
  settle()
  check("8b. a module refusal leaves the wizard's changes unsaved", count("wizard_save") == 0 and pending == true
    and count("fc_write") == 0, table.concat(log, ","))
  module.refuse[2] = nil
  log = {}
  setBoth("150Hz(-112dBm)", "1:8")
  settle()
  check("8c. accepted by the module, the wizard's changes are saved before the FC is written",
    readBackOrder({"module_read:2=" .. optionIndex(RATIOS, "1:8"), "wizard_save", "fc_write", "fc_save"}),
    table.concat(log, ","))
  pending = false

  print("the link drops with a write")
  resetModule()
  resetFc()
  reenter()
  module.dropOnWrite = true
  log = {}
  setBoth("333Hz Full(-105dBm)", "1:32")
  settle()
  check("9. Set on both waits for the link and finishes", fc.crsf_telemetry_link_rate == 333
    and fc.crsf_telemetry_link_ratio == 32 and status("rcv_elrs_both_done"), table.concat(log, ","))

  print("a rate read-back with no rate field")
  resetModule()
  resetFc()
  module.fields[2].value = optionIndex(RATIOS, "1:32")   -- the ratio's index is the rate asked for
  reenter()
  module.hideAfterWrite = 1
  log = {}
  setBoth("333Hz Full(-105dBm)", nil)
  settle()
  check("10. the ratio field is not taken for the rate's read-back: the FC is not written",
    count("fc_write") == 0 and status("rcv_elrs_both_failed"), table.concat(log, ","))

  print("Race and Off")
  resetModule()
  resetFc()
  module.fields[1].value = optionIndex(RATES, "250Hz(-108dBm)")
  module.fields[2].value = optionIndex(RATIOS, "Race")
  reenter()
  local race = drawnTexts()
  check("11a. Race is shown by its name, and not as a match", race["Race"] and race[T("rcv_elrs_differ")]
    and not race[T("rcv_elrs_match")], table.concat(drawn, " | "))
  check("11b. FC takes module values is off with Race", button(T("rcv_elrs_use_module")).disabled == true)
  module.fields[2].value = optionIndex(RATIOS, "Off")
  reenter()
  check("11c. FC takes module values is off with the ratio Off", button(T("rcv_elrs_use_module")).disabled == true)

  print("a failed FC save is saved again")
  resetModule()
  resetFc()
  reenter()
  fcFailSave = true
  button(T("rcv_elrs_use_module")).press()
  button(T("rcv_elrs_use_module")).press()
  settle()
  fcFailSave = false
  log = {}
  button(T("rcv_elrs_use_module")).press()
  button(T("rcv_elrs_use_module")).press()
  settle()
  check("12. the FC already has the values in RAM, so the retry saves them", count("fc_save") == 1
    and count("fc_write") == 0, table.concat(log, ","))

  print("a failed FC save is not owed to the next aircraft, nor once the card is left")
  local bus = package.loaded["rfsuite.lib.bus"]
  resetModule()
  resetFc()
  reenter()
  fcFailSave = true
  button(T("rcv_elrs_use_module")).press()
  button(T("rcv_elrs_use_module")).press()
  settle()
  fcFailSave = false
  bus.publish("session.update", {connected = false, isArmed = false, mspTransport = "crsf"})
  settle(5)
  bus.publish("session.update", {connected = true, isArmed = false, mspTransport = "crsf"})
  settle(5)
  log = {}
  button(T("rcv_elrs_use_module")).press()
  button(T("rcv_elrs_use_module")).press()
  settle()
  check("13a. after a disconnect, an FC that already has the values is not saved", count("fc_save") == 0
    and count("fc_write") == 0, table.concat(log, ","))
  fcFailSave = true
  resetFc()
  button(T("rcv_elrs_use_module")).press()
  button(T("rcv_elrs_use_module")).press()
  settle()
  fcFailSave = false
  reenter()
  log = {}
  button(T("rcv_elrs_use_module")).press()
  button(T("rcv_elrs_use_module")).press()
  settle()
  check("13b. after the card is left and opened again, it is not saved either", count("fc_save") == 0
    and count("fc_write") == 0, table.concat(log, ","))

  print("Set on both with a new rate only, the module's ratio on Race")
  resetModule()
  resetFc()
  module.fields[2].value = optionIndex(RATIOS, "Race")
  reenter()
  log = {}
  setBoth("333Hz Full(-105dBm)", nil)
  settle()
  local raceBoth = drawnTexts()
  check("14a. the module leaves Race for the ratio shown (Std), and the FC takes 333 Hz 1:128: a match",
    module.fields[2].value == optionIndex(RATIOS, "Std") and fc.crsf_telemetry_link_rate == 333
    and fc.crsf_telemetry_link_ratio == 128 and raceBoth[T("rcv_elrs_match")] and raceBoth[T("rcv_elrs_both_done")],
    "module ratio " .. module.fields[2].value .. ", FC " .. fc.crsf_telemetry_link_rate .. " Hz 1:"
    .. fc.crsf_telemetry_link_ratio .. ", " .. table.concat(drawn, " | "))
  resetModule()
  resetFc()
  module.fields[2].options, module.fields[2].value = {"Off", "Race"}, 1
  reenter()
  button(T("rcv_elrs_other")).press()
  choice(T("rcv_elrs_rate")).set(optionIndex(RATES, "333Hz Full(-105dBm)"))
  check("14b. with no ratio the FC can take, Set on both is off", button(T("rcv_elrs_set_both")).disabled == true)
  shown.back()

  print("Module takes FC values picks the rate on air")
  resetModule()
  resetFc()
  module.fields[1].options, module.fields[1].value = DVDA_RATES, optionIndex(DVDA_RATES, "D500(-104dBm)")
  reenter()
  button(T("rcv_elrs_use_fc")).press()
  button(T("rcv_elrs_use_fc")).press()
  settle()
  check("15a. an FC at 250 Hz gets 250Hz, not D250 (1000 Hz on air)",
    module.fields[1].value == optionIndex(DVDA_RATES, "250Hz(-108dBm)"), DVDA_RATES[module.fields[1].value + 1])
  fc.crsf_telemetry_link_rate, fc.crsf_telemetry_link_ratio = 1000, 128
  module.fields[1].value = optionIndex(DVDA_RATES, "D250(-104dBm)")
  reenter()
  moduleWrites = {}
  button(T("rcv_elrs_use_fc")).press()
  button(T("rcv_elrs_use_fc")).press()
  settle()
  local rateWrites = 0
  for _, w in ipairs(moduleWrites) do if w.field == 1 then rateWrites = rateWrites + 1 end end
  check("15b. a module already at 1000 Hz on air (D250) keeps its mode for an FC at 1000 Hz", rateWrites == 0
    and module.fields[1].value == optionIndex(DVDA_RATES, "D250(-104dBm)"), DVDA_RATES[module.fields[1].value + 1])
  module.fields[1].value = optionIndex(DVDA_RATES, "500Hz(-105dBm)")
  reenter()
  button(T("rcv_elrs_use_fc")).press()
  button(T("rcv_elrs_use_fc")).press()
  settle()
  check("15c. from 500Hz, an FC at 1000 Hz gets F1000, not a DVDA mode",
    module.fields[1].value == optionIndex(DVDA_RATES, "F1000(-104dBm)"), DVDA_RATES[module.fields[1].value + 1])

  print("a Set on both wait that runs out just as the link comes back")
  resetModule()
  resetFc()
  reenter()
  local elrsTask = package.loaded["rfsuite.lib.elrslink_task"]
  module.dropOnWrite = true
  log = {}
  setBoth("333Hz Full(-105dBm)", nil)
  for _ = 1, 400 do
    tick()
    if #moduleWrites > 0 then break end
  end
  reconnectAt = nil
  for _ = 1, 400 do
    tick()
    if elrsTask.statusIs("connectFirst") then break end
  end
  -- The read-back's first failed start began the 15 s wait: the link is back on its last tick.
  reconnectAt = clock + 15
  settle()
  check("17. the plan stops at its 15 s bound, not on the link that comes back then: the FC is not written",
    count("fc_write") == 0 and status("rcv_elrs_both_failed"), table.concat(log, ","))

  if slow then
    print("leaving the card while the FC read is out")
    resetModule()
    resetFc()
    reenter()
    log = {}
    button(T("rcv_elrs_use_module")).press()
    button(T("rcv_elrs_use_module")).press()
    for _ = 1, 400 do
      tick()
      if mspQueued(73) then break end
    end
    local readOut = mspQueued(73)
    shown.forward.press()
    settle()
    check("16. Next while the FC read is out: the FC is neither written nor saved afterwards", readOut
      and count("fc_write") == 0 and count("fc_save") == 0, table.concat(log, ","))
    shown.back()
    settle()
  end

  print("leaving the card")
  shown.forward.press()
  check("6. Next on the ELRS card goes to the channel order", shown.title == T("rcv_order_title"), shown.title)
  return failures, checks
end

local function runAll()
  local f1, c1 = run(0)
  local f2, c2 = run(9)
  local f3, c3 = run(9, true)
  return f1 + f2 + f3, c1 + c2 + c3
end

if SELF_TEST then
  local f = assert(io.open(SRC .. "app/pages/setup_wizard_receiver.lua", "rb"))
  local source = f:read("a")
  f:close()
  local mutant, n = source:gsub("if field%.selectedIndex ~= step%.index then", "if false then", 1)
  if n ~= 1 then
    print("self-test: the read-back check was not found in the page")
    os.exit(1)
  end
  print("--self-test: the page as it is must pass")
  if runAll() ~= 0 then
    print("self-test: the page itself fails, so the mutant proves nothing")
    os.exit(1)
  end
  pageOverride = mutant
  failedLabels = {}
  print("--self-test: without the read-back check the FC must be written after a refusal")
  runAll()
  if not failedLabels["4c"] then
    print("self-test: check 4c (the FC not written after a refusal) did not go red")
    os.exit(1)
  end
  print("OK  self-test: check 4c went red without the read-back check")

  -- Each review fix of #2836 removed in turn: its checks must go red.
  f = assert(io.open(SRC .. "lib/elrslink_task.lua", "rb"))
  local taskSource = f:read("a")
  f:close()
  local function mutate(text, find, replace, max)
    local out, count = text:gsub(find, replace, max)
    if count == 0 then
      print("self-test: not found to remove: " .. find)
      os.exit(1)
    end
    return out
  end
  local function mustGoRed(what, page, task, labels)
    pageOverride, taskOverride = page, task
    failedLabels = {}
    print("--self-test: " .. what)
    runAll()
    pageOverride, taskOverride = nil, nil
    for _, label in ipairs(labels) do
      if not failedLabels[label] then
        print("self-test: check " .. label .. " did not go red " .. what)
        os.exit(1)
      end
    end
    print("OK  self-test: check " .. table.concat(labels, ", ") .. " went red " .. what)
  end
  local noRunGuard = mutate(mutate(taskSource, 'state = "fc"', "state = state", 1),
    "if run ~= runId then return end", "")
  mustGoRed("without the task's FC state and run checks", nil, noRunGuard, {"3d", "5b", "12", "16"})
  mustGoRed("without the ratio Set on both sets for a Race module",
    mutate(source, "if not listed then elrsDraft%.ratio = values%[1%]%[2%] end", "", 1), nil, {"14a"})
  mustGoRed("with the rate matched on the label's first number",
    nil, mutate(taskSource, "local airRate = packetRateFromLabel%(label%)", "local airRate = extractFirstInteger(label)", 1),
    {"15a"})
  mustGoRed("with Set on both started again after its wait ran out",
    mutate(source, "if elrsExpired%(plan%) then return elrsStopPlan%(T%.elrsBothFailed%) end", "", 1), nil, {"17"})
  mustGoRed("without the owed save cleared on a disconnect",
    nil, mutate(taskSource, "aircraft owes nothing%.(%s+)fcSaveOwed = false", "aircraft owes nothing.%1", 1), {"13a"})
  os.exit(0)
end

local failures, checks = runAll()
print()
print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
