# Plan: the board on the Mac, through IOKit (macOS port, step 8)

Read `docs/plans/README.md` first, then `docs/plans/macos-port.md` (step 8 in "Steps"), then
the header of `src/usb.zig`: it is the contract this step fulfils. `src/usb_linux.zig` is
the implementation to match in meaning; `src/ft600.zig` is the only caller.

**This is the first step in which a Mac talks to the board.** README rule 1 ("never touch
the acquisition board") holds until the owner lifts it, for a named session, with the
board on the Mac and no animal on it. The owner is present for every run below that is
marked BOARD. Nothing marked BOARD is run by an agent on its own.

## State (2026-11-24)

Written and compiling, **not yet run with a board**:

- `src/usb_iokit.c`: the IOKit calls (plain C, no Objective-C, no thread, no run loop).
- `src/usb_darwin.zig`: the contract's shape, the error mapping, the tests.
- `build.zig`: the C file compiled into the core for macOS only.

Checked without a board: core tests 143 of 146 pass, 3 skipped (two of them the new
switches below); `dimna-headless --sim 32,16 --seconds 5 --record` CLEAN; the Linux
headless cross-build compiles; `zig fmt --check src build.zig` clean.

The board is connected to the owner's MacBook Air (M4) through Apple's USB-C Digital AV
Multiport Adapter (A2119); System Information shows it at 5 Gb/s.

## How it works

- **Finding**: the IORegistry's `IOUSBHostDevice` entries, by `idVendor`, `idProduct` and
  the product string, ordered by location id (where the device is plugged in; stable from
  run to run for the same port). Reading the registry sends nothing to any device.
- **Opening**: the device's user client, by the registry entry's id. The device itself is
  not opened (`USBDeviceOpen`): control requests do not need it. `claimInterface(n)` finds
  the interface numbered n, opens it for this program alone, and learns its endpoints.
- **Control transfers**: `DeviceRequestTO` on the default pipe.
- **Bulk transfers**: `ReadPipeAsync`/`WritePipeAsync`; the completion arrives as a Mach
  message on the interface's port, received on the caller's thread with the timeout. When
  the time is up: `AbortPipe`, then wait for the completion, which carries the bytes that
  had arrived. If an aborted transfer does not report back within 2 s the device is
  treated as gone.

## What is assumed and must be seen with the board

Each is marked "to check" in the code.

1. **A read given up reports the bytes that arrived.** The driver counts on it
   (`ft600.zig`, `read`). IOKit documents the count for a completed read; for an aborted
   one it is to be seen.
2. **`AbortPipe` leaves the pipe usable** for the next read with nothing lost or
   repeated. Its documentation says it clears the halt in the controller and leaves the
   data toggle alone. No clear-halt is sent to the chip afterwards (Linux sends none).
3. **The registry keys** for the product string, the address and the speed (two spellings
   of each are tried), and that the speed read there says 5000.
4. **No kernel driver takes the FT600's interfaces** (if one does, `claimInterface` fails
   with `Busy`).
5. **What a transfer reports when the board is unplugged** (mapped to `NoDevice`:
   `kIOReturnNoDevice`, `kIOReturnNotResponding`, `kIOReturnNotOpen`).
6. **Whether a short bulk read is ever reported as an underrun** (treated as a short read).
7. **The cost per transfer** (IOKit maps the buffer on every call): the delivery-delay
   table will show it.

## The sessions with the board, in order

Stop at the first thing that is not as expected, and write down what was seen.

1. **Registry only** (sends nothing to the board):
   `DIMNA_TEST_USB=1 zig build test -Dgui=false` and, BOARD,
   `DIMNA_TEST_BOARD=1 zig build test -Dgui=false`: the board found once, at 5000, its two
   interfaces claimed and released. No transfer is made.
2. BOARD **Ten seconds, traced**:
   `DIMNA_USB_TRACE=1 zig-out/bin/dimna-headless --seconds 10 2> trace.txt`. Expect the
   chip configuration read, the ONI context made, streaming, `dropped=0 gaps=0 bad=0`,
   and a clean close. In the trace: `TIMEOUT` lines with a count above 0 are assumption 1
   seen (a count that is not a multiple of 1024 followed by correct data is the proof);
   the frame parser reports any byte lost or repeated after a timeout (assumption 2).
3. BOARD **Open and close twenty times** in a row: every run starts and ends clean, none
   leaves the board in a state the next cannot open.
4. BOARD **Ten minutes recorded**, then `tools/dimna_read.py` on the recording: CLEAN,
   every checksum good.
5. BOARD **Unplug while streaming**: the program reports the device gone and exits; it
   does not hang (assumption 5).
6. BOARD **A soak of hours** (`--seconds 14400 --record`): `dropped=0 gaps=0 bad=0`.
7. BOARD **The delivery-delay table** of `docs/install.md`, repeated on the Mac, through
   the adapter and, if a direct cable is at hand, without it.
8. BOARD **The same signal on both machines**: a recording made on the Mac compared with
   one from the rig (`tools/dimna_compare.py`).
