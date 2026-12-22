---
title: SmartFuel
sidebar_label: SmartFuel
sidebar_position: 40
---

# SmartFuel

Setup -> Power -> SmartFuel page.

## Where to find it

*Configuration* → *Setup* → *Power* → *SmartFuel*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| Smart Fuel | Configures Smart Fuel. |
| Voltage Drop Rate | Configures Voltage Drop Rate. Range: 0 to 250 mV/s. Default: 10 mV/s. |
| Charge Drop Rate | Configures Charge Drop Rate. Range: 0 to 250 %/s. Default: 50 %/s. |
| Sag Gain | Configures Sag Gain. Range: 0 to 100 %. Default: 40 %. |
| Power Type | Configures Power Type. |

## Notes

- Changes are written to the flight controller EEPROM upon Save.
- The *Smart Fuel* telemetry sensor in Ethos is sent at least every 2 seconds, also while the model is disarmed. After a disarm, while the estimate restarts, it holds its last value instead of showing as lost.

- *Voltage Drop Rate* and *Charge Drop Rate* are editable with *OFF (LOCAL)*, where the radio runs its
  own estimate with them, and with *VOLTAGE* and *COMBINED*. *Sag Gain* is editable with *VOLTAGE* and
  *COMBINED* only. With *CURRENT* all three are greyed out.
- A drop rate of 0 sets no limit: the estimate follows the voltage or the charge level as fast as it
  falls, on the radio's own estimate as on the flight controller.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
