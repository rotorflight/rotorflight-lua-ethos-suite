---
title: Tune Advisor
sidebar_label: Tune Advisor
sidebar_position: 30
---

# Tune Advisor

While you fly in acro mode, the flight controller measures how the heli answers the sticks. Each time you
disarm, the radio saves that flight's measurements. This page combines your last flights and suggests one change
at a time for each axis. Press *Save* to write the suggested changes for the shown axis to the flight controller,
or make them yourself on *PIDs*, *Rates* or *PID Controller*. Then fly again and come back.

The flight controller counts only acro flight while spooled up and airborne, with the heli moving on some axis.
Time in Angle, Horizon, Trainer, Altitude hold, Rescue, GPS rescue or failsafe is left out. The page combines up
to the last 5 flights flown with the same tune as the newest one: a flight before a change to P, F, B, Iterm
Relax Cutoff or the rates on that axis is left out, because the advice is worked out against the tune you fly
now. A flight on another PID or rate profile is left out too, even with the same values on that axis, and flights
are only combined when the radio knew both profiles. A useful set is about ten seconds of rolls, flips and pirouettes with the stick centred after each one,
which one flight may or may not give.

You can fly on one PID or rate profile and land on another, for example fly on idle-up and land on normal, when the
firmware keeps a flight through a profile switch. The flight controller then measures two profile pairs side by
side and tells the radio which one the numbers belong to: the one with the most acro flight since you armed. The
flight is saved under those profiles, with their Cyclic polarity, Cyclic ring and I-term Relax type. While other
profiles are active than the newest flight's, the suggestions end with "Flown on PID 2, rates 1. Switch to them to
save." and *Save* is greyed out. When the radio knows only one of the two, only that one is named, for example
"Flown on rates 2. Switch to them to save." On older firmware such a flight is lost or cut short (see *Adjustment functions*):
stay on the profiles you flew until the flight is saved.

Each time you disarm, the background task reads all three axes from the flight controller, and the settings the
measurements do not carry (Cyclic polarity and ring, I-term Relax type, and the I, D and O gains, expo, PID mode and
master gains that the flight controller starts its measurements again on), saves them as one flight, then clears the
flight controller so the next flight is measured on its own. This happens whether or not
this page is open. It starts 5 seconds after the disarm and takes about 15 seconds, with pauses between the reads
so telemetry sensors keep updating meanwhile. Once the flight is saved the radio says "Tune data saved": until then
the measurements are only in the flight controller, and unplugging the pack loses them. The callout can be turned
off under *Settings* → *Audio* → *Events* → *State callouts*. If the link drops the reading three times, the radio tries again at
the next disarm; the flight controller keeps the measurements until then. The same applies when the history file
cannot be written (for example a full or locked SD card): the radio tries three times, about 5 seconds apart, then
waits for the next disarm, and does not clear the flight controller, so the flight is not lost. After a reconnect, the radio reads the
connected flight controller's UID before it resumes a capture or retries a pending clear. A clear is only sent to
the controller whose flight was saved, so connecting another controller cannot erase its measurements. The flights are kept in `LOGS:/rfsuite/tune/<model>/history.csv` on the radio's SD card, one
row per axis, newest last; only the last 5 flights are kept. `<model>` is the same flight controller ID that
names the flight log folders, and a `logs.ini` beside the history holds the model name. A flight without rate
flight is not saved. A disarm while the link is down is saved once the radio reconnects, provided the flight
controller has not been powered off in between. Combining flights adds up the counts and averages each
measurement weighted by how much data it came from; the flight controller weights its own figures slightly
differently, so the combined response is a close estimate rather than exact, while the stop figures combine
exactly.

