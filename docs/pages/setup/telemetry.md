---
title: Telemetry
sidebar_label: Telemetry
sidebar_position: 30
---

# Telemetry

Telemetry page. Loaded on demand from Setup -> Telemetry.

## Where to find it

*Configuration* → *Setup* → *Telemetry*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Intermediate* user level.

## Settings

| Setting | What it does |
| --- | --- |
| *None* | This page provides status or interactive operations without persistent settings. |


## Notes

- Changes are written to the flight controller EEPROM upon Save.
- **Save preserves sensor slots this page does not manage.** The flight
  controller has 40 telemetry slots. Any slot holding a sensor the page has no
  switch for — a native CRSF sensor, for instance — keeps its sensor *and its
  position* when you save, instead of being cleared.
- **A sensor that stays ticked keeps its slot.** Saving does not reorder the
  sensors you already have. A switch you turn off frees its slot, and a newly
  ticked switch takes the first free slot.
- **A maximum of 40 sensors can be active in total**, counting the preserved
  slots. If your switches plus the preserved ones would exceed 40, the switch
  that would go over is refused when you tap it, with a dialog that says so.
  The save counts the same slots, so the tap and the save agree on the number. One case is still refused at the tap: a switch that turns off a conflicting child while all 40 slots are in use, even when the save would accept the result.
- **Some sensors cannot be switched off while the flight controller is in
  native CRSF telemetry mode and a CRSF receiver is set**: *Altitude*, *Attitude
  (Combined)* and the native *Flight mode*. With any other receiver (SmartPort,
  F.Port, FBUS, SBUS and the rest) the flight controller does not send them in
  native mode, so they are ordinary switches (#2670). The flight controller sends those as whole CRSF frames in that
  mode whether a slot selects them or not, so their switches read as on, stay
  greyed out and ignore taps. The per-axis children *Pitch Attitude*, *Roll
  Attitude* and *Yaw Attitude* are greyed out for a different reason: they
  conflict with *Attitude (Combined)*, so the flight controller sends the
  combined sensor instead. Beside *Altitude*, *Attitude (Combined)* and *Flight
  mode*, the word *native* shows while the flight controller is in native mode.
  This is not a fault — those sensors really are being sent. The lock applies
  only in native mode: in custom mode all of them are ordinary selectable
  sensors, and the page gives them back.
- **Saving sets the flight controller's CRSF telemetry mode to *Custom*.** The
  suite reads custom telemetry only, so it cannot show sensors otherwise. The
  flight controller's mode is *Native* or *Custom* and this page has no control
  for it; until the first save from this page it is whatever the flight
  controller was configured with (default *Native*). The current mode is shown
  under *Diagnostics* → *ELRS Link*.

- **System Status and System Config** (in the *Status* group) pack the arm
  state, governor and rescue state, failsafe phase, profile numbers and other
  flight controller status into two sensors. They drive the dashboard's status
  banner, and while they are selected the suite reads arm state and profiles
  from them instead of the individual sensors. They are only listed, and only
  included by the header *Default* button, when the flight controller runs
  firmware with MSP API 12.10 or newer. The *Default* button gives the same set
  whether or not the link is up when it is pressed.

## Related

- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
