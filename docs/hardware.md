# Hardware: what is written to the board, and changing settings while acquiring

[Back to the README](../README.md)

## Hardware safety

Only volatile FPGA and Intan-chip registers are written (same sequence as oers and stock).
There are no flash, EEPROM or FTDI chip-configuration writes. Worst case: power-cycle the board.
The `usb` transport (dimna's own USB code: on Linux, on macOS, and on Windows for a board
bound to WinUSB) sends the FT600 only what D3XX sends on every open: GPIO requests (GPIO 0
is the board's FIFO reset), transfer announcements, aborts, and two read-only requests
(firmware version, chip configuration). The request that writes the chip configuration is not
implemented. `src/ft600.zig` enforces this: every control transfer goes through one function
that refuses any request outside a fixed list (in particular 0x40 0xcf) before it reaches the
kernel, and its tests fail if the list or that rule is broken.

With `--driver d3xx`, which on Windows is what dimna uses for a board held by FTDI's older
kernel driver (up to 1.3.0.10; one bound to WinUSB by FTDI's 1.4 package gets the `usb`
transport and its guard), the requests are made by FTDI's closed library, not by
`src/ft600.zig`, so its guard does not stand in the way. That library has a function that
writes the chip configuration (`FT_Set` + `ChipConfiguration`). What holds there is weaker: a
promise that nothing dimna builds calls it. liboni's FT600 driver calls only the function that
reads the configuration, and a test in `src/ft600.zig` fails if any file under `src/` or
`vendor/liboni/` so much as names the one that writes it. A driver library built by someone
else (Open Ephys's own `libonidriver_ft600.dll`) is outside that test.

## Changing settings while acquiring

`Acquisition.applySettings` sorts a change (`acquisition.classify`):

- **Outputs and indicators** (LEDs, DAC routing and high-pass, TTL out and mode, noise slicer,
  fast TTL settle, clock divider): register writes applied by the acquisition thread between
  blocks. The data stream is untouched. Of these, only the LEDs can be asked for today (config,
  `--leds`); the rest is ported but has no way in (`docs/OPEN.md`, "Never tested").
- **Amplifier bandwidth, DSP high-pass, fast settle:** gap-free. The idle AuxCmd3 bank pair
  (1/2 <-> 3/4) gets the new register-config list, then all four ports switch with one
  register write. Only the list entries that differ are written (a bandwidth change is 2-6
  writes, about 5 ms). Not done by stock or oers, which stop and restart. While recording,
  the control window asks for the change to be confirmed (`docs/control.md`).
- **What the board was told, and what was asked for.** While acquiring there are two copies
  of the settings: the caller's (`Acquisition.requested`) and the board's own
  (`Board.settings`, updated by each live command once its register write has succeeded).
  A refused command is reported (`Acquisition.takeFailure`, the alarm) and the caller's
  copy goes back to the board's. Commands still queued when acquisition stops are dropped:
  a restart or a reopen gives the board all of the caller's copy before the first sample.
  The simulator keeps its settings the same way (`acquisition.zig` has the tests).
- **Sample rate, AUX/ADC, 16-channel mode, cable delays, USB block size:** need a restart, and
  are refused while recording.

Each applied change goes into the recording's `events.tsv`, stamped with the estimated
sample at which it reached the board. The estimate is a lower bound: the effect shows in the
data within about 10 ms after it. `dimna-headless --live-test --record DIR` runs a scheduled test
(refused restart, LEDs on/off, 300 Hz high-pass on/off, 1 kHz low-pass on/off).