Sometimes the clear does not happen before the next flight: you arm again within a few seconds of the save, or the clear fails three times on a poor link. The flight controller then keeps the saved flight. From rotorflight-firmware #630 on it names the profiles of the flight it reports, and it adds the next flight to the saved one only when that flight is on the same profiles and tune, so the next reading holds both. On other profiles it measures the new flight beside the saved one and reports only the pair of profiles with the most acro flight since the last arming (if neither pair has flown since arming, the pair with more valid samples since the clear). Older firmware adds the next flight only on the same profiles and tune, and otherwise starts again when you arm. The radio notices the held flight when, since that save, no clear was answered and the link did not drop, and the new reading is on the same PID and rate profile, the same tune and the same gains (the I, D and O gains, the expo, the PID mode and the master gains), with more seconds and no count smaller. It saves the reading with a line naming the flight it holds, and the page leaves that older flight out instead of counting it twice. Nothing saved is removed. The radio cannot tell in four cases:

- After a link loss or a radio restart. A fresh pack restarts the flight controller, and the radio cannot tell that apart from the same flight continuing. The reading is then saved beside the earlier flight unmarked, and both count.
- A value changed during a flight and set back before the reading. The flight controller starts its measurements again when the value changes, but the reading shows the same values as before. This covers the tune, the profile and the gains: the I, D and O gains, the expo, the PID mode and, from rotorflight-firmware #608 on, a master gain (on firmware with #607 the change restarts the measurements during the flight). A change still there at the reading is seen instead: that reading is saved unmarked, and both flights count. Only a change set back before the reading is not seen. The earlier flight is then taken as held, and the page leaves it out of the advice; it stays saved. A longer next reading on the same profiles, tune and gains, with no count smaller on any axis, can be taken as holding the earlier flight. If the reading has exactly the earlier flight's seconds, and the same profiles, tune, gains and counts, it is taken as nothing new flown and is not saved, and the clear that follows can then erase it from the flight controller.
- A clear the flight controller did but whose answer was lost.
- Firmware before rotorflight-firmware #630, which does not name the profiles flown. Its axis replies carry the gains and rates of the profiles active at reading time. If you switch the PID profile on the ground after the disarm and before the reading is saved, the flight is saved under the profile you switched to, with that profile's gains. The entry is then on the wrong profile and tune, and the advice and *Save* for that profile can use data flown on the other one. Press *Clear* to erase the saved flights, or stay on the profile you flew until the radio says "Tune data saved".

A flight landed on another PID or rate profile than the active one. The gains, the expo, the PID mode and the master gains are read on the active profile only, so the radio cannot tell whether they changed on the profile flown. Such a reading is not marked, and both flights count. The same holds when the profile changes while the settings are read, even if it is back by the end.

A flight on another pair of profiles that is not saved yet, for example because its reading failed three times, can be lost too. From rotorflight-firmware #630 on, the flight controller reports only the pair with the most acro flight since the last arming, and the clear that follows drops both pairs. The radio cannot detect this. On older firmware the flight is lost sooner: arming on another profile resets all the flight controller's statistics, so the flight is gone as soon as you arm there.

In the first case the same flight may count twice. In the second and third case one real flight can be left out of the advice. In the fourth case the flight is saved under the wrong profile and tune, and the advice can use it there.

## Where to find it

*Configuration* → *Flight Tuning* → *Tune Advisor*

Greyed out until the flight controller answers. The page works from the flights saved for the connected model,
and updates when a flight is saved while it is open, about 10 seconds after you disarm; through a link loss it keeps showing them. When the page opens, after a flight is saved and after *Save*, it reads the saved flights and the record of applied changes over a moment and shows "Loading..." in place of the advice until it is done. While the radio reads the last flight after a disarm, it shows "Reading the last flight..." in
place of the advice, with *Save* and the erase button greyed out. Opening the page or pressing *Reload* during that read waits for the capture to finish before reading the flights, so the advice appears once the read is done. With no flight saved yet, *Flight data* reads "No flight saved yet" and *Suggested changes* gives the reason: fly acro with real rotation, then disarm. A flight is saved only when the flight controller counted acro flight. If the flight controller holds a flight the radio could not read or save, *Suggested changes* says "Last flight not saved. Retry at the next disarm." instead of the reason. If the radio could not read or save the flight, the
advice from the saved flights comes back with that line above it until you arm again. The page reads the
firmware version the flight controller reports. Firmware older than 4.7.0 has no Tune Advisor: the page shows
"Needs newer firmware" and sends no request, and the same applies to the capture after each flight. Until the
version is known, nothing is sent.

