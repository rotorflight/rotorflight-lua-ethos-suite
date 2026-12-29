---
title: Modes
sidebar_label: Modes
sidebar_position: 10
---

# Modes

Controls -> Modes. Custom editor for BOXIDS/BOXNAMES/MODE_RANGES/MODE_RANGES_EXTRA.

## Where to find it

*Configuration* → *Setup* → *Controls* → *Modes*

Greyed out until the flight controller answers. Read-only while the model is armed, and Save stays off until the radio has read that the model is disarmed.

## Settings

| Setting | What it does |
| --- | --- |
| Loading mode data... | Configures Loading mode data.... |
| No modes reported by FC. | Configures No modes reported by FC.. |
| Mode | Configures Mode. |
| Auto-detect active: toggle desired AUX channel | Configures Auto-detect active: toggle desired AUX channel. |
| No ranges configured for this mode. | Configures No ranges configured for this mode.. |

## Notes

- Changes are written to the flight controller EEPROM upon Save.
- Arming is held off while Save writes the ranges, and released once the EEPROM write is done or the save has failed. A range saved with the arm switch standing in it does not arm the model at once. If the flight controller refuses that release, the radio sends it again about once a second, also after you have left the page, as long as the link that took the block is connected. If you switch to another model on that link, the release waits until the flight controller that took the block is connected again. If you save again while an earlier save is still writing on the same link, the block stays on until the last of them is over. Before you arm a model with its motor connected, check the switch position and the ranges again.
- If you leave the page while a save is running, the save finishes in the background. The ranges are written and then saved as one set. If a range write fails, the save stops before the EEPROM write and the failure is not shown on the closed page; the ranges written before it stay in the flight controller's RAM. Open Modes again and check the ranges before you rely on them.
- The radio can only stop an arm it has read. A model that arms before its telemetry reports the arm state can still arm while Save writes; the block cannot prevent that. Keep the motor disconnected while you set up the ranges.
- "Arm state unknown. Nothing was saved." means the radio has not read whether the model is armed yet. Save comes back on once the radio has read that the model is disarmed.
- The AUX channel pickers, including auto-detect, offer AUX 1 to AUX 13, the number of AUX channels the firmware has. A range the flight controller holds above 13 is shown and saved as AUX 13.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
