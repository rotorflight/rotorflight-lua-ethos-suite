-- Setup Wizard step: ESC telemetry, in six screens. Opened by app/pages/setup_wizard.lua after the
-- Connect servos gate, so the servos are plugged in. The first screen is the blades card. The step is
-- a restart point: a restart owed from the steps before it, or the port change made on screen 1, is
-- done with Save and restart, and the step reopens on the wiring screen, where the port is live.
--
-- Screen 1, as the Configurator's ESC telemetry step on the radio:
--   * Used or Not used: the ESC sensor feature (bit 27) on or off.
--   * Protocol: the ESC's telemetry protocol (MSP_ESC_SENSOR_CONFIG), by API version.
--   * Port: when used, a free UART takes the ESC sensor function (bit 1024, MSP_SET_SERIAL_CONFIG).
--     Not used clears it again. The port change applies after the restart.
--
-- Screen 2, the wiring, as the Configurator's EscWiringDetectWizard on the radio:
--   * Detect: the flight controller tries the half-duplex and pin-swap combinations on the
--     telemetry port (MSP2_ESC_SENSOR_TRIAL, lib/msp_esc_sensor_trial.lua). The step polls it
--     while it runs, and stops after the trial's timeout. For an ESC whose parameters the wizard
--     can read, the walk starts from half duplex: half duplex is written first and put back when
--     the run ends (#2739).
--   * Found: half duplex and pin swap are written to the ESC sensor config. They take effect
--     after a restart, which is Save and restart on this step. Telemetry only, on such an ESC,
--     is said as such: this wiring cannot program it.
--   * Battery voltage and ESC temperature from the telemetry, read live (lib/live_sensors.lua)
--     over the session's transport (sport or crsf). They show "--" until the port is live.
--
-- Screens 4 to 6, the power settings the EdgeTX suite's helicopter wizard shows on the same step
-- (app/setup_wizard_power.lua):
--   4 sources: the voltage and the current source on one card, each with its live reading. The
--     ESC's own telemetry is read live; ADC and F.BUS read the flight controller (MSP_ANALOG,
--     lib/msp_analog.lua).
--   5 batteries: how many different packs are flown, then one cell per battery profile, two to a
--     row: the cell count (Auto, 1S to 24S) and the capacity. Profiles beyond that number keep
--     their values. Firmware without a cell count per profile has one cell count, beside the
--     number of packs, and a capacity per profile.
--   6 SmartFuel: the firmware's SmartFuel mode, a line saying what the chosen mode does, and a
--     note when it needs a voltage source.
--
-- Everything is written as it is set and kept for Discard. Leaving the step cancels a running trial.

local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
local i18nFormat = requireModule("lib/i18n_format.lua")
local ui = requireModule("app/setup_wizard_ui.lua")
local art = requireModule("app/setup_wizard_art.lua")
local power = requireModule("app/setup_wizard_power.lua")
local bus = requireModule("lib/bus.lua")
local live = requireModule("lib/live_sensors.lua")
local analog = requireModule("lib/msp_analog.lua")
local trialConfig = requireModule("lib/msp_esc_sensor_trial.lua")
local escParams = requireModule("lib/esc_params.lua")
local escSensor = requireModule("lib/msp_esc_sensor_config.lua")
local featureConfig = requireModule("lib/msp_feature_config.lua")
local serialConfig = requireModule("lib/msp_serial_config.lua")
local motorConfig = requireModule("lib/msp_motor_config.lua")
local boardInfo = requireModule("lib/msp_board_info.lua")
local portLabels = requireModule("lib/port_labels.lua")

local OWNED = {}

