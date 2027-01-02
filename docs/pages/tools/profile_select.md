---
title: Select Profile
sidebar_label: Select Profile
sidebar_position: 20
---

# Select Profile

Tools -> Select Profile page.

## Where to find it

*System* → *Tools* → *Select Profile*

Greyed out until the flight controller answers. Read-only while the model is armed.

## Settings

| Setting | What it does |
| --- | --- |
| PID profile | Configures PID profile. |
| Rate Profile | Configures Rate Profile. |

## Notes

- Changes are written to the flight controller EEPROM upon Save.
- Save writes only the profile you changed on this page. A profile you did not change follows the flight controller, so a profile switched on the transmitter while the page is open stays as it is.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
