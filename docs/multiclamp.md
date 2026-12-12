# The MultiClamp 700B beside a recording

dimna can read a MultiClamp 700B amplifier while it acquires from a CED 1401
([ced1401.md](ced1401.md)). It shows how the amplifier is set, takes the current
channel's scale and the command's scale from it, refuses a command in mV while the
amplifier is not in voltage clamp, and writes the amplifier's state into the recording.

dimna sets four settings of the amplifier, in voltage clamp only, and only when you press
for it in the window's Amplifier section: the holding, the primary output's gain, the
primary output's filter, and the external command sensitivity. Nothing else: no mode, no
feedback resistor, no whole cell, Rs or Cp compensation, no Auto function, no Zap,
nothing of current clamp, calibration or firmware. Everything else is changed at the
amplifier's own software, as before. [What dimna sets](#what-dimna-sets) and
[What dimna sends](#what-dimna-sends) are the whole lists.

Linux only for now. On Windows and macOS the build has no way to the amplifier, and
dimna says "no amplifier".

## The config

```toml
[multiclamp]
channel = 1            # 1 or 2: the amplifier's channel this rig records
# serial = "00123456"  # only this amplifier (the number on its back, as it reports it)
# primary = "Im1"      # the [[ced1401.channel]] that carries the primary output;
                       # without it, the test pulse's `current` channel
```

The table being there is what makes dimna read the amplifier. Without it nothing is
looked for and the window says "no amplifier". A mistake in the table (a channel that is
not 1 or 2, a key that does not exist) is warned of and the amplifier is not read.
`dimna-headless --multiclamp` reads channel 1 without a table.

Only one program can talk to the amplifier at a time. Commander in a virtual machine
that has been given the amplifier's USB device takes it away from Linux: dimna then
says the amplifier is not answering, and finds it again when it is back.

## What is read

Who the amplifier is (model, serial number, firmware), and for the channel:

| shown as | what it is | from |
|---|---|---|
| mode | VC, IC or I=0 | `<M#C?>` |
| holding | mV in voltage clamp, pA in current clamp | `<I#A?>` with the slot's `<I#AK?>` and `<I#AN?>` |
| Rf | the feedback resistor: 50 MΩ, 500 MΩ, 5 GΩ, 50 GΩ | `<E#S?>` |
| primary | the signal, its gain, and what one volt of it is | `<O#M?>`, `<O#P?>`, `<O#G?>` |
| filter | the primary output's low-pass filter and its kind, AC or DC | `<O#F?>`, `<O#T?>`, `<O#C?>` |
| secondary | gain and low-pass of the secondary output | `<O#I?>`, `<O#B?>` |
| command | what a volt at the external command input is: 20 or 100 mV/V, 400 pA/V or 2 nA/V, or off | `<I#G?>` |
| whole cell | on or off, Cm, Rs (voltage clamp) | `<R#E?>`, `<R#C?>`, `<R#R?>` |
| Rs comp | bandwidth; correction and prediction as codes | `<R#T?>`, `<R#O?>`, `<R#P?>` |
| Cp fast, Cp slow | pF and time constant | `<C#FA?>` with `<C#FAK?>`, `<C#FT?>`, `<C#SA?>`, `<C#ST?>`, `<C#SR?>` |
| leak sub | on or off, and the resistance (voltage clamp) | `<O#X?>`, `<O#L?>` |
| bridge, Cp neut, offset | bridge balance, pipette capacitance neutralization, pipette offset (current clamp) | `<O#X?>`, `<O#L?>`, `<C#FA?>`, `<I#O?>` |
| meters | Vm in mV and Im in pA | `<D>` |

The scope filter and the output zero are read too and are in the recording, not in the
window.

`#` is the amplifier's slot: 1 and 2 are channels 1 and 2 in voltage clamp, 3 and 4 the
same channels in current clamp. I=0 uses the current clamp slot.

Where the scale of a number is not known for sure it is shown as the amplifier's code,
and says so: "code 0". That is so for the Rs correction and prediction, and for the
pipette offset in current clamp. In a recording every setting has its code beside the
words, so nothing depends on dimna's scales being right.

### What cannot be read

For these, no question was ever seen that the amplifier answers, so dimna does not show
them:

- which signal is on the secondary output;
- whether Rs compensation is switched on (its bandwidth, correction and prediction are
  read);
- the seal test, and whether the holding is switched on (a holding that is off reads
  as 0);
- the pipette offset in voltage clamp on its own: it and the holding are one DAC in the
  amplifier, so "holding" there is both together.

## In the window

The patch display has an **Amplifier** section in the column on the right, under the
Cell and above the Protocol. Folded it is one line:

```
▸ Amplifier   VC · 500 MΩ · gain 1 · 10 kHz · hold 0 mV
```

In a narrow column the line goes on under itself, broken only between its parts, so
that `hold -70 mV` is never split.

Its heading opens it: every setting of the table above, and the meters. In voltage
clamp, with the amplifier answering, four of the rows have `-` and `+` buttons: holding,
gain, filter and command (see [What dimna sets](#what-dimna-sets)). With no amplifier
the line is "no amplifier"; when the amplifier stops answering it is "amplifier not
answering since 14:16:08", and opened it shows the settings as they were last read,
without buttons. While the amplifier answers, the first row of the window names it
after the 1401: `MultiClamp 700B ch 1`.

The section gives way first when the window is low: its settings fold by themselves
and its line stays. Opened by its heading it stays open, and is made to fit: in a window
too low for all of it, the rows that cannot be set from here give way and its line says
"the rest folded: no room"; then the long warnings and refusals become one short line
each ("Run refused: see the log"); and at the very last the section folds again, with
the line "no room for its settings in a window this low". The Protocol below it always
stays in the window. A change pending, its Apply, and Run are never under the window's
edge.

A change pending wins the room. While a value is pending or being typed, and once a
value has been stepped, typed or set in the section, until the next Run, a section left
to fold itself is kept as one opened by its heading is, except that what cannot be set
gives way first: the rest of the column (the hints, the Cell's numbers, the protocol's
values, the plot) gives way before the rows that can be set, so the section does not
fold after a set and the pending line stays under its row. Where even that leaves no
room, or the section was folded by its heading, the pending value is said in a line of
its own under the section's heading, with Apply and discard:

```
▸ Amplifier   VC · 500 MΩ · gain 1 · 10 kHz · hold 0 mV
holding: was 0 mV, will be -7 mV      Apply  Enter     discard  Esc
```

That holds for the holding a segments protocol offers at Run too
([ced1401.md](ced1401.md#segments-protocols-potentials-at-the-cell)).

Enter and Apply send only a value whose "was, will be" line the last frame drew inside
the window. Otherwise, as in a window too low even for that line, or with Enter pressed
before the frame that draws it, nothing is sent, the value stays pending, and the
section says "not sent: the change was not on the screen". On the rig, 2026-12-12, before this rule, a typed holding of
-7 mV was pending for 3 s with its line folded away and was sent by a second Enter
unseen.

### The holding, over the panels

Over the panels on the left, on either screen, a band shows the holding current large
and the amplifier's holding potential beside it. It never folds or gives way. The
current is dimna's own measurement, the mean of the current channel while the command
rests ([ced1401.md](ced1401.md#the-patch-display)); the potential is the amplifier's
holding as last read, while it answers in voltage clamp:

```
holding current        holding potential
-52.3 pA               -70 mV  at the amplifier, pipette offset included
```

In voltage clamp the holding and the pipette offset are one DAC in the amplifier, so the
figure has the pipette offset in it. No junction potential is taken off, here or
anywhere in dimna. Without the `[multiclamp]` table, with no amplifier found, or with
it silent, the potential is "not known" and the band says why; the current is shown
all the same. In current clamp the band shows the primary output's mean in its own
units, not as a holding current, and the holding current the amplifier injects; in I=0,
"none in I=0".

**The band against the amplifier's meter.** On the rig (2026-12-12, model cell, gain
1, 2000 pA/V) the band read 2.0 to 3.3 pA more negative than the amplifier's own meter
of the current, at every holding from -55 to +10 mV: an offset that stays, since the
two agree on the slope (520 against 525 MΩ). About 1.8 pA of it is the 1401's: its ADC
reads -0.92 mV with the input driven by nothing, and -0.92 mV at 2000 pA/V is -1.8 pA
(at a gain of 20 it would be a tenth of that). The rest is an offset at or after the
amplifier's output stage: the current at gain 1 and at gains 20 to 50 differs by
2.3 pA, about -1.15 mV at the output. dimna takes nothing off: the band is the mean of
the samples as recorded, so it agrees with the recording to 0.1 pA, and a change of
the holding current is right while its absolute value carries these offsets. There is
no "zero" for it yet.

**Whether the holding is applied.** The amplifier cannot be asked whether its holding
is switched on: Commander's "off" sends 0, and that reads as a holding of 0 mV. As a
backstop, in voltage clamp with nothing playing, the amplifier's meter of the potential
(read about three times a second) is compared with its holding. More than 3 mV and 2 %
apart for three seconds, the band says so in amber, "but its meter reads -0.2 mV: the
holding may not be applied", and the log says it once. On the model cell the meter read
the holding to within 1.5 % at six holdings. With the holding switched off, or with a
pipette offset, the meter has not been seen: this was tried on the imitated amplifier
only (`fake:hold=-70:holddead`).

**A family's levels.** On the sweeps' screen the levels are the potential at the cell,
command and holding together, when the amplifier answered in voltage clamp with its
holding read as the run began and the holding did not change in it; otherwise the
command from the holding, and the command's panel says why
([ced1401.md](ced1401.md#the-levels-at-the-cell-or-from-the-holding)). The protocol
file, the values edited, and what is played and recorded stay the command from the
holding.

### Where the config and the amplifier disagree

The config says what a volt of each channel is (`per_volt`), and what a volt at the DAC
is at the cell (`command_mv_per_v`). The amplifier knows what they really are: the
primary output's scale follows from its signal, feedback resistor and gain, and the
command's from its external command sensitivity. Where the two differ, the section has
a line, open or folded:

```
config says 2000 pA/V for Im1; the amplifier is set to 200 pA/V (500 MΩ, gain 10)
config says 20 mV/V of command; the amplifier is set to 100 mV/V
```

For the current channel's pA per volt and for the command's mV per volt, dimna then
uses the amplifier's number, not the config's (see
[Scales that follow the amplifier](#scales-that-follow-the-amplifier)), and these lines
are no longer shown. A difference that dimna cannot follow (a primary output that is not
membrane current, a command in pA/V in current clamp) stays a warning: correct the
config, or the amplifier. The same lines are in the log.

In a window so low that nothing else can give way, the two lines become one: "config,
amplifier scales differ: see log".

### A command in mV is for voltage clamp only

With a `[multiclamp]` table in the config, the test pulse is not switched on, and a
protocol is not run, unless the amplifier says it is in voltage clamp. dimna asks it
afresh (`<McC?>`) at the press of the test pulse's switch and of Run, in the window,
and at the start of `dimna-headless --test-pulse` and `--protocol`; the last reading is
not trusted. The answers:

- voltage clamp: it goes ahead;
- current clamp or I=0: refused, "the amplifier is in current clamp (IC), not voltage
  clamp". Switch it to voltage clamp at the amplifier's own software, and press again;
- no answer: refused, "the amplifier is not answering, so its mode is not known: fix its
  connection, or take the [multiclamp] table out of the config". There is no flag to go
  ahead regardless. Without the table dimna does not ask, and the config alone decides,
  as before.

The external command sensitivity set to off is refused as well: nothing from the DAC
would reach the cell. Nothing is sent to the 1401 for a refused press. With a `steps`
protocol chosen and the amplifier reporting current clamp, the Protocol section says so
before Run is pressed.

## What dimna sets

Four settings of the channel, in voltage clamp only:

| setting | values | what is sent |
|---|---|---|
| holding | -200 to +200 mV, steps of 5 mV (1 mV with Shift), or typed | `<IsAn>` |
| primary gain | 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000 | `<OsPp>` and `<OsGn>` |
| primary filter | Commander's Bessel corners: 10 kHz is `<OsF47>`, 2 kHz `<OsF38>` (Shift: five at a time) | `<OsFn>` |
| command | 20 mV/V, 100 mV/V, off | `<IsG1>`, `<IsG2>`, `<IsG0>` |

`s` is the slot, 1 or 2 (channel 1 or 2 in voltage clamp). Each command is one that the
amplifier's own software, Commander, sends for that setting, with a value Commander
can send:

- The holding is sent as the amplifier's code, `n = round(N + K × mV)`, with the slot's
  constants read from it (`<IsAK?>`, `<IsAN?>`; about 30.11 codes a mV and 15 at 0 mV
  on the amplifier these were captured from). `<I1A-286>` is -10 mV. dimna sets the
  value only: the amplifier has no command to read or set whether the holding is
  switched on (Commander's "off" sends the value 0). In voltage clamp the holding and
  the pipette offset are one DAC in the amplifier, so the value set is the two
  together, as Commander shows it.
- The gain is two stages, x1 or x10 (`<OsP0>`, `<OsP1>`) and 1, 2, 5, 10, 20, 50, 100 or
  200 (`<OsG0>` to `<OsG7>`). A change within a stage is one command. Across stages it
  is two, in Commander's order, the one that lowers the gain first, so the gain never
  passes through a higher one: 5 to 10 is `<O1G0><O1P1>`, 10 to 5 is `<O1P0><O1G2>`.
- The filter is the index of the corner in Commander's list of 58 Bessel corners
  (`<OsF0>` to `<OsF57>`). A filter of another kind (Butterworth) is not set from here.
- The command sensitivity: `<IsG0>` off, `<IsG1>` 20 mV/V, `<IsG2>` 100 mV/V.

Before each set dimna asks the mode again and reads what is there now; after it, it
reads the setting back. Where the amplifier reads back something else, the section and
the log say so, and nothing more is sent: no retry.

### How a set is made

A press of `-` or `+` sends nothing. It makes the value pending, shown in its row and on
a line under it:

```
was 10 kHz, will be 6 kHz      Apply  Enter     discard  Esc
```

Apply, or Enter, sends it; discard, or Esc, lets it go. A click on the holding's value
lets you type one, in mV; Enter makes it pending, and Enter again sends it. One setting
is pending at a time. Nothing is sent whose line was not on the screen (see above). Each set is a line of the log and of `events.tsv`:

```
multiclamp ch1 set holding 0 mV -> -60 mV (by dimna; sent <I1A-1792>)
123456	multiclamp	ch1 set holding 0 mV -> -60 mV (by dimna)
```

A press is refused, and the section says why, when:

- the amplifier is not answering, or is in current clamp or I=0;
- a protocol runs (holding and gain);
- the DAC plays, the test pulse or a protocol (command sensitivity: a step playing
  would be another size at the cell at once).

The holding can be changed with the test pulse on, as at the rig.

There is one function that sends a set, and one place that calls it: Apply (or Enter)
in the Amplifier section, once its line was drawn. Nothing is set when the config is read, when dimna starts,
when the amplifier is found again, when a protocol starts, or from `dimna-headless`. A
second list of allowed commands holds exactly the set commands above, with their
ranges, and a test holds every other set command of the protocol notes against it.

A scripted run of the window (`DIMNA_SCRIPT`, `amp=holding:-10`, `amp=gain:5`,
`amp=filter:2000`, `amp=command:100`) presses the same buttons, but only with the
imitated amplifier. `DIMNA_RIG_CHECK_MULTICLAMP_SET=1` lets a script press them with a
real amplifier: it is for checking dimna at the rig, not for experiments.

### Checked at the rig

On 2026-12-11, on a model cell (about 513 MΩ, 10 MΩ access, 33 pF) on channel 1 in
voltage clamp, Rf 500 MΩ, a scripted run of the window with
`DIMNA_RIG_CHECK_MULTICLAMP_SET=1` and the test pulse at 5 mV sent, in order:
`<I1A-286>`, `<I1A316>`, `<I1A15>` (holding -10, +10, 0 mV), `<O1G2>`, `<O1G0>`
(gain 5, 1), `<O1F38>`, `<O1F47>` (2 kHz, 10 kHz), `<I1G2>`, `<I1G1>` (100, 20 mV/V).
Every read-back matched. From the recording: the holding current moved by -19.2 and
+19.2 pA for -10 and +10 mV; the resistance read 513 to 516 MΩ throughout; at gain 5
the volts at the 1401 were 5.02 times those at gain 1; the noise fell from 4.6 to 2.6 pA
at 2 kHz and came back; at 100 mV/V the pulse of 5 mV was 50 mV at the DAC instead of
250. The amplifier's settings afterwards were as before the run.

## Scales that follow the amplifier

With a `[multiclamp]` table and the amplifier answering, dimna takes two scales from
the amplifier instead of the config:

- the current channel's pA per volt (from the primary output's signal, feedback
  resistor and gain), when the primary output is membrane current;
- the command's mV per volt (the external command sensitivity).

They are used for the current trace, the test pulse's and a protocol's measurements,
the DAC limit's figures at the cell, and the recording. The config's `per_volt` and
`command_mv_per_v` are what is used until the amplifier is first read, and without the
table. `dac_limit_mv` does not move: at 100 mV/V the same DAC limit is five times as
many mV at the cell, and the figures say so.

At a change of gain the measurement being made is let go (the average of the pulses so
far and the point of the resistance strip it was building), so no measurement mixes two
scales. At a change of the command sensitivity while the DAC plays, the output is
stopped; with the command off, the test pulse and Run are refused.

If the amplifier stops answering, dimna keeps the scales it said last, and the section
says so: "scales kept as it last said: 400 pA/V, 20 mV/V".

In the recording the samples are as they always were: volts at the 1401. Each change of
a scale is a `scale` line of `events.tsv` at the sample from which it holds:

```
60010	scale	channel=Im1 per_volt=400 was=2000 units=pA from=amplifier
70000	scale	command_mv_per_v=100 was=20 from=amplifier
```

The line is written when dimna has taken the new scale, which is after the change at
the amplifier: up to about two seconds after a change made at the amplifier's own
software (it is read about once a second), and up to about half a second after one made
from dimna's window (the set is asked, sent and read back before the scale is taken).
At the rig, on a model cell, the amplifier held its primary output still for about 0.2 s
while its gain changed, and the line came about 0.13 s after the output at the new gain
began. Treat the half second before a current channel's `scale` line as not to be
measured. Where the test pulse's command channel is in mV at the cell, at the config's
`command_mv_per_v`, its scale follows the command sensitivity too, with a line of its
own: `channel=Vcmd1 per_volt=100 was=20 units=mV from=amplifier`.

`meta.toml`'s `signal_per_volt` and `command_mv_per_v` are the scales as the recording
began, and its `[multiclamp]` table says `follows_primary = true` and `follows_command
= true`. `[final]` counts the lines as `scale_events`. `tools/dimna_read.py`'s
`signal(channel)` applies each scale from its sample on, and the reader lists the
changes.

## In the recording

`meta.toml` gets a `[multiclamp]` table: who the amplifier is and every setting as it
was last read when the recording began, each as it is shown and as the amplifier's
code:

```toml
[multiclamp]
answering = true
model = "MultiClamp 700B"
serial = "00123456"
firmware = "2.0.00.25"
channel = 1
mode = "VC"
feedback_resistor_ohm = 500000000
primary_units = "pA"
primary_per_volt = 2000
command_units = "mV"
command_per_volt = 20
holding = "0 mV"
holding_code = 15
primary_gain = "1"
primary_gain_code = 0
...
```

If the amplifier was not answering then, `answering = false`, with the time it stopped
and the settings as last read; if it was never found, `answering = false` and the
channel.

Every setting seen to change during the recording is a line of `events.tsv`, stamped
with the sample dimna had reached when it noticed:

```
123456	multiclamp	ch1 primary_gain 1 -> 5
150000	multiclamp	ch1 not answering (NoDevice)
212345	multiclamp	ch1 answering again
```

A setting dimna set itself has its own line, "ch1 set primary_gain 1 -> 5 (by dimna)",
and the scale it changed a `scale` line (see above).

A change of mode is the mode's line and one more with the new state in short. The
settings are read about once a second, so the change itself was up to about two
seconds before its line. `[final]` counts the lines as `multiclamp_events`.

**The holding in a recording.** meta.toml's `holding` (with `mode`) is the holding as
the recording began; each change after is a line, whether made at the amplifier's own
software or from dimna's window:

```
6053	multiclamp	ch1 set holding -70 mV -> -60 mV (by dimna)
26660	multiclamp	ch1 holding -60 mV -> -80 mV
```

A change in the middle of a family is a line between the protocol's `start` and its
end. The samples and the command channel are as they were: volts at the 1401, the
command from the holding. `tools/dimna_read.py`'s `holding_changes()` lists the holding
from sample to sample (None where it is not known: no table, not answering, not in
voltage clamp), and `command_potential()` adds it to the command channel, the potential
at the cell for every sample, NaN where the holding is not known. Nothing is taken off
for a junction potential.

One case has no line: a recording begun in the second or so after dimna starts, before
the amplifier was first read, has `answering = false` in meta.toml, and the first read
then is not written to events.tsv. The reader gives "not known" for that recording's
holding until its first change.

The recording's format is otherwise unchanged (version 1). `tools/dimna_read.py` reads
it as before, and `signal()` gives the channels in their units, scale changes and all.

## From dimna-headless

`dimna-headless --multiclamp`, or a config with the table, prints who the amplifier is
and every setting at the start, logs each change, follows the same scales, and writes
the same table and lines into a recording. With `--test-pulse` or `--protocol` it asks
the mode first and refuses as the window does, with exit code 2. It never sets
anything. At the end it says how long reading all the settings took.

## The amplifier going away

Reading the amplifier is on a thread of its own. The acquisition thread never waits for
it: it only takes the lines for `events.tsv` between two blocks. An amplifier that is
switched off, unplugged, given to a virtual machine, or silent does not stop or delay
sampling or the recording. dimna says since when it does not answer, looks for it every
two seconds, and says when it is back, with what changed meanwhile.

One reply that does not come is asked for again. Two in a row, or a reply that is not
what the question calls for, and dimna closes the device and starts again from the
top: it sends nothing to "recover" the amplifier.

## What dimna sends

Every question goes through one function that refuses any text not on this list. Each
is a question the amplifier's own software also asks, or its meter poll. The set
commands are on a list of their own, in [What dimna sets](#what-dimna-sets), and go
through another function that refuses any other.

Who it is, once when it is found:

```
<S>  <SN>  <SR1>  <SD?>
```

The meters, about three times a second:

```
<D>
```

The mode, once a round (`c` is the channel, 1 or 2):

```
<McC?>
```

The slot's constants, once for each slot when it is first read (`s` is the slot, 1 to 4):

```
<IsAK?>  <IsAN?>  <CsFAK?>
```

The settings, once a round. In voltage clamp (slot 1 or 2):

```
<EsS?>  <IsA?>  <IsG?>
<OsM?>  <OsP?>  <OsG?>  <OsF?>  <OsT?>  <OsC?>  <OsS?>  <OsA?>  <OsI?>  <OsB?>  <OsX?>  <OsL?>
<RsE?>  <RsC?>  <RsR?>  <RsO?>  <RsP?>  <RsT?>
<CsFA?>  <CsFT?>  <CsSA?>  <CsST?>  <CsSR?>
```

In current clamp and I=0 (slot 3 or 4):

```
<EsS?>  <IsA?>  <IsG?>
<OsM?>  <OsP?>  <OsG?>  <OsF?>  <OsT?>  <OsC?>  <OsS?>  <OsA?>  <OsI?>  <OsB?>  <OsX?>  <OsL?>
<CsFA?>  <IsO?>
```

Nothing else is asked. A round is the meters, the mode and the settings, with the meters
again after every eighth question: 31 questions in voltage clamp, one every 30 ms as the
amplifier's own software paces them, so a round takes about a second. Before the first
question after the device is opened, dimna reads away any replies another program left.

## Access on Linux

The amplifier is the USB HID device `09c0:0136`. A udev rule gives the logged-in user
access to its node, `packaging/70-multiclamp.rules`:

```
sudo install -m 0644 packaging/70-multiclamp.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger --attr-match=idVendor=09c0
```

Without it the window says "no amplifier: its USB node cannot be opened".

## Trying it with no amplifier

`DIMNA_TEST_MULTICLAMP=fake` makes dimna and dimna-headless read an imitated amplifier
that answers as the real one did when its replies were captured. After `fake`, colon by
colon: `gain10` (primary gain 10), `cmd100` (command 100 mV/V), `ic` (current clamp),
`absent`, `vanish=3,5` (gone 3 s after it was found, for 5 s), `gain5at=3` (its gain
turned from 1 to 5 three seconds after it was found, as if at Commander). The imitated
amplifier takes the four set commands too, and answers them as the real one did.

```
DIMNA_TEST_MULTICLAMP=fake:gain10 dimna-headless --sim ced --config rig.toml --seconds 10
```
