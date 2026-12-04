# Windows, macOS and Linux: what each uses, and how far each has been tried

[Back to the README](../README.md)

The programs, the config file, the keys and the recording format are the same on all
three. What differs is what draws, sounds and talks to the board:

| | Windows | macOS | Linux |
|---|---|---|---|
| machines | 10 or 11, x86_64 (tried on one tower, Windows 11) | Apple silicon (tried on macOS 27, a MacBook Air M4) | x86_64, any distribution with glibc 2.34+ or musl |
| windows and graphics | Win32, Vulkan | AppKit, Metal | Wayland directly, Vulkan |
| sound | WASAPI | Core Audio | ALSA (PipeWire behind it on most desktops) |
| the board's USB | dimna's own code through WinUSB, with the driver the Open Ephys GUI 1.1.0 installs ([hardware.md](hardware.md)) | IOKit; no driver, no rule, no permission asked | the kernel's usbfs; a udev rule gives access |
| text | DirectWrite | Core Text | fontconfig and FreeType; HarfBuzz and FriBidi, if installed, for Persian |
| how to get it | an installer (not signed); a zip for those who want one | `dimna.app` (ad-hoc signed, not notarized) | `.deb`, `.rpm`, tarballs |
| frames, by default | one a refresh, queued, an even scroll; `--tearing` shows them at once, drawn as samples arrive | one a refresh, an even scroll; `--tearing` shows them at once | one a refresh, an even scroll; `--tearing` shows them at once |
| sample to screen | not measured. By default a frame is handed over about 5 ms after its samples and shown a refresh or two after that; with `--tearing` the program's estimate is 3.6 ms | about 20 ms by default; 6 to 7 ms with `--tearing`, fullscreen, on a 60 Hz screen | 1.6 to 2.6 ms with `--tearing`, fullscreen under Hyprland; 3 to 5 ms one frame a refresh where the compositor shows a fullscreen window's frames at once; about 20 ms in a composited window |
| a block's delivery from the board | 0.70 ms on average | 0.73 ms on average | 0.76 ms on average |

Every system is quickest fullscreen on a monitor of its own (`monitor` in the config, or
`--monitor`). How frames are paced, and what was measured, is in [latency.md](latency.md).
With no `scheme_image` in the config, Windows and the Mac take their colours from dimna's
icon.

## How far each has been tried

- **Linux:** used on one rig (RHD2132 and RHD2216 headstages, 30 kHz), for recordings
  from animals.
- **macOS:** the same board and headstages ran on a MacBook Air through Apple's USB-C
  Digital AV Multiport Adapter at 5 Gb/s: ten minutes recorded and verified with nothing
  lost, and the display, tiles and sound from the board.
- **Windows:** the same board on the rig's tower: a minute recorded on each of two disks
  and verified with nothing lost, from the headless program and from the control window,
  and the display, tiles and sound from the board.

Not yet done on macOS or Windows: a soak of hours, a recording compared against the
Linux rig's, and a latency measurement that is not the system's or the program's own
report. Until those are done, treat a first recording from an animal on either as a
trial, and check it with `tools/dimna_read.py`.

The records of the two ports, step by step with what was measured, are
[plans/macos-port.md](plans/macos-port.md) and
[plans/windows-port.md](plans/windows-port.md); the board's first sessions on a Mac are
in [plans/macos-step8-usb.md](plans/macos-step8-usb.md).
