-- The "Rotorflight" type of the radio's Create model wizard: its pages and its mixes.
-- Registered by lib/model_wizard_register.lua. The idea and the helicopter icon come
-- from the Ethos-RF-Model-Wizard by Harrykd33 (GPLv3),
-- https://github.com/Harrykd33/Ethos-RF-Model-Wizard
--
-- The channels are those of the EdgeTX suite's model template
-- (src/templates/5.Rotorflight), in the ELRS order whatever the radio link. The pilot
-- only picks switches. What every helicopter needs is in CH1 to CH8, because an ELRS
-- link can be set to send only eight; the later channels are made only when they are used.
--
-- What Ethos allows here (checked on 26.2.0-RC1 and 26.2.1):
--   * Only "free" mixes can be created, and they take the output channels in the
--     order they are created: from CH1, or from CH5 while System > Sticks > First
--     four channels fixed is on. Lua can neither read that setting nor choose the
--     channel, so an alert asks for it and can open the Sticks page. That ends the
--     wizard, which is why it is asked before anything else.
--   * A free mix does not add the stick's trim, so the trims never move roll, pitch,
--     collective or yaw, and their buttons are free for CH12.
--   * Every page's run() is called as soon as the model type is picked, before the
--     pilot has chosen a switch. So the mixes are created when the second page opens.
--     Not from a field: 26.2.0-RC1 drops those.
--   * A mix cannot be changed or removed. Once they are created, the switches are
--     locked. Picking the type again starts a new model, and unlocks them.
--   * model.createTimer() and model.getTimer() act on the model in use, not on the
--     new one. The RF module, the Lua background task and the screens have no API.
--     The second page lists what is left to do by hand.

local wizard = {}

-- The functions on a switch, CH5 to CH10. A default is the switch's number, 1 = SA.
local ROWS = {
  {key = "arm", mix = "ARM", label = "@i18n(app.modules.model_wizard.arm)@", default = 6},
  {key = "idle", mix = "THROTTLE", label = "@i18n(app.modules.model_wizard.idle_up)@", default = 5},
  {key = "profile", mix = "PROFILE", label = "@i18n(app.modules.model_wizard.profile)@", default = 3},
  {key = "rescue", mix = "RESCUE", label = "@i18n(app.modules.model_wizard.rescue)@", default = 8, optional = true},
  {key = "blackbox", mix = "BLACKBOX", label = "@i18n(app.modules.model_wizard.blackbox)@", default = 0, optional = true},
  {key = "backup", mix = "BACKUP", label = "@i18n(app.modules.model_wizard.backup)@", default = 0, optional = true},
}
local MAX_SWITCHES = 32
-- System > Sticks, for system.openPage().
local STICKS_PAGE = 6

-- CH12: what each trim button sends while it is held, by CATEGORY_TRIM_POSITION
-- member (T4, T3, T2, T1, T5, T6, the lower button first).
local TRIM_VALUES = {-60, 60, -45, 45, -90, 90, -75, 75, -30, 30, -15, 15}
-- CH11, the bank: each of the six function switches sets its own value while it is on.
local BANK_VALUES = {-100, -60, -20, 20, 60, 100}

local switchNames = {}
for member = 0, MAX_SWITCHES - 1 do
  local source = system.getSource({category = CATEGORY_SWITCH, member = member})
  local name = source and source:name() or ""
  if name == "" or name == "---" then break end
  switchNames[member + 1] = name
end

local selected = {} -- key -> switch number, 0 = none
local rebuild = false
local asked = false
local created = false

local function freeSwitch()
  for number = 1, #switchNames do
    local used = false
    for _, row in ipairs(ROWS) do used = used or selected[row.key] == number end
    if not used then return number end
  end
  return 0
end

local tuning = 1 -- 1 = the bank on CH11 (FS1 to FS6) and the trim buttons on CH12: the inflight adjustments

for _, row in ipairs(ROWS) do
  if row.default <= #switchNames then selected[row.key] = row.default end
end
-- A radio with fewer switches.
for _, row in ipairs(ROWS) do
  if not selected[row.key] then selected[row.key] = row.optional and 0 or freeSwitch() end
end
-- With only two, they are arm and idle up: the profile shares the second one.
if selected.profile == 0 then selected.profile = selected.idle end

-- Idle up and the profile may be one switch: each position is then a headspeed of its
-- own. Any other two on one switch would do both at once, such as arm and rescue.
local function mayShare(a, b)
  return (a == "idle" and b == "profile") or (a == "profile" and b == "idle")
end

-- Puts a function on a switch. One that was on it and may not share it moves to a
-- free switch, or to none if it is optional. Arm, idle up and the profile always keep
-- a switch: when none is free for one of them, the choice is refused.
local function assign(key, value)
  local before = {}
  for k, number in pairs(selected) do before[k] = number end
  selected[key] = value
  if value == 0 then return end
  for _, row in ipairs(ROWS) do
    if row.key ~= key and selected[row.key] == value and not mayShare(key, row.key) then
      local number = row.optional and 0 or freeSwitch()
      rebuild = true
      if number == 0 and not row.optional then
        selected = before
        return
      end
      selected[row.key] = number
      -- Idle up and the profile share a switch, so the one that moves takes the other along.
      local partner = (row.key == "idle" and "profile") or (row.key == "profile" and "idle") or nil
      if partner and selected[partner] == value then selected[partner] = number end
    end
  end
end