9. BOARD **The display**: `zig-out/bin/dimna` with the board, fullscreen.

## What the sessions showed (2026-11-24)

MacBook Air M4, macOS 27, the board (RHD2132 on A1, RHD2216 on B1, 48 channels, 30 kHz)
through Apple's A2119 adapter, no animal. The owner gave leave for the day's runs.

1. **Registry and claim**: found 1, location 01210000, bus 1, address 4, speed 5000; both
   interfaces claimed and released. Assumptions 3 and 4 hold (no driver had the board, no
   permission was asked).
2. **Ten seconds, traced**: firmware 1.09, gateware v2.0.0, both headstages found; 300032
   samples, `dropped=0 gaps=0 bad=0`, delivery avg 0.75 ms, worst 3.27 ms, CLEAN. No read
   timed out, so this run alone showed nothing about assumption 1. With
   `DIMNA_USB_TEST_ABORT_EVERY=3` (a switch added for this, `usb_darwin.zig`): 92 reads
   given up, 61 of them with 1024 to 6144 bytes already in, 300000 samples, CLEAN. Most
   reads given up at once still completed in full before the abort took hold. With the
   count of a given-up read reported as 0 on purpose: `could not open the board: OniFailed
   (liboni: Received malformed frame)`. Assumptions 1 and 2 hold.
3. **Open and close twenty times** (2 s each): 20 of 20 CLEAN, also straight after the
   broken run above.
