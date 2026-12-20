# Saving to the flight controller

A page's Save writes its values to the flight controller, then asks the flight controller to store them
in its EEPROM. The first step changes the running configuration at once; only the second makes the
values permanent. The two can fail separately.

## When a save fails

The dialog *Save failed* says which case it is.

- **Nothing was sent.** The first write was refused or lost, or a write was refused before any value
  reached the flight controller. The dialog says the settings were not saved, and the flight controller
  runs what it ran before.
- **Some values were sent.** A write went out and a later step failed, or the values went out and the
  EEPROM commit failed. The flight controller may already run the new values until it restarts, and it
  runs the old ones after the next power-up. The dialog says so, and offers **Restart FC**. A restart
  makes the flight controller load what it has stored, and the wait for it to come back is the one the
  save uses.

Restart FC is not offered while the model is armed.

Once the flight controller has confirmed the EEPROM commit, the save counts as done. If the page then
hits an error of its own, for example because the radio's script memory is full, no *Save failed* dialog
is shown.

## A restart that was not seen

Some settings take effect only when the flight controller starts (for example the receiver, loop rate,
board alignment, governor, dynamic notch, swash type and tail mode). A page that stores one of them
restarts the flight controller after the save and waits for it to come back.

When that restart does not happen, the settings are stored but not in effect yet. That is the case when
it is skipped because the model is armed or the radio has not confirmed it is disarmed, or when it is not
seen: the flight controller did not drop the link and answer again within 20 seconds, or the page was
closed during the wait. The restart then stays owed, for that flight controller and that page:

- **Save** stays available on the page, even with nothing changed, and the next save restarts the flight
  controller.
- A restart of that flight controller that is seen ends it, after a save on any page or after **Restart
  FC** in the *Save failed* dialog.
- Another flight controller connected in between does not take it over, and another page does not owe it.

The radio keeps this in memory only; it is lost when the radio restarts. Switching the flight controller off and on by hand is
not seen, so the next save of the page restarts it once more; that is the safe side of not knowing. A save
made before the flight controller has given its MCU id keeps nothing.

## A profile switch during a save

The flight controller stores a PID or rate profile setting in whichever profile is active when the write
arrives. So on a page that edits one profile (PIDs, PID Controller, Tail Rotor, Rates, Rescue and the
other profile pages), Save asks the flight controller which profile is active right before each write. If
it is not the profile the page read, Save stops there: nothing more is sent and nothing is stored. A
switch before the first write fails with nothing sent; a switch after a write, or after a write whose
answer was lost, fails with some values sent, as above. Either way the page then reads the new profile.

A write whose answer is lost is sent again only after the same check. A write the radio dropped from its
queue (when the model arms, or the link reconnects) is not sent again.

The check narrows the window; it cannot close it. The flight controller answers which profile is active
and then receives the write in a separate step, so a switch in the moment between the two can still put
that one write into the new profile. Telemetry is compared again when the answer arrives, which catches
a switch it has already reported.

Without a PID or rate profile telemetry sensor, the page does not know which profile it read. Save then
takes the profile the flight controller names before the first write, so a switch made after the page
was read and before Save is not caught. Every later write must still find that profile.

## A change of flight controller

A page keeps the values it read from one flight controller. If the link drops and another board answers,
the page does not save those values to it:

- While the link is down, or while the new board has not yet confirmed its identity, Save is disabled.
  The edits stay on the page.
- When the same board answers again, the page keeps its edits and Save is enabled again.
- When another board answers, the page reads it again, as it does after a profile change. The edits made
  for the old board are dropped without a prompt, and the page then shows the new board's values.
- A page whose data was read before any board had confirmed its identity: once a board confirms, a page
  without edits reads it again. A page with edits keeps them, and Save stays disabled until Reload is pressed;
  Reload asks first.
- An ESC editor, and the Configuration page, is built from data read for one board, so it stays with that
  board. Another board does not reload it, Save is disabled for it, and Reload is off, because the controls
  were built for that board's data. Reload comes back when that board answers again. Leave the page and open
  it again to use the other board. The first read of an ESC editor waits up to 10 seconds for a board's UID;
  if none confirms in time, the page shows *No ESC response.*
- Ports, Modes, Failsafe, Beepers, Blackbox and Adjustments keep their edits when another board answers, and
  Save is disabled for a board other than the one the page was read from. Pressing Reload reads the board that
  answers then. A page read before any board had confirmed its identity keeps Save off until Reload.

The check runs from the identity the session reports, not before each write. A board swapped in the moment
before the radio notices the lost link can still receive a Save.