## Settings

| Line | What it shows |
| --- | --- |
| Axis | Roll, Pitch or Yaw. Everything below is for the chosen axis. |
| Changes / Why | Only on 480-pixel-wide radios (X18, X18R, X10 and similar), beside Axis. *Changes* shows the suggested changes and as many reasons as fit, ending in "More under Why" when some are left out; *Why* shows all the reasons. Larger radios show everything. |
| Flight data | Minutes and seconds of acro flight in the flights combined, and how many of the last 5 that is, for example "2m 12s, 3/5 flights". "No flight saved yet" until the first flight is saved. |
| Response | How fast the heli turns compared with the rate the stick asks for, for example "53% faster than asked". "Needs more flying" shows how much data is still needed; "Too uneven to judge" means the response varies too much. |
| Stops | How much the heli bounces back after you centre the stick, as a share of the turn rate. Needs 10 stops. "Shaking 49 deg/s" instead means the heli oscillates with the stick centred (see the rules below). |
| Suggested changes | Up to three changes, each named by the page and setting to change and in the units that page shows, for example *PIDs > Roll > F: 100 -> 80* and *Rates > Roll > Rate: 720 -> 900*. When there is something *Save* can write, a last line says so. After they are written, this shows "Changes saved to the flight controller" until the next flight is saved. |
| Why | The reason for each change, and a fact worth knowing when there is room (for example how much faster the heli turns at high collective). |
| Save button | Writes the suggested changes for the shown axis to the flight controller. Enabled only while connected, disarmed, with a known PID profile, with the newest flight's PID and rate profile active, and with a change it can write. See *Applying the changes* below. |
| Tool button | Erases this model's saved flights, and the flight controller's current measurements, after asking to confirm. |

The suggestions follow these rules:

- **Shakes with the stick centred** (15 deg/s or more, measured over at least 5 s of centred stick): lower P by
  one step (P / 1.2), and nothing else for that axis until it is calm. An oscillation also reads as bounce-back
  after every stop and spoils the response figure, so the other rules would be misled. If lowering P does not
  calm it, check D and the linkages. Needs firmware that reports shake; older firmware never shows it. When no P
  step is made (P is already 1, or the suggestions are full), Why still names the shake, so it is never shown
  beside "The heli answers the stick as asked".
- **Turns faster or slower than asked** (more than 15% off): change F and the rates by the same amount in
  opposite directions, so the stick feel stays the same but the heli flies the rate you ask for. One step
  changes F by at most 20%. With Actual, Quick and Rotorflight rates the page gives the exact rate values;
  with the other rate types it gives a percentage. An axis with F set to 0 (often the tail) gets no F advice.
  F, and the rates an F step moves, stay between 60% and 167% of your own values, which allows two steps either
  way. Your own value is the last one you set by hand, worked out from `changes.csv` as for P. Past that the page
  gives no F step and the reasons say how far F or the rates already are: set them on *PIDs* or *Rates* to go
  further. A step back toward your own value is always given. The stops then get neither the F advice nor a P step.
- **Full stick asks for more rate than the heli reaches** (roll and pitch), with the cyclic at its limit: lower
  the rates toward what the heli reaches, by at most 20% per step. The rate the cyclic asks for is capped by the
  *Cyclic ring* when it is below 100%, so a ring of 50% asks for half the curve. A ring of 0% is no limit. When the
  ring caps the rate, the page says so.
- **Polar cyclic on**: roll then follows the *Cyclic* rates, not its own. So a full-stick rate cut for roll is worked
  out from the Cyclic rates and written to the *Cyclic* rate row, not to *Roll*, and the page says so. Roll's own rates
  are not changed. Roll gets no F advice, and with F set its stops get neither the F advice nor a P step there; the
  page says why. Pitch is unchanged.