4. **Ten minutes recorded**: 17999968 samples in 562499 blocks, `dropped=0 gaps=0 bad=0`,
   600 of 600 seconds clean; `dimna_read.py`: complete, gaps 0, OK. Delivery avg 0.73 ms;
   the worst block of a second: median 1.49 ms, 99th percentile 9.38 ms, max 16.64 ms, 25
   of the 600 seconds above 5 ms (the rig's worst over 45 s was 2.58 ms). Nothing was
   lost in them (hardware buffer peak 0.0 %). Not explained; the laptop was in use.
5. **Unplug**: done on 2026-12-02: see "The cable pulled".
6. **Soak**: of hours, not done. Two shorter ones, both stopped early by the owner: see
   "The soaks so far".
7. **Delivery delay by USB block** (10 s each, all CLEAN):

   | usb block | delivery avg / worst | CPU per 10 s (user + sys) | transfers per s |
   |---|---|---|---|
   | 24576 | 2.09 / 4.42 ms | 0.78 s | 493 |
   | 8192 (default) | 0.73 / 1.63 ms | 1.31 s | 1,467 |
   | 4096 | 0.44 / 17.15 ms | 1.74 s | 2,925 |
   | 2048 | 0.23 / 0.51 ms | 1.13 s | 5,808 |

   The averages are the rig's. The CPU per transfer is about twice the rig's at 8192
   (assumption 7: mostly system time). The one 17 ms block at 4096 is the same kind of
   straggler as in session 4.
8. **Against the rig**: not done (needs the same signal recorded on both machines).
9. **The display with the board**: the program opened the board, streamed 20 s (121 MB)
   and closed cleanly, but drew no frames (0 fps); the simulator drew none either at that
   moment, so it was the screen's state (asleep or locked), not the board. To be repeated
   with the owner at the screen.

Not answered yet: assumption 5 (unplug) and 6 (no underrun was seen, which is not proof).
The disk had 43 GB free, less than four hours of recording (41 GB), so the soak runs
without `--record`.

## The late blocks (2026-11-24, afternoon)

`DIMNA_USB_STATS=N` (`usb_iokit.c`) reports every read slower than N microseconds with
where the time went. What it showed, the board streaming to `dimna-headless`:

- Machine idle, 420 s: one slow read. All ten cores busy (`yes`), 120 s: none, worst
  block 3.7 ms. So it is not CPU load.
- The simulator's display redrawing beside it (`dimna --sim --tearing`), 90 to 120 s:
  12 to 73 slow reads a run (six runs), blocks up to 21 ms late. Most of the time is
  `away`: the thread came back 2 to 5 ms late from the pacing sleep of about 0.6 ms
  (`oni_usb.readStream`).
- Not cured by `mach_wait_until` in place of `nanosleep` (20 slow reads), nor by the
  thread's policy: no time-constraint policy 57 and 36, not preemptible 24, a 10 ms
  constraint 73.
- With pacing off (`DIMNA_USB_PACE=0`) the thread waits in the USB transfer instead of a
  timer: 0, 3 and 4 slow reads under the same load, and no more CPU on the Mac (1.17 s
  against 1.25 s per 10 s; 5,600 transfers a second against 1,470).

So pacing is off by default on macOS (`oni_usb.zig`; Linux unchanged). Why a timer wakes
this thread late while the screen is busy is not known.

With that, the display on the board for 60 s: the longest wait for a block in a second,
median 1.9 ms, 95th percentile 2.5 ms (before: 2.0 and 4.4). One stall is left that is
not in the USB reads (no slow read was reported): about 8 s after the start the audio
feeder waited 50 ms for a block and the sound had 19 gaps (26.9 ms and 1 gap in the run
before). Found the same afternoon: it is the audio feeder's own 0.5 ms polling sleep
(`audio_out.zig`), which on an ordinary thread came back 5 to 58 ms late, 12 times in
150 s (45 gaps in the sound). With the user-interactive class: 2 late sleeps, 7 ms at
worst, 5 gaps. With the acquisition thread's time-constraint policy: none, 3 gaps. The
feeder now asks for that policy on macOS. The display thread's class made no difference
that two runs each could show (a frame over 30 ms in 0 to 3 of 117 seconds either way).

## The soaks so far

Neither is the soak of hours that session 6 asks for.

- **2026-11-24, 21 min 40 s, without `--record`** (the disk had 43 GB free, less than four
  hours of recording): 39,017,952 samples in 1,219,311 blocks, `dropped=0 gaps=0 bad=0`,
  1300 of 1300 seconds clean, CLEAN. Stopped by the owner (SIGINT), who wanted the
  display. Read pacing was still on (it was turned off on macOS later that day).
- **2026-12-02, 23 min 30 s, with `--record`**, `main` at `41bc96f` (0.4.1, read pacing off
  on macOS, the Mac a good deal quieter than on 2026-11-24): 42,287,776 samples in
  1,321,493 blocks, `dropped=0 gaps=0 bad=0`, 1409 of 1409 seconds clean, hardware buffer
  peak 0.0 %, CLEAN. Delivery delay avg 0.75 ms, worst 1.59 ms; the worst block of a
  second: median 1.51 ms, 99th percentile 1.55 ms, none above 5 ms (the ten minutes of
  2026-11-24 had 25 of 600 seconds above 5 ms and a worst of 16.64 ms). `DIMNA_USB_STATS=4000`
  reported one read over 4 ms, the control channel's at shutdown. The recording, 3.8 GB:
  `dimna_read.py` says 42,287,776 samples (1409.593 s) in 14,059 chunks, complete, gaps 0,
  unverified tail 0 bytes, OK. Meant for an hour; stopped by the owner (SIGINT) and
  closed cleanly. The recording was then deleted.

Still to do from the sessions: 6 (hours), 8 (against the rig).

## The cable pulled (2026-12-02)

`dimna-headless --seconds 300 --record`, `main` at `c994565`, the owner pulling the board's
USB cable 55 s in and putting it back about half a minute later.

- At the pull: `data read failed: NoDevice`, `acquisition stopped by a read error:
  OniFailed`, in the same second; no hang. So a transfer on an unplugged board reports
  what `mapError` sends to `NoDevice` (assumption 5 holds).
- The recording was closed at once: 1,649,888 samples in 549 chunks, 0 gaps; `dimna_read.py`:
  complete, "stopped: acquisition stopped by a read error (OniFailed)", OK. 25 samples
  acquired in the block under way were not written.
- dimna did not end: "the board is gone; waiting for it", looking for the board every few
  seconds (the reopen of the 0.2.1 review, here for the first time with a real board on a
  Mac). With the cable back it found the board (5000 Mbit/s), set it up, found both
  headstages and started a second recording, which says it continues the first:
  1,014,176 samples, 0 gaps, OK; 37 of 37 seconds clean after the restart. The summary:
  "acquisition was restarted 1 time(s) after read errors (OniFailed); about 33.02 s not
  acquired".
- One thing wrong: straight after the restart the log said "NO DATA FROM THE BOARD for
  3.2 s: it has gone quiet without an error ..." and at once "the board is sending data
  again, after 3.2 s without". Data was coming; the watch for a silent board seems to
  count the time the board took to be opened again. A false alarm, not looked into
  (`headless.zig`, about line 648).

Not tried: the box's power switched off with the cable in (the USB chip may stay
connected and only fall silent, which is another path); the display (`dimna`) through an
unplug; an unplug on Linux with this version.

## Break it on purpose

Without a board, once each: `mapError` sending `kIOReturnExclusiveAccess` to `Io`;
`bulkResult` reporting a given-up transfer's bytes as 0; `Location.lessThan` reversed.
Each has a test that must fail. With the board: in `usb_iokit.c`, report 0 bytes for an
aborted transfer; session 2 must then show bad frames or a stall, not a clean run (if it
stays clean, the ten seconds never exercised a partial timeout, and a test that does is
needed before the soak is believed).

## Files

`src/usb_darwin.zig`, `src/usb_iokit.c`, `build.zig` (the macOS block of the core),
`src/usb.zig` (the backend's comment line only), `docs/install.md` (macOS section),
`docs/plans/macos-port.md` (the step's record). On Linux nothing changes: no statement in
`usb_linux.zig` or `ft600.zig`.

## Done means

Sessions 1 to 8 with what each printed; every assumption above answered, with what was
seen; the break-it results; `docs/install.md` saying what a Mac user needs (cable or
adapter, no driver, no permission); the Linux headless binary's code unchanged.
