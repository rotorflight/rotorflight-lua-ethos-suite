---
title: Governor
sidebar_label: Governor
sidebar_position: 35
---

# Governor

Which governor states the suite announces as the governor enters and leaves them.

## Where to find it

*System* → *Settings* → *Audio* → *Events* → *Governor state*

Always available offline without an active flight controller connection. Editable while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *Governor state* | The master switch. When off, no governor state is announced. Every state below is greyed out while it is off. |
| *Off* | Announces the governor going to Off. |
| *Idle* | Announces the governor going to Idle. |
| *Spool-up* | Announces the governor going to Spool-up. |
| *Recovery* | Announces the governor going to Recovery. |
| *Active* | Announces the governor going to Active. |
| *Throttle off* | Announces the governor going to Throttle off. |
| *Lost headspeed* | Announces the governor going to Lost headspeed. |
| *Autorotation* | Announces the governor going to Autorotation. |
| *Bailout* | Announces the governor going to Bailout. |
| *Bypass* | Announces the governor going to Bypass. |

## Notes

- All states are on by default, so switching the master on announces every state, as it did before
  the states had switches of their own.
- A state is announced only while the model is armed and the governor is in a mode, as before.
- Changes are saved to the radio's settings store, not to the flight controller.

## Related

- [State callouts](state.md)
- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
