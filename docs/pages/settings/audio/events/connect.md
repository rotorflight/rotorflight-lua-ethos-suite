---
title: On Connect
sidebar_label: On Connect
sidebar_position: 60
---

# On Connect

What the suite announces once after the radio connects to the flight controller.

## Where to find it

*System* → *Settings* → *Audio* → *Events* → *On Connect*

Always available offline without an active flight controller connection. Editable while the model is armed. Hidden below the *Intermediate* user level.

![On Connect page with the defaults](images/on-connect.png)

## Settings

| Setting | What it does |
| --- | --- |
| *Model callout* | Plays the connected craft's recorded name on connect. Off by default. |
| *Pack not full* | Says "Pack not full" and the pack voltage when the pack is not full after connecting. Off by default. |
| *Margin (mV/cell)* | How far a cell may sit below the full cell voltage before the pack counts as not full, 0 to 500 mV. Greyed out while *Pack not full* is off. Default 0. |
| *Battery profile* | Announces the pack selected on the flight controller once after connecting, and each later change while connected. On by default. |
| *SmartFuel start* | Says the SmartFuel percentage once after connecting. On by default. |

With *Pack not full* on, the *Margin* row becomes editable:

![On Connect page with Pack not full on](images/on-connect-pack-not-full.png)

## Notes

- **Model callout** plays the sound `SD:/audio/<model name>.wav`. Spaces in the model name are also
  tried as underscores, so a model called `Blade 450` is looked for as both `Blade 450.wav` and
  `Blade_450.wav`.
- Nothing is played when neither file exists. The check latches as soon as the setting is on and
  the craft name is known, so a missing file is **not** retried: copying the file in after that
  point means reconnecting before it will play.
- A craft name that has not arrived yet is not latched against. The name comes from its own MSP
  read, so the search waits for it rather than giving up on the first tick after connect.
- **Pack not full** is judged once per connection. The judgement waits until the flight controller's
  battery configuration has arrived and a voltage has been read on this connection, so a voltage left
  over from an unplugged pack is never judged. The pack is not full when the voltage per cell is below
  the full cell voltage (`vbatFullCell` in the battery configuration) minus the margin.
- The cell count comes from the battery configuration. When that is set to auto (0), the count comes
  from the telemetry cell count sensor, which must be selected in the telemetry sensors. Without a
  count there is no verdict and nothing is said. The sensor is read over CRSF (ELRS) and SmartPort.
- The announcement uses the sound `notfull.wav` and falls back to `voltage.wav` if the voice pack has
  none, followed by the voltage: per cell when *Voltage callout* is set to per cell, otherwise the
  pack total.
- **Battery profile** announces the pack as "Battery, 2200 milliamp hours, 4 cells". The cell count is
  left out when the profile has none set. After the connect, only a change of pack is announced.
- **SmartFuel start** is spoken on the first reading above zero, or after 8 seconds with the reading
  then taken. It waits while the flight controller is silent. It does not depend on the SmartFuel
  switch on the [Fuel](fuel.md) page, which governs the callouts after it.
- **Loading** the voice announcements happens with the first connection, not at boot, so the first
  callouts after a connect can come up to half a second sooner than before. While the load waits for
  room under Ethos' instruction limit, or fails and is tried again 4 seconds later, nothing is said.
  Once it is there, the callouts that are switched on follow for what has changed and still stands:
  the armed state, a profile, and a flight controller status alert that has come up. A rescue, a
  SmartFuel step or an arming that is over again by then is not announced. A tune save made in the
  meantime is, unless the link goes first.
- Changes are saved to the radio's settings store, not to the flight controller.

## Related

- [Fuel](fuel.md)
- [State callouts](state.md)
- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
