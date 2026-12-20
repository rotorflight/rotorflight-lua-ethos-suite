---
title: Alerts
sidebar_label: Alerts
sidebar_position: 20
---

# Alerts

Setup -> Power -> Alerts page.

## Where to find it

*Configuration* → *Setup* → *Power* → *Alerts*

Greyed out until the flight controller answers. Read-only while the model is armed.

![Power alerts page, scrolled to the ESC temperature rows](images/alerts.png)

## Settings

| Setting | What it does |
| --- | --- |
| *Flight time* | The flight time alarm, in seconds. Range 0 to 3600 s, default 300 s. |
| *BEC voltage alert* | Calls out when the BEC supply of this model falls below its threshold. Off by default. |
| *BEC threshold* | The BEC voltage that counts as low, in volts to one decimal. Range 3.0 to 15.0 V, default 6.5 V. Greyed out while *BEC voltage alert* is off. |
| *RX voltage alert* | Calls out when the receiver supply of this model falls below its threshold. Off by default. |
| *RX threshold* | The receiver voltage that counts as low, in volts to one decimal. Range 3.0 to 15.0 V, default 7.5 V. Greyed out while *RX voltage alert* is off. |
| *ESC temperature warning* | The ESC temperature that speaks the warning, for this model. Range 60 to 300 °C (140 to 572 °F on a Fahrenheit radio), default 90 °C (194 °F). |
| *ESC temperature critical* | The ESC temperature that speaks as critical and vibrates the radio, for this model. Range 60 to 300 °C, default 110 °C (230 °F on a Fahrenheit radio). A value below the warning is raised to it. |

## Notes

- The BEC and RX alerts are set per model, and both can be on at once. Each has its own switch
  and its own threshold.
- The alarm is spoken by the Audio > Events page. Its *repeat* and *vibrate* settings for the RX
  alert are radio-wide, on [Audio → Events → Voltage](../../settings/audio/events/voltage.md).
- The ESC temperature levels are the aircraft's own, so they are kept here too. Whether the ESC
  temperature alert speaks at all, its repeats and its vibration are radio-wide, on
  [Audio → Events → ESC](../../settings/audio/events/esc.md).
- Upgrading: the BEC and RX alerts were set on Audio > Events before, shared by every model. The
  first time a model is opened, its alerts take over the switches and thresholds that were on
  Audio > Events, and the values chosen here before. After that each model keeps its own. The ESC
  temperature warning level moves the same way: each model takes the warning level that was set on
  Audio > Events, and gets the default critical level.
- Changes are saved to the radio's model settings, not to the flight controller EEPROM.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
