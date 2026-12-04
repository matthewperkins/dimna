# Getting started: a first run, the three windows, a first config

[Back to the README](../README.md)

dimna installed? If not: [install.md](install.md) (Windows, macOS, Linux).

## A first run

No board is needed: `--sim` starts dimna on simulated headstages (here 32 and 16 channels).

| | the simulator | the board |
|---|---|---|
| Windows, installed | Start menu: "dimna (simulator, no board)" | Start menu: "dimna" |
| Windows (PowerShell, in the unzipped folder) | `.\dimna.exe --sim 32,16` | `.\dimna.exe` |
| macOS | `open -a dimna --args --sim 32,16` | open dimna like any app |
| Linux | `dimna --sim 32,16` | `dimna` |

Three windows open. Press **`?`** on the display for every key and mouse action;
`dimna --help` lists the options. Only one program can hold the board at a time, so close
the Open Ephys GUI first. `dimna-headless` acquires and records with no windows at all
([install.md](install.md), "Run: the headless program").

## The three windows

| window | what it is for |
|---|---|
| the neural display | the traces, in panels you lay out in the config; meant for a monitor of its own, fullscreen |
| the control window | Record, notes, audio, board settings and each panel's settings, in sections that open on a click |
| the spike tiles | one tile per electrode with its last spike waveforms, threshold, noise and rate |

The mouse and keys you will use first:

- **Left click** focuses a channel (amber, in the tiles and on the display); **right
  click** listens to it (♪).
- **Wheel** changes a panel's scale (µV per row; **Ctrl+wheel** one row's alone);
  **Alt+wheel** the time base.
- **Shift+wheel** moves a panel's rows apart; drag with the middle button to scroll them.
- **PgUp** or **Ctrl+Shift+wheel** goes back in time; **`l`** returns to live.

## A minimal config

`~/.config/dimna/config.toml` on Linux and macOS, `%APPDATA%\dimna\config.toml` on
Windows. dimna writes one the first time it starts, with every setting commented out and
explained; this is what a small one looks like:

    monitor = "DP-2"          # the display goes fullscreen there (Windows: "DISPLAY1",
                              # macOS: "Built-in Retina Display"; --monitor x lists them)
    scheme_image = "~/Pictures/lab.jpg"   # optional: take the GUI's colours from this picture
    language = "en"           # optional: en, de, fr, pt, pl, zh or fa (see Languages)

    [board]
    lower_hz = 0.1
    half_channels = "A1"      # a 16-channel headstage on an RHD2132

    [[panel]]
    name = "Port A"
    source = "A1"
    rect = [0.0, 0.0, 0.5, 1.0]
    band = [300, 6000]        # display only; the recording is always as acquired

What you change while running (scales, filters, thresholds, which sections are open) is
kept in `views.toml` beside it by "Save view"; the config itself is never rewritten except
for its `[board]` table, by "Save as default".

Panels, filters, triggered sweeps and the rest of the config are in
[display.md](display.md); the control window and saving in [control.md](control.md).

## Recordings

One session per press of Record, under `~/dimna-recordings/<date_time>/ephys/`
(`dimna-recordings` in your user folder on Windows; `record_dir` in the config moves it),
with `~/dimna-recordings/current` pointing at the newest so other programs (a camera recorder)
can write beside it. Raw int16 samples, TTL edges, typed notes and a text `meta.toml`.
`tools/dimna_read.py` is the reference reader and verifies every chunk.

The layout and the format are in [recording.md](recording.md).

## Languages

The windows can show English, German (`de`), French (`fr`), Brazilian Portuguese (`pt`),
Polish (`pl`), Simplified Chinese (`zh`) or Persian (`fa`): set `language` in the config,
or leave it out to follow `LANG`. Only the windows' texts change: log messages, `--help`,
config keys and recordings stay in English.

- Nothing extra is needed for the Latin-script languages. Chinese needs a Chinese font
  (Noto Sans CJK SC). Persian needs an Arabic-script font (Noto Sans Arabic or
  Vazirmatn) and, to join its letters, HarfBuzz and FriBidi. These are loaded at run time
  only when needed, never linked. Without them dimna says what is missing and shows
  English. On macOS every language works with nothing installed: fonts, joining and
  right-to-left layout are Core Text's.
- In Persian the control window is mirrored and reads from the right. The neural display
  and the spike tiles keep their left-to-right layout, since that is the direction of time.
- The translations are drafts that native speakers have not yet reviewed. Each language's
  notes for a reviewer are in [translations/](translations/), and corrections are welcome. The
  messages are in `src/gui/lang/<code>.zig`.

More in [display.md](display.md), "Language".