- **Stops bounce back 12% or more**: if the I-term pushes back, lower *Advanced > PID Controller > Iterm Relax
  Cutoff* by 20%, but only on an axis I-term relax acts on. With relax *Off* no axis is covered, and with *RP*
  yaw is not; the page says so and gives no cut-off advice there. If F does not match yet, fix F first. Otherwise
  raise P by 20% (or add B).
  The page raises P to at most 50% above your own P, which allows two steps. Your own P is the last one you
  set by hand: the page works it out from `changes.csv` (see below), and setting P by hand starts the count again. If stops still bounce back after that, the reasons say "P is already ...% above your
  setting. Check the mechanics." More P will not fix it.
- **A change would go past a setting's limit**: the page does not suggest it, or any change that goes with it
  (F is never suggested without its rates). Instead, the reasons say "The change needed goes past a setting's
  limit." Look for the cause outside the tune, for example the mechanics or the head speed. The limit is the
  firmware's for the rates type: Actual keeps rc rate and srate at 200, Quick keeps srate at 200, and Rotorflight
  keeps rc rate at 200 (the Rates page shows the same limits).

## Applying the changes

*Save* first lists the changes and asks you to confirm. It then shows each step as it runs:

1. **Reading current settings**: reads PIDs, PID Controller and Rates from the flight controller. A failed or short
   read stops here and nothing is changed.
2. It checks that the flight controller still holds the tune these flights were flown with: the same PID and rate
   profile, and the same P, F, B, Iterm Relax Cutoff, rate type and rates on that axis, and the same Cyclic polarity,
   Cyclic ring and I-term Relax type. If anything differs (you
   changed it by hand, switched profile, or already applied this advice), it stops and nothing is changed: fly
   again on the current settings. It also stops if a new value is out of range or the heli is armed.
3. **Writing changes**: writes only the settings that change; every other setting is written back as it was read.
4. **Saving to flight controller**: commits them so they survive a restart.
5. **Checking saved settings**: reads them back and confirms the new values.

The flight controller writes each setting into the profile that is active when it arrives. So *Save* asks it which
PID and rate profile are active before reading, before each write, before saving and after reading back. If you
switch profile after a write has been sent but before saving, it stops before the next write and nothing is saved:
restart the flight controller to undo the part already sent, then press *Save* again on the profile you flew. If you
switch profile while it reads back, the changes are already saved and a restart does not undo them: it reports that
the read-back did not confirm the change, so check the values on *PIDs*, *Rates* and *PID Controller*.

With Betaflight, Raceflight or KISS rates the page can only give the rate change as a percentage, so *Save* does not
write it, and does not write the F change that goes with it either: F on its own would change the stick feel. Make
both changes by hand, or switch to Actual, Quick or Rotorflight rates.

If writing fails, nothing is saved and restarting the flight controller undoes any part already sent. If every
change was written but saving is not confirmed, the changes are active and may already be stored: the answer to the
save can be lost after the flight controller stored them, and a flight controller armed at that moment refuses the
save but stores the changes when it disarms. Restart it, then check the values on *PIDs*, *Rates* and
*PID Controller*. If the read-back does not confirm the change, check the same values.

The saved flights are kept. The next flight is on the new tune, so the page starts again from it and leaves the
older flights out.

> [!NOTE] After an update
> The flight history file gains two columns (PID profile, rate profile). The page does not
> read a history with the old columns, so its flights are not shown after the update. The file is replaced at the
> next saved flight. Flights saved before the update are not kept.

In `history.csv` a flight whose reading holds an earlier saved flight is followed by a line
`contains,<date>,<flight seconds>` naming that flight. An older version of the suite skips that line and counts
both flights.

Each change written is added to `changes.csv` beside the flight history (date, axis, setting,
old value, new value, PID profile), so you can always see what the advisor changed and set it back by hand. *Clear*
does not erase it. A change is added once the flight controller has acknowledged every write, also when the save
to its EEPROM or the read-back after it then fails: the save's answer can be lost after the values were stored, and
an armed flight controller stores them at the disarm. If the values were not kept, the row does not end at the
value the flight controller holds, and the advisor stops following the record there, so your own value is still
the one on the flight controller.

