-- Run from the repository root with Lua 5.4: lua5.4 bin/tune_advisor_apply/verify_tune_advisor_apply.lua
-- Drives the real app/pages/tune_advisor.lua Apply (header Save) against a
-- mocked FC that answers MSP_PID_TUNING, MSP_PID_PROFILE and MSP_RC_TUNING
-- with the real codecs. Pins what reaches the FC: only the advised fields
-- change, and nothing is written unless every read is complete, the FC still
-- holds the tune the flights were flown on, and the model is disarmed; a
-- failed write never reaches EEPROM; F is never applied without its rates
-- (a percentage-only rates_type applies neither); advice that would leave a
-- setting's range is not offered; a full-stick rate cut is one 20% step;
-- P is raised at most 50% above the pilot's own P (from changes.csv).
-- Also pins that each stage is shown, and that the active profiles are asked
-- of the FC (MSP_STATUS) before the reads, before each write, before the
-- EEPROM commit and after the read-back, so a profile switch part way stops
-- it (issue #2808).
-- i18n tags are left unresolved: messages are matched by their key.

local ROOT = "src/rfsuite/"

local failures, checks = 0, 0
local function check(label, ok, detail)
  checks = checks + 1
  if ok then
    print("  ok    " .. label)
  else
    failures = failures + 1
    print("  FAIL  " .. label)
    if detail then print("        " .. tostring(detail)) end
  end
end

-- Ethos stand-ins: only what the page touches
system = {getVersion = function() return {simulation = false} end}
FONT_S, LEFT, TEXT_LEFT, CENTERED = 0, 0, 0, 0
lcd = setmetatable({
  getWindowSize = function() return 800, 480 end,
  darkMode = function() return false end,
  getTextSize = function(t) return #t * 6, 12 end,
}, {__index = function() return function() end end})

local dialogs = {}
local uiOrder = {}   -- "close" (progress) / "dialog" / "focus", in call order
local progress = nil
local field = setmetatable({}, {__index = function() return function() end end})
form = {
  clear = function() end,
  height = function() return 60 end,
  addLine = function() return field end,
  addChoiceField = function() return field end,
  getFieldSlots = function() return {{x = 0, y = 0, w = 100, h = 30}} end,
  openDialog = function(d) dialogs[#dialogs + 1] = d; uiOrder[#uiOrder + 1] = "dialog" end,
  openProgressDialog = function(o)
    progress = {msgs = {o.message}, closed = false}
    return {
      value = function() end,
      closeAllowed = function() end,
      message = function(_, m) progress.msgs[#progress.msgs + 1] = m end,
      close = function() progress.closed = true; uiOrder[#uiOrder + 1] = "close" end,
    }
  end,
}

local queue, subs = {}, {}
local saveEnabled, toolEnabled, onSave, onTool = nil, nil, nil, nil
local logged = {}
local cache = {
  ["lib/bus.lua"] = {
    publish = function(topic, msg) if topic == "msp.request" then queue[#queue + 1] = msg end end,
    subscribe = function(topic, h) subs[topic] = h end,
    unsubscribe = function() end,
  },
  ["app/header.lua"] = {build = function(_, o)
    onSave, onTool = o.onSave, o.onTool
    return {setSaveEnabled = function(e) saveEnabled = e end,
      setToolEnabled = function(e) toolEnabled = e end,
      focusMenu = function() uiOrder[#uiOrder + 1] = "focus" end,
      focusReload = function() end}
  end},
}
package.loaded["rfsuite.lib.require"] = function(path)
  if cache[path] == nil then
    local result = assert(loadfile(ROOT .. path))()
    cache[path] = result == nil and true or result
  end
  return cache[path]
end
local requireModule = package.loaded["rfsuite.lib.require"]

local tuneAdvisor = requireModule("lib/msp_tune_advisor.lua")
local tuneHistory = requireModule("lib/tune_history.lua")
local codecs = {
  [112] = requireModule("lib/msp_pid_tuning.lua"),
  [94] = requireModule("lib/msp_pid_profile.lua"),
  [111] = requireModule("lib/msp_rc_tuning.lua"),
}
local WRITE_TO_READ = {[202] = 112, [95] = 94, [204] = 111}
local EEPROM = 250
local STATUS = 101
local statusMsp = requireModule("lib/msp_status.lua")

-- The saved flights: one flight from the advisor's simulator fixture, whose
-- tune is the other codecs' fixtures (Actual rates). Roll: F 120 -> 96, and
-- center sensitivity 18 -> 23 and max rate 24 -> 30.
-- The settings every flight carries (issues #2639, #2640, #2642): the values the
-- FC answers with (resetFc). The relax type is the firmware default, RPY, not the
-- codec fixture's OFF, so the rules above keep their cut-off advice.
local FC_SETTINGS = {polar = 0, ring = 150, relaxType = 2}
local flightAxisFields = {}       -- [axis] = fields overriding that axis's flight values
local flightRatesType = nil       -- overrides the fixture's rates_type when set
local flightRollShake = nil       -- overrides roll's shake (deg/s) when set
local flightRoll = nil            -- fields overriding the fixture's roll axis when set
local function fixtureFlights()
  local axes = {}
  for axis = 1, 3 do
    local m = tuneAdvisor.buildReadMessage(axis, function(d) axes[axis] = d.a end)
    local buf = {}
    for i, b in ipairs(m.simulatorResponse) do buf[i] = b end
    m.processReply(nil, buf)
    if flightRatesType then axes[axis].ratesType = flightRatesType end
    for k, v in pairs(FC_SETTINGS) do axes[axis][k] = v end
    for k, v in pairs(flightAxisFields[axis] or {}) do axes[axis][k] = v end
    if flightRoll and axis == 1 then
      for k, v in pairs(flightRoll) do axes[axis][k] = v end
    end
  end
  if flightRollShake then axes[1].shakeRms = flightRollShake end
  return {{date = "d", seconds = 147, axes = axes}}
end
local noFlights = false           -- set to make the history hold no flight yet
tuneHistory.read = function() if noFlights then return {} end return fixtureFlights() end
local logFails = false            -- set to make the record write fail
tuneHistory.logChanges = function(_, axis, changes)
  logged[#logged + 1] = {axis = axis, changes = changes}
  return not logFails
end
local changeLog = {}              -- what changes.csv holds: {axis, key, from, to} rows
tuneHistory.readChanges = function() return changeLog end
-- The page reads both files through lib/tune_history_reader.lua, a step per
-- wakeup; the fixtures above are handed over when the last step is taken,
-- grouped by setting as the real reader does. readerSteps is how many steps a
-- read takes: 1 by default, more where a test needs the read to stay open.
local readerSteps = 1
local realReader = assert(loadfile(ROOT .. "lib/tune_history_reader.lua"))()
cache["lib/tune_history_reader.lua"] = {new = function(mcuId, history, changes)
  local rows = changes and tuneHistory.readChanges(mcuId) or nil
  local left = readerSteps
  return {
    flights = history and tuneHistory.read(mcuId) or nil,
    changes = rows,
    byKey = rows and realReader.group(rows) or nil,
    step = function()
      left = left - 1
      return left <= 0
    end,
    close = function() end,
  }
end}

-- The FC: each codec's simulator fixture, decoded
local fc
local function resetFc()
  fc = {}
  for cmd, codec in pairs(codecs) do
    local m = codec.buildReadMessage(function() end)
    local buf = {}
    for i, b in ipairs(m.simulatorResponse) do buf[i] = b end
    fc[cmd] = codec.decode(buf)
    if cmd == 111 then
      fc[cmd].cyclic_polarity, fc[cmd].cyclic_ring = FC_SETTINGS.polar, FC_SETTINGS.ring
    end
    if cmd == 94 then fc[cmd].iterm_relax_type = FC_SETTINGS.relaxType end
  end
end

local wakeup, paintFn
-- Profiles are 1-based, as tasks/session.lua publishes them
local session = {mcuId = "abc", connected = true, isArmed = false, pidProfile = 1, rateProfile = 1}

-- The FC's active profiles (1-based); nil follows the session. MSP_STATUS
-- answers them 0-based.
local fcProfile = {pid = nil, rate = nil}
local function statusReply()
  local buf = {}
  for i, b in ipairs(statusMsp.buildReadMessage(function() end).simulatorResponse) do buf[i] = b end
  buf[24] = (fcProfile.pid or session.pidProfile) - 1    -- current_pid_profile_index
  buf[26] = (fcProfile.rate or session.rateProfile) - 1  -- current_control_rate_profile_index
  return buf
end

local function openPage()
  local page = assert(loadfile(ROOT .. "app/pages/tune_advisor.lua"))()
  page.open({
    setWakeupHandler = function(f) wakeup = f end,
    setPaintHandler = function(f) paintFn = f end,
    setCleanupHandler = function() end,
    setEventHandler = function() end,
    onBack = function() end,
  })
  subs["session.update"](session)
end

-- Answers one queued request per wakeup, as the radio would. reply(msg) may
-- return "error", or a byte table to send instead.
local function pump(reply)
  local sent = {}
  wakeup()
  while #queue > 0 do
    local m = table.remove(queue, 1)
    sent[#sent + 1] = m.command
    local custom = reply and reply(m)
    if custom == "error" then
      m.errorHandler("timeout")
    elseif type(custom) == "table" then
      m.processReply(nil, custom)
    elseif WRITE_TO_READ[m.command] then
      local r = WRITE_TO_READ[m.command]
      local buf = {}
      for i, b in ipairs(m.payload) do buf[i] = b end
      fc[r] = codecs[r].decode(buf)
      m.processReply(nil, {})
    elseif codecs[m.command] then
      m.processReply(nil, codecs[m.command].encode(fc[m.command]))
    elseif m.command == STATUS then
      m.processReply(nil, statusReply())
    elseif m.command ~= tuneAdvisor.READ_COMMAND then
      m.processReply(nil, {})
    end
    wakeup()
  end
  return sent
end

local function has(list, value)
  for _, v in ipairs(list) do if v == value then return true end end
  return false
end

local function lastMessage()
  return dialogs[#dialogs] and dialogs[#dialogs].message or ""
end

local function applyNow(reply)
  local before = #dialogs
  onSave()
  local confirm = dialogs[#dialogs]
  if #dialogs == before then return nil, "no confirm dialog" end
  confirm.buttons[1].action()
  return pump(reply), confirm
end

-- Snapshot of every field, to tell what a run changed
local function snapshot()
  local copy = {}
  for cmd, data in pairs(fc) do
    copy[cmd] = {}
    for k, v in pairs(data) do if type(v) == "number" then copy[cmd][k] = v end end
  end
  return copy
end

local function changedFields(before)
  local out = {}
  for cmd, data in pairs(before) do
    for k, v in pairs(data) do
      if fc[cmd][k] ~= v then out[#out + 1] = k end
    end
  end
  table.sort(out)
  return table.concat(out, ",")
end

print("Apply writes only the advised fields")
do
  resetFc()
  openPage()
  pump()
  check("Save is enabled with changes to make", saveEnabled == true)
  local before = snapshot()
  local sent, confirm = applyNow()
  local lines = 0
  for _ in confirm.message:gmatch("[^\n]+") do lines = lines + 1 end
  check("the confirm dialog lists F and both rates and asks", lines == 4
    and confirm.message:find("tune_advisor.apply_prompt", 1, true) ~= nil, confirm.message)
  check("roll F and both rates reach the FC", fc[112].roll_f == 96 and fc[111].rcRates_1 == 23
    and fc[111].rates_1 == 30, "F " .. tostring(fc[112].roll_f) .. ", rates " .. tostring(fc[111].rcRates_1)
    .. "/" .. tostring(fc[111].rates_1))
  check("no other field changes", changedFields(before) == "rates_1,rcRates_1,roll_f", changedFields(before))
  check("only the messages holding a change are written", has(sent, 202) and has(sent, 204)
    and not has(sent, 95), table.concat(sent, ","))
  check("the write is committed, then read back", has(sent, EEPROM) and sent[#sent - 1] == 111,
    table.concat(sent, ","))
  check("the profiles are asked before the reads, each write, the commit and after the read-back",
    table.concat(sent, ",") == "101,112,94,111,101,202,101,204,101,250,112,94,111,101", table.concat(sent, ","))
  local stages = table.concat(progress.msgs, ",")
  check("each stage is shown", stages:find("stage_read", 1, true) and stages:find("stage_write", 1, true)
    and stages:find("stage_save", 1, true) and stages:find("stage_verify", 1, true), stages)
  check("the progress dialog closes", progress.closed)
  check("success is reported", lastMessage():find("tune_advisor.applied", 1, true) ~= nil, lastMessage())
  check("the change is logged with its old value", #logged == 1 and logged[1].axis == 1
    and logged[1].changes[1].from == 120 and logged[1].changes[1].to == 96)
  check("Save is disabled once applied", saveEnabled == false)
end

print("An FC write whose change record fails is reported, and Save stays off")
do
  resetFc()
  openPage()
  pump()
  logFails = true
  applyNow()
  logFails = false
  check("the outcome says the record was not written", lastMessage():find("tune_advisor.applied_not_recorded", 1, true) ~= nil,
    lastMessage())
  check("Save stays off after the FC write", saveEnabled == false)
end

print("A tune changed since the flights is never overwritten")
do
  openPage()                      -- the same flights, but the FC holds F 96 now
  pump()
  local before = snapshot()
  local sent = applyNow()
  check("nothing is written", changedFields(before) == "" and not has(sent, 202) and not has(sent, EEPROM),
    table.concat(sent, ","))
  check("the pilot is told why", lastMessage():find("tune_advisor.err_changed", 1, true) ~= nil, lastMessage())
end

print("A profile switch during the reads stops it")
do
  resetFc()
  openPage()
  pump()
  local before = snapshot()
  local sent = applyNow(function(m)
    if m.command == 111 then
      session.pidProfile = 2
      subs["session.update"](session)
    end
  end)
  session.pidProfile = 1
  subs["session.update"](session)
  check("nothing is written", changedFields(before) == "" and not has(sent, EEPROM), table.concat(sent, ","))
  check("reported as changed settings", lastMessage():find("tune_advisor.err_changed", 1, true) ~= nil)
end

print("A failed or short read writes nothing")
do
  resetFc()
  openPage()
  pump()
  local before = snapshot()
  local sent = applyNow(function(m) if m.command == 111 then return "error" end end)
  check("a read error writes nothing", changedFields(before) == "" and not has(sent, 202), table.concat(sent, ","))
  check("a read error is reported", lastMessage():find("tune_advisor.err_read", 1, true) ~= nil, lastMessage())

  -- the codecs read a missing byte as 0: a short reply must not pass as a tune of zeros
  sent = applyNow(function(m) if m.command == 112 then return {105, 0, 45} end end)
  check("a short read writes nothing", changedFields(before) == "" and not has(sent, 202), table.concat(sent, ","))
  check("a short read is reported as a failed read", lastMessage():find("tune_advisor.err_read", 1, true) ~= nil,
    lastMessage())
end

-- Issue #2808: the FC writes into whichever profile is active when each write
-- arrives, so a switch between two writes must stop the rest
local function switchOn(command)
  return function(m)
    if m.command == command then fcProfile.pid = 2 end
  end
end

print("A profile switch between two writes stops before the next one")
do
  resetFc()
  openPage()
  pump()
  logged = {}
  local sent = applyNow(switchOn(202))
  fcProfile.pid = nil
  check("the next write and the commit are not sent", has(sent, 202) and not has(sent, 204)
    and not has(sent, EEPROM), table.concat(sent, ","))
  check("the pilot is told the profile changed while writing",
    lastMessage():find("tune_advisor.err_switched", 1, true) ~= nil, lastMessage())
  check("nothing is logged", #logged == 0)
end

print("A profile switch after the last write is never committed")
do
  resetFc()
  openPage()
  pump()
  local sent = applyNow(switchOn(204))
  fcProfile.pid = nil
  check("no EEPROM commit", has(sent, 204) and not has(sent, EEPROM), table.concat(sent, ","))
  check("reported as a switch while writing", lastMessage():find("tune_advisor.err_switched", 1, true) ~= nil,
    lastMessage())
end

print("A rate profile switch between two writes stops it too")
do
  resetFc()
  openPage()
  pump()
  local sent = applyNow(function(m) if m.command == 202 then fcProfile.rate = 2 end end)
  fcProfile.rate = nil
  check("the rates are not written to the other profile", not has(sent, 204) and not has(sent, EEPROM),
    table.concat(sent, ","))
end

print("A switch the telemetry has not shown yet writes nothing")
do
  resetFc()
  openPage()
  pump()
  local before = snapshot()
  fcProfile.pid = 2
  local sent = applyNow()
  fcProfile.pid = nil
  check("nothing is read or written", changedFields(before) == "" and not has(sent, 112)
    and not has(sent, EEPROM), table.concat(sent, ","))
  check("reported as changed settings", lastMessage():find("tune_advisor.err_changed", 1, true) ~= nil,
    lastMessage())
end

print("A profile switch during the reads, before telemetry shows it, writes nothing")
do
  resetFc()
  openPage()
  pump()
  local before = snapshot()
  local sent = applyNow(switchOn(111))
  fcProfile.pid = nil
  check("nothing is written", changedFields(before) == "" and not has(sent, 202) and not has(sent, EEPROM),
    table.concat(sent, ","))
  check("reported as changed settings", lastMessage():find("tune_advisor.err_changed", 1, true) ~= nil,
    lastMessage())
end

print("A status request that fails or is short writes nothing")
do
  resetFc()
  openPage()
  pump()
  local before = snapshot()
  local sent = applyNow(function(m) if m.command == STATUS then return "error" end end)
  check("a failed status writes nothing", changedFields(before) == "" and not has(sent, 202), table.concat(sent, ","))
  check("reported as a failed read", lastMessage():find("tune_advisor.err_read", 1, true) ~= nil, lastMessage())
  sent = applyNow(function(m) if m.command == STATUS then return {1, 2, 3} end end)
  check("a short status writes nothing", changedFields(before) == "" and not has(sent, 202), table.concat(sent, ","))
end

print("A profile switch during the read-back is not reported as confirmed")
do
  resetFc()
  openPage()
  pump()
  logged = {}
  local sent = applyNow(switchOn(EEPROM))
  fcProfile.pid = nil
  check("the commit was sent", has(sent, EEPROM), table.concat(sent, ","))
  check("reported as unconfirmed", lastMessage():find("tune_advisor.err_verify", 1, true) ~= nil, lastMessage())
end

-- The FC applies a write whose reply is then lost
local function applyWrite(m)
  local r = WRITE_TO_READ[m.command]
  local buf = {}
  for i, b in ipairs(m.payload) do buf[i] = b end
  fc[r] = codecs[r].decode(buf)
end

print("Each write leaves the queue once, and is resent after the profiles are checked again")
do
  resetFc()
  openPage()
  pump()
  local retries = {}
  local lost = false
  local sent = applyNow(function(m)
    if WRITE_TO_READ[m.command] then retries[#retries + 1] = m.maxRetries end
    if m.command == 202 and not lost then
      lost = true
      applyWrite(m)
      return "error"
    end
  end)
  local queueRetries = true
  for _, r in ipairs(retries) do if r ~= 0 then queueRetries = false end end
  check("the queue does not resend a write", #retries > 0 and queueRetries, #retries .. " writes")
  check("a lost reply is resent after a status check", table.concat(sent, ","):find("202,101,202,101,204", 1, true)
    ~= nil, table.concat(sent, ","))
  check("the Apply completes", lastMessage():find("tune_advisor.applied", 1, true) ~= nil, lastMessage())
end

print("A lost write reply followed by a profile switch does not reach the new profile")
do
  resetFc()
  openPage()
  pump()
  local writes = 0
  local sent = applyNow(function(m)
    if m.command == 202 then
      writes = writes + 1
      applyWrite(m)
      fcProfile.pid = 2
      return "error"
    end
  end)
  fcProfile.pid = nil
  check("the write is not resent, and nothing else is written", writes == 1 and not has(sent, 204)
    and not has(sent, EEPROM), table.concat(sent, ","))
  check("reported as a switch while writing", lastMessage():find("tune_advisor.err_switched", 1, true) ~= nil,
    lastMessage())
end

print("A write that keeps failing ends the Apply")
do
  resetFc()
  openPage()
  pump()
  local writes = 0
  local sent = applyNow(function(m) if m.command == 204 then writes = writes + 1 return "error" end end)
  check("tried a bounded number of times", writes == 6 and not has(sent, EEPROM), writes .. " attempts")
  check("reported as a failed write", lastMessage():find("tune_advisor.err_write", 1, true) ~= nil, lastMessage())
end

print("A failed write is never committed")
do
  resetFc()
  openPage()
  pump()
  logged = {}
  local sent = applyNow(function(m) if m.command == 204 then return "error" end end)
  check("no EEPROM commit after a failed write", not has(sent, EEPROM), table.concat(sent, ","))
  check("the failed write is reported", lastMessage():find("tune_advisor.err_write", 1, true) ~= nil, lastMessage())
  check("a write that was not acknowledged is not recorded", #logged == 0, #logged .. " recorded")
end

-- Issue #2837: the commit's answer can be lost after the FC stored the values,
-- and an armed FC refuses the commit but stores the values at the disarm. The
-- changes are recorded once every write was acknowledged, or the next advice
-- takes the advised values as the pilot's own.
print("A commit that is not confirmed still records the changes (issue #2837)")
do
  resetFc()
  openPage()
  pump()
  logged = {}
  readerSteps = 3                 -- the record takes three wakeups to read again
  local sent = applyNow(function(m) if m.command == EEPROM then return "error" end end)
  readerSteps = 1
  check("every write went out and the commit was asked", has(sent, 202) and has(sent, 204) and has(sent, EEPROM),
    table.concat(sent, ","))
  check("the failed commit is reported", lastMessage():find("tune_advisor.err_save", 1, true) ~= nil, lastMessage())
  check("the changes are recorded with their old values", #logged == 1 and logged[1].axis == 1
    and logged[1].changes[1].from == 120 and logged[1].changes[1].to == 96, #logged .. " recorded")
  -- The record is read again over the next wakeups. The advice is cleared
  -- while it is read, so Save stays off until the last step.
  check("the advice waits for the record to be read again", saveEnabled == false)
  wakeup()
  check("Save stays off while the record is read", saveEnabled == false)
  wakeup()
  check("Save stays off until the last step", saveEnabled == false)
  wakeup()
  check("Save comes back once the record is read: the advice is not marked as applied", saveEnabled == true)
end

-- The same window after a flight is saved while the page is open
print("Save waits while the flights are read again after a save")
do
  resetFc()
  openPage()
  pump()
  check("Save is enabled before the save", saveEnabled == true)
  readerSteps = 3
  subs["tune_history.saved"](session.mcuId)
  readerSteps = 1
  wakeup()                        -- the header's Save follows at the wakeup
  check("Save is off while the flights are read again", saveEnabled == false)
  wakeup()
  check("Save is still off before the last step", saveEnabled == false)
  wakeup()
  check("Save comes back once the flights are read", saveEnabled == true)
end

print("A capture during the Apply record read keeps the advice marked applied")
do
  local function screen()
    local shown = {}
    lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
    paintFn()
    lcd.drawText = nil
    return table.concat(shown, "\n")
  end
  resetFc()
  openPage()
  pump()
  logged = {}
  readerSteps = 3
  applyNow()
  check("(setup) the Apply's record read is still open", saveEnabled == false)
  subs["tune_history.state"]("reading")
  wakeup()
  check("the capture stops the read while it is reading", toolEnabled == false)
  readerSteps = 1
  subs["tune_history.state"]("idle")
  wakeup()
  check("the advice is still marked applied once the capture ends",
    screen():find("tune_advisor.applied)@", 1, true) ~= nil, screen())
  check("Save stays off after the capture", saveEnabled == false)
end

-- The Apply's own read of the record replaces the read the save started: it
-- must take over the flights too
print("A flight saved during an Apply is still read when the Apply ends first")
do
  resetFc()
  openPage()
  pump()
  applyNow(function(m)
    if m.command ~= EEPROM then return nil end
    readerSteps = 1000            -- this read is still open when the Apply ends
    subs["tune_history.saved"](session.mcuId)
    readerSteps = 1
    return "error"                -- not confirmed: the advice stays available
  end)
  wakeup()
  wakeup()
  check("the flights are read, and the advice is back", saveEnabled == true)
end

print("A commit refused while armed still records the changes (issue #2837)")
do
  resetFc()
  openPage()
  pump()
  logged = {}
  applyNow(function(m)
    if m.command == EEPROM then
      session.isArmed = true
      subs["session.update"](session)
      return "error"
    end
  end)
  check("the changes are recorded", #logged == 1, #logged .. " recorded")
  session.isArmed = false
  subs["session.update"](session)
end

print("A failed EEPROM commit is reported as not confirmed, armed or not (issue #2829)")
for _, armedAtCommit in ipairs({false, true}) do
  resetFc()
  session.isArmed = false
  openPage()
  pump()
  local sent = applyNow(function(m)
    if m.command == EEPROM then
      if armedAtCommit then session.isArmed = true subs["session.update"](session) end
      return "error"
    end
  end)
  session.isArmed = false
  subs["session.update"](session)
  local label = armedAtCommit and " (armed at the commit)" or ""
  check("the commit was sent" .. label, has(sent, EEPROM), table.concat(sent, ","))
  check("reported as a save not confirmed" .. label,
    lastMessage():find("tune_advisor.err_save", 1, true) ~= nil, lastMessage())
  check("not reported as nothing saved" .. label,
    lastMessage():find("tune_advisor.err_armed", 1, true) == nil, lastMessage())
end

print("A read-back that differs is reported")
do
  resetFc()
  openPage()
  pump()
  logged = {}
  local reads = 0
  applyNow(function(m)
    if m.command == 112 then
      reads = reads + 1
      if reads == 2 then return codecs[112].encode(fc[112]) end
    end
    if m.command == 202 then
      m.processReply(nil, {})     -- the FC acks but keeps its value
      return {}
    end
  end)
  check("reported as unconfirmed", lastMessage():find("tune_advisor.err_verify", 1, true) ~= nil, lastMessage())
  check("every write was acknowledged, so the changes are recorded (issue #2837)", #logged >= 1, #logged .. " recorded")
end

print("Armed or offline, Save is unavailable")
do
  resetFc()
  openPage()
  pump()
  session.isArmed = true
  subs["session.update"](session)
  pump()
  check("disabled while armed", saveEnabled == false)
  session.isArmed, session.connected = false, false
  subs["session.update"](session)
  pump()
  check("disabled while the link is down", saveEnabled == false)
  session.connected = true
end

print("Save waits until the active PID profile is known")
do
  session.pidProfile = nil
  resetFc()
  openPage()
  pump()
  check("no Apply while the PID profile is unknown", saveEnabled == false)
  session.pidProfile = 1
  subs["session.update"](session)
  pump()
  check("Save comes back once the PID profile is known", saveEnabled == true)
end

-- tasks/tune_history.lua reads the last flight for about 10 s after a disarm.
-- Advice and the erase button wait for it.
print("While the last flight is being read, Save and erase wait")
do
  resetFc()
  openPage()
  subs["tune_history.state"]("reading")
  pump()
  check("Save is disabled while reading", saveEnabled == false)
  check("erase is disabled while reading", toolEnabled == false)
  subs["tune_history.state"]("idle")
  pump()
  check("Save comes back once the flight is in", saveEnabled == true)
  check("erase comes back once the flight is in", toolEnabled == true)
  subs["tune_history.state"]("failed")
  pump()
  check("a failed read leaves Save available on the saved flights", saveEnabled == true)
end

print("F is never applied without its rates")
do
  -- Betaflight rates: the rate change can only be given as a percentage
  local BETAFLIGHT = requireModule("lib/rate_curve_scale.lua").RATE_TYPE_BETAFLIGHT
  resetFc()
  fc[111].rates_type = BETAFLIGHT
  flightRatesType = BETAFLIGHT
  openPage()
  pump()
  check("nothing to apply when the rates can only be a percentage", saveEnabled == false)
  flightRatesType = nil
end

-- Issue #2633: a heli oscillating with the stick centred also reads as
-- bounce-back after every stop, and the stop rule asked for more P.
print("A shaking axis gets less P and nothing else")
do
  resetFc()
  flightRollShake = 49            -- the issue log's roll
  logged = {}
  openPage()
  pump()
  local before = snapshot()
  local _, confirm = applyNow()
  local lines = 0
  for _ in confirm.message:gmatch("[^\n]+") do lines = lines + 1 end
  check("the confirm dialog lists P alone", lines == 2, confirm.message)
  check("roll P goes down one step", fc[112].roll_p == 58, "P " .. tostring(fc[112].roll_p))
  check("F and the rates are left for after the shake", changedFields(before) == "roll_p", changedFields(before))
  flightRollShake = 14            -- below the shake limit: F and its rates as before
  openPage()
  pump()
  _, confirm = applyNow()
  lines = 0
  for _ in confirm.message:gmatch("[^\n]+") do lines = lines + 1 end
  check("a calm axis gets its usual advice", lines == 4, confirm.message)
  flightRollShake = nil
end

-- Issue #2643: a shaking axis that gets no P step still names the shake; it
-- must not sit under "answers the stick as asked" with no reason for the shake
print("A shaking axis with no P step still gives the shake reason")
do
  resetFc()
  flightRollShake = 49
  -- P already at its floor: no P step. The response is on target and the
  -- collective is even, so the shake is the only reason and "answers as asked"
  -- would sit beside it on the base page.
  local even = {{gain = 1, count = 0}, {gain = 1, count = 0}, {gain = 1, count = 0}}
  flightRoll = {P = 1, ffGain = 1.0, collBands = even}
  openPage()
  pump()
  local shown = {}
  lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
  paintFn()
  lcd.drawText = nil
  local text = table.concat(shown, "\n")
  check("the shake is named in the reasons", text:find("why_shake_no_step_fmt", 1, true) ~= nil, text)
  check("the axis is not said to answer as asked", text:find("why_ok", 1, true) == nil, text)
  flightRollShake = nil
  flightRoll = nil
end

print("Advice past a setting's limit is not given")
do
  -- Max rate 220: F 120 -> 96 would need it at 275, past the FC's 255
  resetFc()
  fc[111].rates_1 = 220
  flightRoll = {sRate = 220}
  openPage()
  pump()
  check("neither F nor the rates are offered", saveEnabled == false)
  flightRoll = nil
end

-- Issue #2756: Actual keeps rc_rate and srate at 200 (fc/rc_rates.c
-- ratesSettingLimits), not at the byte's 255. The firmware trims a larger value
-- on the next EEPROM write, so the advice must not offer it.
print("Actual's rate ceiling is the firmware's 200, not the byte's 255")
do
  -- srate 190: F 120 -> 96 needs it at 238, past 200 but within the byte
  resetFc()
  fc[111].rates_1 = 190
  flightRoll = {sRate = 190}
  openPage()
  pump()
  check("F and srate are not offered past Actual's srate limit of 200", saveEnabled == false)
  flightRoll = nil

  -- control: srate 150 needs 188, within 200, so the same advice is offered
  resetFc()
  fc[111].rates_1 = 150
  flightRoll = {sRate = 150}
  openPage()
  pump()
  check("the same advice is offered while srate stays within 200", saveEnabled == true)
  flightRoll = nil

  -- rc rate 170: the same 1.25 step needs 212, past Actual's rc_rate limit of 200
  resetFc()
  fc[111].rcRates_1 = 170
  flightRoll = {rcRate = 170}
  openPage()
  pump()
  check("F and rc rate are not offered past Actual's rc_rate limit of 200", saveEnabled == false)
  flightRoll = nil
end

-- The same ceiling per rates_type (RAW_LIMITS in lib/rate_curve_scale.lua, from
-- fc/rc_rates.c ratesSettingLimits): Quick's srate and Rotorflight's rc rate also stop at 200.
print("Quick's srate and Rotorflight's rc rate also stop at the firmware's 200")
do
  local rateCurveScale = requireModule("lib/rate_curve_scale.lua")

  -- Quick: srate 190 -> 238 for the same 1.25 step, past 200
  resetFc()
  fc[111].rates_type = rateCurveScale.RATE_TYPE_QUICK
  flightRatesType = rateCurveScale.RATE_TYPE_QUICK
  fc[111].rates_1 = 190
  flightRoll = {sRate = 190}
  openPage()
  pump()
  check("Quick: F and srate are not offered past its srate limit of 200", saveEnabled == false)
  flightRoll = nil
  flightRatesType = nil

  -- control: Quick srate 150 -> 188 stays within 200, so the advice is offered
  resetFc()
  fc[111].rates_type = rateCurveScale.RATE_TYPE_QUICK
  flightRatesType = rateCurveScale.RATE_TYPE_QUICK
  fc[111].rates_1 = 150
  flightRoll = {sRate = 150}
  openPage()
  pump()
  check("Quick: the same advice is offered while srate stays within 200", saveEnabled == true)
  flightRoll = nil
  flightRatesType = nil

  -- Rotorflight: rc rate 170 -> 212 for the same 1.25 step, past its rc rate limit of 200
  resetFc()
  fc[111].rates_type = rateCurveScale.RATE_TYPE_ROTORFLIGHT
  flightRatesType = rateCurveScale.RATE_TYPE_ROTORFLIGHT
  fc[111].rcRates_1 = 170
  flightRoll = {rcRate = 170}
  openPage()
  pump()
  check("Rotorflight: F and rc rate are not offered past its rc rate limit of 200", saveEnabled == false)
  flightRoll = nil
  flightRatesType = nil

  -- control: Rotorflight rc rate 150 -> 188 stays within 200, so the advice is offered
  resetFc()
  fc[111].rates_type = rateCurveScale.RATE_TYPE_ROTORFLIGHT
  flightRatesType = rateCurveScale.RATE_TYPE_ROTORFLIGHT
  fc[111].rcRates_1 = 150
  flightRoll = {rcRate = 150}
  openPage()
  pump()
  check("Rotorflight: the same advice is offered while rc rate stays within 200", saveEnabled == true)
  flightRoll = nil
  flightRatesType = nil
end

print("With no flight saved, the page says so instead of the too-little-data advice")
do
  resetFc()
  noFlights = true
  openPage()
  pump()
  local shown = {}
  lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
  paintFn()
  lcd.drawText = nil
  local text = table.concat(shown, "\n")
  check("Flight data says no flight is saved", text:find("tune_advisor.no_flight)@", 1, true) ~= nil, text)
  check("the reason to fly is given", text:find("tune_advisor.no_flight_hint)@", 1, true) ~= nil, text)
  check("no 0/5 flight count is shown", text:find("tune_advisor.data_flights_fmt)@", 1, true) == nil, text)
  check("no too-little-data response is given", text:find("tune_advisor.resp_more_fmt)@", 1, true) == nil, text)
  check("Save stays disabled", saveEnabled == false)
  noFlights = false
end

print("Erasing the saved flights on the open page drops the advice and the pending changes")
do
  resetFc()
  openPage()
  pump()
  local function paintText()
    local shown = {}
    lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
    paintFn()
    lcd.drawText = nil
    return table.concat(shown, "\n")
  end
  -- The fixture gives advice with a change to write: the test starts from that state
  check("before the erase, the advice has a change to save", saveEnabled == true and paintText():find("tune_advisor.act_f_fmt)@", 1, true) ~= nil)

  -- The erase: the saved flights go, then the page reloads them (no flights left)
  local erased = false
  tuneHistory.erase = function() erased = true; noFlights = true end
  onTool()
  local confirm = dialogs[#dialogs]
  confirm.buttons[1].action()
  pump()
  check("the erase reached the saved flights", erased)

  local text = paintText()
  check("no advice is left on the page", text:find("tune_advisor.act_f_fmt)@", 1, true) == nil, text)
  check("the page says no flight is saved", text:find("tune_advisor.no_flight)@", 1, true) ~= nil, text)
  check("Save is disabled, nothing is left to write", saveEnabled == false)
  noFlights = false
end

print("A flight the FC holds but the radio did not read is not met with a hint to fly again")
do
  local function paintText()
    local shown = {}
    lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
    paintFn()
    lcd.drawText = nil
    return table.concat(shown, "\n")
  end
  resetFc()
  noFlights = true
  openPage()
  pump()
  for _, state in ipairs({"unread", "failed"}) do
    subs["tune_history.state"](state)
    pump()
    local text = paintText()
    check(state .. ": the last flight is said to be not read", text:find("tune_advisor.not_read)@", 1, true) ~= nil, text)
    check(state .. ": no fly-again hint", text:find("tune_advisor.no_flight_hint)@", 1, true) == nil, text)
    check(state .. ": Flight data still says no flight is saved", text:find("tune_advisor.no_flight)@", 1, true) ~= nil, text)
  end
  subs["tune_history.state"]("idle")
  pump()
  check("idle again: the fly-again hint is back", paintText():find("tune_advisor.no_flight_hint)@", 1, true) ~= nil)
  noFlights = false
end

print("A flight the FC holds but the radio did not read is said so over saved flights too")
do
  resetFc()
  noFlights = false
  openPage()
  pump()
  subs["tune_history.state"]("unread")
  pump()
  local shown = {}
  lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
  paintFn()
  lcd.drawText = nil
  local text = table.concat(shown, "\n")
  check("the last flight is said to be not read", text:find("tune_advisor.not_read)@", 1, true) ~= nil, text)
  check("the saved flights are still shown", text:find("tune_advisor.data_flights_fmt)@", 1, true) ~= nil, text)
  subs["tune_history.state"]("idle")
  pump()
end

print("A full-stick rate cut is limited to one step")
do
  -- The response matches, but full stick reaches 100 of the 240 deg/s asked:
  -- the rates come down 20%, not to 100
  resetFc()
  flightRoll = {ffGain = 1.0, fullCount = 200, fullSatCount = 200, fullMaxRate = 100}
  openPage()
  pump()
  applyNow()
  check("the rates drop by 20%", fc[111].rcRates_1 == 14 and fc[111].rates_1 == 19,
    tostring(fc[111].rcRates_1) .. "/" .. tostring(fc[111].rates_1))
  check("F is left alone", fc[112].roll_f == 120, tostring(fc[112].roll_f))
  flightRoll = nil
end

print("F is not offered when its rates round back to the same values")
do
  -- Centre sensitivity 1 and max rate 0: x1.25 rounds to 1 and 0 again
  resetFc()
  flightRoll = {rcRate = 1, sRate = 0}
  openPage()
  pump()
  check("no F change without a rate change", saveEnabled == false)
  flightRoll = nil
end

print("F and the rates it moves stay within reach of the pilot's own values (issue #2788)")
do
  -- The fixture's roll runs hot: F 120 -> 96, with its rates raised by 120 / 96
  local function shown()
    local out = {}
    lcd.drawText = function(_, _, text) out[#out + 1] = tostring(text) end
    paintFn()
    lcd.drawText = nil
    return table.concat(out, "\n")
  end

  -- The page already lowered the pilot's F 200 twice: 96 would be past 60% of 200
  resetFc()
  changeLog = {{axis = 1, key = "F", from = 200, to = 160, pidProfile = 1},
    {axis = 1, key = "F", from = 160, to = 120, pidProfile = 1}}
  openPage()
  pump()
  local text = shown()
  check("no F step past 60% of the pilot's own F", saveEnabled == false
    and text:find("act_f_fmt", 1, true) == nil, tostring(saveEnabled))
  check("the reasons say how far F already is", text:find("why_f_below_fmt", 1, true) ~= nil, text)

  -- Within the bound: own F 150, 96 is 64% of it
  resetFc()
  changeLog = {{axis = 1, key = "F", from = 150, to = 120, pidProfile = 1}}
  openPage()
  pump()
  check("an F step within the bound is given", saveEnabled == true and shown():find("act_f_fmt", 1, true) ~= nil)

  -- A step back toward the pilot's own value is never held back
  resetFc()
  changeLog = {{axis = 1, key = "F", from = 50, to = 120, pidProfile = 1}}
  openPage()
  pump()
  check("a step back toward the pilot's own F is given", saveEnabled == true)

  -- The rates: the page raised the pilot's rc rate 12 to 18; 23 would be past 167% of 12
  resetFc()
  changeLog = {{axis = 1, key = "rcRate", from = 12, to = 18, pidProfile = 1}}
  openPage()
  pump()
  text = shown()
  check("no F step whose rates go past 167% of the pilot's own", saveEnabled == false, tostring(saveEnabled))
  check("the reasons say how far the rates already are", text:find("why_rates_above_fmt", 1, true) ~= nil, text)
  changeLog = {}
end

print("P is raised at most 50% above the pilot's own P")
do
  -- The response matches and stops bounce back 20% with no I-term push: more P
  local bouncy = {ffGain = 1.0, fullCount = 0, releases = 20, meanRebound = 0.2, meanIterm = 0}

  resetFc()
  flightRoll = bouncy
  changeLog = {}
  openPage()
  pump()
  local before = snapshot()
  applyNow()
  check("with no Apply record, P 70 -> 84", fc[112].roll_p == 84 and changedFields(before) == "roll_p",
    tostring(fc[112].roll_p) .. " " .. changedFields(before))

  -- The page raised the pilot's 50 twice already: 84 would be past 75
  resetFc()
  changeLog = {{axis = 1, key = "P", from = 50, to = 60, pidProfile = 1},
    {axis = 2, key = "P", from = 50, to = 60, pidProfile = 1},
    {axis = 1, key = "P", from = 60, to = 70, pidProfile = 1}}
  openPage()
  pump()
  check("no more P past 1.5x the pilot's own", saveEnabled == false)

  -- The pilot set 70 by hand after the page's 50 -> 60: 70 is the pilot's own
  resetFc()
  changeLog = {{axis = 1, key = "P", from = 50, to = 60, pidProfile = 1}}
  openPage()
  pump()
  check("a P set by hand starts again from that P", saveEnabled == true)
  changeLog = {}
  flightRoll = nil
end

print("pilotValue follows only an unbroken chain of Apply changes")
do
  local log = {{axis = 1, key = "P", from = 40, to = 48, pidProfile = 0},
    {axis = 1, key = "F", from = 100, to = 80, pidProfile = 0},
    {axis = 1, key = "P", from = 48, to = 58, pidProfile = 0}}
  check("follows the chain back", tuneHistory.pilotValue(log, 1, "P", 58, 0) == 40)
  check("a different current value is the pilot's", tuneHistory.pilotValue(log, 1, "P", 65, 0) == 65)
  check("another axis is not followed", tuneHistory.pilotValue(log, 2, "P", 58, 0) == 58)
  check("another PID profile is not followed", tuneHistory.pilotValue(log, 1, "P", 58, 1) == 58)
  check("no record: the current value", tuneHistory.pilotValue({}, 1, "P", 58, 0) == 58)
end

print("Advice refreshes when the PID profile changes on the same aircraft")
do
  resetFc()
  flightRoll = {ffGain = 1.0, fullCount = 0, releases = 20, meanRebound = 0.2, meanIterm = 0}
  changeLog = {
    {axis = 1, key = "P", from = 50, to = 60, pidProfile = 1},
    {axis = 2, key = "P", from = 50, to = 60, pidProfile = 1},
    {axis = 1, key = "P", from = 60, to = 70, pidProfile = 1},
  }
  session.pidProfile = 1
  openPage()
  pump()
  check("the current profile's 1.5x P cap blocks another increase", saveEnabled == false)

  session.pidProfile = 2
  subs["session.update"](session)
  pump()
  check("same-aircraft profile change refreshes the P cap", saveEnabled == true)

  -- Flown on one profile, landed on another: its advice is not for the active one
  local function shown()
    local out = {}
    lcd.drawText = function(_, _, text) out[#out + 1] = tostring(text) end
    paintFn()
    lcd.drawText = function() end
    return table.concat(out, "\n")
  end
  local OTHER, HINT = "tune_advisor.other_profile_fmt", "tune_advisor.apply_hint"
  flightAxisFields[1] = {pidProfile = 2, rateProfile = 1}
  openPage()
  pump()
  check("(control) the flown profile active: Save is on", saveEnabled == true
    and shown():find(OTHER, 1, true) == nil and shown():find(HINT, 1, true) ~= nil)
  session.pidProfile = 1
  subs["session.update"](session)
  pump()
  check("another PID profile active: Save is off and the page names the one to switch to", saveEnabled == false
    and shown():find(OTHER, 1, true) ~= nil and shown():find(HINT, 1, true) == nil, shown())
  session.pidProfile, session.rateProfile = 2, 2
  subs["session.update"](session)
  pump()
  check("another rate profile active: the same", saveEnabled == false and shown():find(OTHER, 1, true) ~= nil)
  session.rateProfile = 1
  subs["session.update"](session)
  pump()
  check("switched back: Save is on again", saveEnabled == true and shown():find(OTHER, 1, true) == nil)
  -- The pilot's own P is the flown profile's, whatever profile is active
  flightAxisFields[1] = {pidProfile = 1, rateProfile = 1}
  openPage()
  pump()
  check("the P cap is the flown profile's: no P step to name a profile for", saveEnabled == false
    and shown():find(OTHER, 1, true) == nil)
  flightAxisFields[1] = nil

  -- No rate profile in the telemetry, and the flight names rate profile 2: Save stays
  -- on, so Apply must hold the FC to rate profile 2, not take whichever is active
  -- (pull request #2860)
  flightAxisFields[1] = {pidProfile = 2, rateProfile = 2}
  session.pidProfile, session.rateProfile = 2, nil
  fcProfile.rate = 1
  resetFc()
  openPage()
  pump()
  local before = snapshot()
  local sent = applyNow()
  check("rate telemetry missing, the FC on another rate profile: nothing is written",
    sent ~= nil and changedFields(before) == "" and not has(sent, 202) and not has(sent, EEPROM),
    sent and table.concat(sent, ",") or "no Apply")
  check("reported as changed settings", lastMessage():find("tune_advisor.err_changed", 1, true) ~= nil, lastMessage())
  fcProfile.rate = 2
  resetFc()
  openPage()
  pump()
  sent = applyNow()
  check("(control) the FC on the flown rate profile: the Apply is committed",
    sent ~= nil and has(sent, EEPROM), sent and table.concat(sent, ",") or "no Apply")
  fcProfile.rate = nil
  resetFc()

  -- A profile neither the flight nor the telemetry knows is not named, and does not
  -- stop the page (a nil PID profile reached string.format)
  local OTHER_PID, OTHER_RATE = "tune_advisor.other_pid_fmt", "tune_advisor.other_rate_fmt"
  local savedLog = changeLog
  changeLog = {}
  flightAxisFields[1] = {pidProfile = 0, rateProfile = 2}
  session.pidProfile, session.rateProfile = nil, 1
  local ok, err = pcall(function() openPage(); pump() end)
  check("PID profile unknown, another rate profile active: the page opens", ok, err)
  check("and names only the rate profile to switch to", ok and saveEnabled == false
    and shown():find(OTHER_RATE, 1, true) ~= nil and shown():find(OTHER, 1, true) == nil, ok and shown())
  flightAxisFields[1] = {pidProfile = 2, rateProfile = 0}
  session.pidProfile, session.rateProfile = 1, nil
  ok, err = pcall(function() openPage(); pump() end)
  check("rate profile unknown, another PID profile active: only the PID profile is named", ok and saveEnabled == false
    and shown():find(OTHER_PID, 1, true) ~= nil and shown():find(OTHER, 1, true) == nil, ok and shown() or err)
  flightAxisFields[1] = nil
  session.rateProfile = 1
  changeLog = savedLog

  session.pidProfile = 1
  flightRoll = nil
  changeLog = {}
end

-- What the page paints: the advice reasons and actions, by their i18n keys
local function paintText()
  local shown = {}
  lcd.drawText = function(_, _, text) shown[#shown + 1] = tostring(text) end
  paintFn()
  lcd.drawText = nil
  return table.concat(shown, "\n")
end

print("Polar cyclic: roll gets no F advice (issue #2639)")
do
  resetFc()
  flightAxisFields[1] = {polar = 1}
  openPage()
  pump()
  check("no F or rate change is offered on roll", saveEnabled == false)
  check("the reason names the Cyclic rates", paintText():find("why_polar", 1, true) ~= nil)
  flightAxisFields[1] = nil
end

print("Polar cyclic: roll's full-stick cut is advised on, and written to, the Cyclic rates (issue #2639)")
do
  resetFc()
  -- The FC is on polar cyclic too, as the flights say: Apply holds the FC to the tune they show
  fc[111].cyclic_polarity = 1
  flightAxisFields[1] = {polar = 1}
  flightRoll = {ffGain = 1.0, fullCount = 200, fullSatCount = 200, fullMaxRate = 100}
  openPage()
  pump()
  -- The base flight still gets a P step from its rebound, so only the rate lines count here
  local text = paintText()
  check("the full-stick rate is cut", text:find("act_rate_fmt", 1, true) ~= nil, text)
  check("the reason names the Cyclic rates", text:find("why_polar", 1, true) ~= nil, text)
  -- The cut is the Cyclic (pitch) rates: roll's own rate bytes stay as they are
  local before = snapshot()
  applyNow()
  -- roll_p is the P step from the rebound on the same flight, as above
  check("the write holds the Cyclic rates, not roll's", changedFields(before) == "rates_2,rcRates_2,roll_p",
    changedFields(before))
  check("roll's own rates are untouched", fc[111].rcRates_1 == before[111].rcRates_1 and fc[111].rates_1 == before[111].rates_1,
    tostring(fc[111].rcRates_1) .. "/" .. tostring(fc[111].rates_1))
  flightAxisFields[1] = nil
  flightRoll = nil
end

print("A cyclic ring below 100% caps the rate asked at full stick (issue #2640)")
do
  -- Actual rates: the curve asks for 240 deg/s; a 50% ring caps that at 120,
  -- so 100 deg/s is no shortfall
  resetFc()
  flightRoll = {ffGain = 1.0, fullCount = 200, fullSatCount = 200, fullMaxRate = 100, ring = 50}
  openPage()
  pump()
  local text = paintText()
  check("100 deg/s is not short of the 120 the ring allows", text:find("act_rate_fmt", 1, true) == nil, text)
  check("no full-stick reason is given", text:find("why_full_fmt", 1, true) == nil, text)
  -- control: ring 0 is no limit in the firmware, so the same 100 deg/s is a shortfall
  flightRoll = {ffGain = 1.0, fullCount = 200, fullSatCount = 200, fullMaxRate = 100, ring = 0}
  openPage()
  pump()
  check("with no ring limit the rates are cut", paintText():find("act_rate_fmt", 1, true) ~= nil)
  flightRoll = nil
end

print("A ring that caps the rate asked says so, next to the full-stick reason (issue #2640)")
do
  -- Ring 50 asks 120 deg/s; the heli tops out at 50, so the rates are cut, and the
  -- reason names the ring as well as the capped number
  resetFc()
  flightRoll = {ffGain = 1.0, fullCount = 200, fullSatCount = 200, fullMaxRate = 50, ring = 50}
  openPage()
  pump()
  local text = paintText()
  check("the rates are cut toward the ring's limit", text:find("act_rate_fmt", 1, true) ~= nil, text)
  check("the reason names the ring", text:find("why_ring_fmt", 1, true) ~= nil, text)
  check("the full-stick reason is still given", text:find("why_full_fmt", 1, true) ~= nil, text)
  -- control: with no ring limit there is no ring reason
  flightRoll = {ffGain = 1.0, fullCount = 200, fullSatCount = 200, fullMaxRate = 50, ring = 0}
  openPage()
  pump()
  check("with no ring limit no ring reason is given", paintText():find("why_ring_fmt", 1, true) == nil)
  flightRoll = nil
end

print("Polar cyclic: roll's stops get no F-first reason (issue #2639)")
do
  -- Relax off on roll, so the cut-off branch is out and the stops reach the F branch
  resetFc()
  -- F set and feed-forward off (gain 1.3): only then do the stops reach the F branch
  flightAxisFields[1] = {polar = 1, relaxType = 0, F = 120}
  -- meanIterm stays under the push: no relief reason, so the 3 reasons are not full
  flightRoll = {ffGain = 1.3, releases = 20, meanRebound = 0.2, meanIterm = 0.01}   -- F off: too hot
  openPage()
  pump()
  local text = paintText()
  check("no F-first reason on roll under polar", text:find("why_fix_f_fmt", 1, true) == nil, text)
  check("the reason names the Cyclic rates", text:find("why_polar", 1, true) ~= nil, text)
  check("no change is offered on roll under polar", saveEnabled == false)
  -- control: polar off, the same stops say fix F first
  flightAxisFields[1] = {polar = 0, relaxType = 0, F = 120}
  openPage()
  pump()
  local control = paintText()
  check("with polar off the F-first reason is given", control:find("why_fix_f_fmt", 1, true) ~= nil, control)
  flightAxisFields[1] = nil
  flightRoll = nil
end

print("I-term relax off on an axis: no relax cut-off there (issue #2642)")
do
  resetFc()
  flightAxisFields[1] = {relaxType = 0}   -- OFF: relax acts on no axis
  flightRoll = {ffGain = 1.0, releases = 20, meanRebound = 0.2, meanIterm = 0.05}
  openPage()
  pump()
  local text = paintText()
  check("the reason says I-term relax does not act on this axis", text:find("why_relief_off", 1, true) ~= nil, text)
  check("no relax cut-off is offered", text:find("act_relax_fmt", 1, true) == nil, text)
  flightAxisFields[1] = nil
  flightRoll = nil
end

print("I-term relax on the axis: the cut-off is still offered (issue #2642)")
do
  resetFc()
  flightRoll = {ffGain = 1.0, releases = 20, meanRebound = 0.2, meanIterm = 0.05}
  openPage()
  pump()
  check("the cut-off is offered with relax on RPY", paintText():find("act_relax_fmt", 1, true) ~= nil)
  flightRoll = nil
end

print("Apply does not write a flight's advice onto another relax type (issue #2642)")
do
  resetFc()
  flightAxisFields[1] = {relaxType = 1}   -- flown on RP; the FC holds RPY
  openPage()
  pump()
  local before = snapshot()
  local sent = applyNow()
  check("nothing is written", changedFields(before) == "" and not has(sent, 202) and not has(sent, EEPROM),
    table.concat(sent, ","))
  check("the pilot is told the tune changed", lastMessage():find("tune_advisor.err_changed", 1, true) ~= nil,
    lastMessage())
  flightAxisFields[1] = nil
end

-- A form focus call made while a dialog is open moves focus to the page
-- behind it: on a radio without a touch screen (X14) the dialog's buttons
-- can then not be reached, and Enter presses Save under it.
do
  local behind, before = 0, 0
  for i = 3, #uiOrder do
    local a, b, c = uiOrder[i - 2], uiOrder[i - 1], uiOrder[i]
    if a == "close" and b == "dialog" and c == "focus" then behind = behind + 1 end
    if a == "close" and b == "focus" and c == "dialog" then before = before + 1 end
  end
  check("the outcome dialog opens after the page is refocused, not before", behind == 0 and before > 0,
    behind .. " refocused behind the dialog, " .. before .. " before it")
end

print()
print(string.format("%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
