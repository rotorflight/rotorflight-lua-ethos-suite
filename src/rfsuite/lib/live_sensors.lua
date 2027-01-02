-- Live telemetry sources and the dashboard's sensor values (#2344).
--
-- Moved here from widgets/dashboard/context.lua so the session reads the same values
-- the dashboard shows while it records the flight extremes, with the dashboard closed.
-- Both share this one copy, so there is a single source cache for both.
--
-- read(state, name) takes any table with the session's field names (the session
-- itself, or the dashboard widget, which copies them from the session snapshot).

if package.loaded["rfsuite.lib.live_sensors"] then
  return package.loaded["rfsuite.lib.live_sensors"]
end

-- Loaded on the first fallback that needs it: most callers never read the fuel level.
local smartfuel_reserve = nil
local function reserveModule()
  if not smartfuel_reserve then
    local requireModule = package.loaded["rfsuite.lib.require"] or assert(loadfile("lib/require.lua"))()
    smartfuel_reserve = requireModule("lib/smartfuel_reserve.lua")
  end
  return smartfuel_reserve
end

local live_sensors = {}

local liveSourceCache = {}
local liveMissRetryAt = {}
local liveMissCount = {}
local liveRevalidateAt = {}
-- Same fix as lib/telemetry_sensors.lua's own MISS_RETRY_INITIAL/_MAX: a flat
-- 5s lockout from the first miss meant a box whose sensor simply hadn't
-- broadcast yet (common right after connect) stayed blank for up to 5s
-- rather than the fraction of a second it actually took to start
-- broadcasting. Exponential backoff keeps the same eventual 5s cap for a
-- sensor that's genuinely absent on this build, while resolving a merely-late
-- one much sooner.
local LIVE_MISS_RETRY_INITIAL = 0.5
local LIVE_MISS_RETRY_MAX = 5.0
local LIVE_MISS_RETRY_MULTIPLIER = 2
-- Same fix as lib/telemetry_sensors.lua's own REVALIDATE_INTERVAL, ported
-- here after noticing this cache never got it: liveSensorSource() picks the
-- *first* candidate that resolves and, unlike the miss path above, kept it
-- forever with no way back through the candidate list. If that first hit is
-- a stale/unwired duplicate sensor slot -- or one Ethos discovered before it
-- ever carried a real reading -- the box using it (e.g. the header's rssi
-- step-gauge) gets stuck showing that slot's value (often 0/nil) for the
-- rest of the session, exactly the "populates once, then stops updating"
-- symptom lib/telemetry_sensors.lua's own comment describes. Re-running the
-- scan every LIVE_REVALIDATE_INTERVAL seconds gives a better candidate that
-- shows up later a chance to take over, without rescanning every wakeup.
local LIVE_REVALIDATE_INTERVAL = 8.0

-- Each protocol's candidates, in the order they are tried, live in their own
-- file and are loaded on the first lookup on that protocol: a model uses one
-- protocol, and the other's list would only sit in the heap. false marks a
-- protocol with no list.
local CANDIDATE_DIR = "lib/live_sensor_candidates/"
local LIVE_SENSOR_CANDIDATES = {}

local function normalizeLiveSensorName(name)
  if name == "headspeed" then return "rpm" end
  return name
end

local function liveProtocol(state)
  local protocol = state and state.mspTransport
  if protocol == "sport" or protocol == "crsf" then return protocol end
  return nil
end

local function liveSensorSource(protocol, name)
  name = normalizeLiveSensorName(name)
  if not protocol or not name then return nil end

  local byProtocol = liveSourceCache[protocol]
  if not byProtocol then
    byProtocol = {}
    liveSourceCache[protocol] = byProtocol
  end

  local now = os.clock()
  local source = byProtocol[name]
  if source then
    local revalidate = liveRevalidateAt[protocol]
    local dueAt = revalidate and revalidate[name]
    if not dueAt or now < dueAt then return source end
    -- Due for a recheck: fall through and re-scan candidates instead of
    -- trusting this cached source forever (see LIVE_REVALIDATE_INTERVAL's
    -- comment above).
    byProtocol[name] = nil
    source = nil
  end

  local misses = liveMissRetryAt[protocol]
  if misses and misses[name] and now < misses[name] then return nil end

  local byName = LIVE_SENSOR_CANDIDATES[protocol]
  if byName == nil then
    local chunk = (protocol == "sport" or protocol == "crsf") and loadfile(CANDIDATE_DIR .. protocol .. ".lua")
    byName = chunk and chunk() or false
    LIVE_SENSOR_CANDIDATES[protocol] = byName
  end
  local candidates = byName and byName[name]
  if not candidates then return nil end
  for i = 1, #candidates do
    source = system.getSource(candidates[i])
    if source then
      byProtocol[name] = source
      if misses then misses[name] = nil end
      local missCounts = liveMissCount[protocol]
      if missCounts then missCounts[name] = nil end
      local revalidate = liveRevalidateAt[protocol]
      if not revalidate then
        revalidate = {}
        liveRevalidateAt[protocol] = revalidate
      end
      revalidate[name] = now + LIVE_REVALIDATE_INTERVAL
      return source
    end
  end

  if not misses then
    misses = {}
    liveMissRetryAt[protocol] = misses
  end
  local missCounts = liveMissCount[protocol]
  if not missCounts then
    missCounts = {}
    liveMissCount[protocol] = missCounts
  end
  local count = (missCounts[name] or 0) + 1
  missCounts[name] = count
  local interval = math.min(LIVE_MISS_RETRY_INITIAL * (LIVE_MISS_RETRY_MULTIPLIER ^ (count - 1)), LIVE_MISS_RETRY_MAX)
  misses[name] = now + interval
  return nil
