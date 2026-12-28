-- lua5.4 bin/model_wizard/verify_model_wizard.lua [--self-test]
-- Runs the real app/model_wizard.lua and lib/model_wizard_register.lua against a fake
-- Ethos wizard that calls the pages in the order the radio does, and checks the
-- channels of the model they create.
local source = debug.getinfo(1, "S").source:sub(2)
local root = (source:match("^(.*)[/\\][^/\\]+$") or ".") .. "/../../src/rfsuite/"
local checks = 0
local function check(label, ok)
  checks = checks + 1
  assert(ok, label)
end

local function radio(switchCount)
  local r = {mixes = {}, fields = {}, opened = {}, dialogs = {}, cleared = 0}
  local env = setmetatable({
    package = {loaded = {}},
    CATEGORY_SWITCH = "switch", CATEGORY_ANALOG = "analog", CATEGORY_TRIM_POSITION = "trim",
    ANALOG_STICK_RUDDER = 0, ANALOG_STICK_ELEVATOR = 1, ANALOG_STICK_THROTTLE = 2, ANALOG_STICK_AILERON = 3,
    TEXT_LEFT = 0,
    lcd = {
      loadMask = function() return {} end,
      getWindowSize = function() return 480, 320 end,
      getTextSize = function(text) return #text * 8, 16 end,
    },
    system = {
      getVersion = function() return {lcdWidth = 480} end,
      getSource = function(spec)
        if spec.member < switchCount then
          return {name = function() return "S" .. string.char(65 + spec.member) end, member = function() return spec.member end, category = function() return spec.category end}
        end
      end,
      registerWizard = function(_, _, pages) r.pages = pages end,
      openPage = function(page) r.opened[#r.opened + 1] = page end,
    },
    model = {createMix = function(kind, spec)
      assert(kind == "free", "only free mixes can be created")
      r.mixes[#r.mixes + 1] = spec
    end},
  }, {__index = _G})
  env.form = {
    addLine = function(label) return label end,
    addStaticText = function(_, _, text) r.heading = r.heading or text end,
    addSourceField = function(line, _, get, set)
      local field = {get = get, set = set, enabled = true, source = true}
      function field:enable(state) self.enabled = state end
      r.fields[line:match("model_wizard%.([%w_]+)")] = field
      return field
    end,
    getFieldSlots = function() return {{x = 0, y = 0, w = 480, h = 40}} end,
    clear = function() r.cleared = r.cleared + 1; r.fields = {} end,
    openDialog = function(spec) r.dialogs[#r.dialogs + 1] = spec end,
    addChoiceField = function(line, _, choices, get, set)
      local field = {choices = choices, get = get, set = set, enabled = true}
      function field:enable(state) self.enabled = state end
      r.fields[line:match("model_wizard%.([%w_]+)")] = field
      return field
    end,
  }
  env.loadfile = function(path) return loadfile(root .. path, "t", env) end
  assert(loadfile(root .. "lib/model_wizard_register.lua", "t", env))().register()

  local function build(i)
    r.fields = {}
    r.pages[i].build()
  end
  function r.open() for _, page in ipairs(r.pages) do if page.init then page.init() end end end
  -- Ethos builds the first page, then calls every run(), before the pilot sees it.
  function r.pick()
    r.mixes = {}
    build(1)
    for _, page in ipairs(r.pages) do if page.run then page.run() end end
    r.pages[1].wakeup()
  end
  function r.next() build(2) end
  function r.back() build(1); r.pages[1].wakeup() end
  -- A switch field passes a source (nil for none); the harness gives member() like Ethos does.
  function r.set(key, value)
    local field = r.fields[key]
    if field.source then
      if value == 0 then field.set(nil) else field.set({category = function() return "switch" end, member = function() return value - 1 end}) end
    else
      field.set(value)
    end
    r.pages[1].wakeup()
  end
  function r.get(key)
    local v = r.fields[key].get()
    if type(v) == "table" then return v.member() + 1 end
    if v == nil then return 0 end
    return v
  end
  return r
end

local function names(r)
  local t = {}
  for i, mix in ipairs(r.mixes) do t[i] = mix.name end
  return table.concat(t, " ")
end
local function switchOf(r, channel) return r.mixes[channel].input and r.mixes[channel].input.member end
local ESSENTIAL = "ROLL PITCH COLLECTIVE YAW ARM THROTTLE PROFILE RESCUE"

local function defaults()
  local r = radio(8)
  r.open(); r.pick()
  check("no mix before the pilot has chosen", #r.mixes == 0)
  check("one alert", #r.dialogs == 1)
  r.fields.arm.set({category = function() return "analog" end, member = function() return 0 end})
  check("a non-switch source is refused", r.get("arm") == 6)
  r.next()
  check("default channels: " .. names(r), names(r) == ESSENTIAL .. " BLACKBOX BACKUP BANK TRIMS")
  check("sticks", r.mixes[1].input.member == 3 and r.mixes[2].input.member == 1
    and r.mixes[3].input.member == 2 and r.mixes[4].input.member == 0)
  check("switches", switchOf(r, 5) == 5 and switchOf(r, 6) == 4 and switchOf(r, 7) == 2 and switchOf(r, 8) == 7)
  r.back(); r.next()
  check("Back and Next add nothing", #r.mixes == 12)
  check("the alert is not repeated", #r.dialogs == 1)
end

local function chosenSwitchReachesModel()
  local r = radio(8)
  r.open(); r.pick()
  r.set("arm", 5)
  check("the displaced function moves to a free switch", r.get("idle_up") == 1 and r.get("arm") == 5)
  r.next()
  check("the model has the chosen switches", switchOf(r, 5) == 4 and switchOf(r, 6) == 0)
  r.back()
  for key, field in pairs(r.fields) do check("locked: " .. key, not field.enabled) end
  r.pick()
  for key, field in pairs(r.fields) do check("unlocked: " .. key, field.enabled) end
  r.set("arm", 6)
  r.next()
  check("a second model has only its own mixes", #r.mixes == 12 and switchOf(r, 5) == 5)
end

local function sharing()
  local r = radio(8)
  r.open(); r.pick()
  r.set("profile", 5)
  check("idle up and profile may share", r.get("idle_up") == 5 and r.get("profile") == 5)
  r.set("arm", 8)
  check("an optional function goes to none", r.get("rescue") == 0)
  r.set("tuning", 0)
  r.next()
  check("the channels end at the last one used", names(r) == "ROLL PITCH COLLECTIVE YAW ARM THROTTLE PROFILE")
end

local function optional()
  local r = radio(8)
  r.open(); r.pick()
  r.set("rescue", 0); r.set("backup", 1); r.set("tuning", 0)
  r.next()
  check("unused channels keep their place", names(r) == ESSENTIAL .. " BLACKBOX BACKUP")
  for _, channel in ipairs({8, 9}) do
    local action = r.mixes[channel].actions[1]
    check("unused channel is off", not r.mixes[channel].input and action.active == -100 and action.inactive == -100)
  end
  r = radio(8)
  r.open(); r.pick()
  r.set("tuning", 1)
  r.next()
  check("tuning channels", names(r) == ESSENTIAL .. " BLACKBOX BACKUP BANK TRIMS")
  local seen = {}
  for i, action in ipairs(r.mixes[12].actions) do
    check("trim is momentary", action.inactive == 0 and action.condition.member == i - 1)
    check("trim value is its own", not seen[action.active])
    seen[action.active] = true
  end
  check("twelve trim buttons", #r.mixes[12].actions == 12)
end

local function reopenAndSmallRadio()
  local r = radio(8)
  r.open(); r.pick(); r.set("arm", 1)
  r.open(); r.pick()
  check("a new run starts from the defaults", r.get("arm") == 6 and #r.dialogs == 2)
  local dialog = r.dialogs[1]
  dialog.buttons[1].action()
  check("It is OFF stays in the wizard", #r.opened == 0)
  dialog.buttons[2].action()
  check("Open Sticks opens System > Sticks", r.opened[1].system == 6)

  r = radio(4)
  r.open(); r.pick()
  local used = {}
  for _, key in ipairs({"arm", "idle_up", "profile"}) do
    local value = r.get(key)
    check("four switches: " .. key, value >= 1 and value <= 4 and not used[value])
    used[value] = true
  end
  -- Arm moves to the last free switch, so blackbox cannot have it.
  r.set("rescue", r.get("arm"))
  local arm, rescue = r.get("arm"), r.get("rescue")
  check("arm moved to the free switch", arm ~= rescue and arm >= 1)
  r.set("blackbox", arm)
  check("a choice that leaves arm without a switch is refused",
    r.get("arm") == arm and r.get("blackbox") == 0 and r.get("rescue") == rescue)
  r.next()
  check("arm is on its switch", switchOf(r, 5) == arm - 1)

  r = radio(2)
  r.open(); r.pick()
  check("the page starts with the heading", r.heading == "ROTORFLIGHT")
  check("two switches: idle up and the profile share one",
    r.get("arm") ~= r.get("idle_up") and r.get("profile") == r.get("idle_up") and r.get("profile") >= 1)
  -- Arm takes switch 2: idle up moves to 1, and the profile shares it with idle up.
  r.set("arm", 2)
  check("two switches: arm takes idle up's switch and idle up and the profile move together",
    r.get("arm") == 2 and r.get("idle_up") == 1 and r.get("profile") == 1)

  r = radio(1)
  r.open(); r.pick(); r.next()
  check("one switch: required functions without a switch make no mixes", #r.mixes == 0)
end

local cases = {defaults, chosenSwitchReachesModel, sharing, optional, reopenAndSmallRadio}

if arg and arg[1] == "--self-test" then
  -- The faults this harness is for: each must fail it.
  local realLoadfile = loadfile
  local function broken(label, file, from, to)
    loadfile = function(path, mode, env)
      if path:sub(-#file) ~= file then return realLoadfile(path, mode, env) end
      local handle = assert(io.open(path, "rb"))
      local text = handle:read("a"):gsub("\r\n", "\n")
      handle:close()
      local first, last = text:find(from, 1, true)
      assert(first, "self-test text not found: " .. label)
      return load(text:sub(1, first - 1) .. to .. text:sub(last + 1), "@" .. path, "t", env)
    end
    local ok = true
    for _, case in ipairs(cases) do ok = ok and pcall(case) end
    loadfile = realLoadfile
    assert(not ok, "not caught: " .. label)
    print("caught: " .. label)
  end
  broken("mixes created when the type is picked", "model_wizard_register.lua",
    "wizard().typePicked()", "wizard().typePicked() wizard().createMixes()")
  broken("Back and Next create them twice", "app/model_wizard.lua", "if created then return end", "")
  broken("switches stay locked for a new model", "app/model_wizard.lua", "rebuild = rebuild or created", "")
  broken("arm may share a switch", "app/model_wizard.lua", "and not mayShare(key, row.key)", "and false")
  broken("arm left without a switch", "app/model_wizard.lua", "if number == 0 and not row.optional then", "if false then")
  broken("idle up moves without the profile", "app/model_wizard.lua",
    "if partner and selected[partner] == value then selected[partner] = number end", "")
  broken("required function without a switch makes mixes", "app/model_wizard.lua",
    "if not row.optional and selected[row.key] == 0 then return end", "")
  broken("a non-switch source is accepted", "app/model_wizard.lua",
    "if okc and okm and category == CATEGORY_SWITCH and member and member >= 0 and member < #switchNames then", "if okm and member then")
  broken("two sticks swapped", "app/model_wizard.lua", "ANALOG_STICK_THROTTLE", "ANALOG_STICK_ELEVATOR")
end

for _, case in ipairs(cases) do case() end
print(string.format("Model wizard: %d checks passed", checks))
