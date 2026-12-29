-- Flight phase and flight extremes, owned by the session (#2344).
--
-- The session calls update(session, read) every tick, so the phase and the extremes
-- are kept whether a dashboard is open or not. `read` is lib/live_sensors.lua's
-- read(): the same sensor values the dashboard shows. The dashboard and the ActiveLook widget
-- only read the result from the session snapshot (`flightState`, `flight`).
--
-- Phases: preflight, armed, inflight, postflight, offline. The rules are the ones the
-- dashboard used to apply itself (its tracker plus the reconnect and craft-change
-- resets around it).

local flight_stats = {}

local STAT_SUFFIXES = {
  rssi = "Rssi",
  link = "Link",
  vfr = "Vfr",
  voltage = "Voltage",
  cell_voltage = "CellVoltage",
  consumption = "Consumption",
  smartconsumption = "Consumption",
  current = "Current",
  throttle_percent = "ThrottlePercent",
  rpm = "Rpm",
  headspeed = "Rpm",
  tailspeed = "Tailspeed",
  smartfuel = "FuelPercent",
  fuel = "FuelPercent",
  temp_mcu = "TempMcu",
  temp_esc = "TempEsc",
  bec_voltage = "BecVoltage",
  altitude = "Altitude",
  watts = "Watts",
}

local STAT_ALIASES = {
  headspeed = "rpm",
  smartconsumption = "consumption",
  fuel = "smartfuel",
}

local PRESENTATION_STAT_SOURCES = {
  "voltage",
  "cell_voltage",
  "current",
  "consumption",
  "smartconsumption",
  "throttle_percent",
  "rpm",
  "headspeed",
  "tailspeed",
  "link",
  "rssi",
  "vfr",
  "smartfuel",
  "fuel",
  "temp_mcu",
  "temp_esc",
  "bec_voltage",
  "altitude",
  "watts",
  "esc_load",
}

-- The entry key for a sensor name: an alias shares the entry of the name it stands for.
local function statKey(name)
  return STAT_ALIASES[name or ""] or name
end

-- Sampled every in-flight tick, three slots per sensor: name, min key, max key (false
-- where the sensor has no flat min/max). Built once here, so a tick allocates no key
-- strings. An alias reads the same value as the name it stands for, so it is skipped.
local ROWS = {}
for _, name in ipairs(PRESENTATION_STAT_SOURCES) do
  if not STAT_ALIASES[name] then
    local suffix = STAT_SUFFIXES[name]
    ROWS[#ROWS + 1] = name
    ROWS[#ROWS + 1] = suffix and ("min" .. suffix) or false
    ROWS[#ROWS + 1] = suffix and ("max" .. suffix) or false
  end
end

-- One value into the extremes: flat min/max keys (when given) and the
-- {min, max, sum, count, avg} entry under `key`. Shared with the dashboard's own
-- sensor samples (widgets/dashboard/context.lua).
-- `noMin` leaves both minima out: those are taken by the powered gate below.
local function sample(stats, minKey, maxKey, key, value, noMin)
  value = tonumber(value)
  if value == nil then return end
  if minKey then
    if not noMin and (stats[minKey] == nil or value < stats[minKey]) then stats[minKey] = value end
    if stats[maxKey] == nil or value > stats[maxKey] then stats[maxKey] = value end
  end
  local entry = stats[key]
  if not entry then
    entry = {min = (not noMin) and value or nil, max = value, sum = 0, count = 0, avg = value}
    stats[key] = entry
  end
  if not noMin and value < entry.min then entry.min = value end
  if value > entry.max then entry.max = value end
  entry.sum = entry.sum + value
  entry.count = entry.count + 1
  entry.avg = entry.sum / entry.count
end

-- The powered gate for the minima of headspeed and current (#2344), as the EdgeTX suite's
-- flight record has it (tasks/events/telemetry/flight_record.lua, EdgeTX PR #384).
--
-- A minimum taken over the whole flight phase is the minimum of the spool-up and the
-- spool-down: the first readings after arming are the lowest of the flight, and minimum
-- current reads 0 A. So these two minima are only taken while the rotor is under power.
-- The maxima, and every other value, keep the whole flight phase. The headspeed band of each
-- PID profile is gated on both ends (offerRpm, #2372).
--
-- With the FC's governor state, "under power" is ACTIVE (4) or BYPASS (9) held for 2 s. The
-- state is trusted once a value in its own range has been seen in this flight; without it
-- (governor off, or the sensor not sent) the head has to turn (>= 100 rpm) and be driven
-- (throttle >= 25 % or current >= 1.5 A) for 4 s. Either way a minimum is offered 2 s late, and
-- only if the reading was itself under that gate when taken and the gate still finds the rotor
-- under power then. The spool-up ramp and the last 2 s of a stretch -- a spool-down, a bogging
-- head, or a throttle cut that the governor state has not reported yet (#2913) -- never count.
-- The gate runs on the EdgeTX cadence of 0.5 s, so the hold and the delay are the same there.
local POWERED_GOVERNOR_STATE = {[4] = true, [9] = true}
local SPINNING_RPM = 100
local DRIVEN_THROTTLE_PERCENT = 25
local DRIVEN_CURRENT = 1.5
local GATE_INTERVAL = 0.5
local POWERED_HOLD_SAMPLES = 4
local POWERED_TAIL_SAMPLES = 4

-- Offers the current's minimum through the gate. `line` holds the last four gate samples of
-- this sensor, slots 5 to 8 the powered flag of each sample as it was taken. The value offered is
-- the one of four samples ago, and only if it was itself under power then and is still under power
-- now (the same rule as offerRpm: a spool-up ramp never sets it). This holds with the governor
-- state too (#2913): the state reaches the radio late, so a reading taken as the throttle is cut
-- still finds the gate open for a while, and the four-sample wait keeps it out.
local function offerMin(self, line, key, minKey, value)
  value = tonumber(value)
  local powered = self.powered
  value, line[1], line[2], line[3], line[4] = line[1], line[2], line[3], line[4], value
  powered, line[5], line[6], line[7], line[8] = line[5], line[6], line[7], line[8], powered
  if not powered or not self.powered or value == nil then return end
  local stats = self.stats
  if stats[minKey] == nil or value < stats[minKey] then stats[minKey] = value end
  local entry = stats[key]
  if entry and (entry.min == nil or value < entry.min) then entry.min = value end
end

-- The headspeed band of each PID profile (#2372): PID profiles 1 to 3 have one pair each,
-- profiles 4 to 6 feed the overall extremes only. The bands live in their own table
-- (self.bands), not in the stats table: six more keys there would double its hash part.
-- The key strings are literals, so a gate tick builds none.
local PROFILE_MAX_KEY = {"maxRpmP1", "maxRpmP2", "maxRpmP3"}
local PROFILE_MIN_KEY = {"minRpmP1", "minRpmP2", "minRpmP3"}

-- Offers the headspeed through the gate: the overall minimum, and the band of the PID profile
-- it was read on. Both ends of a band are gated on `powered`, the maximum as well as the
-- minimum, so spool-up and spool-down never widen a profile's band.
--
-- `line` holds the last four gate samples of the headspeed. Its slots 5 to 8 hold the profile
-- of each of those samples, so a reading is booked to the profile the flight controller was on
-- when it was taken (EdgeTX flight_record.lua, trackProfiles). Slots 9 to 12 hold the powered
-- flag of each sample at the time it was taken. The three registers move four samples later,
-- together. Nothing new is allocated.
--
-- A reading is offered only when it was itself under power when taken (its slot 9 to 12 flag)
-- and the gate is still powered now. Without the first check a spool-up ramp under throttle
-- would enter the band: the four-sample lag would offer a reading taken before the gate
-- confirmed the drive (#2372 review). The lag holds with the governor state too (#2913), for the
-- same reason as offerMin: a reading taken as the throttle is cut must not set a minimum.
local function offerRpm(self, value, profile)
  value = tonumber(value)
  -- The band's maximum is taken on the reading as it comes, while the gate has the rotor under
  -- power (self.powered is the confirmed state). A peak that a throttle cut follows within 2 s
  -- keeps its place. The band's minimum still waits for the four-sample lag below.
  if self.powered and value ~= nil and value > 0 then
    local maxKey = PROFILE_MAX_KEY[profile]
    if maxKey and (self.bands[maxKey] == nil or value > self.bands[maxKey]) then self.bands[maxKey] = value end
  end
  local line = self.rpmLine
  local powered = self.powered
  value, line[1], line[2], line[3], line[4] = line[1], line[2], line[3], line[4], value
  profile, line[5], line[6], line[7], line[8] = line[5], line[6], line[7], line[8], profile
  powered, line[9], line[10], line[11], line[12] = line[9], line[10], line[11], line[12], powered
  if not powered or not self.powered or value == nil or value <= 0 then return end
  local stats = self.stats
  if stats.minRpm == nil or value < stats.minRpm then stats.minRpm = value end
  local entry = stats.rpm
  if entry and (entry.min == nil or value < entry.min) then entry.min = value end
  local minKey = PROFILE_MIN_KEY[profile]
  if minKey then
    local bands = self.bands
    if bands[minKey] == nil or value < bands[minKey] then bands[minKey] = value end
  end
end

local FlightStats = {}
FlightStats.__index = FlightStats

function FlightStats:clear()
  for key in pairs(self.stats) do self.stats[key] = nil end
  for key in pairs(self.bands) do self.bands[key] = nil end
  -- The sample histories of the last flight: a new flight books only its own readings (#2913).
  for i = 1, 12 do self.rpmLine[i] = nil end
  for i = 1, 8 do self.currentLine[i] = nil end
  self.headspeedVariancePct = nil
  self.govStateSeen = false
  self.poweredSamples = 0
  self.powered = false
  self.gateAt = nil
end

-- The voltage and cell count at the moment the flight ends. The post-flight tiles
-- show these, not the live values, which change once the pack is unplugged or the
-- next pack is plugged in (#2663). Kept in the stats table, so the next flight's
-- clear() drops it, and an offline phase keeps it.
function FlightStats:land(s, read)
  local voltage = tonumber((read(s, "voltage"))) -- read() also returns the unit
  if voltage == nil then return end
  local cells = s.batteryConfig and tonumber(s.batteryConfig.cellCount)
  -- A configured count of 0 is auto-detect: the count comes from Cel#, as in live_sensors.
  if cells == nil or cells <= 0 then cells = tonumber(s.telemetryCellCount) end
  self.stats.landing = {voltage = voltage, cells = cells}
end

-- The dashboard's "reset flight" action, and the start state.
function FlightStats:reset()
  self.phase = "preflight"
  self.flown = false
  self.lastArmed = false
  self:clear()
end

-- True while the record holds the statistics of a flight that flew. Arming clears it, so an
-- armed-and-disarmed flight that never left the ground has none, and the flight log writes
-- that flight without them (#2345).
function FlightStats:holdsFlight()
  return self.flown == true
end

function flight_stats.new()
  -- Four more slots of rpmLine hold the profile register (see offerRpm).
  local self = setmetatable({stats = {}, bands = {}, rpmLine = {}, currentLine = {}}, FlightStats)
  self:reset()
  return self
end

-- One tick. `s` is the session: connected, isArmed, mcuId, governorState, rxMap,
-- throttlePercent and the fields `read` takes its values from. Returns the phase.
function FlightStats:update(s, read, now)
  local previous = self.phase
  local connected = s.connected == true
  local armed = s.isArmed == true
  local mcuId = s.mcuId

  -- A different craft: nothing of the previous one carries over.
  if mcuId ~= self.prevMcuId and connected and mcuId and mcuId ~= "" then
    if self.lastMcuId and self.lastMcuId ~= mcuId then self:reset() end
    self.lastMcuId = mcuId
  end
  -- The link is back: a finished flight is closed, the extremes start empty. A flight the flight
  -- timer still holds (s.flightHeld, set by the session) is the same flight: its extremes from
  -- before the drop stay, so the flight log writes them with the flight (#2345).
  if connected and not self.prevConnected and not s.flightHeld then
    if previous == "postflight" or previous == "offline" then self:reset() else self:clear() end
  end

  -- In flight: the governor drives the rotors, or the radio's throttle channel
  -- (RX_MAP), or until RX_MAP is known the FC's telemetry throttle, is above 35.
  local flying = false
  if armed and connected then
    local governor = s.governorState
    if type(governor) == "number" and governor >= 4 and governor <= 8 then
      flying = true
    else
      local member = s.rxMap and s.rxMap.throttle
      local value
      if type(member) == "number" then
        if self.throttleMember ~= member then
          self.throttleMember = member
          self.throttleSource = CATEGORY_CHANNEL ~= nil
            and system.getSource({category = CATEGORY_CHANNEL, member = member, options = 0}) or nil
        end
        value = self.throttleSource and self.throttleSource:value()
      end
      if type(value) ~= "number" then value = s.throttlePercent end
      flying = type(value) == "number" and value > 35
    end
  end

  -- `flown` is set exactly while the phase is inflight, postflight or offline.
  -- A held flight that reconnects armed is the same flight: the session reports the arm state
  -- as unknown while the link is down, so the offline tick has lastArmed=false, and this must
  -- not start a new arming (which would clear the extremes of the flight the timer still holds).
  local mode
  if self.flown and not connected then
    self.flown = true
    mode = "offline"
  elseif armed and not self.lastArmed and not (self.flown and s.flightHeld == true) then
    self.flown = false
    mode = "armed"
  elseif flying then
    self.flown = true
    mode = "inflight"
  elseif self.flown then
    -- Armed after a flight holds inflight through a gap in the spool-up check.
    mode = armed and "inflight" or "postflight"
  else
    mode = armed and "armed" or "preflight"
  end
  self.lastArmed = armed
  self.phase = mode
  if mode == "postflight" and previous ~= "postflight" then self:land(s, read) end

  if mode == "inflight" then
    if previous == "preflight" or previous == "armed" then self:clear() end
    -- A link that has not yet confirmed the owner's UID may be another flight controller: its samples
    -- stay out of the flight's extremes until the UID matches (#2345). The phase still follows the link.
    local sampling = s.flightLinkUnconfirmed ~= true
    local stats, rpm, current, throttle = self.stats, nil, nil, nil
    if sampling then
      for i = 1, #ROWS, 3 do
        local name = ROWS[i]
        local value = read(s, name)
        local gated = name == "rpm" or name == "current"
        sample(stats, ROWS[i + 1], ROWS[i + 2], name, value, gated)
        if name == "rpm" then rpm = tonumber(value)
        elseif name == "current" then current = tonumber(value)
        elseif name == "throttle_percent" then throttle = tonumber(value) end
      end

      now = now or os.clock()
      if self.gateAt == nil or now >= self.gateAt then
        self.gateAt = now + GATE_INTERVAL
        local governor = tonumber(s.governorState)
        if governor and governor >= 1 and governor <= 9 then self.govStateSeen = true end
        local gate, need
        if self.govStateSeen then
          gate = POWERED_GOVERNOR_STATE[governor] == true
          need = POWERED_HOLD_SAMPLES
        else
          gate = (rpm or 0) >= SPINNING_RPM
            and ((throttle or 0) >= DRIVEN_THROTTLE_PERCENT or (current or 0) >= DRIVEN_CURRENT)
          need = POWERED_HOLD_SAMPLES + POWERED_TAIL_SAMPLES
        end
        self.poweredSamples = gate and self.poweredSamples + 1 or 0
        self.powered = self.poweredSamples >= need
        offerRpm(self, rpm, s.pidProfile)
        offerMin(self, self.currentLine, "current", "minCurrent", current)
      end
      local entry = stats.rpm
      if rpm and entry and entry.avg > 0 then
        self.headspeedVariancePct = math.floor(math.abs(rpm - entry.avg) / entry.avg * 100 + 0.5)
      end
    end
  end

  self.prevConnected = connected
  self.prevMcuId = mcuId
  return mode
end

flight_stats.sample = sample
flight_stats.statKey = statKey
flight_stats.STAT_SUFFIXES = STAT_SUFFIXES

-- The layout a phase draws with: armed draws preflight, offline draws postflight.
function flight_stats.layoutPhase(mode)
  if mode == "armed" then return "preflight" end
  if mode == "offline" then return "postflight" end
  return mode
end

package.loaded["rfsuite.lib.flight_stats"] = flight_stats
return flight_stats
