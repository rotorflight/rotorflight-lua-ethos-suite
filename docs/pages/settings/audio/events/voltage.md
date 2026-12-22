---
title: Voltage
sidebar_label: Voltage
sidebar_position: 10
---

# Voltage

Callouts for the flight pack and the main power, and the repeat settings of the receiver voltage alert.

## Where to find it

*System* → *Settings* → *Audio* → *Events* → *Voltage*

Always available offline without an active flight controller connection. Editable while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *Low voltage alert* | Calls out the pack when it drops below the warning cell voltage the flight controller reports. |
| *Voltage callout* | What the low-voltage callout says once it fires: *Alert only* (the default, no number), *Pack voltage* (e.g. "22.4 volts") or *Cell voltage* (the average cell, e.g. "3.65 volts"). Greyed out while *Low voltage alert* is off. |
| *Hold time* | Seconds the pack must stay below the warning cell voltage before the alert fires, 0.0 to 10.0, default 2.0. This is what filters a momentary voltage sag. Greyed out while *Low voltage alert* is off. |
| *Repeat interval* | Seconds between repeats of a standing low-voltage callout. Range 5 to 120, default 10. Greyed out while *Low voltage alert* is off. |
| *Max repeats* | How many times one low-voltage episode may call out. 0 (default) repeats for as long as the pack stays low; 1 to 10 stops after that many callouts. An episode ends when the pack recovers or the telemetry link is lost, and a new one starts its count again. Greyed out while *Low voltage alert* is off. |
| *Vibrate* | Vibrates the radio with the low-voltage callout. Off by default. Greyed out while *Low voltage alert* is off. |
| *Main power lost* | Calls out a main pack that has gone while the flight controller stays alive on a BEC or a backup battery (a backup guard or a separate receiver pack). Off by default. |
| *Reset margin* | How far, in millivolts per cell, the pack must come back above the warning cell voltage before a sounding low-voltage alert counts as cleared. Range 50 to 500 mV, default 100 mV (0.1 V per cell). Greyed out while *Low voltage alert* is off. |
| *[RX] Max repeats* | How many times one receiver-voltage episode may call out, as *Max repeats* above. 0 (default) repeats for as long as the voltage stays low. A lost telemetry link ends the episode, as for *Max repeats*. The RX alert itself is switched on and set per model in *Setup* → *Power* → *Alerts*. |
| *[RX] Vibrate* | Vibrates the radio with the receiver-voltage callout. On by default. The RX alert itself is switched on per model in *Setup* → *Power* → *Alerts*. |

The BEC and RX voltage alerts, with their switches and thresholds, are set per model on the
[Setup → Power → Alerts](../../../setup/power/alerts.md) page. Before this change they were on this
page, shared by every model.

## Notes

- Changes are saved to the radio's settings store, not to the flight controller. Nothing here
  is written to flight controller EEPROM.
- The reset margin keeps a pack that hovers on the warning line from calling out again and again:
  while the alert is sounding, the pack has to come back above the line by the reset margin before
  the alert clears. Between the line and that margin the alert stays silent and waits for its
  repeat interval.
- The low-voltage alert waits out voltage sag. An aggressive 3D maneuver pulls the pack below
  the warning cell voltage for a fraction of a second and it recovers immediately; the alert
  only fires once the reading has stayed below the threshold for *Hold time*. Set *Hold time*
  to 0 to alarm on the first low reading, as earlier releases did.
- *Cell voltage* is the average cell: the pack voltage divided by the configured cell count,
  the same value the flight controller broadcasts as *Cell Voltage*. There is no separate
  lowest-cell sensor to read.
- A pack reading below 1 V in total is ignored, so a bench run on USB power with no pack
  attached does not sound the low-voltage alarm on noise.
- *Main power lost* needs two readings to mean anything: the pack voltage and a BEC voltage.
  It fires only once the pack has read above 1.0 V in the current connection and a BEC voltage
  is there beside it, so a model whose pack is not measured at all -- or one with no BEC
  sensor -- stays quiet. The pack then counts as gone in any of three ways:
  - it reads 1.0 V or less in total;
  - it reads 2.0 V per cell or less, once it has read at least 3.0 V per cell in this
    connection (6S: 12.0 V). No flight pack gets that low, even under load;
  - it keeps falling while the current reads 1 A or less -- what an unplugged pack does while
    the ESC's capacitors discharge. A pack only drops under load and recovers without it.
    Disarmed this is enough on its own; armed it also needs a current sensor that has shown a
    load in this connection, so a spool-up on a model whose current always reads 0 is not
    mistaken for a lost pack. The fall is confirmed only if it goes on for a second (two armed or
    with the arm state unknown, for a sag that settles more slowly), so a sag that settles and
    wobbles by one step is not taken for an unplug. If the arm state changes during a fall, the
    count starts over. A load above 1 A ends a loss at once: a connected pack is the
    only thing that supplies one.

  While the pack is falling away or gone, the *Low voltage alert* and the fuel callouts stay
  quiet, so the first thing the pilot hears after unplugging is *Main power lost*, not a run
  of low-voltage and *Battery empty* callouts. With *Main power lost* off they sound as before.
  It repeats every 10 seconds while the pack is
  gone, speaks the remaining BEC voltage to one decimal (e.g. "4.6 volts"), and announces once
  more when the pack comes back, once it reads above 1.0 V, or above 2.0 V per cell when that
  test applies in this connection (6S: 12.0 V; with the cell count set too high it does not, and
  the 1.0 V line is the one that counts). The alert plays the dedicated *Main power lost* sound: the pack's own copy, else the English
  one. Without either it falls back to the *Battery empty* word, and if no loss sound resolves at all
  the BEC voltage and the haptic still sound.
- Each threshold belongs to the toggle above it and is greyed out while that toggle is off, so
  the stored value is never mistaken for an active one.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*