end

local function liveSensorValue(protocol, name)
  local source = liveSensorSource(protocol, name)
  if not source then return nil end
  if source.state and source:state() == false then return nil end
  return source:value()
end

local function sensorValue(widget, name)
  if not widget then return nil end
  if widget.connected ~= true then return nil end
  local protocol = liveProtocol(widget)
  if name == "voltage" then return widget.voltage or liveSensorValue(protocol, name), "V" end
  if name == "cell_voltage" then
    -- A configured count of 0 is auto-detect: the count the radio reads from Cel#, as in EdgeTX.
    local cells = widget.batteryConfig and tonumber(widget.batteryConfig.cellCount)
    if cells == nil or cells <= 0 then cells = tonumber(widget.telemetryCellCount) end
    local voltage = tonumber(widget.voltage) or tonumber(liveSensorValue(protocol, "voltage"))
    if cells and cells > 0 and voltage then return voltage / cells, "V" end
    return nil, "V"
  end
  if name == "consumption" or name == "smartconsumption" then return widget.consumption or liveSensorValue(protocol, "consumption"), "mAh" end
  if name == "current" then return widget.current or liveSensorValue(protocol, name), "A" end
  if name == "throttle_percent" then return widget.throttlePercent or liveSensorValue(protocol, name), "%" end
  if name == "rpm" or name == "headspeed" then return widget.rpm or liveSensorValue(protocol, name), "rpm" end
  if name == "tailspeed" then return liveSensorValue(protocol, name), "rpm" end
  if name == "link" then return widget.linkQuality or liveSensorValue(protocol, name), "dB" end
  if name == "rssi" or name == "vfr" then return liveSensorValue(protocol, name), "%" end
  if name == "smartfuel" or name == "fuel" then
    if widget.fuelPercent then return widget.fuelPercent, "%" end
    -- The flight controller's own level has the consumption reserve off (tasks/session.lua, updateFuel).
    -- Until SmartFuel has a value, the fallback takes the reserve off that level too, once the battery
    -- settings are there (#3078). Without them it stays the level as sent. The suite's own Smart Fuel
    -- sensor (0x5FE1, the second candidate) already has the reserve, so it is answered as it is.
    local fc = liveSensorValue(protocol, "smartfuel_fc")
    if fc == nil then return liveSensorValue(protocol, "smartfuel"), "%" end
    local warning = widget.batteryConfig and tonumber(widget.batteryConfig.consumptionWarningPercentage)
    if warning then return reserveModule().applyPercent(fc, warning), "%" end
    return fc, "%"
  end
  if name == "watts" then
    local voltage = tonumber(widget.voltage) or tonumber(liveSensorValue(protocol, "voltage"))
    local current = tonumber(widget.current) or tonumber(liveSensorValue(protocol, "current"))
    if voltage and current then return voltage * current, "W" end
    return nil, "W"
  end
  -- Derived, not measured: the current as a percentage of the speed controller's own limit (#2355).
  -- Nil where no limit is on file for the model, which a box draws as `--`.
  if name == "esc_load" then
    local limit = tonumber(widget.escCurrentLimit)
    local current = tonumber(widget.current) or tonumber(liveSensorValue(protocol, "current"))
    if limit and limit > 0 and current then return current / limit * 100, "%" end
    return nil, "%"
  end
  if name == "governor" then return widget.governorState end
  if name == "pid_profile" then return widget.pidProfile end
  if name == "rate_profile" then return widget.rateProfile end
  if name == "battery_profile" then return widget.batteryProfile end
  if name == "temp_mcu" then return widget.tempMcu or liveSensorValue(protocol, name), "°C" end
  if name == "temp_esc" then return widget.tempEsc or liveSensorValue(protocol, name), "°C" end
  if name == "bec_voltage" then return widget.becVoltage or liveSensorValue(protocol, name), "V" end
  if name == "altitude" then return liveSensorValue(protocol, name), "m" end
  if name == "armflags" then
    if widget.isArmed == true then return 1 end
    if widget.isArmed == false then return 0 end
  end
  if name == "armdisableflags" then return widget.armDisableFlags end
  return nil
end

live_sensors.source = liveSensorSource
live_sensors.value = liveSensorValue
live_sensors.read = sensorValue

-- Drops the resolved sources and the miss backoff, as a theme reload did before.
function live_sensors.reset()
  for _, t in ipairs({liveSourceCache, liveMissRetryAt, liveMissCount}) do
    for key in pairs(t) do t[key] = nil end
  end
end

package.loaded["rfsuite.lib.live_sensors"] = live_sensors
return live_sensors
