---
title: PWM Output
sidebar_label: PWM Output
sidebar_position: 10
---

# PWM Output

Servos -> PWM Output. Builds the PWM servo list from MSP_STATUS servo_count plus MIXER_CONFIG swash/tail mode, then opens an indexed per-servo config editor.

## Where to find it

*Configuration* → *Setup* → *Servos* → *PWM Output*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| Center | Configures Center. |
| Minimum | Configures Minimum. |
| Maximum | Configures Maximum. |
| Scale Negative | Configures Scale Negative. |
| Scale Positive | Configures Scale Positive. |
| Rate | Configures Rate. |
| Speed | Configures Speed. |
| Reverse | Configures Reverse. |
| Geometry | Configures Geometry. |

## Notes

- Changes are written to the flight controller EEPROM upon Save.
- The list shows only the PWM outputs. When a SBUS or FBUS port is configured, the bus channels are not listed here; they are on the Bus page.
- The Tool button is disabled until the page has loaded the servo's values. In addition, confirming the override dialog before values are read is prevented as defence in depth.
- The list behind the page has its own Tool button, which switches the override on for all servos at once. It exists only after the status and mixer read has answered; on a failed read the page shows the load error instead and no Tool button.
- Closing the tool from a servo's editor while the list's override is on switches that override off for all servos, as leaving the list does. The servos then follow their normal control again.
- An override switched on with the Tool button ends by itself 3 seconds after the radio stops renewing it, for example when the link is lost or Ethos stops Lua. The page then shows it as off; it is not switched on again by itself. This needs MSP API 12.10; older firmware holds the override until it is switched off or restarted.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
