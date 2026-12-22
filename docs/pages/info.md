---
title: Info
sidebar_label: Info
sidebar_position: 5
---

# Info

The user level and the state of the flight-controller link on one page.

## Where to find it

The *Info* button at the right of the header, on every menu screen and every page.

Always available offline without an active flight controller connection. Editable while the model is armed.

On a page the button leaves the page first, as *Back* does, and *Info* opens over the menu screen the page was opened from. Back from *Info* returns to that menu screen, not to the page. A page with unsaved changes asks first, as on *Back*; after leaving it the menu screen shows and *Info* needs a second press.

The button is disabled where *Back* stays inside the page: a model or a flight in the flight log, a log list or a log in *Logs*, a theme's settings under *Dashboard*, the setup wizard's step list, and on *Info* itself.

If a lower level was saved on *Info* and that level hides the menu screen *Info* was opened from, Back returns to the nearest menu screen above it that the level still shows.

## Settings

| Setting | What it does |
| --- | --- |
| *User level* | How much of the menu shows. *Beginner* shows the pages needed to set up and fly a model, *Intermediate* adds tuning and the remaining setup pages, *Advanced* shows everything. Takes effect with *Save*, like any other setting; *Back* with an unsaved level asks first. The same choice is under [*System* → *Settings* → *General*](settings/general.md). While the model is armed, a submenu is locked when every entry the level shows in it is locked. At *Beginner* this locks *Controls*, *Power* and with them *Setup*, because the level hides their entries that stay open while armed (*Stats*, *Preferences*). |

## Connection

The rows below *Connection* show the link as the background task holds it. They update while the page is open.

| Row | What it shows |
| --- | --- |
| *Link* | *connected* or *not connected*. |
| *Handshake* | How many of the eight connection steps have completed, for example *8 of 8 steps*. |
| *Craft Name* | The craft name read from the flight controller. |
| *Firmware* | The Rotorflight version, or the flight-controller firmware version when the Rotorflight version is not known. |
| *MSP Version* | The MSP API version the flight controller reported. |

## Notes

- Which pages each level hides is listed in the *Conditions* column of the [page index](README.md).
- The suite starts on *Beginner* until a level is saved, after an update from a version without user levels too. See [General](settings/general.md).
- This page replaces the connection dialog the *Info* button used to open.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
