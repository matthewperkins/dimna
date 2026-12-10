# The neural display

[Back to the README](../README.md)

    dimna --sim 32,16                             # simulated signals in a window
    dimna --16ch A1 --adc                         # the board (config file decides the rest)

The traces are drawn on the GPU (Vulkan on Windows and Linux, Metal on macOS) from a ring
of sample history that only new samples are written to. The display reads the acquisition
ring with a lossy reader, so it can never hold acquisition back, and nothing on this page
touches what is recorded.

Contents: [config](#config) · [the splash](#the-splash) · [keys and mouse](#keys-and-mouse) ·
[display filter](#display-filter) · [rows](#rows-filtered-as-they-are-or-hidden) ·
[CAR](#common-average-reference-car) · [sweep mode and long time bases](#sweep-mode-and-long-time-bases) ·
[triggered sweeps](#triggered-sweeps) · [slope trigger](#slope-trigger-spikes) ·
[TTL](#ttl-lanes-and-tint) · [review](#scroll-back-review) · [notes](#notes) ·
[off scale](#off-scale) · [colour scheme](#colour-scheme-from-a-picture) ·
[language](#language) · [text and fonts](#text-and-fonts) · [probes](#what-is-plugged-in-probe)

## Config

`~/.config/dimna/config.toml` (Windows: `%APPDATA%\dimna\config.toml`); command-line
options win. dimna writes one on its first start with every setting commented out and
explained, so this is only the shape of it:

```toml
monitor = "DP-2"      # fullscreen on this monitor (--monitor x lists the names)
tearing = true        # show each frame at once (latency.md)
font = "sans-serif"   # optional: a font family's name
font_px = 14          # optional: text size in pixels (6 to 64), for all three windows;
                      #   display_font_px, control_font_px and tiles_font_px set one
                      #   window's. With none: 14 everywhere; on macOS 20, 24 and 14
scheme_image = "~/Pictures/lab.jpg"   # optional: colours taken from this picture (below)
language = "en"       # optional: the language of the texts (below)

[[panel]]
name = "Port B"
source = "B1"                 # a headstage, "electrodes", "aux", "adc" or "ttl"
rect = [0.0, 0.0, 0.5, 0.75]  # x, y, width, height as fractions of the display
span_s = 2.0                  # optional: the time base
scale = 400                   # optional: µV per row (V per row for aux and adc)
spacing = 1                   # optional: rows this many times further apart (1 to 16)
mode = "scroll"               # optional: "scroll" (default), "sweep" or "triggered"
band = [300, 6000]            # optional: show band-passed (Hz; 0 leaves a side out)

[[panel]]
source = "A1"
rect = [0.5, 0.0, 0.5, 0.75]

[[panel]]
source = "adc"                # needs --adc
rect = [0.0, 0.75, 1.0, 0.25]
```

Without `[[panel]]` tables there is one panel per headstage, side by side. **With no
headstage connected dimna starts all the same** and shows what the board has without
one: its eight analogue inputs (acquired then whatever the config says) over its TTL
lines, for checking triggers and a stimulator with no animal attached. A config's own
`adc` and `ttl` panels are kept where they are; if it has none for the TTL lines, one is
added where its headstages' panels would be, when that room is clear. There are no spike
tiles and no sound meanwhile. After plugging a headstage in, "Look for headstages" in
the control window's Board section restarts acquisition, looking at the ports again, and
brings it in; so does starting dimna again. A panel
whose headstage is not connected in this run, or whose `aux` or `adc` is not acquired, is
left out and the others stay where they were put; a notice over the display and the log
say which. With all of them left out, there is one panel per headstage. A table dimna
cannot use as it is does not stop it either: a key that does not fit what is connected in
this run (a `trigger_channel`, or a row in `hide`, `raw_rows`, `car_ref` or
`car_subtract`, beyond the rows the headstage has: panels left over from another setup),
or a mistake (a source that is no such name, a rect outside the display). Then none of
the config's panels are shown: dimna starts with its default layout, one panel per
headstage, and says which table and why in a warning on the terminal (and in the log)
and in a notice over the display for the first seconds.

**Mistakes in the config.** None of them stops dimna, and none is passed over in
silence. Each is a warning on the terminal (and in the log) that begins with the file
and the line, and names the table, the key and the value as it is written; the first is
also shown over the display for 20 seconds, with how many more there are. For a name
that is not one of a known set (a key of a table, a table, a source, a mode) the warning
gives the nearest one, and all of them when they are few:

    config.toml: line 7: [[panel]] table 1 has no key 'scael' (it is given 400) (did you mean 'scale'?)
    The line is ignored: that setting is NOT in force

The suggestion is words only: a misspelt key is never read as the key it resembles.
What dimna does about each kind:

- a key that there is no such thing as, or a value of the wrong kind (`scale = "400"`),
  outside the tables or in `[[panel]]`, `[ttl]`, `[notes]`: that line is ignored;
- a number out of its range in `[[panel]]` (`span_s = 300`): the nearest that is in
  range is used, and the warning says so;
- a table that there is no such thing as (`[[panels]]`): everything in it is ignored;
- a `[[panel]]` that cannot be made (a `source` or `mode` that is no such name, a `rect`
  outside the display): none of the config's panels are shown, as above;
- a mistake in `[board]` or `[[probe]]`: that table is not used at all (not the part of
  it before the mistake), and the board runs with dimna's defaults;
- a line that cannot be read at all (a text or a list or a table's name that is not
  closed, a text without its quotes, a `[table]` that is there twice, a key set twice
  in one table): the warning says what is wrong with the line and shows it, and **the
  whole file is not used**: dimna starts with its defaults, as if there were no config.
  What the rest of the file means cannot be known when one line of it cannot be read.

Each panel is
titled with what it shows (`A1`; `A` when the port has one headstage; `all`, `AUX`, `ADC`,
`TTL`; not the config's `name`), its time base and its scale per row, and its rows are
numbered as on the headstage. The bottom right corner shows the latency and frame rate of
the last second, and in amber how many blocks the display skipped, if any.

## The splash

When it starts, dimna shows its icon, its version and one line from the tales of Kalila and
Dimna, the book it is named after: twenty of them, in this program's own words and not a
translation's, the next at each start. Where it appears depends on how dimna was started:

| started | the splash |
|---|---|
| on Windows | a small window of its own, at once and above every other window |
| as the Mac app | the same, as a panel |
| from a terminal (Linux, macOS) | in that terminal, above the log: the icon in characters, tinted with its colours where the terminal has them (`NO_COLOR` for none) |
| on Linux with no terminal | over the display, once it is there |

It goes 7 seconds after it came, and not before the display has drawn (so it covers the
wait for the board); a click sends it away sooner, as does a key where it is over the
display. `--no-splash`, or `splash = false` in the config, for none; a run with `--seconds`
or a script has none.

## Keys and mouse

**`?` shows every key and mouse action** of the display and the tile window, over the
display; `dimna --help` prints the display's. They act on the panel under the pointer,
marked by a bar along its top. The ones that need a word:

| | |
|---|---|
| wheel | the panel's scale (µV per row) |
| Ctrl+wheel | the scale of the row under the pointer alone; its label then shows it in amber. The plain wheel keeps such a row's ratio. Not saved |
| Shift+wheel | rows further apart or closer together, about the row under the pointer, without making the traces larger. Rows then run below the panel's edge: drag with the middle button, or Shift and the left button, to scroll them; a bar down the right edge shows which part is in sight. Saved with the view (`spacing`) |
| Alt+wheel, pinch, `[` `]` | the time base, up to 30 s |
| `r` | scale, row scales and spacing back to the config's |
| `~` | hides the ADC panels and shows them again; panels that border a hidden one along a whole edge grow over it. Not saved |
| Ctrl+Q, Esc | quit (plain `q` does not; while recording it asks first, see [control.md](control.md)) |

Keys go by what they are labelled in your keyboard layout, and reach dimna while its
window has the keyboard focus. `DIMNA_KEY_DEBUG=1` logs focus changes and every key.

## Display filter

Each electrode panel can show its channels band-passed: a 4th-order
Butterworth high-pass and low-pass with the panel's own corners (`band = [low, high]`; a 0
leaves that side out, so `[10, 0]` is a 10 Hz high-pass). `f` switches the panel under the
pointer between raw and filtered, `,` `.` step the low corner and `;` `'` the high corner;
the title shows the band. Two panels on the same headstage can have different bands. AUX
and ADC are always drawn as they are.

The filter is for the display only: recordings hold the samples as acquired. It runs on
the display's thread as blocks arrive (`src/feed.zig`, `src/dsp.zig`; about 4 % of a core
for 48 channels) and writes what each electrode panel shows beside the acquired samples
in the GPU's sample history. When the filter is switched or its corners change, the
panel's recent past (its window plus a second) is made again, so the whole trace changes
at once; at a 30 s sweep (a minute of signal) the picture stands still for most of a
second while it does. Latency is unchanged.

**Where the history is.** 218 MB for 56 channels with 48 filtered, and a 117 MB copy of
the raw samples in RAM for refiltering. On Linux and Windows it is in memory on the card
that the program writes directly, where all of it fits there (the rig's card has 246 MB
of that). Where it does not, it is in the computer's memory and the card keeps a copy in
its own, to which each frame adds the samples written since the last (a few hundred
kilobytes); the log's `sample history` line says which.

## Rows: filtered, as they are, or hidden

Within one panel each row can be shown
through the display filter or as it is, and rows can be left out: fast and slow signals
from one headstage side by side, without the dead channels.

```toml
[[panel]]
name = "Port B"
source = "B1"
rect = [0.0, 0.0, 0.5, 0.75]
band = [300, 6000]              # rows 1 to 8: skeletal muscle, filtered
raw_rows = [9, 10, 11, 12]      # smooth muscle: shown as acquired
raw_scale = 1000                # µV per row for those rows (the others: scale)
hide = [13, 14, 15, 16]         # not shown
```

In the control window each electrode panel has a row of numbered toggles "rows shown" and,
while its filter is on, "filtered". Rows shown as they are in a filtered panel are marked
"raw", with their own scale beside the label; Ctrl+wheel scales one row. Hidden rows are
still recorded, still take part in a common average reference if chosen for it, and keep
their numbers: row 9 stays row 9. Changing any of this redoes the panel's recent past.

## Common average reference (CAR)

Per electrode panel (so per port): the plain mean of
the rows you choose, sample by sample, is subtracted from the rows you choose. Turn it on
in the control window (CAR on, then the two rows of numbered buttons: "average of" and
"subtract from"; all / none), or in the config:

```toml
[[panel]]
source = "A1"
rect = [0.5, 0.0, 0.5, 0.75]
car_ref = [1, 2, 3, 5, 6, 7, 8]      # rows averaged (default: all); leave dead ones out
car_subtract = [1, 2, 3, 4, 5, 6, 7, 8]   # rows it is subtracted from (default: all)
```

The mean is uniform (sum divided by the number of reference rows) and is taken from the
samples as acquired, then subtracted before a channel's filter. For these filters that is
exactly the same as filtering all channels alike and then referencing, whichever band the
panel shows, because filtering and averaging are both linear; nothing has to be padded or
run ahead. A row that is in both sets loses 1/N of itself with the average, as in any CAR.

It applies to what the panel displays (raw or band), to a slope trigger on one of the
panel's subtract rows, and to the sound when a channel listened to is one of them (the
Audio section's CAR button turns that off; the noise is measured again when it changes).
Like the display filter, it never touches what is recorded. The panel's title says CAR.
Changing either set redoes the panel's recent past, so the whole window changes at once.

## Sweep mode and long time bases

By default traces scroll, with the newest sample at the right edge. In sweep mode they
stand still and a cursor moves left to right, overwriting the previous pass. Set it per
panel with `mode = "sweep"`, for all panels with a top-level `mode = "sweep"` or
`--sweep`, or flip the panel under the pointer with `m`. It is the same drawing with a
different choice of samples per column, so the latency is the same. Changing the time
base restarts the pass.

The time base goes up to 30 s in both modes, and a long one costs the graphics card no
more than a short one: beside the samples the card holds the minimum and maximum of every
16 (`src/decimate.zig`). A pixel column that holds 64 samples or more is drawn from those
alone; one that holds 32 to 64 takes the whole sixteens inside it from them and only the
samples at its two ends one by one. The picture is the same, in about a quarter of the
reads: 128 rows across 1920 pixels at 2 s take 0.60 ms a frame on the rig's card against
1.36 ms (measured off-screen, 2026-12-02).

## Triggered sweeps

A panel in triggered mode (`mode = "triggered"`, or `t` on the
panel under the pointer) shows the signal around each rising edge of a TTL input line:
10 ms before to 40 ms after by default, the last 10 sweeps overlaid with the newest
brightest. The newest sweep is drawn as it fills in. A line marks the trigger and a tint
marks while the trigger line was high (the laser, for opto-tagging). `1`-`8` pick the
line; `[` `]`, Alt+wheel and pinch zoom the window; the panel's display filter applies
as usual. Edges are found on the display thread from the digital words of each block
(`src/sweeps.zig`). Sweeps older than the GPU's sample history (about 30 s) are dropped, so
with slow triggers fewer are overlaid. After a filter corner change, only the recent past
is refiltered, so older overlaid sweeps keep the old corners until they are replaced.

A triggered panel keeps a strip along its top for its title, so that the title never
lies over the first row. The time axis along the bottom gives the window: `-10.0 ms` at
the left, `0` at the trigger and `+40.0 ms` at the right.

The sweeps are drawn through the panel's own display filter, while spike detection and the
slope trigger always use 300-6000 Hz. So the title's filter text (the band, or "raw") is in
the warning colour when it is not about the detector's band (low corner 250-350 Hz, high
5-7 kHz, as for the threshold line): the sweeps may then not look like the spike tiles'
waveforms. With the pointer over that text a tip says so.

## Slope trigger (spikes)

A triggered panel of electrodes can start its sweeps where one
of its own channels crosses a level, instead of at a TTL edge: `s` on the panel (with the
pointer over the row to listen to), the TTL / spikes buttons in the control window, or
`trigger_channel = 5` in the config. Clicking another row moves the trigger there.

- The channel is band-passed 300 Hz to 6 kHz for the detection, whatever the panel shows.
- The level and slope are the channel's threshold (above). When a panel starts triggering
  on a channel whose threshold follows the noise, the threshold is fixed where it is at
  that moment (as the tile window reports it, or without one after the trigger's first
  second of signal), once: `n` puts it back to following the noise, and the trigger then
  follows it too, until triggering is started on a channel anew. In the control
  window the level's − / + scales it by 15 % and falling / rising flips its sign. A dashed
  line shows it on the trigger's row, in that row's scale; it sits on the trace when the
  panel shows a band near 300-6000 Hz.
- The sweep is aligned on the extreme within 0.5 ms after the crossing (the spike's
  trough or peak); 1 ms dead time plus an optional holdoff.
- The window is its own: -1 / +2 ms, kept apart from the TTL window (-10 / +40 ms).

After a very large spike the band-pass rings for a few ms and can trigger once more once
the dead time is over; a holdoff of a few ms stops that. Detection runs on the display
thread (`src/slope.zig`) and has nothing to do with what is recorded.

## TTL lanes and tint

A panel with `source = "ttl"` shows the digital input lines as
square-wave lanes, one row per line (`lines = [1, 2]` picks them; all 8 otherwise). It is
drawn from the same sample history as the traces, so it scrolls, sweeps and zooms with
them. Lines can be named in the config; the names label the lanes and are written to each
recording's `meta.toml` (`[ttl] line_names`):

```toml
[ttl]
line1 = "camera"
line2 = "laser"

[[panel]]
name = "TTL"
source = "ttl"
lines = [1, 2]
rect = [0.0, 0.9, 1.0, 0.1]
```

Any panel can also be shaded while one line is high: `tint = 2` in its `[[panel]]` table.
It is off unless asked for, and meant for a slow line such as the laser (a 60 Hz camera
trigger would stripe the whole panel). Up to 512 pulses are kept per panel.

## Scroll-back review

Look at what went by without stopping anything: acquisition, the
recording and the sound carry on, and the live display's own history keeps filling, so
going back to live is instant.

| | |
|---|---|
| Ctrl+Shift+wheel, sideways scroll | back and forth in time, a tenth of the window per click; back from live enters review, forward to the live edge leaves it |
| Space | freeze where the display is (again: back to live) |
| Left / Right | back and forth by a tenth of the window |
| PgUp / PgDn | by a whole window |
| Home | the start of the recording |
| `l`, End | back to live |

While in review an amber badge
across the top says so, how far behind live the view is, and where in the run it is;
each panel's title says "review" too. Triggered panels stay live.

- **While recording**, review reads the recording's own `samples.i16` and TTL edge files
  back (`src/review.zig`), through a feed set up exactly as the live one, into a second
  history on the GPU (as large as the live one, made on first use). So the whole session
  is there, filtered, referenced and laid out as the live display would show it, with
  the TTL lanes and note markers. Only what a move newly exposes is read; a filter or
  row change redoes the stretch.
- **Without a recording** it is a freeze of the last half minute that the live history
  still holds; it ends by itself when that has scrolled away.

**Long stretches.** While a recording runs, dimna keeps an overview of it in memory: the
minimum and maximum of every 64 samples of every trace, and of 4, 16, ... times as many
(`src/pyramid.zig`, `src/overview.zig`). In review the time base (Alt+wheel, `[` `]`) can
then be as long as the recording, two hours at most, and a panel whose pixel columns hold
64 samples or more is drawn from the overview instead of from the file, so scrolling
through minutes is immediate. Back in the live view the time base returns to what it was.
The overview is built from what the display shows as it arrives; what it missed, and
everything after a change of a panel's filter, reference or rows, is made again from the
file by a thread at idle priority (about 50 times real time on the rig's machine), nearest
the stretch on screen first. Until that is done the panel says "building the overview of
this stretch" in place of its traces, and the REVIEW badge says so too. It uses about 0.65 GB
an hour at 72 traces, up to 1.5 GB; beyond that the finest detail of the oldest part is
let go. It never touches acquisition or the recorder.

Limits for now: the newest second of TTL edges may not be in the file yet; the tint is not
drawn for stretches older than the last 512 pulses; after lost blocks (gaps in the
recording) later samples would be shown early by the length of the gap; no dragging with
the mouse yet.

## Notes

On the neural display, `/` opens a note stamped at that moment; type, and
Enter (or `\`) saves it, Esc drops it. While a note is open every key is its text, so no
shortcut fires (q does not quit). Tab keeps the text as a draft instead, and `` ` `` stamps
the oldest draft at the moment it is pressed: type what you are about to do, stamp it
when you do it. `1` to `9` stamp preset notes from the config, where there is one:

```toml
[notes]
preset1 = "lick"
preset2 = "laser on"
```

The stamp is the newest sample acquired plus the time since it was acquired (so the
display's latency is not in it; keys are read once per frame, so it can be a few ms
late). A saved note goes into the recording's `events.tsv` as kind `note`, if one is
running; into a log of every note, recorded or not
(`~/.local/state/dimna/notes.log`, on Windows `%LOCALAPPDATA%\dimna\notes.log`: local
time, sample, session folder, text); and onto the
traces as a line with the text beside it. The control window shows the last three, the
presets as buttons, and how many drafts wait. Notes are limited to 200 bytes; characters
beyond Latin-1 are drawn from the fallback fonts ("Text and fonts").

Digits that have a preset do not pick a triggered panel's TTL line (the control
window's stepper does that).

## Off scale

A trace may reach 4 rows from its row's centre (rows as far apart as they are drawn),
drawing over its neighbours: `trace_reach` in the config, 0.5 to 64 rows. Where it is
wholly beyond that, a dashed line in the trace's own colour near the row's upper or lower
edge shows which way it has gone. Nothing marks a saturated amplifier or converter on the
traces.

## Colour scheme from a picture

`scheme_image = "<path>"` in the config (`~/` is the home folder; a relative path is
relative to the config file's folder) makes dimna derive its colours from a JPEG or PNG at
startup. Without the key the colours are the built-in ones on Linux, and taken from
dimna's icon on macOS and Windows. A file that cannot be used (missing, over 64 MB, not a
JPEG or PNG) logs one warning and the built-in colours stay. The same picture always
gives the same scheme. To judge a picture before putting it in the config:

    dimna --print-scheme picture.jpg [--swatch out.png]

prints the derived colours, the clusters, the contrast ratios, optionally draws a swatch,
and exits without opening a window or the board.

- **Neutrals** (background, panels, buttons, text) take the hue of the picture's
  commonest colour at fixed lightnesses and low chroma; the background is always dark,
  and text is lightened until it contrasts with it by at least 10 (bright) or 4.5 (dim).
- **Eight trace colours**, which channels use in turn: four colours, then a second shade
  of each, so that channels four apart are told apart too. The four are the picture's own
  colours, chosen colourful before plentiful and each unlike the ones before it, so a
  small vivid part of a picture (a red shirt, on 3% of it) is among them; a speck (under
  half a percent) is not. Each is lightened as far as it must be to contrast with the
  background by 4.5, and a greyish one is drawn more colourful than it is in the picture:
  thin lines on a dark ground show less colour than a photograph does.
- **Invented colours.** Where the picture has too few colours for four, the missing ones
  are of hues the picture does not have (the first trace colour's turned 60 degrees, then
  60 the other way, then to its opposite), so a brown picture gives brown, a sage green,
  a dusty rose and a slate blue; `--print-scheme` marks them. `scheme_invent = false`
  (`--no-invent`) gives lighter and darker shades of the picture's own colours instead. A
  grey picture gives four greys.
- **The accent** (a button that is on, the bar over the panel that input goes to) takes
  the first trace colour's hue, as do the spike tiles' waveforms.
- **Alarms clash on purpose.** The alarm (its bar and text, REC) takes the hue farthest
  from every colour of the picture and the traces; the warning the farthest at least 60
  degrees from the alarm. A grey picture keeps red and amber.
- **Never themed:** the focus amber, notes, the detection threshold and the trigger
  level, the TTL tint, a row's own scale, the review badge's text.

How the colours are found: the picture is shrunk to at most 96x96 cells in linear light,
each cell becomes an Oklab colour, and k-means (16 clusters, a fixed seed) finds its
colours (`src/gui/scheme.zig`). While a scheme is in use, or the picture named could not
be used, a banner over the display says so for its first 8 seconds.

## Language

`language = "de"` in the config (one of `en`, `de`, `fr`, `pt`, `pl`, `zh`, `fa`) picks
the language of every text the windows show; without it the first two letters of `LANG`
are used when they name one, else English. A message a language lacks is shown in
English. Log messages, `--help`, config keys and file contents are not translated. The
translations are drafts that native speakers have not yet reviewed
([translations/](translations/)); the catalogues are `src/gui/lang/<code>.zig`.

- **What Chinese and Persian need.** On macOS and Windows, nothing. On Linux, Chinese
  needs a font with Simplified Chinese (Noto Sans CJK SC: `noto-fonts-cjk` on Arch,
  `fonts-noto-cjk` on Debian/Ubuntu); Persian needs an Arabic-script font (Noto Sans
  Arabic or Vazirmatn) and the HarfBuzz and FriBidi libraries, which dimna loads only
  when Persian text is drawn (they are not linked). If something is missing, dimna shows
  English, logs what to install, and says so in a banner for its first 8 seconds.
- **Persian is read right to left.** The control window is mirrored (rows start at the
  right edge; only the drawing and the pointer are mirrored, `Ui.rtl` in
  `src/gui/ui.zig`). The neural display, the spike tiles and the key summary are not:
  their layout follows the data, left to right in time. A text with a Persian letter
  (typed notes included) is laid out right to left even when it starts with a Latin name
  or a number.
- **Translations are longer than English** (German and French by up to a half). In the
  control window a text that does not fit its row goes on to the next, broken between
  words. `DIMNA_FIT_CHECK=1` runs an opt-in test that lays out every state of the control
  window in every language with the real font (`DIMNA_FIT_WIDTH`, default 800 px;
  `DIMNA_FIT_FONT`) and reports texts past the edge. zig caches test runs, so run the
  test binary itself: `DIMNA_FIT_CHECK=1 $(ls -t .zig-cache/o/*/gui-test | head -1)`.

## Text and fonts

Text is drawn by dimna itself into one atlas, in the same render pass as the traces,
since nothing else may be on the monitor while frames are shown at once. The system's own
text engine lays it out and draws the glyphs: DirectWrite on Windows, Core Text on macOS
(both with every language's fonts already there), FreeType and fontconfig on Linux.

On Linux, Latin-1 and a few symbols are rasterized at startup from the `font` named in
the config. Any other character comes from the first font that has it (the primary, then
`Noto Sans CJK SC`, then `Vazirmatn` or `Noto Sans Arabic`, then fontconfig's best
match), scaled to the primary's line height and rasterized the first time it is drawn
(`src/gui/shape.zig`). Right-to-left and joined scripts are shaped with HarfBuzz and
ordered with FriBidi, loaded at run time (`libharfbuzz.so.0`, `libfribidi.so.0`); without
them such text is drawn unshaped and the log says so once. A missing fallback font logs
one line, and its characters draw as the primary font's missing glyph.

## What is plugged in: `[[probe]]`

Not for the display but for recordings: which channels of a headstage may see the same
unit, written to each recording's `meta.toml` for the spike sorter (`docs/recording.md`,
"Which channels belong together").

```toml
[[probe]]
headstage = "A1"
name = "microwire bundle, 16 wires"
group = "each"          # "each", "all", or a number of channels per group (4: tetrodes)
```
