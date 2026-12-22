---
title: Advanced
sidebar_label: Advanced
sidebar_position: 10
---

# Advanced

Rates Advanced editor page. Loaded on demand (plain loadfile) only when the user opens Flight Tuning -> Advanced -> Rates Advanced -> Advanced -- see app/tool.lua.

## Where to find it

*Configuration* → *Flight Tuning* → *Rate Options* → *Advanced*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Advanced* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *None* | This page provides status or interactive operations without persistent settings. |


## Notes

- Changes are written to the flight controller EEPROM upon Save.
- Parameters are scoped to the currently active Rate profile.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
