# Dashboard controls

The RFSuite dashboard widget has two overlays on top of whatever theme is
showing: a toolbar along the bottom and an info panel from the top. Both are
hidden until you ask for them, so they never cover the theme on their own.

Source: `src/rfsuite/widgets/dashboard.lua`.

## Toolbar

Open it by sliding up on the dashboard, or with a long press of PAGE. Close it
by sliding down or pressing the rotary down. It closes by itself after 10
seconds without a touch or key press. While it is open the dashboard behind it
is dimmed. The tiles share the full width of the bar, so the row is centred
on the screen.
What each tile opens is set under **System → Settings → Dashboard → Toolbar**; see
[Toolbar settings](../pages/settings/dashboard/toolbar.md).

![Toolbar tile row, centred](screenshots/toolbar-centred.png)

| Tile | Does | Greyed out when |
| --- | --- | --- |
| Reset | Resets the flight (timers and min/max stats) after a confirmation. | Never. |
| Erase | Erases the blackbox dataflash after a confirmation. The dialog closes once the flash reports ready (or the board has no dataflash); if that does not happen within four minutes of awake time after the erase is acknowledged, an error is shown (a full chip erase takes up to 200 seconds). | Not connected, armed, or the armed state is currently unknown after having been armed. |
| Battery | Opens the battery picker (below) to choose the active battery profile. | Not connected, armed or unknown-after-armed, or fewer than two battery profiles are set. |
| Info | Opens the info panel (below). | Never. |
| Setup | Opens the RFSuite system tool. | Ethos is older than 26.1. |

Erase and Battery write to the flight controller, so both are greyed out while the
model is armed and do nothing when tapped. Arming also closes an open battery picker.

They stay greyed out while the armed state is *unknown after having been armed*. Losing
the link in flight clears the armed state, and the reconnect is published before the
first arm flags arrive, so for a moment the flight controller is connected and its
armed state is missing while the rotor may still be turning. A flight controller that has
never reported arm flags at all is not affected: these two tiles stay usable for it.

The same holds for the connect sequence. On a new link the suite reads the identity and
configuration of the flight controller only after it has the armed state of that link, or
fifteen seconds after the link came up when the flight controller reports neither the arm flags
nor the System Status word. A flight controller whose arm-state reading arrives late, within
that wait, is still held until the reading is in. A model that is already armed when the link comes up therefore
gets none of those reads while it is armed, and the connect waits for the disarm.

## Loading splash

While a tool is open, for example from the **Setup** tile or the Ethos system menu, the
dashboard frees its theme, so that the tool has the Lua memory to itself. When you return,
the dashboard loads its theme again. Until it has drawn its first frame, it shows the
Rotorflight logo in the middle and a thin bar along the bottom that fills as it loads. The
same splash shows after the radio starts, before the dashboard has drawn for the first time.
The logo follows the light or dark mode of Ethos.

The flight time and the total flight time keep their last values across this. The audio
announcements are not affected: the background task plays them, and it keeps running while
the tool is open.

## Focus frame

While the dashboard widget has focus, a 3 px yellow frame runs around it. Focus
comes from the rotary: a short press on it selects the widget. The frame is the
sign that the long PAGE press and the Exit key reach the toolbar and the info
panel. Without it, a long PAGE press does nothing.

![Dashboard with the focus frame](screenshots/focus-frame-2-focused.png)

Ethos takes the focus away after about 10 seconds without a touch or key press. While
the dashboard has the focus, each touch and key press restarts that count. So does an
open toolbar, which closes by itself after 10 seconds. The info panel and the battery
picker do not restart it. Once the focus is gone, the long PAGE press and the toolbar
keys do nothing until the rotary selects the dashboard again.

## Armed warning

While the model is armed, the dashboard shows a red bar across the top edge with an
"Armed" label hanging from its centre, on every theme. It is drawn over the theme and
moves nothing. It appears only once the FC reports the armed state, and it goes away
when the model is disarmed.

The warning can be switched off in *Settings* → *General* → *Display* with
**Dashboard armed warning**. It is on by default.

## Battery picker

The picker shows the battery profiles as a grid, one cell per pack, with the
pack number and its capacity. It is three cells across on a dashboard 400 px
wide or wider, and two cells across on a narrower one. It opens with the pack
the FC reports as active already selected.

It drops down from the top of the dashboard, like the info panel, as tall as
its grid needs (at most 85% of the dashboard). The rest of the dashboard is
dimmed behind it, so the panel is the part to look at.

It opens in two ways:

- from the **Battery** tile on the toolbar;
- by itself, once each time the radio connects to an FC with more than one
  battery profile. This follows **Settings > General > Integration > Battery
  profile on connect**, which is on by default.

To change the active pack, tap its cell, or turn the rotary to it and press
Enter. The FC receives the change, and the picker closes.

Exit or Return closes the picker and changes nothing. So does a tap on the
dimmed part of the dashboard, or a swipe up, the same as for the info panel.
Choosing the pack that is already active changes nothing and shows a short
confirmation.

## Info panel

Slide down on the dashboard to open it, or pick **Info** on the toolbar. It
drops from the top, as tall as its contents need (at most 85% of the
dashboard), and updates live. The dashboard behind it is dimmed. Unlike the
toolbar it does not time out. It closes when you:

