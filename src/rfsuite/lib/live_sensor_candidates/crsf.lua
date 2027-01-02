-- CRSF sensor candidates for lib/live_sensors.lua, in the order they are tried.
-- Loaded on the first lookup on CRSF, so the other protocol's list stays
-- out of the heap.
return {
  -- subId=2 is the dedicated Link Quality field on firmware that broadcasts
  -- Rotorflight's newer CRSF telemetry frame (probed pre-rewrite via a
  -- 0xEE01 marker sensor -- see tasks/scheduler/telemetry/telemetry.lua's
  -- detectSourceMode() in the pre-rewrite tree). Older firmware without
  -- that marker never exposed subId=2 at all and instead used this
  -- subIdStart/subIdEnd range (see that same tree's
  -- sources/crsf_legacy.lua), which is what "link" below also uses as its
  -- structured candidate. Kept as a plain fallback here rather than fully
  -- reviving the old two-table firmware-format split: it stops rssi being
  -- permanently stuck on nil for old-firmware users, though the range's
  -- value is raw antenna RSSI rather than a true 0-100 LQ%, so it may not
  -- land on this box's step gauge as cleanly as subId=2 does.
  rssi = {
    {crsfId = 0x14, subId = 2},
    {crsfId = 0x14, subIdStart = 0, subIdEnd = 1},
  },
  voltage = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1011},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1041},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1051},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1080},
  },
  consumption = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1013},
  },
  current = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1012},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1042},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x104A},
  },
  throttle_percent = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1035},
  },
  rpm = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10C0},
  },
  tailspeed = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10C1},
  },
  link = {
    {crsfId = 0x14, subIdStart = 0, subIdEnd = 1},
    "Rx RSSI1",
  },
  -- Same rssi/subId=2 fallback reasoning as above -- vfr mirrors rssi
  -- one-for-one in this table (see sensorValue()'s `name == "rssi" or
  -- name == "vfr"` branch, which already treats them identically).
  vfr = {
    {crsfId = 0x14, subId = 2},
    {crsfId = 0x14, subIdStart = 0, subIdEnd = 1},
  },
  smartfuel = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1014},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x5FE1},
  },
  -- The flight controller's own level only (no 0x5FE1): that one is the suite's Smart Fuel
  -- sensor, which already has the consumption reserve applied.
  smartfuel_fc = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1014},
  },
  temp_esc = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10A0},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1047},
  },
  temp_mcu = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10A3},
  },
  bec_voltage = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1081},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1049},
  },
  altitude = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10B2},
  },
}
