<p align="center">
  <img src="packaging/icon/dimna-icon.svg" width="160" alt="The dimna icon: two jackals in profile, one blue and one red, on parchment">
</p>

# dimna — Open Neural Acquisition in Zig, for the Gamers.

Acquisition, display and recording for the Open Ephys acquisition board (the ECP5 / FT600
USB 3 / ONI board), written in Zig. It runs on Linux (Wayland), on macOS (Apple silicon)
and on Windows (10 or 11, x86_64), with each system's own windows, graphics, text and
sound behind one shared core.

It is built for one job: recording single units and EMG from an animal without losing a
sample, while showing the signals with as little delay as the screen allows.

- **Records** to a simple, append-only format with a checksum per chunk; a failing disk or
  a crash costs at most the last second, and never stops acquisition.
- **Shows** the traces on the GPU, 1.6 to 2.6 ms from a sample's arrival to the screen
  on Linux (fullscreen with tearing under Hyprland; the other systems' figures are under
  "Linux, macOS and Windows"), with display-only filters, common average reference, triggered sweeps, TTL
  lanes, scroll-back review and typed notes.
- **Spike tiles and spike audio** for judging and hearing units, with one detection
  threshold per channel that can follow the noise or be dragged to a value.
- **Talks to the board** through its own USB code on Linux and macOS (no FTDI library or
  driver needed), and through FTDI's driver on Windows, beside the Open Ephys GUI's own
  setup; it writes only volatile registers.

Its sibling is kalila (formerly oers), the same instrument in Rust; dimna began
as a port of its driver. The two are named after the jackals of the Tales of Bidpai.

![The neural display, fullscreen, recording from an animal](docs/images/display.png)

