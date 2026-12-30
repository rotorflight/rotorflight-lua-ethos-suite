---
title: General
sidebar_label: General
sidebar_position: 10
---

# General

Settings -> General.

## Where to find it

*System* → *Settings* → *General*

Always available offline without an active flight controller connection. Read-only while the model is armed.

## Settings

| Setting | What it does |
| --- | --- |
| *User level* | How much of the menu shows: *Beginner*, *Intermediate* or *Advanced*. Takes effect with *Save*, together with the other changes on this page. The same choice is on the [Info page](../info.md). |
| *Display* → *Tx Battery Options* | How the dashboard shows the radio's own battery. |
| *Display* → *Temperature Unit* | Celsius or Fahrenheit for temperatures on the dashboard. |
| *Display* → *Dashboard armed warning* | While the model is armed, the dashboard shows a red bar across the top with an "Armed" label. On by default. |
| *Developer* → *Developer mode* | Shows the developer tools. |
| *Safety Prompts* → *Save confirm* / *Reload confirm* | Ask before a page saves to or reloads from the flight controller. |
| *Integration* → *Telemetry logging* | Writes a CSV log of the telemetry of each flight to the SD card (`LOGS:/rfsuite/telemetry/`). This is not *Tools* → [*Flight Log*](../tools/flight_log.md), which has a switch of its own. On by default. Switched off when the radio starts, the suite does not load the logging task at all; switched off while it runs, logging stops at once and the task stays loaded until the radio is restarted. |
| *Integration* → *Sync model name* | Sets the Ethos model name to the flight controller's craft name. |
| *Integration* → *Battery profile on connect* | Offers the battery profile chooser on connect when more than one profile is set up. |


## Notes

- These settings are stored on the radio, not on the flight controller. They take effect when you Save.
- The suite starts on *Beginner* until a level is saved: on a new install, and after an update from a version without user levels too. A pilot who wants every page back chooses *Advanced* and saves.
- The user level only hides menu tiles. The dashboard toolbar's shortcuts still open their page at every level.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