Once an Apply leaves `changes.csv` above 16 KiB, it is started afresh: it keeps one row per setting and PID profile, the advisor's newest run of its own changes from the value it started at to the value it ended at, which is all the page needs to work out your own P. The full record before that is kept beside it as `changes.csv.old` until the next time.

Changes written before the PID profile column was added have no profile. The advisor counts them on every profile, so
on a profile that holds the same value they can still set the pilot's P. If the flight controller accepted the
change but `changes.csv` cannot be written, the page says so after the write, and that change is missing from the
record.

## Adjustment functions

In-flight adjustments (*Setup* → *Controls* → *Adjustments*) can change settings the advisor compares (P, F, B and
the rates per axis) and can switch the PID and rate profile. *Save* never switches a profile: it is available
only while the PID and rate profile of the newest flight are active (when the radio knows them), and stops if they
change while it reads and writes. The firmware applies an adjustment
straight away and saves it when you disarm.

- **A profile switch during a flight keeps the flight** on firmware that tells the radio which profiles were flown
  (see the top of this page). It keeps two profile pairs; a third one replaces the pair with the least data. What the
  next points say about a profile switch is for firmware without that.
- **Adjusting during a flight starts the measurements again.** On firmware that has rotorflight-firmware pull
  request #607, a PID or rate profile switch during a flight, or a change to a P, I, D, F, B or O gain, Iterm Relax
  Cutoff, the PID mode, the rates type, a rate or an expo, makes the flight controller drop what it has measured and start again
  on the new tune. A change to a master gain does the same only from pull request #608 on. That holds for an
  adjustment and for a write from the radio or the configurator alike. The flight is then saved with only the part
  flown after the last change: a change shortly before landing leaves too little, or nothing, to save. A flight the
  radio has not read yet is dropped with it. Leave these adjustments alone while collecting flights for the
  advisor.
- **On older firmware, adjusting during a flight mixes two tunes.** On a development build without #607 the flight
  controller checks the tune only when you arm, so a flight where you adjusted one of these settings (or switched
  profile) is measured partly on the old value and saved as if flown on the value you ended on. A build with #607
  but not #608 does the same for a master gain. If you did use one, press *Clear* and fly again.
- **Adjusting between flights is fine for what the advisor compares.** A *Stepped* adjustment (a switch) is saved at
  disarm, so the next flight is on a new tune. After a change to P, F, B or a rate the advisor starts again from it
  on that axis, as it does after *Save*. An I or D gain, a master gain and an expo are not among what it compares:
  after a change to one of them, the flights from before can stay combined with the next ones. Press *Clear* after such a change if
  the advice should rest on the new tune only. A value changed during a flight and set back can also leave out a
  flight the flight controller no longer holds (see the cases at the top of this page).
- **A *Mapped* adjustment (a knob or slider) overrides Apply.** It sets the value from the knob's position: once the
  knob moves, and at every power-up while its range is enabled, the value goes back to what the knob says. A value
  written by *Save* then lasts only until that happens. Before applying advice to a setting, set its *Mapped*
  adjustment's *Type* to *Off*, or leave the knob where it gives the new value.
- The page refreshes when the active PID or rate profile changes, so *Save* comes back once you switch to the
  profiles flown. Your own P, F and rates are looked up on the PID profile flown. Before its first
  write, *Save* checks the profiles, the compared settings of the shown axis (for Roll with polar cyclic, the Cyclic
  rates rather than Roll's own) and each change's starting value. So an adjustment to P, F, B or a rate made since
  the flights stops it with nothing changed, as long as the value still differs when *Save* reads it; an adjustment
  on another axis, or one set back, does not. An adjustment to an I or D gain, a master gain or an expo does not
  stop it either. It asks the flight controller which profiles are active and stops with nothing changed unless they
  are the ones the newest flight was saved under, even when the telemetry does not report them. It checks the profiles before each write: a switch before the first write stops it with nothing changed, and a switch between
  two writes stops it with nothing saved (see *Applying the changes*).

## Source

[Page implementation](../../../src/rfsuite/app/pages/tune_advisor.lua). Menu conditions come from `app/tool.lua`.
Firmware side: `src/main/flight/tune_advisor.c` in rotorflight-firmware.
