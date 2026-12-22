---
title: Flight Log
sidebar_label: Flight Log
sidebar_position: 30
---

# Flight Log

The flights the radio has logged, one line per flight in `LOGS:/rfsuite/flightlog/flights.csv`:
when the craft armed, on which model, how long the flight was, and what its telemetry reached. The
file and its columns are described in [Flight Log (CSV)](../../reference/flight-log.md).

## Where to find it

*System* → *Tools* → *Flight Log*

Always available offline without an active flight controller connection: the page reads the SD
card only. Locked while the model is armed, as in the EdgeTX suite: it writes nothing to the
flight controller, but reading the whole file costs RAM and CPU the flight needs. The lock holds
for the whole visit. Arming while the page is open stops a read that is still running, and *Reload*
is off until the model is disarmed. Disarming does not resume the read by itself: *Reload* reads
the file again.

Nothing is written to the log until *Write a flight log* is switched on in the
[*Settings*](#settings) tab. While it is off, *Flights* and *Models* say so above what the log
already holds.

## Getting around the page

Three tabs below the header: *Flights*, *Models* and *Settings*. The tab on screen is marked with a
dot. A flight opened from the list, and a model's flights opened from *Models*, keep the tab they
belong to marked.

Back steps out of whatever was opened before it leaves the page: an opened flight, then a model's
flights, then the page itself.

The file is read a few lines at a time, so the page shows *Reading flight log...* until it has
read the whole file. *Reload* in the header reads it again; a flight written since the page was
opened appears only then.

## Flights

The number of flights and their total time, then a table of the flights, newest first: the date
and time the craft armed, the model, the flight time and the mAh used. A five-column line, which
carries no statistics, shows `-` for the mAh. Twenty flights fit on one page; *Prev* and *Next*
below the table show the others, with which flights are shown out of how many. The table holds the
newest 100 flights; the count above it counts every flight in the file.

`>` at the end of a row opens the flight. Its heading is the flight's date and time; below it are
the model, the flight time and, where the line carries them, its statistics: consumption, cell
voltage, the headspeed of PID profiles 1 to 3, current, ESC temperature and BEC voltage, each as
lowest and highest. A flight recorded without statistics says so instead.

## Models

One row per model name in the log, with its number of flights and their total time, most flights
first. Twenty models fit on one page; *Prev* and *Next* show the others, as on *Flights*. `>` opens
the *Flights* table with only that model's flights, headed by the model's name, its number of
flights and its total time.

## Settings

| Setting | What it does |
| --- | --- |
| Write a flight log | Off by default. While it is off no flight is written; the flights already in the log are still listed. |
| Minimum flight length | An arm shorter than this is a spool-up check rather than a flight, and is not logged. 30 s by default, 0 to 600 s; 0 logs every arm. |

Both apply when a flight ends. *Save* in the header writes them to the settings file and asks
first. Another tab, or Back, with unsaved changes asks whether to save, discard or stay.

## Notes

- The battery tab of the EdgeTX suite's flight log, and its *Set the pack's battery profile*
  setting, follow with the battery pack registry
  ([#2903](https://github.com/rotorflight/rotorflight-lua-ethos-suite/issues/2903)).
- The telemetry logs with their graphs are a separate page, *System* → *Logs*.

## Related

- [Flight Log (CSV)](../../reference/flight-log.md)

*Documented against RFSuite Ethos 2.3.1.*