local ESC_SENSOR_BIT = 27
local ESC_SENSOR_FUNCTION = 1024
-- Identifiers 0 to 9 are UART1 to UART10 (app/pages/ports.lua's UART_NAMES).
local UART_MAX = 9
local NO_PORT = -1
local CASTLE = motorConfig.CASTLE_PROTOCOL
local MIN_VOLTAGE = 1
local POLL_INTERVAL = 0.2     -- seconds between polls while the flight controller tries
local TRIAL_TIMEOUT = 12      -- seconds; seven protocols need up to 10 s for all four wiring combinations
local ANALOG_INTERVAL = 0.5   -- seconds between MSP_ANALOG reads on a flight controller source
local ANALOG_MAX_AGE = 1.0    -- a reading older than this is shown as "--"

local BLADES, SETUP, WIRING, SOURCES, BATTERIES, SMARTFUEL = 1, 2, 3, 4, 5, 6
local SCREEN_COUNT = 6
-- Rows of the wiring screen: status, detect, then the readings. Rows of the sources screen: the
-- voltage source and its reading, then the current source and its reading.
local STATUS_ROW, VOLTAGE_ROW, TEMP_ROW = 1, 3, 4
local VOLTAGE_SOURCE_ROW, VOLTAGE_READING_ROW, CURRENT_SOURCE_ROW, CURRENT_READING_ROW = 1, 2, 3, 4
-- The batteries screen: the number of packs, then two battery profiles to a row.
local PACKS_ROW = 1
local PACKS_PER_ROW = 2

local T = {
  title = "@i18n(app.modules.setup_wizard.tel_title)@",
  blades = "@i18n(app.modules.setup_wizard.sen_blades_removed)@",
  bladesText = "@i18n(app.modules.setup_wizard.mot_prepare_blades)@",
  start = "@i18n(app.modules.setup_wizard.btn_start)@",
  wiringTitle = "@i18n(app.modules.setup_wizard.wir_title)@",
  telemetry = "@i18n(app.modules.setup_wizard.tel_row_used)@",
  used = "@i18n(app.modules.setup_wizard.tel_used)@",
  notUsed = "@i18n(app.modules.setup_wizard.tel_not_used)@",
  protocol = "@i18n(app.modules.setup_wizard.tel_protocol)@",
  port = "@i18n(app.modules.setup_wizard.tel_port)@",
  noPort = "@i18n(app.modules.setup_wizard.tel_no_port)@",
  restart = "@i18n(app.modules.setup_wizard.swa_restart)@",
  wiringRestart = "@i18n(app.modules.setup_wizard.wir_restart)@",
  wiring = "@i18n(app.modules.setup_wizard.wir_row_wiring)@",
  detect = "@i18n(app.modules.setup_wizard.wir_detect)@",
  stop = "@i18n(app.modules.setup_wizard.wir_stop)@",
  status = "@i18n(app.modules.setup_wizard.wir_status)@",
  trying = "@i18n(app.modules.setup_wizard.wir_trying_fmt)@",
  idle = "@i18n(app.modules.setup_wizard.wir_idle)@",
  found = "@i18n(app.modules.setup_wizard.wir_found)@",
  telemetryOnly = "@i18n(app.modules.setup_wizard.wir_telemetry_only)@",
  notFound = "@i18n(app.modules.setup_wizard.wir_not_found)@",
  rejected = "@i18n(app.modules.setup_wizard.wir_rejected)@",
  timeout = "@i18n(app.modules.setup_wizard.wir_timeout)@",
  unsupported = "@i18n(app.modules.setup_wizard.wir_unsupported)@",
  stopped = "@i18n(app.modules.setup_wizard.wir_stopped)@",
  voltage = "@i18n(app.modules.setup_wizard.tel_voltage)@",
  temperature = "@i18n(app.modules.setup_wizard.tel_temperature)@",
  needRestart = "@i18n(app.modules.setup_wizard.wir_need_restart)@",
  needProtocol = "@i18n(app.modules.setup_wizard.wir_need_protocol)@",
  needPort = "@i18n(app.modules.setup_wizard.wir_need_port)@",
  castle = "@i18n(app.modules.setup_wizard.wir_castle)@",
  voltageSource = "@i18n(app.modules.power.voltage_meter_source)@",
  currentSource = "@i18n(app.modules.power.current_meter_source)@",
  sensorVoltage = "@i18n(telemetry.sensor_voltage)@",
  sensorCurrent = "@i18n(telemetry.sensor_current)@",
  srcTitle = "@i18n(app.modules.setup_wizard.pwr_src_title)@",
  srcBody = "@i18n(app.modules.setup_wizard.pwr_src_body)@",
  battery = "@i18n(app.modules.power.battery_name)@",
  cellCount = "@i18n(app.modules.power.cell_count)@",
  batTitle = "@i18n(app.modules.setup_wizard.pwr_bat_title)@",
  batBody = "@i18n(app.modules.setup_wizard.pwr_table_body)@",
  packs = "@i18n(app.modules.setup_wizard.pwr_packs)@",
  smartFuel = "@i18n(app.modules.power.smartfuel_name)@",
  smartFuelRow = "@i18n(sensors.smartfuel)@",
  sfBody = "@i18n(app.modules.setup_wizard.pwr_sf_body)@",
  sfModeOff = "@i18n(app.modules.setup_wizard.pwr_sf_mode_off)@",
  sfModeVoltage = "@i18n(app.modules.setup_wizard.pwr_sf_mode_voltage)@",
  sfModeCurrent = "@i18n(app.modules.setup_wizard.pwr_sf_mode_current)@",
  sfModeCombined = "@i18n(app.modules.setup_wizard.pwr_sf_mode_combined)@",
  sfVoltage = "@i18n(app.modules.setup_wizard.pwr_sf_voltage)@",
  sfMissing = "@i18n(app.modules.setup_wizard.pwr_sf_missing)@",
  loading = "@i18n(app.msg_loading)@",
  loadFailed = "@i18n(app.msg_load_failed_body)@",
}

-- The session's transport, from the bus (one subscription per wizard session).
local transports = package.loaded["rfsuite.setup_wizard.esctelemetry"] or setmetatable({}, {__mode = "k"})
package.loaded["rfsuite.setup_wizard.esctelemetry"] = transports
-- The wiring result of the session. It outlives the step instance, so it still shows after the
-- restart that Found asks for (the step reopens on screen 2).
local outcomes = package.loaded["rfsuite.setup_wizard.esctelemetry.outcomes"] or setmetatable({}, {__mode = "k"})
package.loaded["rfsuite.setup_wizard.esctelemetry.outcomes"] = outcomes

local function hasBit(value, bit)
  return math.floor((value or 0) / (2 ^ bit)) % 2 == 1
end

local function withBit(value, bit, on)
  value = value or 0
  local has = hasBit(value, bit)
  if on and not has then return value + 2 ^ bit end
  if not on and has then return value - 2 ^ bit end
  return value
end

local function copy(t)
  local r = {}
  for k, v in pairs(t) do r[k] = v end
  return r
end

-- The names the Ports page uses (app/pages/ports.lua's UART_NAMES).
local PORT_NAMES = {[20] = "USB VCP", [30] = "SOFTSERIAL1", [31] = "SOFTSERIAL2"}
local USB_VCP = 20
-- The receiver function (ports.lua's FUNCTION_MASK_RX_SERIAL): such a port is locked on the Ports page.
local FUNCTION_MASK_RX_SERIAL = 64

-- The name a port has on this board: the silkscreen name of the board (lib/port_labels.lua, as the
-- Ports page shows it) with the UART name beside it, or the UART name alone.
local function portName(port, board)
  local uart = port.identifier <= UART_MAX and ("UART" .. (port.identifier + 1))
    or PORT_NAMES[port.identifier] or ("Port " .. tostring(port.identifier))
  local silk = board and portLabels.lookup(board.boardDesign, port.identifier, board.boardName)
  if silk then return silk .. " (" .. uart .. ")" end
  return uart
end

local function voltageText(v)
  if v == nil or v < MIN_VOLTAGE then return "--" end
  return string.format("%.1f V", v)
end

local function tempText(t)
  if t == nil then return "--" end
  return string.format("%d °C", math.floor(t + 0.5))
end

local function sourceVoltageText(v)
  if v == nil then return "--" end
  return string.format("%.2f V", v)
end

local function sourceCurrentText(c)
  if c == nil then return "--" end
  return string.format("%.2f A", c)
end

-- The number of packs, 1 to one per battery profile: built once, when the batteries screen is first shown.
local packChoices = nil
local function packChoiceList()
  if not packChoices then
    packChoices = {}
    for n = 1, power.PROFILE_COUNT do packChoices[n] = {text = tostring(n), value = n} end
  end
  return packChoices
end

-- What each SmartFuel mode does (firmware sensors/smartfuel.c), by mode.
local SF_MODE_TEXT = {[0] = T.sfModeOff, [1] = T.sfModeVoltage, [2] = T.sfModeCurrent, [3] = T.sfModeCombined}

local function new(wiz)
  local self = {}
  local scr = ui.new(wiz)
  local picture = art.image("motor-esc", 220, 160)
  -- The blades card comes first on a fresh visit; a restart reopens on the wiring screen.
  local screen = wiz.takeResume() == WIRING and WIRING or BLADES
  local left = false       -- set when the step is left
  local answers = {blades = false}   -- the safety answer, kept across rebuilds
  local pw = power.new(wiz)

  -- The transport the link runs on, from the session. The subscription lives while the step does.
  if not transports[wiz] then
    local state = {}
    state.handler = function(snapshot)
      state.transport = snapshot and snapshot.mspTransport
    end
    transports[wiz] = state
    bus.subscribe("session.update", state.handler)
  end

  local loaded, failed = false, false
  local features = 0       -- the enabled feature bits
  local esc = nil          -- the ESC sensor config
  local ports = {}         -- the serial ports
  local motor = nil        -- the motor config (the protocol decides whether there is a wiring)
  local trial = nil        -- {startedAt, nextPoll, inFlight, combo} while the flight controller tries
  local shownStatus = nil
  local shownVoltage, shownTemp = nil, nil
  local shownVoltageStep, shownCurrentStep = nil, nil   -- the readings on the sources screen
  local packCount = nil    -- the number of packs on the batteries screen, once it is known
  local focusRow = nil     -- the row whose field keeps the focus over a rebuild it caused
  local analogData, analogAt, analogNext = nil, nil, 0

  local protocolValues = {}
  for _, c in ipairs(escSensor.choicesFor(wiz.apiAtLeast(10) and 10 or 0)) do
    protocolValues[#protocolValues + 1] = {text = c[1], value = c[2]}
  end

  local function used() return hasBit(features, ESC_SENSOR_BIT) end

  -- The port that has the ESC sensor function, if any.
  local function escPort()
    for _, p in ipairs(ports) do
      if (p.function_mask or 0) & ESC_SENSOR_FUNCTION ~= 0 then return p end
    end
    return nil
  end

  local function hasEscPort()
    return escPort() ~= nil
  end

  local function freePort()
    for _, p in ipairs(ports) do
      if (p.function_mask or 0) == 0 and p.identifier <= UART_MAX then return p end
    end
    return nil
  end

  wiz.fetch({
    feature = function(ok, err) return featureConfig.buildReadMessage(ok, err) end,
    esc = function(ok, err) return escSensor.buildReadMessage(ok, err) end,
    serial = function(ok, err) return serialConfig.buildReadMessage(ok, err) end,
    motor = function(ok, err) return motorConfig.buildReadMessage(ok, err) end,
  }, function(results, failedAny)
    features = results.feature and results.feature.enabledFeatures or 0
    esc = results.esc
    ports = results.serial and results.serial.ports or {}
    motor = results.motor
    failed = failedAny or esc == nil
    loaded = true
    wiz.rebuild()
  end)

  -- The power settings load on their own: a failed read does not fail the telemetry step.
  pw.load(function() wiz.rebuild() end)

  -- The board's name for its ports, read on its own too: without it the ports show their UART names.
  local board = nil
  wiz.fetch({
    board = function(ok, err) return boardInfo.buildReadMessage(ok, err) end,
  }, function(results)
    board = results.board
    wiz.rebuild()
  end)

  -- Writes: each reads the value it changes first, so the others are kept.
  local function writeFeature(on)
    wiz.send(featureConfig.buildReadMessage(function(f)
      wiz.send(featureConfig.buildWriteMessage({enabledFeatures = withBit(f.enabledFeatures, ESC_SENSOR_BIT, on)}))
    end))
  end

  local function writeEsc(data)
    wiz.send(escSensor.buildWriteMessage(data))
  end

  local function writePort(port, mask)
    port.function_mask = mask
    wiz.send(serialConfig.buildWriteMessage(port))
  end

  -- The values as they are, for Discard.
  local function snapshot()
    local ps = {}
    for i, p in ipairs(ports) do ps[i] = copy(p) end
    return {on = used(), esc = esc and copy(esc) or nil, ports = ps}
  end

  local function restore(o)
    writeFeature(o.on)
    if o.esc then
      esc = copy(o.esc)
      writeEsc(copy(esc))
    end
    for _, p in ipairs(o.ports) do
      local now = nil
      for _, q in ipairs(ports) do if q.identifier == p.identifier then now = q end end
      if now and now.function_mask ~= p.function_mask then writePort(copy(now), p.function_mask) end
    end
    wiz.requestReboot()
    wiz.rebuild()
  end

  local function setUsed(on)
    if on == used() then return end
    wiz.change("esc_telemetry", snapshot(), restore)
    outcomes[wiz] = nil
    features = withBit(features, ESC_SENSOR_BIT, on)
    writeFeature(on)
    if on then
      if not escPort() then
        local free = freePort()
        if free then
          writePort(free, ESC_SENSOR_FUNCTION)
          free.function_mask = ESC_SENSOR_FUNCTION
        end
      end
    else
      local old = escPort()
      if old then writePort(old, 0) end
      -- Drop the stored protocol so validateAndFixConfig does not turn the
      -- feature back on (F.BUS with a master port) at the next save or boot.
      if esc then
        esc.protocol = 0
        writeEsc(copy(esc))
      end
    end
    wiz.requestReboot()
    wiz.rebuild()
  end

  -- The ports the Ports page offers for the ESC sensor: every serial port but the USB VCP, and not
  -- one that receives (a receiver port keeps its function). Choosing one replaces its function, as
  -- on the Ports page, and the port the telemetry had before is freed.
  local function portValues()
    local values = {}
    local current = escPort()
    if not current then values[#values + 1] = {text = T.noPort, value = NO_PORT} end
    for _, p in ipairs(ports) do
      -- Only free ports (and the one already in use) are offered, so an occupied
      -- port (S.Port, GPS, MSP, SBUS out, ...) is never replaced silently.
      local free = (p.function_mask or 0) == 0
      if p.identifier ~= USB_VCP and (free or p == current) then
        values[#values + 1] = {text = portName(p, board), value = p.identifier}
      end
    end
    return values
  end

  local function setPort(identifier)
    if not identifier or identifier == NO_PORT then return end
    local target = nil
    for _, p in ipairs(ports) do if p.identifier == identifier then target = p end end
    local old = escPort()
    if not target or (old and old.identifier == identifier) then return end
    wiz.change("esc_telemetry", snapshot(), restore)
    outcomes[wiz] = nil
    if old then writePort(old, 0) end
    writePort(target, ESC_SENSOR_FUNCTION)
    wiz.requestReboot()
    wiz.rebuild()
  end

  local function setProtocol(v)
    if not esc or v == esc.protocol then return end
    wiz.change("esc_telemetry", snapshot(), restore)
    outcomes[wiz] = nil
    esc.protocol = v
    writeEsc(copy(esc))
    -- The port was opened at boot with the old protocol's baud and callback;
    -- a protocol change only takes effect after a restart.
    wiz.requestReboot()
    wiz.rebuild()
  end

  -- Wiring: the detection. ---------------------------------------------------------------

  local function readValues()
    local transport = transports[wiz] and transports[wiz].transport
    if not transport then return nil, nil end
    return live.value(transport, "voltage"), live.value(transport, "temp_esc")
  end

  -- The ESC's own live reading of a signal, or nil.
  local function escLive(signal)
    local transport = transports[wiz] and transports[wiz].transport
    if not transport then return nil end
    return live.value(transport, signal)
  end

  -- Why detection cannot run now, as the text to show; nil when it can.
  local function blocker()
    if wiz.rebootPending() then return T.needRestart end
    if not esc or (esc.protocol or 0) == 0 then return T.needProtocol end
    if not hasEscPort() then return T.needPort end
    if motor and motor.motor_pwm_protocol == CASTLE then return T.castle end
    return nil
  end

  local function statusText()
    if trial then return i18nFormat.format(T.trying, trial.combo + 1, trialConfig.COMBINATIONS) end
    return outcomes[wiz] or T.idle
  end

  -- The wiring a detection starts from. The firmware walks outward from the configured wiring and
  -- keeps the first one that delivers frames. An ESC that sends telemetry by itself passes at once
  -- with half duplex off, and on that wiring its parameters cannot be read. So for an ESC whose
  -- parameters the wizard can read (lib/esc_params.lua), the walk starts from half duplex (#2739).
  -- Nil when there is no such ESC, or the configured wiring already has half duplex on.
  local function presetFor()
    if not esc or not escParams.familyFor(esc.protocol) or esc.half_duplex == 1 then return nil end
    local preset = copy(esc)
    preset.half_duplex = 1
    -- Pin swap is off only on an F4 board, as in the EdgeTX suite. A board whose name is not known
    -- keeps pin swap on, the setting for the other boards.
    local target = board and board.targetName
    local isF4 = type(target) == "string" and string.find(target, "F4", 1, true) ~= nil
    preset.pin_swap = isF4 and 0 or 1
    return preset
  end

  -- Puts back the ESC sensor config a run started from. The flight controller's cancel restores the
  -- wiring the walk started from, which is the preset when there was one.
  local function putBack(ended)
    if ended and ended.original then writeEsc(copy(ended.original)) end
  end

  -- Ends the run: a cancel makes the flight controller restore its wiring, the page's own values
  -- go back where a preset changed them, and the outcome is shown. Nothing happens when no run is going.
  local function stopWith(text)
    if not trial then return end
    local ended = trial
    trial = nil
    wiz.send(trialConfig.buildCancelMessage())
    putBack(ended)
    outcomes[wiz] = text
    wiz.rebuild()
  end

  local function found(halfDuplex, pinSwap)
    -- A run that started from the preset and found telemetry only: the wiring is kept, and the
    -- status says it cannot program this ESC.
    local presetRun = trial ~= nil and trial.original ~= nil
    trial = nil
    wiz.change("esc_wiring", snapshot(), restore)
    esc.half_duplex = halfDuplex
    esc.pin_swap = pinSwap
    wiz.send(escSensor.buildWriteMessage(copy(esc)))
    wiz.requestReboot()
    outcomes[wiz] = (presetRun and halfDuplex ~= 1) and T.telemetryOnly or T.found
    wiz.rebuild()
  end

  local function fail()
    stopWith(T.unsupported)
  end

  local function handle(d)
    if not trial then return end   -- a late reply, after the run was stopped
    trial.inFlight = false
    local S = trialConfig.STATE
    if d.state == S.RUNNING then
      trial.combo = d.combo_index
      return
    end
    if d.state == S.SUCCESS then
      return found(d.half_duplex, d.pin_swap)
    end
    stopWith(d.state == S.FAILED and T.notFound or T.rejected)
  end

  local function start()
    if trial or blocker() then return end
    outcomes[wiz] = nil
    local t = {startedAt = os.clock(), nextPoll = 0, inFlight = true, combo = 0}
    trial = t
    local preset = presetFor()
    if preset then
      -- The preset is written first, and the walk starts once the write has been answered. A
      -- failed write starts the walk all the same, from the wiring the ESC already had.
      t.original = copy(esc)
      local function startWalk()
        if trial == t then wiz.send(trialConfig.buildStartMessage(handle, fail)) end
      end
      wiz.send(escSensor.buildWriteMessage(preset, startWalk, startWalk))
    else
      wiz.send(trialConfig.buildStartMessage(handle, fail))
    end
    wiz.rebuild()
  end

  local function stop()
    stopWith(T.stopped)
  end

  -- Navigation ---------------------------------------------------------------------------

  local function go(to)
    if to ~= WIRING and trial then stopWith(T.stopped) end
    -- The batteries table starts from the values as they are now: a profile that leaves it goes
    -- back to them.
    if to == BATTERIES and screen ~= BATTERIES then pw.keep() end
    screen = to
    focusRow = nil
    wiz.rebuild()
  end

  -- Moves on to a screen. Changes made on this screen are saved first (Save and continue), as the
  -- step saves them on its last screen; the move waits for the write, and does not run once the
  -- step has been left.
  local function moveTo(to)
    if not wiz.hasPending() then return go(to) end
    wiz.saveThen(function()
      if not left then go(to) end
    end)
  end

  -- The way forward from a screen. A restart owed (the port change on screen 2, a wiring
  -- found on screen 3, or one from before) is done first, and the step reopens on the wiring
  -- screen. Otherwise the next screen follows; after the last one the step is finished.
  local function forwardFrom(from)
    if wiz.rebootPending() then
      wiz.setResume(WIRING)
      wiz.finishStep()
      return
    end
    if from < SCREEN_COUNT then
      moveTo(from + 1)
      return
    end
    wiz.finishStep()
  end

  local function backTo(index)
    return function() go(index - 1) end
  end

  -- Power settings: the readings --------------------------------------------------------

  -- The live reading of a source: the ESC's telemetry, or the flight controller's analog
  -- reading for ADC and F.BUS, only while it is fresh; nil when there is none.
  local function sourceReading(key, signal)
    local source = pw.source(key)
    if source == power.SOURCE_NONE or not pw.loaded then return nil end
    if source == power.SOURCE_ESC then return escLive(signal) end
    local age = analogAt and os.clock() - analogAt
    if not analogData or not age or age > ANALOG_MAX_AGE then return nil end
    if signal == "voltage" then return analogData.voltage / 100 end
    return analogData.current / 100
  end

  -- A reading in hundredths, as it is shown (false for "--"): the text is made only when it changes.
  local function readingStep(v)
    if v == nil then return false end
    return math.floor(v * 100 + 0.5)
  end

  local function pollAnalog(now)
    if now < analogNext then return end
    analogNext = now + ANALOG_INTERVAL
    wiz.send(analog.buildReadMessage(function(d)
      analogData, analogAt = d, os.clock()
    end))
  end

  -- Screens ------------------------------------------------------------------------------

  -- The safety card first: the blades are off before the port and the power settings are touched.
  local function buildBlades()
    scr:text(T.title, T.bladesText)
    scr:picture(picture)
    scr:step(BLADES, SCREEN_COUNT)
    return scr:safety(answers, {{key = "blades", label = T.blades}}, T.start, function() go(SETUP) end)
  end

  local function buildSetup()
    local isUsed = used()

    local accent = wiz.rebootPending() and T.restart or nil
    scr:text(T.title, nil, accent)
    scr:picture(picture)
    local rows = {
      {label = T.telemetry, choice = {
        values = {{text = T.used, value = 1}, {text = T.notUsed, value = 0}},
        get = function() return used() and 1 or 0 end,
        set = function(val) setUsed(tonumber(val) == 1) end}},
      {label = T.protocol, choice = {
        values = protocolValues,
        get = function() return esc and esc.protocol or 0 end,
        set = function(val) setProtocol(tonumber(val)) end,
        disabled = not isUsed}},
      {label = T.port, choice = {
        values = portValues(),
        get = function() local p = escPort(); return p and p.identifier or NO_PORT end,
        set = function(val) setPort(tonumber(val)) end,
        disabled = not isUsed}},
    }
    local field = scr:checks(rows)
    scr:step(SETUP, SCREEN_COUNT)
    local rowField = scr:row(nil, nil, wiz.forward(function() forwardFrom(SETUP) end))
    return field or rowField
  end

  local function buildWiring()
    local accent = wiz.rebootPending() and T.wiringRestart or nil
    scr:text(T.wiringTitle, nil, accent)
    scr:picture(picture)

    local running = trial ~= nil
    local reason = (not running) and blocker() or nil
    shownStatus = statusText()
    local v, t = readValues()
    shownVoltage, shownTemp = v, t
    local rows = {
      {label = T.status, value = shownStatus},
      {label = T.wiring,
        answer = running and T.stop or T.detect,
        press = running and stop or start,
        disabled = reason ~= nil},
      {label = T.voltage, value = voltageText(v)},
      {label = T.temperature, value = tempText(t)},
    }
    if reason then rows[#rows + 1] = {note = reason} end
    local field = scr:checks(rows)
    scr:step(WIRING, SCREEN_COUNT)
    local rowField = scr:row(backTo(WIRING), nil, wiz.forward(function() forwardFrom(WIRING) end))
    return field or rowField
  end

  -- The drop-down values of a source: the known sources, and the stored one when it is not known.
  local function sourceValues(key)
    local values = {}
    for i, c in ipairs(power.SOURCE_CHOICES) do values[i] = c end
    local current = pw.source(key)
    local known = false
    for _, c in ipairs(values) do if c.value == current then known = true end end
    if not known then values[#values + 1] = {text = tostring(current), value = current} end
    return values
  end

  -- The voltage and the current source on one card, each a drop-down with its reading below.
  local function buildSources()
    scr:text(T.srcTitle, T.srcBody)
    scr:picture(art.power("voltage"))
    local volts = sourceReading("voltageMeterSource", "voltage")
    local amps = sourceReading("currentMeterSource", "current")
    shownVoltageStep, shownCurrentStep = readingStep(volts), readingStep(amps)
    local rows = {
      {label = T.voltageSource, choice = {
        values = sourceValues("voltageMeterSource"),
        get = function() return pw.source("voltageMeterSource") end,
        set = function(val)
          pw.setSource("voltageMeterSource", tonumber(val))
          focusRow = VOLTAGE_SOURCE_ROW
          wiz.rebuild()
        end}},
      {label = T.sensorVoltage, value = sourceVoltageText(volts)},
      {label = T.currentSource, choice = {
        values = sourceValues("currentMeterSource"),
        get = function() return pw.source("currentMeterSource") end,
        set = function(val)
          pw.setSource("currentMeterSource", tonumber(val))
          focusRow = CURRENT_SOURCE_ROW
          wiz.rebuild()
        end}},
      {label = T.sensorCurrent, value = sourceCurrentText(amps)},
    }
    local field = scr:checks(rows, focusRow)
    focusRow = nil
    scr:step(SOURCES, SCREEN_COUNT)
    local rowField = scr:row(backTo(SOURCES), nil, wiz.forward(function() forwardFrom(SOURCES) end))
    return field or rowField
  end

  -- The pilot's number of packs. Fewer: the profiles that leave the table go back to the values
  -- they had when the table opened, so nothing changed in them is written. Never fewer than
  -- reach the active battery profile: the one the flight controller flies on stays in view.
  local function setPackCount(n)
    n = tonumber(n)
    if not n or n < 1 or n > power.PROFILE_COUNT then return end
    local active = pw.activeProfile()
    if active and n < active + 1 then n = active + 1 end
    if n == packCount then
      -- The list may show the count asked for; put it back to the one kept
      focusRow = PACKS_ROW
      wiz.rebuild()
      return
    end
    if n < packCount then pw.keepFrom(n) end
    packCount = n
    focusRow = PACKS_ROW
    wiz.rebuild()
  end

  -- One battery profile's cell: its cell count as a list and its capacity (in mAh, as the body
  -- says: the unit does not fit beside both fields on the X18). On firmware without a cell count
  -- per profile, the capacity alone.
  local function batteryCell(index)
    local cell = {label = T.battery .. " " .. (index + 1),
      number = {0, power.CAPACITY_MAX,
        function() return pw.capacity(index) end,
        function(val) pw.setCapacity(index, val) end}}
    if pw.hasProfileCells() then
      cell.choice = {values = power.CELL_CHOICES,
        get = function() return pw.profileCells(index) end,
        set = function(val) pw.setProfileCells(index, tonumber(val)) end}
    end
    return cell
  end

  -- The batteries as one table: the number of packs, then the packs two to a row, Battery 1 and
  -- 2 on the first. Firmware without a cell count per profile has its one cell count beside the
  -- number of packs.
  local function buildBatteries()
    if not packCount then packCount = pw.usedProfiles() end
    scr:text(T.batTitle, T.batBody)
    scr:wide()
    local packs = {values = packChoiceList(), get = function() return packCount end, set = setPackCount}
    local rows
    if pw.hasProfileCells() then
      rows = {{label = T.packs, choice = packs}}
    else
      rows = {{cells = {
        {label = T.packs, choice = packs},
        {label = T.cellCount, choice = {values = power.CELL_CHOICES,
          get = function() return pw.cellCount() end,
          set = function(val) pw.setCellCount(tonumber(val)) end}}}}}
    end
    for first = 0, packCount - 1, PACKS_PER_ROW do
      local cells = {}
      for index = first, math.min(first + PACKS_PER_ROW, packCount) - 1 do
        cells[#cells + 1] = batteryCell(index)
      end
      rows[#rows + 1] = {cells = cells, columns = PACKS_PER_ROW}
    end
    local field = scr:checks(rows, focusRow)
    focusRow = nil
    scr:step(BATTERIES, SCREEN_COUNT)
    local rowField = scr:row(backTo(BATTERIES), nil, wiz.forward(function() forwardFrom(BATTERIES) end))
    return field or rowField
  end

  local function buildSmartFuel()
    scr:text(T.smartFuel, T.sfBody)
    scr:picture(art.power("smartfuel"))
    local rows
    if not pw.hasSmartFuel() then
      rows = {{note = T.sfMissing}}
    else
      rows = {
        {label = T.smartFuelRow, choice = {
          values = power.MODE_CHOICES,
          get = function() return pw.mode() end,
          set = function(val) pw.setMode(tonumber(val)); focusRow = 1; wiz.rebuild() end}},
        {note = SF_MODE_TEXT[pw.mode()] or "", plain = true},
      }
      if pw.voltageMissing() then rows[#rows + 1] = {note = T.sfVoltage} end
    end
    local field = scr:checks(rows, focusRow)
    focusRow = nil
    scr:step(SMARTFUEL, SCREEN_COUNT)
    local rowField = scr:row(backTo(SMARTFUEL), nil, wiz.forward(function() forwardFrom(SMARTFUEL) end))
    return field or rowField
  end

  function self.build()
    scr:begin()
    if failed then
      scr:text(T.title, T.loadFailed)
      return scr:row()
    end
    if not loaded then
      scr:text(T.title, T.loading)
      return scr:row()
    end
    if screen == BLADES then return buildBlades() end
    if screen == WIRING then return buildWiring() end
    if screen == SETUP then return buildSetup() end
    if not pw.loaded then
      scr:text(T.title, T.loading)
      return scr:row()
    end
    if not pw.battery and screen ~= SMARTFUEL then
      scr:text(T.title, T.loadFailed)
      return scr:row()
    end
    if screen == SOURCES then return buildSources() end
    if screen == BATTERIES then return buildBatteries() end
    return buildSmartFuel()
  end

  function self.paint() scr:paint() end

  -- The status and the readings update in place, without a rebuild.
  local function updateWiringInPlace()
    local changed = false
    local text = statusText()
    if text ~= shownStatus then
      shownStatus = text
      changed = scr:setCheckValue(STATUS_ROW, text) or changed
    end
    local v, t = readValues()
    if v ~= shownVoltage then
      shownVoltage = v
      changed = scr:setCheckValue(VOLTAGE_ROW, voltageText(v)) or changed
    end
    if t ~= shownTemp then
      shownTemp = t
      changed = scr:setCheckValue(TEMP_ROW, tempText(t)) or changed
    end
    if changed then wiz.invalidate() end
  end

  local function updateSourcesInPlace()
    local changed = false
    local v = sourceReading("voltageMeterSource", "voltage")
    local step = readingStep(v)
    if step ~= shownVoltageStep then
      shownVoltageStep = step
      changed = scr:setCheckValue(VOLTAGE_READING_ROW, sourceVoltageText(v)) or changed
    end
    v = sourceReading("currentMeterSource", "current")
    step = readingStep(v)
    if step ~= shownCurrentStep then
      shownCurrentStep = step
      changed = scr:setCheckValue(CURRENT_READING_ROW, sourceCurrentText(v)) or changed
    end
    if changed then wiz.invalidate() end
  end

  -- A source the flight controller measures itself (ADC, F.BUS): its reading is polled.
  local function readsFc(key)
    local source = pw.source(key)
    return source ~= power.SOURCE_ESC and source ~= power.SOURCE_NONE
  end

  -- Polls while the wiring trial runs, and gives up after the timeout. The readings and the
  -- source readings follow in place; flight controller analog readings are polled.
  function self.wakeup()
    if not loaded or failed then return end
    local now = os.clock()
    if screen == WIRING then
      updateWiringInPlace()
      if not trial then return end
      if now - trial.startedAt > TRIAL_TIMEOUT then
        return stopWith(T.timeout)
      end
      if trial.inFlight or now < trial.nextPoll then return end
      trial.inFlight = true
      trial.nextPoll = now + POLL_INTERVAL
      wiz.send(trialConfig.buildPollMessage(handle, fail))
      return
    end
    if screen == SOURCES then
      if readsFc("voltageMeterSource") or readsFc("currentMeterSource") then pollAnalog(now) end
      updateSourcesInPlace()
    end
  end

  -- The link was lost or the model armed: a running trial stops, and the step stays. The
  -- readings come back with the session, so the transport subscription stays (#3050).
  function self.released()
    if trial then stopWith(T.stopped) end
    scr:refresh()
  end

  -- The step is closed (Back, the picker, another step): the transport subscription goes.
  function self.leave()
    left = true
    if trial then stopWith(T.stopped) end
    local state = transports[wiz]
    if state and state.handler then
      bus.unsubscribe("session.update", state.handler)
      transports[wiz] = nil
    end
  end

  return self
end

return {new = new, owned = OWNED}
