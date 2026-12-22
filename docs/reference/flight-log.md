# Flight Log (CSV)

Every finished flight is appended as one line to a CSV file on the SD card. The file is meant to
be read off the radio, in a spreadsheet or with any text editor.

## File

`LOGS:/rfsuite/flightlog/flights.csv`

Written by `lib/flight_log.lua`, once per flight, when the flight ends (the disarm). The header
is written once, when the file is created. A flight that ends after a link loss is written when
it ends, under the time it started. A flight is written once the flight controller that flew it
has confirmed its UID and its craft name; a flight whose controller never confirms both is not
written (see below).

Two settings under *Tools* → *Flight Log* → *Settings* decide at the flight's end whether it is
written at all: *Write a flight log* (off by default, so nothing is written until it is switched on) and *Minimum flight length* (30 s by default;
0 writes every arm). They are kept in `settings.ini`, section `[flightlog]`, as `enabled` and
`min_seconds` (0 to 600).

## Columns

```
date,time,model,battery_id,flight_s,mah,vcel_min,vcel_max,hs1_min,hs1_max,hs2_min,hs2_max,hs3_min,hs3_max,curr_min,curr_max,tesc_min,tesc_max,vbec_min,vbec_max,sags,sag_min
```

| Column | Meaning |
| --- | --- |
| `date`, `time` | When the flight started (armed, not disarmed), local time of the radio. |
| `model` | The craft name of the flight controller that flew the flight, as read on its own connection. A comma, a double quote or a control character in the name is written as a space. A name that starts with `=`, `+`, `-` or `@` gets an apostrophe in front, so a spreadsheet shows it as text and does not run it as a formula. |
| `battery_id` | Always empty for now. The battery pack registry is a separate feature, see [#2903](https://github.com/rotorflight/rotorflight-lua-ethos-suite/issues/2903). |
| `flight_s` | Flight time in whole seconds. A flight held across a link loss counts its whole time. |
| `mah` | Consumed capacity at the end of the flight, whole mAh. |
| `vcel_min`, `vcel_max` | Lowest and highest cell voltage: the pack voltage over the cell count. The cell count is the configured one, or the one the radio reads from the `Cel#` telemetry sensor when the battery is set to auto-detect. Empty when neither is known. |
| `hs1_min` … `hs3_max` | Headspeed band of PID profile 1, 2 and 3, in rpm. Only while the rotor was under power. |
| `curr_min`, `curr_max` | Lowest and highest current, in A. The minimum is taken only under power. |
| `tesc_min`, `tesc_max` | Lowest and highest ESC temperature, in °C. |
| `vbec_min`, `vbec_max` | Lowest and highest BEC voltage. |
| `sags`, `sag_min` | Not recorded yet; always empty. |

A column that the flight did not measure is empty. A flight held across a link loss keeps the
statistics it had before the drop. The statistics are written only when they belong to the
flight. A flight is written with the first five columns only when:

- it never left the ground (armed and disarmed, no throttle or governor flight state);
- another flight controller connected while the flight was held, so the statistics are that controller's;
- a link came back while the flight was held, and the flight closed before that link had read the
  owner's UID again. Until then the link may be another controller, so its samples are not counted
  as the owner's and the line goes without statistics;
- its statistics were lost to a reconnect after the flight had closed.

## Lines that are not written

A flight is not written while *Write a flight log* is off, and an arm shorter than *Minimum flight
length* is not written either: it is a spool-up check rather than a flight. Both are noted in the
debug log as `flight not logged (disabled)` and `(short)`.

A flight with no start time is not written. A flight whose flight controller never confirms its
UID and craft name is not written either: it is dropped when the next connection starts.

An append is refused, and the file is left as it was, when the start time is missing or the file
cannot be opened or measured, and when the end of the file cannot be read: a line added onto a
fragment would be lost with it. Such a refusal is reported in the log.

A file whose header was cut short (the very first write was interrupted inside the header) has no
usable schema for a reader. The new log is first written to `flights.new.csv`, with its header and the
flight. The broken file is then moved aside to `flights.broken.csv` (or `flights.broken-2.csv`, and so
on), and the new file takes the log's name. Nothing is deleted. Whether a move happened is judged by
the files on the card, not by the return value of the rename, because Ethos may report nothing on
success. If the broken file cannot be moved, the append is refused with the reason `header`, the log
is left as it was and `flights.new.csv` is removed. If the new file cannot take the log's name, the
append is refused with the reason `header` as well, and the flight stays in `flights.new.csv` for the
pilot to recover.

An append that was started can fail after the card has taken part or all of the line. A write
that fails, or whose size on the card does not match the bytes written, is reported in the log
and not assumed to have worked. Afterwards the file may hold the complete row (the size check
failed, not the write), or only part of it. A part is a fragment without its line feed; the next
flight is then written on a line of its own, so the fragment stays in the file as a line. The
reader skips a line that does not have five or all of its columns. A part that ends inside the
flight time, or right after it, has five columns and is read as a flight with the time it has; the
line itself cannot show that it was cut.

## On the radio

*System* → *Tools* → *Flight Log* shows the file, with its flights, its models and the two
settings above: see [the page](../pages/tools/flight_log.md).

The page reads the file with `lib/flight_log_reader.lua`, a few lines per wakeup, so no callback
parses it whole. The reader keeps the newest 100 flights for the table and counts every line for
the totals. It skips a line it cannot use and counts it: a line longer than 1024 bytes, a line
without a flight time or with a number of columns that is neither five nor all of them, and a
flight time that is not a whole number of seconds between 0 and 1000000000. A mAh that is not a
finite, non-negative number is left out of the sums and the flight is kept. The header is not
counted. A missing file is an empty log. A file that is there but cannot be opened or read is a
read error, and the lines read before the failure stay counted. While the model is armed the read
stops and keeps what it has read, so the page can say that it is locked and not show a part of the
log as the whole.
