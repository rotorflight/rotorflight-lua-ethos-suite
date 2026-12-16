---
title: State callouts
sidebar_label: State callouts
sidebar_position: 40
---

# State callouts

What the suite announces when a state changes rather than when a value crosses a threshold.

## Where to find it

*System* → *Settings* → *Audio* → *Events* → *State callouts*

Always available offline without an active flight controller connection. Read-only while the model is armed.

## Settings

| Setting | What it does |
| --- | --- |
| *Arming flags* | Announces arming flags as the flight controller reports them. |
| *Governor state* | Announces the governor as it enters and leaves a running mode. |
| *PID profile* | Announces the newly selected PID profile. |
| *Rate profile* | Announces the newly selected rate profile. |
| *Battery profile* | Announces the newly selected pack. |
| *Adjustment function* | Announces the name of the function an in-flight adjustment is changing, followed by its value. |
| *Adjustment value* | Announces the value an in-flight adjustment has settled on. |
| *Tune data saved* | Says "Tune data saved" once a flight's Tune Advisor measurements are saved on the radio, about 15 seconds after you disarm. On by default. |

## Notes

- **Battery profile** announces the newly selected pack as "Battery, 2200 milliamp hours, 4
  cells". The cell count is left out when the profile has none set.
- **Adjustments** are spoken once the value has stopped changing for about a third of a second.
  A burst of trim clicks therefore says one number, the one the model ended up with, rather than
  each step. Nothing is spoken while the value is still moving. A change that settles while the
  previous announcement is still playing is spoken after it.
- **Several changes at once** are spoken one after another, not on top of each other. The arming,
  PID profile, rate profile, battery profile and governor callouts each wait until the previous one
  has finished. A change that has to wait is spoken then, once, and is not dropped.
- **Tune data saved** tells you the pack can come out. Until the radio has saved the flight, the
  [Tune Advisor](../../../flight_tuning/tune_advisor.md) measurements are only in the flight
  controller, and unplugging the pack loses them. Nothing is said for a flight that is not saved,
  for example one the flight controller measured nothing on, or on firmware without the Tune Advisor. It waits for
  any callout the disarm set off to finish first.
- None of these depends on a threshold, so nothing on this page is greyed out by another setting
  here.
- Changes are saved to the radio's settings store, not to the flight controller.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*