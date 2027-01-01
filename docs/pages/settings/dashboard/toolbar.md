---
title: Toolbar
sidebar_label: Toolbar
sidebar_position: 30
---

# Toolbar

Choose what each of the five tiles of the dashboard toolbar opens, under
**System → Settings → Dashboard → Toolbar**. The toolbar opens with a swipe up on
the dashboard, or with a long press of PAGE while the widget has focus (see
[dashboard controls](../../../dashboard/controls.md)).

![Toolbar settings with PIDs at Position 5](../../../dashboard/screenshots/toolbar-settings-pids.png)

## Where to find it

*System* → *Settings* → *Dashboard* → *Toolbar*. The page is available offline,
without a flight controller connection (`offline = true`). The page tiles it
chooses are not: see *What a position can open* below.

The page has one choice per position, *Position 1* to *Position 5*, from left to
right. The default is the layout the toolbar has always shown:

| Position | Default | What it does |
| --- | --- | --- |
| 1 | Reset | Resets the flight (timers and min/max stats) after a confirmation. |
| 2 | Erase | Erases the blackbox after a confirmation. Greyed out while armed. |
| 3 | Battery | Opens the battery profile picker. Greyed out while armed. |
| 4 | Info | Opens the info panel. |
| 5 | Setup | Opens the suite's main menu. |

## What a position can open

Each position can hold any of these:

- **Reset**, **Erase**, **Battery profile**, **Info**: the actions above.
- **Setup**: the suite's main menu.
- A single page of the suite: **PIDs**, **Rates**, **Tune Advisor**, **Governor**,
  **Modes**, **Adjustments**, **Battery settings**, **Blackbox status**.

A page or submenu opened from a tile does not go through the main menu. Back
leaves the tool and shows the dashboard that started the jump, so one Back is
enough. Opening a page from the main menu is unchanged.

A page tile obeys the same rules as its entry in the menu. It is greyed out until
the flight controller answers, and the pages that change the flight controller are
greyed out while the model is armed, as they are in the menu. If a tile is tapped
while its page may not open, the main menu opens instead, with the usual alert
when the Rotorflight background task is not running.

## Notes

- The choice is saved with **Save**, and takes effect the next time the toolbar
  opens. A position with no valid choice shows its default.
- A tile for a page shows its own 55 px icon, as the actions do.
- The page's titles follow the language of the radio. Touch targets are the same
  as before: each tile is one slot of the row.

*Documented against RFSuite Ethos 2.3.1.*
