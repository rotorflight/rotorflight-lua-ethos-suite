---
title: Receiver
sidebar_label: Receiver
sidebar_position: 20
---

# Receiver

Step 2 of the Model setup wizard. It sets the receiver protocol, checks that the receiver
sends every channel, sets the channel order, measures the throttle range, and sets the
stick center.

## Where to find it

*Configuration* → *Wizards* → *Model setup*, step 2 *Receiver*. The step works through
several screens: the prepare card, the link card, the ELRS link card (a CRSF / ELRS receiver
only), the channel order, the sticks, the throttle range, the stick center and the summary.

Only inside the wizard. Greyed out until the flight controller answers. Read-only while the
model is armed.

## Settings

| Setting | What it does |
| --- | --- |
| Servos unplugged, All blades removed | Two toggles on the prepare card (No / Yes). Start is enabled once both are Yes. |
| Protocol | The receiver protocol, in alphabetical order. F.Port2 is offered only on API 12.7 to 12.9; from 12.10 the FBUS driver detects it. Choosing a protocol writes it to the flight controller. A wrong protocol cuts the radio link, so the card warns first. |
| Save and restart | Saves the protocol and restarts the flight controller, which applies it. |
| ELRS link | Only when the receiver protocol is CRSF / ELRS (#2801). A table shows the flight controller's CRSF link rate and telemetry ratio beside the ExpressLRS transmitter module's, with one result: *Match* or *Differ* (`--` while a side is not read yet). A module ratio of *Race* (telemetry only while disarmed) or *Off* is shown by its name and never as a match. Both sides are read fresh each time the card opens, and the flight controller again before *Module takes FC values*. *Module takes FC values* sets the module's packet rate and telemetry ratio to the flight controller's (the rate by what the module runs on air: a DVDA mode such as D250 runs at 1000 Hz, so a flight controller at 250 Hz gets 250Hz; a module already at the rate keeps its mode, otherwise a plain rate is taken over a DVDA one); *FC takes module values* sets the flight controller's to the module's and saves them; it is greyed out while the module's ratio is *Off* or *Race*. |
| ELRS link: Other values, Set on both | Choose a packet rate and a telemetry ratio from the module's own lists (only those the flight controller can take: a ratio of 1:n or Std, not Off or Race). With the module's ratio on *Race* or *Off*, the ratio list shows the first one the flight controller can take, and *Set on both* sets it too, so a new rate alone never leaves the module on Race while the flight controller is saved with a number; with no such ratio, *Set on both* is greyed out. *Set on both* writes them to the module first, one at a time, and reads each back; only then does the flight controller take the module's values and save them. A value the module does not take stops there and leaves the flight controller unchanged, and the card says so. If the radio link drops after a write, *Set on both* waits up to 15 seconds for it to come back. |
| Channel order: presets | ELRS, FrSky, Futaba/Hitec or Spektrum/JR. Each bar should follow its own stick. |
| Channel order: Detect | Move the sticks as asked and the wizard sets the order from them. The other sticks stay still. |
| Check the sticks | Each stick shows its live position in percent. Next waits until each of the four sticks has reached 95 % in both directions. |
| Throttle range: Measure, Stop, Use | Measure, move the throttle end to end, Stop, then Use the measured range. Under 300 µs of travel the step asks you to move it end to end again. |
| Throttle range: Defaults | Uses the default throttle range instead of a measurement. |
| Stick center: Detect | Sets the stick center: normally 1500 µs, but some radios, ELRS among them, send 1520 µs. Center the roll, pitch and yaw trims and remove any subtrim, center the sticks and let go, then press Detect. It reads the flight controller's channels five times over about 1.5 seconds, averages the three sticks and writes the result. If one stick reads differently from the others it names that stick (its trim is off) and changes nothing. It also changes nothing if a stick moved or the result is outside 1400–1600 µs. |

## Notes

- Bars and throttle measurement use the radio's own channel outputs through the receiver
  map. On S.Port, F.Port and FBUS every MSP reply pauses the flight controller's telemetry
  sensors, so the values come from the radio instead.
- After each stick movement, once the stick has settled, the step compares the radio's channels with what the flight controller receives, and names a stick that differs.
- The throttle range is not used if the flight controller reads the throttle more than 14 µs away from the radio
  at the low end. A larger gap would stop the flight controller arming, so Use stays greyed out
  while it differs, even when the note names another stick.
- The last screen says whether the way forward is Next (nothing changed) or Save and
  continue (the changes already work on the flight controller but are not yet stored in
  its EEPROM).
- The stick center reads the flight controller's channels, not the radio's: the offset is in
  what reaches the flight controller. It reads once when the card opens, which shows a note
  when the resting sticks don't match the stick center, and five times when you press Detect.
  Each read briefly pauses the telemetry sensors on S.Port, F.Port and FBUS.
- Every ELRS link change asks first, since the radio link may drop for a moment. The flight
  controller's side is written and saved to its EEPROM straight away (as on *Diagnostics* →
  *ELRS Telemetry*), so the wizard's unsaved changes are saved just before it is written: after
  the module has taken every value in *Set on both*, and not at all for *Module takes FC values*.
  If a flight controller save failed, the next change that finds its values already in place
  saves them again, while the card stays open and the flight controller connected. One change
  reads, writes and saves the flight controller once. Leaving the card stops an unfinished
  *Set on both*, and a flight controller change whose read is still queued writes nothing. The ELRS link card does nothing in the simulator, which has no
  transmitter module.
- The port and the wiring are not changed here. They stay in the Configurator.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
