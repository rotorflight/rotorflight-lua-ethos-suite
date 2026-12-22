---
title: ELRS Telemetry
sidebar_label: ELRS Telemetry
sidebar_position: 20
---

# ELRS Telemetry

Tools -> Diagnostics -> ELRS Telemetry page. Ported from rotorflight-lua-ethos-suite's master branch (app/modules/diagnostics/tools/elrs_telemetry.lua).

## Where to find it

*System* → *Tools* → *Diagnostics* → *ELRS Telemetry*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *None* | This page provides status or interactive operations without persistent settings. |


## Notes

- Changes are written to the flight controller EEPROM upon Save.
- The *Rotorflight* row shows the flight controller's telemetry mode, link rate and ratio, for
  example "custom, 500 Hz  1:4". The *ELRS Module* row shows the module's packet rate and telemetry
  ratio as the module names them, for example "D250(-104dBm)  Std (effective 1:128)"; the effective
  ratio is added when the module's label is not already 1:N. Both rows are in the installed
  language, apart from the module's own labels (issue #2844).
- *ELRS -> RF* reads the flight controller's telemetry config again, writes the module's packet rate
  and telemetry ratio into it and saves the EEPROM once per tap. Leaving the page while that read is
  still queued writes nothing (issue #2838).
- *RF -> ELRS* picks the module's packet rate by what it runs on air: a DVDA mode such as D250
  runs at 1000 Hz, so a flight controller at 250 Hz gets 250Hz, not D250. A module already at the
  rate keeps its mode; otherwise a plain rate is taken over a DVDA one.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