*The neural display on its own monitor, from an animal: EMG on port B (left, 20 s,
300-6000 Hz on rows 1-8; rows 9-12 raw, where the stomach's slow waves show), single
units on port A (right, 300-6000 Hz with a common average reference; row 10 is in focus,
with its spike threshold as a red line, and listened to), the ADC inputs below.*

| | |
|---|---|
| ![The spike tiles](docs/images/tiles.png) | ![The control window](docs/images/control.png) |
| *Spike tiles for port A: the last waveforms of each electrode, its threshold, noise and rate; A1-4 in focus (amber) and listened to (♪).* | *The control window: one summary line per section, Notes and Port A open.* |

**Triggered on spikes.** A panel can draw sweeps around each crossing of one channel's
threshold instead of scrolling. Here port A is triggered on row 4 at a fixed −85 µV
(the dashed red line, which can be dragged), 3.5 ms before to 7 ms after, the last 20
sweeps overlaid: the unit on row 4, and what the other electrodes see at the same moment
(row 6). Beside it, the tiles at the same moment: thresholds that were set by hand show
their value in red (A1-4 at −85 µV), the others follow the noise.

| | |
|---|---|
| ![Port A triggered on spikes on row 4](docs/images/triggered.png) | ![The spike tiles with some thresholds fixed](docs/images/tiles-fixed.png) |

**Triggered on the laser.** The same panel triggered on TTL line 2 (the laser), 10 ms
before to 40 ms after each pulse, the last 20 sweeps overlaid, the pulse shaded. Rows 10
and 11 respond at a fixed latency after the light comes on (row 10 about 6-7 ms in), the
kind of response opto-tagging looks for.

![Port A triggered on the laser](docs/images/laser.png)

## Linux, macOS and Windows

The programs, the config file, the keys and the recording format are the same on all
three. Linux (x86_64) is where dimna is used for recordings from animals: Wayland and
Vulkan, with packages to install. macOS (Apple silicon) is newer: AppKit, Metal and Core
Text, an app to download, the board reached with no driver and nothing else to install;
it has recorded from the board without losing a sample, but has not yet had a soak of
hours. [docs/platforms.md](docs/platforms.md) sets those two side by side.

Windows (10 or 11, x86_64) is the newest: Win32 windows, Vulkan, DirectWrite and WASAPI, a
zip to download. The board is reached through FTDI's D3XX driver, the one the Open Ephys
GUI's installer sets up, so the two programs can be used on one machine (one at a time).
On one machine it has recorded minutes from the board without losing a sample, from the
headless program and from the control window; it has not had a soak of hours, and its
latency figures are the program's own estimates, not measurements. By default frames are
shown at once (the quickest; it may tear); `--no-tearing` queues one frame a refresh and
scrolls evenly. The record of the port is
[docs/plans/windows-port.md](docs/plans/windows-port.md).

## Quick start

**Installing a release** (Linux, x86_64): the GitHub release page has a `.deb` (Debian 12+, Ubuntu
22.04+), an `.rpm` (Rocky/Alma/RHEL 9, Fedora) and tarballs for any glibc 2.34+ or musl
distribution. The packages set up the board's udev rule and the real-time limits; then add
yourself to the two groups they create and log out and in:

    sudo apt install ./dimna_<version>-1_amd64.deb     # or: sudo dnf install ./dimna-<version>-1.x86_64.rpm
    sudo usermod -aG dimna,realtime $USER

**The Mac app** (Apple silicon; it needs the macOS it was built on or newer, which the
release's notes name). In a terminal, so that macOS does not hold it back as a download
from a browser:

    cd ~/Downloads && curl -L -O https://github.com/matthewperkins/dimna/releases/latest/download/dimna-macos-arm64.zip \
      && unzip -o dimna-macos-arm64.zip && mv dimna.app /Applications/

Then open dimna like any app: it opens the board, or, if none answers, offers its
simulator; `open -a dimna --args --sim 32,16` starts it on simulated headstages at once. [docs/install.md](docs/install.md), "macOS", has the rest (a copy downloaded
with a browser, the log, the programs from a terminal).

**Windows** (10 or 11, x86_64): a zip with the two programs, the board's driver and FTDI's
library that it needs. In PowerShell (fetched this way, Windows does not mark the
programs as a download from a browser and ask before each start):

    cd ~\Downloads
    curl.exe -L -O https://github.com/matthewperkins/dimna/releases/latest/download/dimna-windows-x86_64.zip
    Expand-Archive dimna-windows-x86_64.zip -DestinationPath .
    cd dimna-windows-x86_64
    .\dimna.exe --sim 32,16      # simulated headstages: no board needed
    .\dimna.exe                  # the board

It needs a graphics driver with Vulkan (NVIDIA's, AMD's and Intel's have it). For the
board, Windows must have FTDI's D3XX kernel driver, version 1.3.0.10 or newer: the Open
Ephys GUI's installer brings it, and Device Manager then lists the board as an FTDI FT60x
device. Keep the files of the folder together; `WINDOWS.txt` in it says what each is. The
config file is `%APPDATA%\dimna\config.toml` (dimna writes one with every setting
commented out the first time), and recordings go to `dimna-recordings` in your user folder
unless it says otherwise.

**From source**, on Linux, macOS or Windows (Zig 0.17.1; what Linux and macOS need is in
[docs/install.md](docs/install.md); Windows needs nothing but Zig):

    zig build --release=safe
    zig-out/bin/dimna --sim 32,16            # simulated headstages, in a window: no board needed
    zig-out/bin/dimna                        # the board; ~/.config/dimna/config.toml decides the rest
    zig-out/bin/dimna-headless --seconds 600 --record ~/somewhere    # no windows

Press **`?`** on the display for every key and mouse action. `dimna --help` lists the
options. Only one program can hold the board at a time. A first config file and the three
windows are in [docs/getting-started.md](docs/getting-started.md).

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
| [docs/getting-started.md](docs/getting-started.md) | building and running, the three windows, a first config, languages, where recordings go |
| [docs/platforms.md](docs/platforms.md) | Linux and macOS: what each uses, the figures on each, how far each has been tried |
| [docs/install.md](docs/install.md) | installing (packages, tarballs, groups), building on Linux and on macOS, the two ways to reach the FT600, the headless tool |
| [docs/display.md](docs/display.md) | panels and their config, filters, reference, triggered sweeps, TTL, review, notes, languages |
| [docs/tiles-and-audio.md](docs/tiles-and-audio.md) | spike tiles, focus and listening, thresholds, the audio chain |
| [docs/control.md](docs/control.md) | the control window, recording, board settings, alarms, saving the view |
| [docs/recording.md](docs/recording.md) | the session layout, the recording format, how the recorder is tested |
| [docs/hardware.md](docs/hardware.md) | what is written to the board, changing settings while acquiring |
| [docs/latency.md](docs/latency.md) | what display latency was measured, and how frames are paced |
| [docs/OPEN.md](docs/OPEN.md) | known faults, unexplained observations, what was never tested |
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
