# The Master-8 beside a recording

dimna can read an A.M.P.I. Master-8 pulse generator (the -cp model, with its serial port)
while it acquires. It shows each channel's mode and times, says which of them are wired
to what, writes the box's state into the recording when it begins, and writes a line in
events.tsv for each change.

dimna changes one setting of one channel at a time, and only when you press for it in
the window's Master-8 section: a channel's mode (OFF, TRIG or TRAIN only), its duration,
delay or interval, or the pulses of its train. Nothing else: no FREE-RUN, DC or GATE, no
links, no paradigm switched, cleared or copied, nothing that clears or turns off every
channel, no manual trigger. [What dimna sends](#what-dimna-sends) is the whole list.

## The config

```toml
[master8]
port = "/dev/master8"            # its serial port: /dev/ttyUSB0, a udev link, or COM3
# baud = 19200                   # or 9600: as set on the box (press ALL twice)
# What is wired to the box, in words of your own, for the window and the recording:
ext1 = "1401 digital output 0"   # what drives EXT 1 (it triggers channel 1)
# ext2 = ""                      # EXT 2 (channel 2)
out1 = "ADC 2"                   # where channel 1's output goes
# out2 ... out8
```

The table being there is what makes dimna look for the box. Without it nothing is
opened and nothing is sent to any serial port. A mistake in the table (no port, a baud
rate that is not 19200 or 9600, a key that is not one of these) is said in the window's
config warning and in the log, and the box is not read: dimna runs as with none.

The wiring keys are words only: dimna does not check them against the cables. They are
what the folded section shows, what meta.toml keeps, and what says which channels a
running protocol may be using ([Not while a protocol uses it](#not-while-a-protocol-uses-it)).

## What is read, and when

The box answers a read-back (`H A E`) with the whole paradigm as text: each channel's
mode, duration, delay, interval and M (pulses of a train), and the links between
channels. dimna reads it:

- when it finds the box (at start, and each time it is found again),
- at "read again" in the window,
- around each change made from the window: the channel and the links just before, the
  channel just after (`H c E`, `H X E`).

Nothing else, and nothing on a timer. The box does not frame its replies and has no
way to say "busy": a read-back that arrives while someone is typing at the front panel
mixes with their keys. Between reads dimna only looks at the port's node, every two
seconds, without sending anything. So a change made at the box's own keys is not seen
until the next read: press "read again" after one.

A value the box reads as not set (`FFFF. FF`) is "unset". FREE-RUN and DC are shown
as the box has them; GATE's code in the box's replies has not been seen, so a channel
in GATE may read as something else (the library's notes).

## In the window

The section is under the Amplifier in the patch display's column, with a 1401 and a
test pulse ([ced1401.md](ced1401.md)). Folded, one line: each wired channel in short,
as `1 TRIG 1 ms to ADC 2 · 7 not wired`, or with no wiring in the config every channel
that is not OFF. Open:

- a row for each channel that is not OFF or is wired: its number, its mode and times in
  words (`TRAIN 400 of 8 ms every 50 ms`), and the wiring (`from 1401 digital output 0
  (EXT 1), to ADC 2`);
- the channels that are OFF and not wired, as numbers on one row;
- the links (`links 5 -> 6`), and "read again".

The section folds and opens by itself as the column has room, as the Amplifier's does.
With no box, one line says why: its port is not there, cannot be opened (the udev
rule), is held by another program, or the box does not answer (switched off, another
baud rate). When the box stops answering, the section says since when, and shows the
channels as last read, dim.

## What dimna sets

A channel's number opens its settings under its row: its mode, as OFF, TRIG and TRAIN
buttons, and its duration, delay, interval and pulses, each with `-` and `+` (1, 2, 5,
10 ... from 50 µs to 100 s; pulses 1 to 50 000), or typed after a click on the value
(`2.5ms`, `500us`, `1.5s`; a number alone is ms). A press sends nothing. It makes one
change pending, on a line right under the section's heading, whether the section is
open or folded:

    ch1 duration: was 1 ms, will be 2 ms      [Apply  Enter]  [discard  Esc]

Apply (or Enter) sends it; discard (or Esc) lets it go. One change is pending at a
time: another press replaces it. A change to what the channel already has is none.

### How a set is made

1. **Seen.** Apply sends only the change whose line was drawn whole inside the window
   in the frame before. In a window too small for it (the column too narrow, the line
   below the bottom edge), Apply refuses and says so; nothing is sent.
2. **Checked in the window.** The value is one the box holds exactly (four figures,
   within its range), and the change keeps within the manual's rules for the channel
   (Table 1 of the manual: a train's interval longer than its duration plus 59 µs, and
   the others the library knows). One that would make the box show `Err` is refused
   with the manual's words, and nothing is pending.
3. **Checked again before it is sent**, on the poller's thread: the channel is read
   (`H c E`). If it is no longer what the window showed (changed at the front panel
   meanwhile), nothing is sent and the window says so. The links are read (`H X E`) and
   the manual's rules checked against what the box has now.
4. **Sent once**: the keys of that one change (below), 2 ms apart.
5. **Read back** (`H c E`). The window says `set: ch1 duration 1 ms -> 2 ms`, or what
   the box has instead: `ch1 set duration 1 ms -> 2 ms asked (by dimna; sent D12E3E),
   and the box reads back 1 ms. Nothing more is sent`. A set is never retried.

Every set that was sent, matched or not, is a `master8` line of events.tsv and a line
of the log. A change refused before sending is said in the window and the log only.

There is one function that sends a set, and one place that calls it: Apply (or Enter)
in the section. Nothing is set when the config is read, when dimna starts, when the box
is found again, when a protocol starts or stops, or from `dimna-headless`.

A scripted run of the window (`--script`: `m8=1:duration:2ms`, `m8=1:mode:trig`,
`m8=apply`, `m8=read`) presses the same buttons, but Apply only with the fake box
([Trying it with no box](#trying-it-with-no-box)). `DIMNA_RIG_CHECK_MASTER8_SET=1` lets
a script press Apply with the real box: it is for checking dimna at the rig, not for
experiments. After a scripted set that does not go as asked, the script's later sets
are not sent.

### Not while a protocol uses it

While a protocol runs (or a family plays), a channel that may be part of it cannot be
changed: its buttons are flat, and a change already pending is refused at Apply. That is
a channel that is wired (`outN`, or `ext1`/`ext2` for channels 1 and 2), or linked by the
box's own links to one that is, through any number of links. With a config that says
nothing of the wiring, every channel. Stop the protocol first.

### Checked at the rig

On 2026-12-12, a Master-8-cp at 19200 baud, channel 1 in TRIG and triggered at EXT 1 by
the 1401's digital output 0, its output to the 1401's ADC input 2. Read on connecting,
dimna's eight channels and its link (`5 -> 6`) were what the master8 library's own
`m8ctl dump` read. A scripted run of the window with `DIMNA_RIG_CHECK_MASTER8_SET=1`
sent `H 1 E`, `H X E`, `D 1 2 E 3 E`, `H 1 E` (channel 1's duration 1 ms to 2 ms), and
in a second run `D 1 1 E 3 E` (back to 1 ms), then `G 7 E` and `O 7 E` (channel 7, not
wired, TRIG and back to OFF), each between the same reads. Every read-back matched, and
each set is a `master8` line of its recording's events.tsv. Triggered 20 times from the
1401 and sampled at 100 kHz, channel 1's pulse was 1999.8 µs wide (sd 0.12) at 2 ms and
1000.1 µs (sd 0.01) at 1 ms, beginning 109 µs after the trigger's edge (sd 1.5 to 2).
Afterwards `m8ctl dump` read the box exactly as before the run.

## In the recording

meta.toml has the box as last read before the recording began, the config's port and
wiring with it:

```toml
[master8]
answering = true
port = "/dev/master8"
baud = 19200
ext1 = "1401 digital output 0"
out1 = "ADC 2"
read_at = "14:02:11"            # the wall clock of the read
paradigm = 1
links = ["5 -> 6"]              # source -> target; "(inactive)" after one the box ignores

[master8.ch1]
mode = "TRIG"
duration_s = 0.001              # as the box holds it, exact
duration = "1 ms"
interval_s = 0.020
interval = "20 ms"
pulses = 1000
unset = ["delay"]               # read from the box as not set
```

and a `[master8.chN]` table for each of the eight channels. With the box not answering,
`answering = false` and `not_answering_since`, and the channels as last read, if it was
ever read. Without a `[master8]` table there is no `[master8]` in meta.toml.

events.tsv has a `master8` line for each change, stamped with the sample at which dimna
had it (after the read-back):

    91084   master8   ch1 set duration 2 ms -> 1 ms (by dimna)
    ...     master8   ch1 set duration 1 ms -> 2 ms asked, reads back 1 ms (by dimna)
    ...     master8   ch3 mode TRIG -> OFF          (seen at a read: changed at the box)
    ...     master8   now paradigm 2: 1 TRIG 1 ms · 4,5,6,7,8 off ...
    ...     master8   not answering (NoDevice)
    ...     master8   answering again

`[final]` counts them: `master8_events`. When the box fired is not in meta.toml or
events.tsv: wire its outputs to the 1401's inputs (`outN`), and the samples say it.

## From dimna-headless

`dimna-headless` does not read the box: its `[master8]` table is accepted and nothing is
done with it.

## The box going away

Unplugged (its port's node gone), switched off, or not answering a read: the section and
the log say "not answering", a `master8` line goes into events.tsv, acquisition goes on,
and dimna looks again every two seconds (every ten after a read got no reply, so as not
to send into a box that is off). Found again, it is read whole; what changed meanwhile
is said, channel by channel.

## What dimna sends

Read-backs, on the list of allowed reads: `H A E` (everything), `H 1 E` to `H 8 E` (one
channel), `H X E` (the links).

Sets, on the list of allowed sets, each a change of one channel `c` (1 to 8):

| keys | what |
| --- | --- |
| `O c E` | OFF |
| `G c E` | TRIG |
| `N c E` | TRAIN |
| `D c m E x E` | duration |
| `L c m E x E` | delay |
| `I c m E x E` | interval |
| `M c n E 0 E` (`E 1 E` above 9999) | pulses of a train |

with `m` up to four figures and `x` 0, 3 or 6 (s, ms, µs), written as the library writes
the value. A set is refused before a byte is sent unless it is exactly the library's
own writing of a value within the manual's ranges. Never sent: `A` (all channels), a
paradigm key, FREE-RUN, DC, GATE, a link, a trigger, `B` (echo), `Y`, or any other key.

The keys and the replies are the library's: master8 (`vendor/master8`, a copy of
<https://github.com/matthewperkins/master8> at the commit its README names, MIT, its
licence shipped with dimna's). Its HANDOFF.md is what dimna follows: read-backs only
on connecting; a change only at a deliberate press, read back after.

## Access on Linux

The box's USB serial bridge (a PL-2303) is `/dev/ttyUSB0` or the like. A user needs
read and write access to it: master8's udev rule gives it and a stable name,
`/dev/master8`. Without access the window says so ("its port cannot be opened").
Windows builds, with `port = "COM3"`, but has not been tried with the box.

## Trying it with no box

`DIMNA_TEST_MASTER8=fake` makes dimna read a fake box instead of the port: the
library's simulator, loaded with a read-back captured from a real box, with channel 1
in TRIG for 1 ms. `fake:absent` has no box, `fake:silent` a box that never answers,
`fake:refuse` one that reads back the old value after a set, `fake:vanish=S` one that
goes away after S seconds. A `[master8]` table is still needed; its port is never
opened.

```sh
DIMNA_TEST_MASTER8=fake dimna --sim ced --script "4:m8=1:duration:2ms;5:m8=apply"
```

## Not yet: a protocol that triggers the box

A protocol cannot yet trigger the box from the 1401. What it would take:

- **The keys of a protocol file**: a trigger at a time in each sweep (`[trigger] at_ms =
  20, output = 0`), for steps and segments protocols alike, shown in the Protocol
  section and in the sweep's preview, and written with the run in meta.toml.
- **The 1401's output.** dimna's list of allowed 1401 commands refuses, on purpose, any
  `DIGTIM` slice that moves digital output 0 or 1 (bits 8 and 9, masks 1 and 2): on the
  rig output 0 triggers the box. A trigger would add exactly those slices, and only when
  the config names the box's EXT input as driven by that output and a protocol asks.
  `DIGTIM` already starts `MEMDAC` and `ADCMEM` together (ced1401.md); a slice raising
  output 0 at the sweep's trigger time, and lowering it 100 µs later, would put the edge
  on the same clock as the samples. A trigger test of 2026-12-11 measured channel 1's
  pulse beginning 109 µs after the edge (sd 1.5 µs).
- **Every sweep, not once**: the waveform is played over and over from 1401 memory, and
  the table of slices would have to repeat with it, sweep by sweep, without drifting.
  `DIGTIM`'s repeat count and its clock against `MEMDAC`'s have to be tried on the 1401
  before anything is written: nothing in dimna's notes says yet how they keep in step.
- **What is recorded**: a `trigger` line of events.tsv for each edge (its sample is
  known exactly: it is where the table put it), and the box's output on an ADC input
  for when it fired.
- **Refusals**: no trigger while the channel on that EXT input is not in TRIG or TRAIN
  as read, or while the box is not answering; Stop and F12 stop `DIGTIM` with the rest.
