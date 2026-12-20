-- CRSF/ELRS candidate appIds for lib/telemetry_sensors.lua -- what
-- tasks/elrs_sensors.lua decodes off CRSF's custom-telemetry frames and
-- creates DIY sensors for. Split into its own file (rather than a sub-table
-- of one big CANDIDATES literal) so lib/telemetry_sensors.lua can
-- loadfile() only the protocol actually in use for this session instead of
-- constructing all three protocols' tables regardless -- see that file's
-- own header.

return {
  altitude = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10B2},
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
  rpm = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x10C0},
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
  -- The rescue phase: 0 when no rescue runs (#2880). Read by tasks/audio_events.lua when the
  -- System Status word is not there.
  rescue = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1204},
  },
  -- The pack's cell count as the flight controller reports it (Rotorflight's Cel#, the id the ELRS
  -- table calls Cell Count). The On Connect pack check reads it where the battery configuration says
  -- auto-detect (0), as the EdgeTX suite does. Only sent when the sensor is selected in telemetry.
  cell_count = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1020},
  },
  throttle_percent = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1035},
  },
  smartfuel = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1014},
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x5FE1},
  },
  -- Same appIds tasks/elrs_sensors.lua's DIY sensors use (SIDs 0x1211/
  -- 0x1212/0x1214) -- this resolves to that same sensor once it exists.
  pid_profile = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1211},
  },
  rate_profile = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1212},
  },
  battery_profile = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1214},
  },
  -- rotorflight-firmware telemetry/crsf.c ESC1_STATUS and ESC1_MODEL: the speed controller's
  -- status word and its signature, decoded by lib/esc_status.lua (issue #2354).
  esc_status = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x104E},
  },
  esc_model = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x104F},
  },
  governor = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1205},
  },
  -- Packed status words, decoded by lib/system_status.lua. Same appIds
  -- tasks/elrs_sensors.lua's DIY sensors use (lib/elrs_sensor_table.lua).
  system_status = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1230},
  },
  system_config = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1231},
  },
  -- rotorflight-firmware telemetry/crsf.c FLIGHT_MODE and GPS_SATS.
  flight_mode = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1201},
  },
  gps_sats = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1121},
  },
  adj_f = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1221},
  },
  adj_v = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1222},
  },
  armflags = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1202},
  },
  -- Why-can't-arm bitmask (see lib/msp_status.lua's own arming_disable_flags
  -- and widgets/dashboard/context.lua's armingDisableFlagsToString()) --
  -- broadcast at the appId right after armflags's own.
  armdisableflags = {
    {category = CATEGORY_TELEMETRY_SENSOR, appId = 0x1203},
  },
}
