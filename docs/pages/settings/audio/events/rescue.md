---
title: Rescue
sidebar_label: Rescue
sidebar_position: 45
---

# Rescue

The start and the end of a rescue, spoken once each.

## Where to find it

*System* → *Settings* → *Audio* → *Events* → *Rescue*

The switches can be changed at any time. The announcements need an active flight controller connection, since the rescue state comes from telemetry. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *Rescue on* | Says "Rescue on" when a rescue starts. Off by default. |
| *Rescue off* | Says "Rescue off" when a rescue ends. Off by default. |

## Notes

- A rescue is spoken on its two edges only: when the flight controller leaves the off state for a
  rescue, and when it returns to it. The phases in between (pull-up, flip, climb, hover, exit) are
  not spoken.
- There is no repeat and no vibration. Each edge is spoken once.
- The reading is the rescue state of the flight controller's System Status word. A flight controller
  that sends no System Status word is read from the *Rescue* sensor instead. That sensor is not in the
  *Default* telemetry set, so it has to be added by hand; the default set carries the System Status word.
- A rescue that is already under way when the radio connects, or when the switches are turned on, is
  not announced as if it had just begun. Only the next change is spoken.
- Changes are saved to the radio's settings store, not to the flight controller.

## Related

- [State callouts](state.md)
- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
