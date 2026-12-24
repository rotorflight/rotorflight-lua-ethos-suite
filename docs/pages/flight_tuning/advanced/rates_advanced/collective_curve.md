---
title: Coll. Curve
sidebar_label: Coll. Curve
sidebar_position: 25
---

# Coll. Curve

Sets the shape of the collective: how much collective each stick position gives, with separate end points for
positive and negative pitch.

## Where to find it

*Configuration* → *Flight Tuning* → *Rate Options* → *Coll. Curve*

Greyed out until the flight controller answers. Read-only while the model is armed. Hidden below the *Advanced* user level.

Needs firmware with the collective curve (`collective_curve` in the CLI). On older firmware the page reports that it
could not be read.

## Settings

| Setting | What it does |
| --- | --- |
| Points 1 to 9 | Collective at nine evenly spaced stick positions, from full negative (left) to full positive (right), in percent. -100 to 100. The default is a straight line: -100, -75, -50, -25, 0, 25, 50, 75, 100. |

The curve is applied to the stick before the collective rate and expo, so 100 % is the maximum collective set on the
[Rates](../../rates.md) page.

The Tool button in the header draws straight lines from both end points to the middle point. To set only the ends:

1. Set the maximum collective on the Rates page to the larger of the two pitch ranges you want.
2. Here, set the first point (full negative) or the last point (full positive) of the smaller side. With 12° maximum
   collective, -75 gives -9° at full negative stick.
3. Press Tool, then Save.

## Notes

- The middle point is the collective at mid stick. Leave it at 0 unless you want pitch there.
- Curve and rate limit the stick only. The pitch at the blades also depends on the mixer's collective calibration
  and limits: check it with a pitch gauge.
- Changes are written to the flight controller EEPROM upon Save. The curve takes effect without a restart.
- The curve is part of the currently active Rate profile.

## Related

- [Rates](../../rates.md)
- [Rotorflight documentation](https://doc.rotorflight.org/)

*Documented against RFSuite Ethos 2.3.1.*
