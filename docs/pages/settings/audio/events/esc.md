---
title: ESC
sidebar_label: ESC
sidebar_position: 20
---

# ESC

The ESC temperature, the flight controller's own (MCU) temperature, and the ESC load.

## Where to find it

*System* → *Settings* → *Audio* → *Events* → *ESC temp*

Always available offline without an active flight controller connection. Editable while the model is armed. Hidden below the *Intermediate* user level.

![ESC temperature audio page](images/esc.png)

The warning and critical levels are not on this page. They are set per model on [Setup > Power > Alerts](../../../setup/power/alerts.md).

## Settings

| Setting | What it does |
| --- | --- |
| *ESC temp* | Calls out when an ESC reports a temperature at the warning level or the critical level. The two levels are set per model on [Setup → Power → Alerts](../../../setup/power/alerts.md). Recovering is silent. Off by default. |
| *Max repeats* | How many times one hot episode may call out. 0 (default) repeats every 10 seconds for as long as the controller stays hot; 1 to 10 stops after that many callouts. A rise to the critical level calls out at once. A lost telemetry link ends the episode, and the next connection starts a new one. Greyed out while *ESC temp* is off. |
| *Vibrate* | Vibrates the radio at the critical level only. On by default. Greyed out while *ESC temp* is off. |
| *MCU temp* | Calls out when the flight controller's own temperature reaches the warning level. Off by default. |
| *MCU warning* | The MCU temperature that speaks the warning. Range 40 to 150 °C, default 80 °C (Fahrenheit on a Fahrenheit radio). Greyed out while *MCU temp* is off. |
| *MCU critical* | The level above the warning. It speaks as well and vibrates the radio. Range 40 to 150 °C, default 95 °C. Greyed out while *MCU temp* is off. |
| *ESC load* | Calls out when the current reaches a share of the model's ESC current limit while armed. Off by default. |
| *Load warning* | The load in percent of the ESC current limit that speaks the warning. Range 10 to 200 %, default 80 %. Greyed out while *ESC load* is off. |
| *Load critical* | The load that speaks as the critical level and vibrates the radio. Range 10 to 200 %, default 100 %. Greyed out while *ESC load* is off. |
| *Load hold* | Seconds the load must stay at or above a level before it is spoken. Range 0 to 30 s, default 5 s. Greyed out while *ESC load* is off. |

## Notes

- Off by default. The ESC temperature alert needs ESC temp telemetry from the flight controller;
  with nothing reporting, there is nothing to compare against the levels.
- The warning and critical levels belong to the aircraft, so they are kept per model on
  [Setup → Power → Alerts](../../../setup/power/alerts.md): 60 to 300 °C (140 to 572 °F on a
  Fahrenheit radio), defaults 90 °C (194 °F) and 110 °C (230 °F). A critical level set below the warning
  level is raised to it. Before this change the warning level was one value shared by every model;
  each model now takes it over as its own, and the critical level starts at 110 °C.
- Both levels speak the same ESC temperature callout. Only the critical level vibrates the radio,
  and only when *Vibrate* is on.
- The ESC load uses the current limit set on *Setup* → *Power* → *Preferences* for the connected
  model. Without a limit on file there is nothing to compare against, and nothing is spoken.
- The ESC load is spoken only while armed. A level clears when the load falls 5 % below it, so a
  load that wobbles on a line is not called out again and again.
- The load is spoken as "ESC Load" and the percentage, for example "ESC Load, 85 percent".
- Changes are saved to the radio's settings store, not to the flight controller.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*