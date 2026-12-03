# Display latency: what was measured, and how frames are paced

[Back to the README](../README.md)

Latency here is the time from a sample's block reaching the program to the frame that
shows it being on screen; the bottom right corner of the display and a once-a-second log
line give it. The pacing code is `src/gui/pacing.zig`. Windows' and macOS's figures and
modes are in [platforms.md](platforms.md); the measurements below are from the Linux rig
(Hyprland 0.57, NVIDIA RTX 2000 Ada, 60 Hz), where the times frames were shown come from
Wayland's presentation feedback.

## In short

| on the rig | latency |
|---|---|
| fullscreen with `--tearing`: frames drawn as samples arrive and shown at once | 1.6 to 2.6 ms |
| fullscreen, one frame a refresh, shown at once by the compositor (`immediate` rule) | 3 to 5 ms |
| fullscreen, direct scanout | 3.5 ms, not dependable |
| a composited window, drawn just before each refresh | 20.2 ms |

## Two ways of showing frames

- **One a refresh** (the default on Linux and macOS; `--no-tearing` on Windows). Each
  frame is drawn a margin before the next refresh, predicted from the times earlier
  frames were shown. With the steady scroll (the default in this mode) the right edge
  follows the clock, about 2 ms behind the newest sample, so the traces move by the same
  amount every frame.
- **At once** (`--tearing`, `tearing = true`; the default on Windows). A frame is drawn
  whenever new samples have arrived, at most every 2 ms (`--free MS`), and shown mid-scan.
  A new frame is on screen about every 3 ms, so every scan line is at most a few ms old;
  with one frame a refresh the bottom of the screen is a refresh staler than the top. It
  may tear.

## What the compositor must allow (Hyprland)

Hyprland shows frames at once only when all of these hold (`hyprctl monitors` shows
`activelyTearing` and `tearingBlockedBy`):

- `general.allow_tearing = true`;
- `cursor.no_hardware_cursors = 1` (no tearing while a hardware cursor is visible);
- the window is fullscreen (`--monitor`, or `monitor` in the config) and the only thing
  on that monitor: no popup, floating window, overlay or notification over it. So panels
  are laid out inside dimna's one surface, anything on the neural display is drawn by
  dimna, and the control window and tiles belong on another monitor;
- the window asks for it (`--tearing` does) or a window rule `immediate` names it.

With a rule `immediate` for dimna, Hyprland shows a fullscreen dimna's frames at once
whatever dimna asked for. One frame a refresh then reaches the screen under a millisecond
after it is handed over: an even scroll at 3 to 5 ms. Since those frames are shown
mid-refresh, one tear line stands where the beam was, drifting slowly. It is easiest to
see in sweep mode and when rows share a signal.

## The pacer

- **The margin** is 3 ms (`--margin-ms` fixes it). It widens while frames keep landing
  late, judged against the best latency of the last seconds, and then returns.
- **Slow drawing.** When 5 frames in a second are handed over less than 0.3 ms before
  the refresh they aimed at, the margin becomes the mean drawing time and 1 ms, if that
  is more; it stays while drawing takes as long, and comes back 0.5 ms for every 3 clean
  seconds. The time is the program's own, not the card's (which it waits for only with
  `DIMNA_FRAME_DEBUG`, when the log also splits a frame's time into its parts).
- **Frames shown at once that were meant for a refresh.** Their times say nothing of
  where the refreshes are; following them started every frame early (63 frames a second
  on a 60 Hz screen). So after 4 frames in a row shown more than 0.25 ms before the
  refresh aimed at, the pacer stops following the times and counts refreshes on by the
  reported period. It follows them again after 30 frames in a row that are not early and
  are each shown the same time after their refresh as the one before.
- **Direct scanout** (Hyprland's `render.direct_scanout`, a fullscreen window) has two
  stable states: frames on screen at the refresh aimed at (3.5 ms), or, after a
  disturbance, every frame a refresh late. Leaving one refresh out lets the output go
  idle again, so after 8 frames in a row a refresh late one frame is skipped; the wait
  before the next skip doubles each time (250 ms to 8 s). Drawing as samples arrive
  without tearing queues frames there (33.6 ms).

## Tried and removed

`--direct DP-2` drove the monitor with no compositor (VK_KHR_display): 1.45 ms at a 1 ms
margin. It needed the monitor to itself and was a second main loop without the later
features; tearing under the compositor reaches about the same figure. The last commit
that has it is `5112336` (`src/gui/direct.zig`).
