---
title: Scorpion
sidebar_label: Scorpion
sidebar_position: 70
---

# Scorpion

Setup -> ESC & Motors -> Forward Programming -> Scorpion.

## Where to find it

*Configuration* → *Setup* → *ESC & Motors* → *ESC Prog.* → *Scorpion*

Greyed out until the flight controller answers. Read-only while the model is armed. Lit only while the flight controller reports this ESC telemetry protocol (Protocol ID: 4). Hidden below the *Advanced* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *None* | This page provides status or interactive operations without persistent settings. |


## Notes

- Every read is checked against this vendor's signature, Reload included: a reply that is
  not this vendor's (or that carries no signature at all) is refused, the editor is not
  loaded and the page cannot be saved, so another vendor's block in the slot is never
  written back.
- Reload works only while the board this editor was read from answers. With another
  board, or with none, Reload is off. The first read waits for that board's UID, and if
  no board confirms it within 10 seconds, the page shows *No ESC response.* instead.
- Changes are written to the flight controller EEPROM upon Save.
- The line under the title names the model, the firmware version and the ESC's own
  **serial number**, so two ESCs of the same model can be told apart. An ESC that
  reports `0` for it shows no serial at all: a printed `S/N 0` would read like data
  and identify nothing. See #2455.
- A save sends the whole parameter block the flight controller asks for -- 84 bytes
  for a Scorpion, the same length the EdgeTX suite uses. The two `stick` words at the
  end (bytes 77..84) have no row on this page: they are read from the ESC and written
  back unchanged, so a save cannot overwrite them. See #2457.
- *Bailout Time* runs from 0 s to 65 s. The ESC holds it as a 16-bit count of
  milliseconds, so 65 s is the longest whole second it can store; a longer time would
  wrap to a short one. See #2657.

## Choosing the ESC

If the flight controller reports more than one ESC, this page lists them and you
pick the one to program. The list has one entry per ESC that is actually there.

With a single ESC there is nothing to choose, so the list is skipped and the page
goes straight to that ESC.

If the flight controller does not say how many ESCs there are, all four entries are
listed and only *ESC 1* can be opened. The page does not guess.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