-- Wrapped text, one form row for each line. A form row is only as tall as Ethos makes it,
-- and more than two lines in one row are cut off or sit on the separator line.
local function addText(text)
  local width = lcd.getWindowSize() - 24
  local _, height = lcd.getTextSize("Ag")
  local lines, line = {}, ""
  for word in text:gmatch("%S+") do
    local longer = line == "" and word or line .. " " .. word
    if line ~= "" and lcd.getTextSize(longer) > width then
      lines[#lines + 1] = line
      longer = word
    end
    line = longer
  end
  lines[#lines + 1] = line
  for _, text_line in ipairs(lines) do
    form.addStaticText(form.addLine(""), {x = 4, y = 2, w = width, h = height + 8}, text_line)
  end
end

function wizard.buildSwitches()
  rebuild = false
  -- The heading: the name of the type, centred over the page. The form has no alignment
  -- argument we can rely on, so the text is placed by its measured width.
  local headLine = form.addLine("")
  local headSlot = form.getFieldSlots(headLine, {0})[1] or {x = 0, y = 0, w = 0, h = 40}
  local headW = lcd.getTextSize("ROTORFLIGHT")
  form.addStaticText(headLine, {x = math.floor((lcd.getWindowSize() - headW) / 2), y = headSlot.y or 0, w = headW, h = headSlot.h or 40}, "ROTORFLIGHT")
  addText("@i18n(app.modules.model_wizard.intro)@")
  if created then addText("@i18n(app.modules.model_wizard.locked)@") end
  for _, row in ipairs(ROWS) do
    -- A source field: operating the switch on the radio picks it.
    local field = form.addSourceField(form.addLine(row.label), nil,
      function()
        local number = selected[row.key]
        if number == 0 then return nil end
        return system.getSource({category = CATEGORY_SWITCH, member = number - 1})
      end,
      function(src)
        if src == nil then
          if row.optional then assign(row.key, 0) end
          return
        end
        -- Only a switch of the radio counts; an analog or other source is ignored.
        local okc, category = pcall(function() return src:category() end)
        local okm, member = pcall(function() return src:member() end)
        if okc and okm and category == CATEGORY_SWITCH and member and member >= 0 and member < #switchNames then
          assign(row.key, member + 1)
        end
      end)
    if created and field.enable then field:enable(false) end
  end
  local field = form.addChoiceField(form.addLine("@i18n(app.modules.model_wizard.tuning)@"), nil,
    {{"@i18n(app.modules.model_wizard.none)@", 0}, {"CH11, CH12", 1}},
    function() return tuning end,
    function(value) tuning = value end)
  if created then field:enable(false) end
end

local function askSticks()
  form.openDialog({
    title = "@i18n(app.modules.model_wizard.sticks_title)@",
    message = "@i18n(app.modules.model_wizard.sticks_message)@",
    -- The last button is the leftmost, and has the focus.
    buttons = {
      {label = "@i18n(app.modules.model_wizard.sticks_off)@", action = function() return true end},
      {label = "@i18n(app.modules.model_wizard.sticks_open)@", action = function()
        system.openPage({system = STICKS_PAGE})
        return true
      end},
    },
    options = TEXT_LEFT,
  })
end

-- A field's own callback cannot clear the form it belongs to.
function wizard.wakeup()
  if not asked then
    asked = true
    askSticks()
  end
  if not rebuild then return end
  form.clear()
  wizard.buildSwitches()
end

function wizard.buildNextSteps()
  addText("@i18n(app.modules.model_wizard.next_steps)@")
  addText("@i18n(app.modules.model_wizard.next_module)@")
  addText("@i18n(app.modules.model_wizard.next_task)@")
  addText("@i18n(app.modules.model_wizard.next_setup)@")
  addText("@i18n(app.modules.model_wizard.next_sticks)@")
end

local function inputMix(name, category, member)
  model.createMix("free", {name = name, input = {category = category, member = member}})
end

-- The type was picked: the new model has no mixes. Ethos has already built the first
-- page, locked if it was picked before.
function wizard.typePicked()
  rebuild = rebuild or created
  created = false
end

function wizard.createMixes()
  if created then return end
  -- Arm, idle up and the profile each need a switch. A radio with too few makes no
  -- mixes, rather than a constant output for one of them.
  for _, row in ipairs(ROWS) do
    if not row.optional and selected[row.key] == 0 then return end
  end
  created = true
  inputMix("ROLL", CATEGORY_ANALOG, ANALOG_STICK_AILERON)
  inputMix("PITCH", CATEGORY_ANALOG, ANALOG_STICK_ELEVATOR)
  inputMix("COLLECTIVE", CATEGORY_ANALOG, ANALOG_STICK_THROTTLE)
  inputMix("YAW", CATEGORY_ANALOG, ANALOG_STICK_RUDDER)
  local last = tuning == 1 and #ROWS or 0
  for i, row in ipairs(ROWS) do
    if selected[row.key] > 0 and i > last then last = i end
  end
  for i = 1, last do
    local row = ROWS[i]
    local number = selected[row.key]
    if number > 0 then
      -- The whole switch: up -100 (off), middle 0, down +100.
      inputMix(row.mix, CATEGORY_SWITCH, number - 1)
    else
      -- Off, and the channels after it keep their place.
      model.createMix("free", {name = row.mix, actions = {{action = "offset", active = -100, inactive = -100}}})
    end
  end
  if tuning ~= 1 then return end
  -- The bank: each function switch, while it is on, sets its own value on CH11.
  local bank = {}
  for i, value in ipairs(BANK_VALUES) do
    bank[i] = {
      action = "offset", active = value, inactive = 0,
      condition = {category = CATEGORY_FUNCTION_SWITCH, member = i - 1},
    }
  end
  model.createMix("free", {name = "BANK", actions = bank})
  local actions = {}
  for i, value in ipairs(TRIM_VALUES) do
    actions[i] = {
      action = "offset", active = value, inactive = 0,
      condition = {category = CATEGORY_TRIM_POSITION, member = i - 1},
    }
  end
  model.createMix("free", {name = "TRIMS", actions = actions})
end

return wizard
