---
title: Create a Rotorflight model
sidebar_label: Create model wizard
---

# Create a Rotorflight model

RFSuite adds the type **Rotorflight** to the radio's own *Create model* wizard. It makes a model
with the channels Rotorflight expects; you only pick the switches. It needs Ethos 26.2 or later. On an
older version the type is not shown, and everything else in RFSuite works as before.

## Where to find it

*Model* → *Model select* → **+** → *Create model* → **Rotorflight**.

## Before you start

In *System* → *Sticks*, **First four channels fixed** must be OFF while the model is made. With it ON,
the Ethos default, Ethos keeps CH1 to CH4 for itself and the model would start at CH5. A script can
neither read nor change that setting, so the wizard asks about it first:

- **It is OFF** goes on with the wizard.
- **Open Sticks** opens the *Sticks* page. That ends the wizard, so start it again afterwards.

![The question before the wizard starts](../assets/model-wizard/sticks_alert.png)

Once the model is made, the setting can go back ON. The model keeps its channels.

## Switches

![The switch page of the wizard](../assets/model-wizard/switches.png)

| Row | Default | Channel |
| --- | --- | --- |
| Arm | SF | CH5 |
| Idle up | SE | CH6, the throttle channel |
| Profile and rates | SC | CH7 |
| Rescue | SH, or none | CH8 |
| Blackbox | none | CH9 |
| Backup battery | none | CH10 |
| Bank and trims | on | CH11 the bank (FS1 to FS6), CH12 the trim buttons |

- Pick a switch from the list, or operate the switch on the radio: the row takes it.
- A switch sends -100 up, 0 in the middle and +100 down. Up is off.
- If you pick a switch that another function uses, the other one moves to a free switch, or to none if it
  is optional. Only *Idle up* and *Profile and rates* can share a switch, and they move together. If no switch
  is free for *Arm*, *Idle up* or *Profile and rates*, your choice is not taken.
- A radio with fewer switches starts with other defaults. With fewer than two, *Arm* and *Idle up* cannot both
  have a switch, so the wizard makes no channels.

*Next* makes the channels. If you go back after that, the switches are greyed out. To change them, go back
once more and pick **Rotorflight** again. That starts the model over, with the switches you had.

## Channels

| Channel | Source |
| --- | --- |
| CH1 | Roll (aileron stick) |
| CH2 | Pitch (elevator stick) |
| CH3 | Collective (throttle stick) |
| CH4 | Yaw (rudder stick) |
| CH5 to CH10 | The switches above |
| CH11 | The bank: FS1 to FS6, each sets its own value while it is on, 0 when none is on |
| CH12 | The trim buttons |

- This is the ELRS order, with arm on CH5, and the same layout as the EdgeTX suite's model template.
- Everything a helicopter needs is on CH1 to CH8, for links set to send only eight channels. The model
  ends at the last channel you use. An unused channel before it stays at -100.
- The trim buttons are also the stick trims in Ethos: pressing one moves roll, pitch, collective or yaw
  as well. Ethos can switch the stick trims off in its settings; the wizard cannot, and that is error-prone.
- On CH12 each trim button sends its own value while it is held, and 0 otherwise: T2 ±90, T1 ±75, T4 ±60,
  T3 ±45, T5 ±30, T6 ±15. Use CH11 and CH12 for adjustments on the flight controller.

## What is left to do

Ethos has no way for a script to do these. The wizard's second page lists them too.

1. *Model* → *RF system*: turn the module on and bind.
2. *Model* → *Lua*: turn on **Rotorflight [Background]**.
3. *Rotorflight* → *Wizards* → [*Model setup*](../pages/wizards/setup_wizard.md): set up the helicopter.

Check every channel on the [receiver step](../pages/wizards/setup_wizard/receiver.md) with the blades off before
the first flight.

The idea and the icon come from the
[Ethos-RF-Model-Wizard](https://github.com/Harrykd33/Ethos-RF-Model-Wizard) by Harrykd33. Both can be installed
on one radio.

*Documented against RFSuite Ethos 2.3.1.*
