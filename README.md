<p align="center">
  <img src="packaging/icon/dimna-icon.svg" width="160" alt="The dimna icon: two jackals in profile, one blue and one red, on parchment">
</p>

# dimna — Open Neural Acquisition in Zig, for the Gamers.

Acquisition, display and recording for the Open Ephys acquisition board (the ECP5 / FT600
USB 3 / ONI board), written in Zig.

**Runs on Windows** (10 or 11), **macOS** (Apple silicon) and **Linux** (Wayland): the
same programs, config file, keys and recording format on all three.

**[Install dimna](docs/install.md)** · [Latest release](https://github.com/matthewperkins/dimna/releases/latest) · [Getting started](docs/getting-started.md)

<p align="center">
  <a href="docs/images/display.png"><img src="docs/images/display.png" width="640" alt="The neural display, fullscreen, recording from an animal"></a>
</p>

*The neural display on its own monitor, from an animal: EMG on the left, single units on
the right (row 10 in focus, with its spike threshold as a red line), the ADC inputs below.*

It is built for one job: recording single units and EMG from an animal without losing a
sample, while showing the signals with as little delay as the screen allows.

## Features

- **Records** to a simple, append-only format with a checksum per chunk; a failing disk or
  a crash costs at most the last second, and never stops acquisition.
- **Shows** the traces on the GPU with a few milliseconds from a sample's arrival to the
  screen (1.6 to 2.6 ms measured on Linux, fullscreen with tearing; each system's figures
  are under "Windows, macOS and Linux"), with display-only filters, common average
  reference, TTL lanes, scroll-back review and typed notes.
- **Triggered sweeps** around each crossing of a channel's threshold, or each pulse on a
  TTL line, overlaid.
- **Spike tiles and spike audio** for judging and hearing units, with one detection
  threshold per channel that can follow the noise or be dragged to a value.
- **Talks to the board** beside the Open Ephys GUI's own setup, through its own USB code
  on all three systems (on Windows with the driver the GUI installs from version 1.1.0;
  FTDI's library with the older one). It writes only volatile registers.
- **Seven languages** for the windows: English, German, French, Brazilian Portuguese,
  Polish, Simplified Chinese and Persian.

<table>
  <tr>
    <td width="33%" valign="top"><a href="docs/images/tiles.png"><img src="docs/images/tiles.png" alt="The spike tiles"></a><br><sub><b>Spike tiles.</b> The last waveforms of each electrode, its threshold, noise and rate; A1-4 in focus (amber) and listened to (♪).</sub></td>
    <td width="33%" valign="top"><a href="docs/images/control.png"><img src="docs/images/control.png" alt="The control window"></a><br><sub><b>The control window.</b> One summary line per section; Notes and Port A open.</sub></td>
    <td width="33%" valign="top"><a href="docs/images/tiles-fixed.png"><img src="docs/images/tiles-fixed.png" alt="The spike tiles with some thresholds fixed"></a><br><sub><b>Thresholds.</b> Those set by hand show their value in red (A1-4 at −85 µV); the others follow the noise.</sub></td>
  </tr>
  <tr>
    <td width="33%" valign="top"><a href="docs/images/triggered.png"><img src="docs/images/triggered.png" alt="Port A triggered on spikes on row 4"></a><br><sub><b>Triggered on spikes.</b> Sweeps around each crossing of row 4's threshold (the dashed red line, which can be dragged), 3.5 ms before to 7 ms after, the last 20 overlaid: the unit on row 4, and what the other electrodes see at the same moment.</sub></td>
    <td width="33%" valign="top"><a href="docs/images/laser.png"><img src="docs/images/laser.png" alt="Port A triggered on the laser"></a><br><sub><b>Triggered on the laser.</b> TTL line 2, 10 ms before to 40 ms after each pulse, the pulse shaded. Rows 10 and 11 respond at a fixed latency after the light comes on: the kind of response opto-tagging looks for.</sub></td>
    <td width="33%" valign="top"></td>
  </tr>
</table>

Press **`?`** on the display for every key and mouse action; `dimna --help` lists the
options. What each window does is in the [documentation](#documentation).

## Install

**[docs/install.md](docs/install.md)** has the steps for each system:
[Windows](docs/install.md#windows) (a zip),
[macOS](docs/install.md#macos) (an app) and
[Linux](docs/install.md#linux) (a `.deb`, an `.rpm` or a tarball).
No board is needed to try it: every download can start on simulated headstages.

## Windows, macOS and Linux

| | Windows | macOS | Linux |
|---|---|---|---|
| machines | 10 or 11, x86_64 | Apple silicon | x86_64, glibc 2.34+ or musl, a Wayland session |
| windows, graphics, sound | Win32, Vulkan, WASAPI | AppKit, Metal, Core Audio | Wayland, Vulkan, ALSA |
| the board's USB | the driver the Open Ephys GUI's installer sets up, so the two programs can be used on one machine, one at a time; with its current version dimna uses its own USB code | no driver and nothing to install | a udev rule, which the packages set up |
| how far it has been tried | minutes recorded from the board without losing a sample; no soak of hours yet; its latency figures are the program's own estimates, not measurements | ten minutes recorded and verified with nothing lost; no soak of hours yet | used on one rig for recordings from animals |

Linux is where dimna has been used for recordings from animals so far; Windows and macOS
are newer and less tried, and reports from other rigs are welcome.
[docs/platforms.md](docs/platforms.md) has the figures of all three side by side.

Its sibling is kalila (formerly oers), the same instrument in Rust; dimna began as a port
of its driver. The two are named after the jackals of the Tales of Bidpai.

## Languages

The windows can be shown in English, German, French, Brazilian Portuguese, Polish,
Simplified Chinese or Persian (mirrored, read from the right), so that someone new to a
rig can work in the language they read most easily. Put `language = "de"` (or `fr`, `pt`,
`pl`, `zh`, `fa`) in `~/.config/dimna/config.toml` (`%APPDATA%\dimna\config.toml` on
Windows), or leave it out to follow the system's `LANG`. The translations are drafts that native speakers have not yet reviewed, and
corrections are welcome: [docs/getting-started.md](docs/getting-started.md), "Languages".

## Status

Used on one rig (RHD2132 and RHD2216 headstages, 30 kHz). Supported gateware: 2.x (2.0.0
is the only version dimna has been run on; with an older one it warns and carries on,
untested). What has been checked and how is in the commit messages; what is known to be
wrong, unexplained or never tested is in [docs/OPEN.md](docs/OPEN.md). It is not an Open
Ephys product.

## Documentation

| | |
|---|---|
| [docs/install.md](docs/install.md) | installing on Windows, macOS and Linux; the two ways to reach the board on Linux; the headless program |
| [docs/getting-started.md](docs/getting-started.md) | running, the three windows, a first config, languages, where recordings go |
| [docs/platforms.md](docs/platforms.md) | Windows, macOS and Linux: what each uses, the figures on each, how far each has been tried |
| [docs/display.md](docs/display.md) | panels and their config, filters, reference, triggered sweeps, TTL, review, notes, languages |
| [docs/tiles-and-audio.md](docs/tiles-and-audio.md) | spike tiles, focus and listening, thresholds, the audio chain |
| [docs/control.md](docs/control.md) | the control window, recording, board settings, alarms, saving the view |
| [docs/recording.md](docs/recording.md) | the session layout, the recording format, how the recorder is tested |
| [docs/hardware.md](docs/hardware.md) | what is written to the board, changing settings while acquiring |
| [docs/latency.md](docs/latency.md) | what display latency was measured, and how frames are paced |
| [docs/OPEN.md](docs/OPEN.md) | known faults, unexplained observations, what was never tested |
| [docs/building.md](docs/building.md) | building from source on each system, the tests, how releases are made |
| [docs/plans/](docs/plans/) | the plans the work was delegated from, and their rules of evidence; `macos-port.md` and `windows-port.md` are the records of those ports |
| [docs/readability-review.md](docs/readability-review.md), [docs/review-as-claude.md](docs/review-as-claude.md) | two code reviews, and what was done about them |

## Built on Open Ephys's work

dimna exists because the Open Ephys team publishes its hardware, gateware and software
openly.

The ONI protocol in dimna is spoken entirely by [liboni](https://github.com/open-ephys/liboni)
(MIT; vendored in `vendor/liboni`), written by Jonathan Newman, Aarón Cuevas López and
contributors, and called directly from Zig. Its driver interface is what let dimna replace
FTDI's closed USB library with its own driver without touching the protocol code. Its
FT600 driver, largely Aarón Cuevas López's work, was both the template for that driver
and the reference it was tested against; it still runs in dimna on Linux as
`--driver d3xx`, and on Windows it is the driver.

The board code (`src/board.zig`, `src/registers.zig`) is a port of the Open Ephys
[acquisition-board plugin](https://github.com/open-ephys-plugins/rhythm-oni-plugin): every
register write, its order and its timing follow it, so the board and the Intan chips are
set up exactly as the Open Ephys GUI sets them up.

dimna is not an Open Ephys product, and its faults are its own.

## Licence

Copyright (C) 2026 Matthew Perkins. dimna is free software: you can redistribute it and
modify it under the terms of the GNU General Public License, version 3, as published by
the Free Software Foundation ([LICENSE](LICENSE)). It comes with no warranty of any kind.

Third-party code: liboni (MIT) is vendored in `vendor/liboni`; stb_image and
stb_image_write by Sean Barrett (public domain / MIT) in `vendor/stb`, used only to read the
colour-scheme image and to write its swatch (see `vendor/stb/README.md`). The Wayland
protocol XMLs (`vendor/wayland-protocols`) and the Vulkan registry (`vendor/vulkan/vk.xml`)
the bindings are generated from are vendored too, with their versions and checksums in the
README of each folder.

Not under dimna's licence: `vendor/ftd3xx` holds FTDI's D3XX library for Windows (a
header, an import library and `FTD3XX.dll`), unchanged and under FTDI's own terms, which
its README quotes. Only the Windows build uses it, and a Windows release carries the DLL.

## Icon

The icon shows Kalila and Dimna, the two jackals of the *Tales of Bidpai* that dimna and its
sibling kalila are named after. It is an original drawing, covered by the repository's licence;
credits and inspiration are in [packaging/icon/ICON-CREDITS.md](packaging/icon/ICON-CREDITS.md).
