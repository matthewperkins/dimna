# The MultiClamp 700B beside a recording

dimna can read a MultiClamp 700B amplifier while it acquires from a CED 1401
([ced1401.md](ced1401.md)). It shows how the amplifier is set, warns where the config's
scales are not the amplifier's, and writes the amplifier's state into the recording.

dimna only reads the amplifier. It sends nothing that changes a setting: no mode, no
gain, no holding, no compensation, no Auto function, no Zap, nothing of calibration or
firmware. There is no flag or key that makes it do so. The settings are changed at the
amplifier's own software, as before. [What dimna sends](#what-dimna-sends) is the whole
list.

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

Its heading opens it: every setting of the table above, and the meters. There is no
button in it but the heading. With no amplifier the line is "no amplifier"; when the
amplifier stops answering it is "amplifier not answering since 14:16:08", and opened it
shows the settings as they were last read. While the amplifier answers, the first row
of the window names it after the 1401: `MultiClamp 700B ch 1`.

The section gives way first when the window is low: its settings fold by themselves
and its line stays. Opened by its heading it stays open, and in a low window the column
is then longer than the window; fold it again to see the Protocol.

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

That is all dimna does about it. Nothing is rescaled, nothing is refused: the traces,
the measurements and the recording's `signal_per_volt` go on using the config's number.
Correct the config, or the amplifier. The same lines are in the log.

In a window so low that nothing else can give way, the two lines become one: "config,
amplifier scales differ: see log".

### A protocol in mV while the amplifier is in current clamp

With a `steps` protocol chosen, whose levels are in mV, and the amplifier reporting
current clamp or I=0, the Protocol section says so. It is a warning: Run is not held
back.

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

A change of mode is the mode's line and one more with the new state in short. The
settings are read about once a second, so the change itself was up to about two
seconds before its line. `[final]` counts the lines as `multiclamp_events`.

The recording's format is otherwise unchanged (version 1), and `tools/dimna_read.py`
reads it as before.

## From dimna-headless

`dimna-headless --multiclamp`, or a config with the table, prints who the amplifier is
and every setting at the start, logs each change, warns of the same disagreements, and
writes the same table and lines into a recording. At the end it says how long reading
all the settings took.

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

Everything goes through one function that refuses any text not on this list, and a test
holds every set command of the protocol notes against it. Each is a question the
amplifier's own software also asks, or its meter poll.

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

Nothing else, ever. A round is the meters, the mode and the settings, with the meters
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
`absent`, `vanish=3,5` (gone 3 s after it was found, for 5 s).

```
DIMNA_TEST_MULTICLAMP=fake:gain10 dimna-headless --sim ced --config rig.toml --seconds 10
```
