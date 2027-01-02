-- Mixer -> Geometry page.
--
-- Ports the API >= 12.0.9 swash geometry page, including Swash Setup
-- Mode: the Tool button toggles passthrough mixer override and live-writes
-- edits without EEPROM while it is enabled. Save still commits the current
-- values to EEPROM through page_runtime's normal flow.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local bus = requireModule("lib/bus.lua")
local pageRuntime = requireModule("app/page_runtime.lua")
local mixerConfig = requireModule("lib/msp_mixer_config.lua")
local mixerInputFactory = requireModule("lib/msp_mixer_input.lua")
local mixerOverride = requireModule("lib/msp_mixer_override.lua")
local overrideKeeper = requireModule("lib/override_keeper.lua")

local PAGE_TITLE = "@i18n(app.modules.mixer.geometry)@"
local BTN_OK = "@i18n(app.btn_ok)@"
local BTN_CANCEL = "@i18n(app.btn_cancel)@"

local LIVE_INTERVAL = 0.25

local FIELD_ORDER = {
  "cyclic_calibration",
  "collective_calibration",
  "geo_correction",
  "cyclic_pitch_limit",
  "collective_pitch_limit",
  "swash_pitch_limit",
  "swash_phase",
  "collective_tilt_correction_pos",
  "collective_tilt_correction_neg",
}

local SPECS = {
  cyclic_calibration = {label = "@i18n(app.modules.mixer.cyclic_calibration)@", min = 200, max = 2000, suffix = "%", decimals = 1, default = 400},
  collective_calibration = {label = "@i18n(app.modules.mixer.collective_calibration)@", min = 200, max = 2000, suffix = "%", decimals = 1, default = 400},
  geo_correction = {label = "@i18n(app.modules.mixer.geo_correction)@", min = -250, max = 250, suffix = "%", decimals = 1, default = 0},
  cyclic_pitch_limit = {label = "@i18n(app.modules.mixer.cyclic_pitch_limit)@", min = 0, max = 200, suffix = "°", decimals = 1, default = 20},
  collective_pitch_limit = {label = "@i18n(app.modules.mixer.collective_pitch_limit)@", min = 0, max = 200, suffix = "°", decimals = 1, default = 20},
  swash_pitch_limit = {label = "@i18n(app.modules.mixer.swash_pitch_limit)@", min = 0, max = 360, suffix = "°", decimals = 1, default = 200},
  swash_phase = {label = "@i18n(app.modules.mixer.swash_phase)@", min = -1800, max = 1800, suffix = "°", decimals = 1, default = 0},
  collective_tilt_correction_pos = {label = "@i18n(app.modules.mixer.collective_tilt_correction_pos)@", min = -100, max = 100, suffix = "%", default = 0},
  collective_tilt_correction_neg = {label = "@i18n(app.modules.mixer.collective_tilt_correction_neg)@", min = -100, max = 100, suffix = "%", default = 10},
}

local function u16ToS16(value)
  if not value then return 0 end
  if value >= 0x8000 then return value - 0x10000 end
  return value
end

local function s16ToU16(value)
  if value < 0 then return value + 0x10000 end
  return value
end

local function round(value)
  if value >= 0 then return math.floor(value + 0.5) end
  return math.ceil(value - 0.5)
end

local function rateToDirection(value)
  return u16ToS16(value) < 0 and 0 or 1
end

local function dirSign(direction)
  return direction == 0 and -1 or 1
end

local function digest(formData)
  local parts = {}
  for i = 1, #FIELD_ORDER do
    parts[i] = tostring(formData[FIELD_ORDER[i]] or "")
  end
  return table.concat(parts, "|")
end

local function queueOverride(value, timeoutMs, onWritten, onError, validUntil)
  for i = 1, 4 do
    local last = i == 4
    bus.publish("msp.request", mixerOverride.buildWriteMessage(i, value,
      last and onWritten or nil, last and onError or nil, timeoutMs, validUntil))
  end
end

local function holdOverride(timeoutMs, onWritten, onError, validUntil)
  queueOverride(mixerOverride.OVERRIDE_PASSTHROUGH, timeoutMs, onWritten, onError, validUntil)
end

