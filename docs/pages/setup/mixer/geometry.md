---
title: Geometry
sidebar_label: Geometry
sidebar_position: 20
---

# Geometry

Mixer -> Geometry page. Ports the API >= 12.0.9 swash geometry page, including Swash Setup Mode: the Tool button toggles passthrough mixer override and live-writes edits without EEPROM while it is enabled. The Tool button remains disabled until the page has loaded its values; in addition, the override is switched on only after the read has answered.

## Where to find it

*Configuration* → *Setup* → *Mixer* → *Geometry*

Greyed out until the flight controller answers. Read-only while the model is armed.

## Settings

| Setting | What it does |
| --- | --- |
| *None* | This page provides status or interactive operations without persistent settings. |


## Notes

- Changes are written to the flight controller EEPROM upon Save.
- The page shows rounded values (limits in tenths of a degree). Save writes back only the settings you changed;
  every other setting keeps the exact value the flight controller holds, including a roll limit that differs from
  pitch (set in the Configurator). The Cyclic Calibration and Cyclic Pitch Limit you change here are written to both
  pitch and roll.
- The *Total Pitch Limit* is never below the *Collective Pitch Limit* plus 6 degrees, unless it is 0 (off). A smaller value is stored at that floor, because the flight controller raises it to the same value when it saves. Changing the Collective Pitch Limit later does not raise a Total Pitch Limit that was stored before.
- An override switched on with the Tool button ends by itself 3 seconds after the radio stops renewing it, for example when the link is lost or Ethos stops Lua. The page then shows it as off; it is not switched on again by itself. This needs MSP API 12.10; older firmware holds the override until it is switched off or restarted.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
