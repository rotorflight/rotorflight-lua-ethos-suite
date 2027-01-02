-- S.Port sensor candidates for lib/live_sensors.lua, in the order they are tried.
-- Loaded on the first lookup on S.Port, so the other protocol's list stays
-- out of the heap.
return {
  rssi = {
    {appId = 0xF010, subId = 0},
  },
  voltage = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0210},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0211},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0218},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x021A},
  },
  consumption = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x5250},
  },
  current = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0200},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0208},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0201},
  },
  throttle_percent = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x5440},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x51A4},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x5269},
  },
  rpm = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0500},
  },
  tailspeed = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0501},
  },
  link = {
    {appId = 0xF101, subId = 0},
    "RSSI",
  },
  vfr = {
    {appId = 0xF010, subId = 0},
  },
  smartfuel = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0600},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x5FE1},
  },
  -- The flight controller's own level only (no 0x5FE1): that one is the suite's Smart Fuel
  -- sensor, which already has the consumption reserve applied.
  smartfuel_fc = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0600},
  },
  temp_esc = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0401},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0418},
  },
  temp_mcu = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0400},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0401},
  },
  bec_voltage = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0901},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0219},
  },
  altitude = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x0100},
  },
}