- press Exit, Return or Enter, slide up, or tap anywhere on the dashboard;
- arm the model. It cannot be opened while armed.

When the toolbar is open, sliding down closes the toolbar first. Only one of the
two is open at a time. Exit reaches the panel only while the dashboard widget
has focus, the same as the toolbar's keys.

**Left column: Controller**

| Row | Shows |
| --- | --- |
| Link | Telemetry link type (S.Port or CRSF), plus link quality when the link reports it. |
| Flight mode | Failsafe, GPS Rescue, Rescue, Horizon, Angle, or Normal, from the FC's Flight Mode sensor. The first that applies, in the order the firmware's own CRSF flight-mode text uses. |
| Governor | Governor state (OFF, IDLE, SPOOLUP, ACTIVE, …), when the governor sensor or the System Status sensor reports. With the FC's governor mode set to None or Limit (an external ESC governs), the state never leaves OFF in the firmware, so the tile shows **PASSTHRU** instead of OFF. |
| Arming | **Ready** (green), **Blocked** (amber), or **Armed** (red). When blocked, each reason is listed at the bottom of the column, with the same names as [FBL Status](../pages/tools/diagnostics/fblstatus.md) (the dashboard only knows the MSP API version, so it assumes 26 flags before API 12.9, 27 on 12.9 and 12.10, and 29 after that). *Arm Switch* is left out because it only ever accompanies another reason. `-` until the FC reports its arming flags (or System Status). |
| Profile | Active PID, rate and battery profile numbers. |
| BEC Voltage | BEC voltage, when the sensor reports it. |
| Blackbox | How full the blackbox dataflash is. On a board without dataflash it shows *No dataflash* instead of a capacity. |

**Right column: Battery, then GPS**

| Row | Shows |
| --- | --- |
| Pack | Cell count and capacity of the active battery profile, for example `6S  2200mAh`. |
| Voltage | Pack voltage. |
| Used | mAh used so far. |

A **GPS** section with the **Satellites** count follows only while the FC's
**GPS Sats** sensor is reporting (S.Port and CRSF/ELRS). Without one the column
is just Battery.

Each row only appears once its value is known. If the panel can't fit
everything, the last rows of a column are left off. While no model is connected,
both columns show **Not connected**.

## Status banner

When the flight controller sends the **System Status** or **System Config**
telemetry sensor (firmware with MSP API 12.10 or newer, sensor selected under
*Setup* → *Telemetry*), a banner across the bottom of the dashboard shows the
most important problem they report. REBOOT REQUIRED and BLACKBOX FULL come
from System Config, the others from System Status, so each banner needs its
own sensor selected. Critical problems are red, warnings amber. When
more than one is active, the banner adds a count, for example
`GYRO OVERFLOW (+2)`. The banner goes away by itself when the problem clears.

On **Ethos 26.2 and later**, the same alert is shown as an Ethos system toast
instead, by the suite's background task. It appears at the bottom of whatever
screen is up, not only the dashboard, and works even if the dashboard is not
loaded. A toast only stays up for a few seconds, so it appears when a problem
starts and again when the top problem or the count changes. A critical (red)
alert comes back every 30 seconds while it lasts, for 10 seconds each time; a
warning (amber) shows once, for 6 seconds, each time it starts. A problem must
hold for half a second before it is shown. Touch a toast to close it. The
dashboard then draws no banner for these, so the alert is not shown twice; the
"background task not running" banner stays on the dashboard.

| Banner | Level | Shown while |
| --- | --- | --- |
| FAILSAFE | Critical | The FC is in a failsafe phase. |
| BATTERY CRITICAL | Critical | The FC reports the battery as critical. |
| GYRO OVERFLOW | Critical | The gyro has overflowed. |
| GOVERNOR FALLBACK | Warning | The governor has lost its headspeed signal and is on its fallback throttle. |
| GPS NOT RESPONDING | Warning | The GPS was talking to the FC earlier on this connection and has stopped. |
| ACC NOT CALIBRATED | Warning | An accelerometer is fitted but has never been calibrated. |
| TEST OVERRIDE ACTIVE | Warning | A servo, motor or mixer override from a setup tool is on. |
| REBOOT REQUIRED | Warning | A saved setting only takes effect after a reboot. Needs **System Config**. |
| BLACKBOX FULL | Warning | The blackbox storage is full. Needs **System Config**. |

The "background task not running" and "unsupported firmware" banners take
priority over these. With older firmware, or without either sensor, there is
no status banner, and the rest of the dashboard works as before.

A dashboard theme that is written for a newer Suite is told of in a banner across the bottom of the dashboard, once and for ten seconds, while the model is disarmed and no other banner shows. See [Themes](../pages/settings/dashboard/theme.md#user-themes).

## Lua preparation

After an install or an update the suite prepares its Lua files in the background, one file per step, while the model is disarmed. While it compiles, a banner across the bottom of the dashboard shows the progress: *Preparing Lua files* with the count of files done. When it has finished and new files were written, the banner asks you to restart the radio: *Restart the radio to use the prepared Lua files*. The banner stays until you restart.

Until the restart the suite keeps running from its source files. Only the speed and the memory change. While the model is armed the preparation waits and shows nothing. An interrupted preparation resumes where it stopped.