local function open(opts)
  local formData = {}
  -- The form fields the pilot changed since the last read. The fields are rounded on read
  -- (limits in tenths of a degree from 1/12-degree steps, geo correction halved), so a raw
  -- field is written from the form only when the field behind it was edited; every other raw
  -- field keeps the value read, including a roll limit that differs from pitch and a minimum
  -- that is not -max (#2792).
  local edited = {}
  -- The firmware raises a total pitch limit below the collective limit plus 6 degrees when it
  -- stores the settings (validateAndFixMixerConfig, flight/mixer.c: the larger of the collective's
  -- maximum and minimum, plus min_cyclic 500 raw = 60 tenths). The page keeps that floor itself, so
  -- the screen and the store agree. 0 stays off (#2956).
  local TOTAL_OVER_COLLECTIVE_TENTHS = 60
  -- The collective's most, tenths of a degree: the edited value once the pilot changed it, else the
  -- stored maximum or minimum, whichever is larger (onLoaded).
  local loadedCollectiveMost = 0
  local function collectiveFloor()
    local most = edited.collective_pitch_limit and (formData.collective_pitch_limit or 0) or loadedCollectiveMost
    return most + TOTAL_OVER_COLLECTIVE_TENTHS
  end
  local function totalFloor(total)
    total = total or 0
    if total <= 0 then return total end
    return math.max(total, collectiveFloor())
  end
  -- Nothing between 0 and the floor can be stored, so a step down from the floor turns the total
  -- off. Without it the wheel stops at the floor and 0 cannot be reached on this page (CodeRabbit on #3053).
  local function totalStep(current, value)
    if current == collectiveFloor() and value < current then return 0 end
    return value
  end
  local directions = {}
  local inOverride = false
  local keeper = overrideKeeper.new(holdOverride)
  local lastLiveDigest = nil
  local lastLiveAt = 0

  local runtime
  runtime = pageRuntime.new({
    pageTitle = PAGE_TITLE,
    logTag = "mixer_geometry",
    sources = {
      {key = "mixer", mspModule = mixerConfig},
      {key = "pitch", mspModule = mixerInputFactory.pitch()},
      {key = "roll", mspModule = mixerInputFactory.roll()},
      {key = "collective", mspModule = mixerInputFactory.collective()},
    },
    opts = opts,
    profileField = "none",
    unloadPackageKeys = {
      "rfsuite.lib.msp_mixer_config",
      "rfsuite.lib.msp_mixer_input",
      "rfsuite.lib.msp_mixer_override",
      "rfsuite.lib.override_keeper",
    },
    onLoaded = function()
      local mixer = runtime.data.mixer or {}
      local pitch = runtime.data.pitch or {}
      local roll = runtime.data.roll or {}
      local collective = runtime.data.collective or {}

      directions.elevator = rateToDirection(pitch.rate_stabilized_pitch)
      directions.aileron = rateToDirection(roll.rate_stabilized_roll)
      directions.collective = rateToDirection(collective.rate_stabilized_collective)

      formData.cyclic_calibration = math.abs(u16ToS16(pitch.rate_stabilized_pitch))
      formData.collective_calibration = math.abs(u16ToS16(collective.rate_stabilized_collective))
      formData.geo_correction = (mixer.swash_geo_correction or 0) * 2
      formData.cyclic_pitch_limit = round(math.abs(u16ToS16(pitch.max_stabilized_pitch)) * 12 / 100)
      formData.collective_pitch_limit = round(math.abs(u16ToS16(collective.max_stabilized_collective)) * 12 / 100)
      loadedCollectiveMost = round(math.max(math.abs(u16ToS16(collective.max_stabilized_collective)),
        math.abs(u16ToS16(collective.min_stabilized_collective))) * 12 / 100)
      formData.swash_pitch_limit = round((mixer.swash_pitch_limit or 0) * 12 / 100)
      formData.swash_phase = mixer.swash_phase or 0
      formData.collective_tilt_correction_pos = mixer.collective_tilt_correction_pos or 0
      formData.collective_tilt_correction_neg = mixer.collective_tilt_correction_neg or 0
      for k in pairs(edited) do edited[k] = nil end
      lastLiveDigest = digest(formData)
      lastLiveAt = os.clock()
      if form.invalidate then form.invalidate() end
    end,
    beforeSave = function(rt)
      local mixer = rt.data.mixer
      if mixer then
        if edited.geo_correction then mixer.swash_geo_correction = round((formData.geo_correction or 0) / 2) end
        -- A collective limit raised after the total was set moves the floor: the form takes the
        -- floored value, so the screen shows what is stored (CodeRabbit on #3053). A save that touches
        -- neither limit keeps the raw total as read (#2792).
        if edited.swash_pitch_limit or edited.collective_pitch_limit then
          local total = formData.swash_pitch_limit or 0
          local floored = totalFloor(total)
          if floored ~= total then
            formData.swash_pitch_limit = floored
            edited.swash_pitch_limit = true
            if form.invalidate then form.invalidate() end
          end
        end
        if edited.swash_pitch_limit then
          mixer.swash_pitch_limit = round(totalFloor(formData.swash_pitch_limit) * 100 / 12)
        end
        if edited.swash_phase then mixer.swash_phase = formData.swash_phase or 0 end
        if edited.collective_tilt_correction_pos then
          mixer.collective_tilt_correction_pos = formData.collective_tilt_correction_pos or 0
        end
        if edited.collective_tilt_correction_neg then
          mixer.collective_tilt_correction_neg = formData.collective_tilt_correction_neg or 0
        end
      end

      -- One cyclic rate and one cyclic limit on this page set both pitch and roll
      local cyclicRate = round(formData.cyclic_calibration or 0)
      local cyclicLimit = round((formData.cyclic_pitch_limit or 0) * 100 / 12)
      local pitch = rt.data.pitch
      if pitch then
        if edited.cyclic_calibration then
          pitch.rate_stabilized_pitch = s16ToU16(cyclicRate * dirSign(directions.elevator))
        end
        if edited.cyclic_pitch_limit then
          pitch.max_stabilized_pitch = s16ToU16(math.abs(cyclicLimit))
          pitch.min_stabilized_pitch = s16ToU16(-math.abs(cyclicLimit))
        end
      end
      local roll = rt.data.roll
      if roll then
        if edited.cyclic_calibration then
          roll.rate_stabilized_roll = s16ToU16(cyclicRate * dirSign(directions.aileron))
        end
        if edited.cyclic_pitch_limit then
          roll.max_stabilized_roll = s16ToU16(math.abs(cyclicLimit))
          roll.min_stabilized_roll = s16ToU16(-math.abs(cyclicLimit))
        end
      end
      local collective = rt.data.collective
      if collective then
        if edited.collective_calibration then
          local collectiveRate = round(formData.collective_calibration or 0)
          collective.rate_stabilized_collective = s16ToU16(collectiveRate * dirSign(directions.collective))
        end
        if edited.collective_pitch_limit then
          local collectiveLimit = round((formData.collective_pitch_limit or 0) * 100 / 12)
          collective.max_stabilized_collective = s16ToU16(math.abs(collectiveLimit))
          collective.min_stabilized_collective = s16ToU16(-math.abs(collectiveLimit))
        end
      end
    end,
    toolIcon = "app/gfx/nav/override.png",
    onTool = function(focusFn)
      local wantDisable = inOverride == true
      form.openDialog({
        title = inOverride and "@i18n(app.modules.mixer.disable_swash_override)@"
          or "@i18n(app.modules.mixer.enable_swash_override)@",
        message = inOverride and "@i18n(app.modules.mixer.disable_swash_override_message)@"
          or "@i18n(app.modules.mixer.enable_swash_override_message)@",
        buttons = {
          {label = BTN_OK, action = function()
            -- Acts only while the override is still in the state the question asked for (#2934).
            if wantDisable == (inOverride == true) then
              if wantDisable then
                keeper:stop()
                queueOverride(mixerOverride.OVERRIDE_OFF)
                inOverride = false
              else
                -- The live write below waits for the read; so must the override.
                -- focusFn() runs on this path too: the form loses its focus when a
                -- dialog closes (app/page_runtime.lua's own note on closeDialog),
                -- so every outcome of this dialog has to hand focus back.
                if not runtime.loaded then
                  if focusFn then focusFn() end
                  return true
                end
                keeper:start()
                inOverride = true
                lastLiveDigest = digest(formData)
                lastLiveAt = os.clock()
              end
            end
            if focusFn then focusFn() end
            return true
          end},
          {label = BTN_CANCEL, action = function()
            if focusFn then focusFn() end
            return true
          end},
        },
        wakeup = function() end,
        paint = function() end,
        options = TEXT_LEFT,
      })
    end,
    onWakeup = function(rt)
      if inOverride and not keeper:tick() then inOverride = false end
      if not inOverride or not rt.loaded or rt.activeDialog then return end
      local now = os.clock()
      local current = digest(formData)
      if current ~= lastLiveDigest and (now - lastLiveAt) >= LIVE_INTERVAL then
        rt.beforeSave(rt)
        for _, source in ipairs(rt.sources) do
          local values = rt.data[source.key]
          bus.publish("msp.request", source.mspModule.buildWriteMessage(values))
        end
        -- beforeSave may have moved the total to the floor: the digest is taken after it
        lastLiveDigest = digest(formData)
        lastLiveAt = now
      end
    end,
    onDispose = function()
      if inOverride then
        keeper:stop()
        queueOverride(mixerOverride.OVERRIDE_OFF)
        inOverride = false
      end
    end,
  })

  -- Captured instead of closing over `runtime` directly in each field
  -- setter below -- matching app/pages/pids.lua's own dataRef convention
  -- (see its comment): Ethos retains some form callback closures past
  -- this page's own lifetime, and controlRef.runtime gets nilled on
  -- dispose (app/page_runtime.lua's own PageRuntime:dispose()), so
  -- whatever gets retained here stays small instead of pinning the whole
  -- disposed PageRuntime.
  local controlRef = runtime.controlRef
  local function markDirty()
    local rt = controlRef.runtime
    if rt then rt:markDirty() end
  end

  local function addNumber(key)
    local spec = SPECS[key]
    local line = form.addLine(spec.label)
    local field = form.addNumberField(line, nil, spec.min, spec.max,
      function() return formData[key] or 0 end,
      function(value)
        markDirty()
        if key == "swash_pitch_limit" then value = totalFloor(totalStep(formData.swash_pitch_limit or 0, value)) end
        formData[key] = value
        edited[key] = true
      end)
    if spec.suffix then field:suffix(spec.suffix) end
    if spec.decimals then field:decimals(spec.decimals) end
    field:default(spec.default or 0)
    if field.enableInstantChange then field:enableInstantChange(true) end
    runtime:registerField(key, field)
  end

  form.clear()
  runtime:buildChrome()
  for _, key in ipairs(FIELD_ORDER) do
    addNumber(key)
  end
  runtime:loadInitial()
end

return {open = open}
