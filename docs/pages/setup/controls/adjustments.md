---
title: Adjustments
sidebar_label: Adjustments
sidebar_position: 20
---

# Adjustments

Controls -> Adjustments. Custom editor for ADJUSTMENT_RANGES.

## Where to find it

*Configuration* → *Setup* → *Controls* → *Adjustments*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| Loading adjustment data... | Configures Loading adjustment data.... |
| Unsaved changes | Configures Unsaved changes. |
| Auto-detect active: toggle desired AUX channel | Configures Auto-detect active: toggle desired AUX channel. |
| Range | Configures Range. |
| Type | Configures Type. |
| Function | Configures Function. |
| Enable Channel | Configures Enable Channel. |
| Value Channel | Configures Value Channel. |
| Step Size | Configures Step Size. |
| Value Range | Configures Value Range. |

## Notes

- Changes are written to the flight controller EEPROM upon Save.
- The AUX channel pickers offer AUX 1 to AUX 13, the number of AUX channels the firmware has. A channel above 13 is written as AUX 13.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
