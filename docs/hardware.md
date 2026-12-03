# Hardware: reaching the board, what is written to it, changing settings while acquiring

[Back to the README](../README.md)

## How dimna reaches the board

The board's USB chip is an FTDI FT600. The ONI protocol on top of it is spoken by
[liboni](https://github.com/open-ephys/liboni), Open Ephys's library, on every system and
with either transport. Beneath liboni there are two transports:

- **`usb`, dimna's own code**, the default. Open source throughout; nothing of FTDI's is
  in the program. It is a port of liboni's FT600 driver onto dimna's own implementation
  of the chip's protocol.
- **`d3xx`, FTDI's closed library** under liboni's own FT600 driver: the fallback, and
  what the Open Ephys GUI itself uses.

| | `usb` needs | `d3xx` |
|---|---|---|
| Windows | the board bound to WinUSB: FTDI's D3XX driver 1.4 or newer, which the Open Ephys GUI installs from 1.1.0 | taken by itself for a board on FTDI's older driver (up to 1.3.0.10, from GUI 0.6); the library is in dimna's folder |
| macOS | nothing | not there |
| Linux | a udev rule for access ([install.md](install.md)) | `--driver d3xx`, with `libonidriver_ft600.so` built against D3XX 1.0.x and found via `$ONI_DRIVER_PATH`, beside the program, or in `~/.local/lib` |

`--driver usb` or `--driver d3xx` asks for one; the log's first lines say which was taken
("driver dimnausb ... opened without D3XX", or "driver ft600").

- **Windows has one driver per device**, so it is one generation or the other. With the
  newer one, FTDI's older library no longer opens the board ("Invalid device ID"): dimna
  0.5.2 and earlier, which have only that library, cannot reach a board on a machine with
  GUI 1.1.0. dimna and the GUI can be used on one machine, one at a time.
- **What `usb` covers.** Only what this board uses: two channels in one FIFO mode, one
  transfer at a time. It is not a replacement for FTDI's library on other FT600 devices.
- **Chip firmware.** FTDI publishes no specification; the protocol was learned by logging
  what FTDI's library sends for this board's calls, on a chip with firmware 1.09, the
  only version dimna has run on. Another version is opened with a warning in the log; if
  the board then misbehaves, `--driver d3xx` is the way out.
- **How far it has been tried.** Linux: the rig's recordings. macOS: ten minutes
  recorded and verified, and the cable pulled. Windows (WinUSB): 30 s recorded and
  verified, and the cable pulled; `d3xx` there ran minutes before the driver changed and
  has not been run since. No soak of hours on macOS or Windows.

### The `usb` transport: its layers, and what was measured

Under liboni there are three layers, all in this repository:

- `src/usb_linux.zig`, `usb_darwin.zig`, `usb_windows.zig`: one bulk or control transfer
  at a time through the system's own USB interface (usbdevfs, IOKit, WinUSB), without
  libusb. A read that times out still reports the bytes that arrived, which the driver
  counts on.
- `src/ft600.zig`: the FT600 wire protocol (documented at the top of the file). It was learned
  by logging the usbdevfs requests D3XX 1.0.14 makes for the ONI driver's calls on this board.
  Nothing is sent that D3XX does not send on every open, and the chip configuration is only
  ever read.
- `src/oni_usb.zig`: a port of liboni's `drivers/ft600/onidriver_ft600.c` onto that.

`DIMNA_USB_TRACE=1` logs every command and control-channel transfer to stderr.

Measured on the Linux rig against `d3xx` (46 channels, 30 kHz):

| | usb | d3xx |
|---|---|---|
| CPU for a 20 s recording run (user + sys) | 2.2 s | 8.7 s |
| open + port scan | about 2.5 s | about 8.6 s |
| delivery delay, avg / worst (8 KB USB blocks) | 0.76 / 2.45 ms | 0.73 / 4.58 ms |

Recordings made back to back agree: electrode noise profile r = 0.9999, AUX within 0.3 mV,
ADC within 0.03 mV. Two things make the difference:

- **Paced reads.** The chip ends a transfer whenever its FIFO runs empty, so reading as fast
  as possible (as D3XX does) fetches each block in dozens of one-sample pieces: about 12,400
  transfers a second, each with its announcement. liboni needs the whole block before it hands
  anything on, so after a read that emptied the FIFO the driver sleeps until the rest of the
  block should have been produced and fetches it in one transfer. `DIMNA_USB_PACE=0` turns that
  off.
- **No idle waits.** D3XX waits 200 ms on every pipe abort; that is skipped when no transfer
  is announced (the chip then has nothing it may send).

`--usb-block BYTES` (`Settings.usb_block_bytes`) sets how much liboni fetches at a time.
Nothing reaches the pipeline before a block is complete, so it sets the delivery delay:

| usb block | delivery delay avg / worst | CPU per 10 s | transfers per s |
|---|---|---|---|
| 24576 | 2.05 / 4.21 ms | 0.40 s | 495 |
| 8192 (default) | 0.70 / 1.92 ms | 0.60 s | 1,498 |
| 4096 | 0.38 / 1.34 ms | 0.89 s | 3,531 |
| 2048 | 0.23 / 2.10 ms | 1.37 s | 8,263 |

(Delivery delay: how much later than the quickest block of the same second a block's newest
sample reached the ring; `dimna-headless` prints it.) The FT600's stream mode was also tried and
is not used: see the notes at the top of `src/ft600.zig`.

## Hardware safety

Only volatile FPGA and Intan-chip registers are written (same sequence as oers and stock).
There are no flash, EEPROM or FTDI chip-configuration writes. Worst case: power-cycle the board.
The `usb` transport sends the FT600 only what D3XX sends on every open: GPIO requests (GPIO 0
is the board's FIFO reset), transfer announcements, aborts, and two read-only requests
(firmware version, chip configuration). The request that writes the chip configuration is not
implemented. `src/ft600.zig` enforces this: every control transfer goes through one function
that refuses any request outside a fixed list (in particular 0x40 0xcf) before it reaches the
kernel, and its tests fail if the list or that rule is broken.

With the `d3xx` transport the requests are made by FTDI's closed library, not by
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
