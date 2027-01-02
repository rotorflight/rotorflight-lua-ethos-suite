-- Behaviour check for the Select Profile page: a refused profile write is reported and keeps the
-- Save button lit (#2498); only the profile the pilot changed is written (#3058); and the page
-- follows the transmitter for the profile the pilot has not changed, without undoing a save (#3077).
--
-- Run it:
--     lua5.4 bin/profile_select/verify_profile_select.lua
--
-- What it drives, and why:
--   * The real src/rfsuite/app/pages/profile_select.lua, the real bus and the real
--     lib/msp_select_profile.lua and lib/mspcodec.lua. The status read, the progress
--     dialog and the header are stubs. The FC's answer to each write is given by the
--     scenario: processReply() on success, errorHandler() on refusal.
--   * os.clock is a clock the scenario moves on, for the window in which a saved profile may
--     still come back from the session with its old value.
--   * A refused rate write, or a refused PID write after the rate write was accepted, must
--     show the save-failed dialog. After a refusal the Save button stays lit.
--   * A write the FC accepted is not written again after a later refusal.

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

local function resolvePath(name)
  local f = io.open(name, "r")
  if f then f:close() return name end
  return SUITE .. "/" .. name
end

local realLoadfile = loadfile
loadfile = function(path, mode, env)
  if type(path) == "string" then path = resolvePath(path) end
  if env ~= nil then return realLoadfile(path, mode, env)
  elseif mode ~= nil then return realLoadfile(path, mode)
  else return realLoadfile(path) end
end

local function requireModule(name)
  local key = "rfsuite." .. name:gsub("%.lua$", ""):gsub("/", ".")
  local cached = package.loaded[key]
  if cached ~= nil then return cached end
  local chunk, err = loadfile(resolvePath(name))
  if not chunk then error(err) end
  local ok, result = pcall(chunk)
  if not ok then error(result) end
  package.loaded[key] = (result == nil) and true or result
  return package.loaded[key]
end
package.loaded["rfsuite.lib.require"] = requireModule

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

local function anything()
  local t = {}
  return setmetatable(t, {
    __index = function() return function() return anything() end end,
    __call = function() return anything() end,
  })
end

-- ---------------------------------------------------------------------------
-- Stubs
-- ---------------------------------------------------------------------------

-- The page's clock: a window is over once the scenario moves this on.
local clock = 0
os.clock = function() return clock end

lcd = anything()
system = anything()

local dialogs = {}
local choiceSetters = {}
local clears = 0
form = anything()
form.clear = function() clears = clears + 1 end
form.addLine = function() return anything() end
form.addChoiceField = function(_, _, _, getter, setter)
  choiceSetters[#choiceSetters + 1] = {get = getter, set = setter}
  return anything()
end
-- The real form returns the dialog's handle; the page keeps it while the question is open.
form.openDialog = function(opts)
  dialogs[#dialogs + 1] = opts
  return {value = function() end, close = function() end}
end

local headerOpts = nil
local saveEnabledCalls = {}
local headerHandle = anything()
headerHandle.setSaveEnabled = function(v) saveEnabledCalls[#saveEnabledCalls + 1] = v end
package.loaded["rfsuite.app.header"] = {build = function(_, opts) headerOpts = opts; return headerHandle end}
package.loaded["rfsuite.app.close_key"] = {shouldHandleClose = function() return true end}
package.loaded["rfsuite.app.progress_dialog"] = {open = function() return {value = function() end, close = function() end} end}

-- The status read: the page takes its state from the reply.
local statusRead = nil
package.loaded["rfsuite.lib.msp_status"] = {
  buildReadMessage = function(onOk, onErr)
    statusRead = {
      processReply = function()
        onOk({pid_profile_count = 3, control_rate_profile_count = 3,
              current_pid_profile_index = 0, current_control_rate_profile_index = 0})
      end,
      errorHandler = onErr,
    }
    return statusRead
  end,
}

local bus = requireModule("lib/bus.lua")
local writes = {}   -- every msp.request the page publishes, in order
bus.subscribe("msp.request", function(message) writes[#writes + 1] = message end)

local page = requireModule("app/pages/profile_select.lua")

-- ---------------------------------------------------------------------------
-- Scenario helpers
-- ---------------------------------------------------------------------------

local wakeupHandler = nil
local function open()
  dialogs, saveEnabledCalls, writes, choiceSetters = {}, {}, {}, {}
  headerOpts, wakeupHandler = nil, nil
  page.open({
    onBack = function() end,
    setWakeupHandler = function(fn) wakeupHandler = fn end,
  })
  statusRead.processReply()                   -- the FC answers the status read
  if wakeupHandler then wakeupHandler() end   -- renders the page
end

local function choose(index)
  choiceSetters[2].set(index)                 -- the rate field is the second choice field
end

local function pressSave()
  headerOpts.onSave()                         -- Save
  local confirm = dialogs[#dialogs]
  if confirm and confirm.buttons then confirm.buttons[1].action() end  -- confirm
end

local function failureDialogOpened()
  for _, d in ipairs(dialogs) do
    if d.title == "@i18n(app.msg_save_failed_title)@" and d.message == "@i18n(app.msg_save_failed_body)@" then
      return true
    end
  end
  return false
end

local function lastSaveEnabled()
  return saveEnabledCalls[#saveEnabledCalls]
end

-- ---------------------------------------------------------------------------
-- 1. A refused rate write is reported and the button stays lit
-- ---------------------------------------------------------------------------

print("refused rate write")
open()
choose(1)                                     -- a real change: rate profile 0 -> 1
pressSave()
local rateWrite = writes[#writes]
rateWrite.errorHandler()                      -- the FC refuses the rate write
check("a refused rate write shows the save-failed dialog", failureDialogOpened())
check("a refused rate write keeps the Save button lit", lastSaveEnabled() == true,
      tostring(lastSaveEnabled()))
local before = #writes
pressSave()
check("after a refusal a second attempt is written again", #writes > before,
      "writes=" .. #writes .. " before=" .. before)

-- ---------------------------------------------------------------------------
-- 2. A refused PID write, after the rate write was accepted, is reported
-- ---------------------------------------------------------------------------

print("refused PID write")
open()
choiceSetters[1].set(1)                       -- the PID profile changes too: only changed profiles are written (#3058)
choose(2)
pressSave()
writes[#writes].processReply()                -- rate write accepted
local pidWrite = writes[#writes]
pidWrite.errorHandler()                       -- PID write refused
check("a refused PID write shows the save-failed dialog", failureDialogOpened())
check("a refused PID write keeps the Save button lit", lastSaveEnabled() == true,
      tostring(lastSaveEnabled()))

-- ---------------------------------------------------------------------------
-- 3. An accepted rate write is not written again after a refused PID write (#3077)
-- ---------------------------------------------------------------------------

print("accepted rate write, refused PID write, second attempt")
open()
choose(1)                                     -- rate profile 0 -> 1
choiceSetters[1].set(1)                       -- PID profile 0 -> 1
pressSave()
writes[#writes].processReply()                -- the rate write is accepted
writes[#writes].errorHandler()                -- the PID write is refused
local base3 = #writes
pressSave()
local again = #writes - base3
check("the second attempt writes only the PID profile the FC refused",
      again == 1 and writes[#writes].payload[1] == 1,
      "writes=" .. again .. " last=" .. tostring(writes[#writes] and writes[#writes].payload and writes[#writes].payload[1]))

-- ---------------------------------------------------------------------------
-- 4. The profile the pilot changed is written, and only that one (#3058)
-- ---------------------------------------------------------------------------

print("profile switched on the transmitter")
open()
local base = #writes                          -- the status read is not a write
bus.publish("session.update", {pidProfile = 1, rateProfile = 3})   -- the transmitter moved the rate profile to 3
choiceSetters[1].set(1)                       -- the pilot chooses PID profile 2
pressSave()
local written = #writes - base
check("only the changed PID profile is written", written == 1 and writes[#writes].payload[1] == 1,
      "writes=" .. written .. " last=" .. tostring(writes[#writes].payload and writes[#writes].payload[1]))
writes[#writes].processReply()
check("after the save the page follows the transmitter's rate profile", choiceSetters[2].get() == 2,
      "rate shown " .. tostring(choiceSetters[2].get()))

print("profile the pilot changed stays his choice")
open()
local base2 = #writes
choose(2)                                     -- the pilot chooses rate profile 3
bus.publish("session.update", {pidProfile = 1, rateProfile = 1})   -- the transmitter moves it to 1
pressSave()
local written2 = #writes - base2
check("a rate profile the pilot changed is still written as he chose it",
      written2 == 1 and writes[#writes].payload[1] == 128 + 2,
      "writes=" .. written2 .. " last=" .. tostring(writes[#writes].payload and writes[#writes].payload[1]))
writes[#writes].processReply()
check("no other profile is written after the pilot's rate profile is accepted",
      #writes - base2 == 1, "writes=" .. (#writes - base2))

-- ---------------------------------------------------------------------------
-- 5. Telemetry that still shows the profile from before a save does not move the page back (#3077)
-- ---------------------------------------------------------------------------

print("telemetry still shows the profile from before the save")
open()
clock = 100
choiceSetters[1].set(1)                       -- PID profile 0 -> 1
pressSave()
writes[#writes].processReply()                -- accepted
bus.publish("session.update", {pidProfile = 1, rateProfile = 1})   -- the session still shows PID profile 0
check("a session value from before the save does not move the page back", choiceSetters[1].get() == 1,
      "PID shown " .. tostring(choiceSetters[1].get()))
bus.publish("session.update", {pidProfile = 2, rateProfile = 1})   -- the session catches up
check("the session catching up keeps the saved profile", choiceSetters[1].get() == 1,
      "PID shown " .. tostring(choiceSetters[1].get()))
clock = 200                                   -- past the window
bus.publish("session.update", {pidProfile = 1, rateProfile = 1})   -- the transmitter switches back to 0
check("after the window the page follows the transmitter again", choiceSetters[1].get() == 0,
      "PID shown " .. tostring(choiceSetters[1].get()))

-- ---------------------------------------------------------------------------
-- 6. A transmitter switch during the save is followed once the save is done (#3077)
-- ---------------------------------------------------------------------------

print("the transmitter switches during the save")
open()
choose(1)                                     -- rate profile 0 -> 1; only the rate is written
pressSave()
bus.publish("session.update", {pidProfile = 3, rateProfile = 2})   -- during the save: PID profile moves to 3
writes[#writes].processReply()
check("after the save the untouched PID profile follows the transmitter", choiceSetters[1].get() == 2,
      "PID shown " .. tostring(choiceSetters[1].get()))

-- ---------------------------------------------------------------------------
-- 7. A transmitter switch while the leave question is open does not rebuild the page (#3077)
-- ---------------------------------------------------------------------------

print("a transmitter switch while the leave question is open")
open()
choose(1)                                     -- the pilot changed the rate profile
local rendersBefore = clears
headerOpts.onBack()                           -- Back with unsaved changes: the question opens
local question = dialogs[#dialogs]
bus.publish("session.update", {pidProfile = 2, rateProfile = 1})   -- the transmitter moves the PID profile
wakeupHandler()
check("the page is not rebuilt under the open question", clears == rendersBefore,
      "rebuilt " .. (clears - rendersBefore) .. " time(s)")
question.buttons[#question.buttons].action()  -- Stay: the question closes
wakeupHandler()
check("once the question is closed the page is rebuilt", clears > rendersBefore)

-- ---------------------------------------------------------------------------
-- 8. An accepted save: no failure dialog, the button goes dark
-- ---------------------------------------------------------------------------

print("accepted save")
open()
choose(1)
pressSave()
writes[#writes].processReply()                -- rate accepted
check("an accepted save shows no failure dialog", not failureDialogOpened())
check("an accepted save darkens the Save button", lastSaveEnabled() == false,
      tostring(lastSaveEnabled()))

-- ---------------------------------------------------------------------------
-- 9. A pilot's choice of the opening value, made after a transmitter switch, is still saved (#3077)
-- ---------------------------------------------------------------------------

print("the pilot selects the opening value again after a transmitter switch")
open()
local base3 = #writes
choose(2)                                     -- the pilot chooses rate profile 3 (opening value: 1)
bus.publish("session.update", {pidProfile = 1, rateProfile = 2})   -- the transmitter moves the rate profile to 2
choose(0)                                     -- the pilot chooses rate profile 1, the opening value
choiceSetters[1].set(1)                       -- and PID profile 2
pressSave()
check("the pilot's rate choice is written although it equals the opening value",
      #writes - base3 == 1 and writes[#writes].payload[1] == 128,
      "writes=" .. (#writes - base3) .. " last=" .. tostring(writes[#writes] and writes[#writes].payload and writes[#writes].payload[1]))
writes[#writes].processReply()                -- the FC accepts the rate profile
check("then the changed PID profile follows", #writes - base3 == 2 and writes[#writes].payload[1] == 1,
      "writes=" .. (#writes - base3))
writes[#writes].processReply()

print(string.format("\n%d checks, %d failed", checks, failures))
os.exit(failures == 0 and 0 or 1)
