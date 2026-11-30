# A Direct3D renderer for Windows: what it would buy, and a plan

Written 2026-11-30, after the first day of dimna on Windows (`windows-port.md`, "First runs
on the tower"). An analysis and a proposed order of work, for the owner to decide on. Nothing
here is built. Statements about Direct3D and DXGI are from their documentation and from
memory; the ones that decide something are marked **to check**.

## Why one would want it

Not for drawing: the Vulkan renderer draws correctly on Windows today, and the picture
would be the same. The reason is what happens after a frame is drawn, which on Windows
belongs to DXGI, the layer under Direct3D that owns swapchains. Three things were missing
on the tower, and DXGI has all three:

1. **When a frame reached the screen.** A Vulkan swapchain on Windows reports nothing. The
   window backend works refresh times out from the compositor's timing, and frames aimed
   at them hitched (seen 2026-11-30). DXGI reports, for a swapchain, the count and the
   time of the refresh at which its last frame was shown (`GetFrameStatistics`), on the
   performance counter, which is the clock `nowNs` reads. That is what Wayland's
   presentation feedback gives on Linux: the latency read-out would be a measurement
   again, and the pacer could aim at the refresh and correct itself.
2. **Tearing in a window, asked for by the program** (`DXGI_PRESENT_ALLOW_TEARING` on a
   flip-model swapchain). With Vulkan it is the driver's and the compositor's decision.
3. **A wait for the moment to draw** (a "waitable" swapchain: a handle that is signalled
   when the next frame should be started), which stands in for Wayland's frame callback
   and can be waited on together with the window's messages.

Also: it runs where there is no Vulkan (old Intel graphics, a remote desktop session, a
virtual machine), down to Windows' software renderer, which would let a CI runner draw.

What it does not buy: lower latency than the present default (frames shown at once,
`--tearing`) already has. That mode needs no timing and was smooth on the tower.

## What it costs

A second renderer for the same picture, kept in step with the first for good. The Mac
port paid this once: `gpu_metal.zig` is 1,452 lines with a 572-line shim and two shader
files (226 lines) beside the Vulkan ones.

- **A backend of `gpu.zig`**, about 1,300 to 1,600 lines of Zig and a C shim of 500 to
  700 (Direct3D is COM; its C interface is in the headers Zig brings, as DirectWrite's
  and WASAPI's were). It cross-compiles from Linux like the rest: `d3d11.h`, `dxgi1_6.h`
  and `d3dcompiler.h` and their import libraries are there.
- **The four shaders again, in HLSL** (the Vulkan ones are 168 lines of GLSL). Compiled
  when the renderer starts by `d3dcompiler_47.dll`, which is part of Windows, as the Mac
  compiles its Metal source at start: no shader compiler in the build.
- **The window backend's timing** rewritten on DXGI's statistics, and its frame callback
  on the waitable swapchain: this is the part that is the point.
- **Testing only on the tower.** Every shader and every draw has to be compared by eye
  with the Vulkan picture; there is no way to run it on the office host.

Rough size: a week or two of agent work to a first picture, then the days on the tower
that the comparison and the timing take.

## The one hard part: memory the GPU reads while the CPU writes it

`gpu.zig`'s contract gives the callers mapped memory (`hist`, `dec`, `rev`, `rev_cols`,
`row_gains`): the CPU writes samples in, and the next frame sees them with no flush. The
feed also rewrites the recent past in place when a panel's filter changes. Vulkan maps the
card's own memory (100 MB "on the card" on the tower); Metal's buffers are shared memory.

Direct3D on Windows 10 has no buffer that is both on the card and written by the CPU. So
the history lives in ordinary memory and what changed is copied to the card before each
frame. Two ways:

- **Copy what the frame's writes touched.** `writeSamples` knows its range; the feed's
  rewrite of the past does not pass through the renderer, so the contract would gain one
  call ("this range of the history changed"). A small change to shared code, used by all
  three backends (a no-op on the other two).
- **Copy the whole visible span every frame.** No contract change, and 100 MB a frame at
  the worst: too much.

The first is the plan. It is the only place where shared code changes.

## Direct3D 11 or 12

**11.** The renderer is a handful of draws from a few buffers; 12's explicit control buys
nothing here and costs two to three times the code (command lists, heaps, fences,
descriptor tables). Everything in "Why one would want it" is DXGI's and is the same under
either. 11 is on every Windows 10 machine and is fully supported. The one thing 12 has
that 11 lacks, a buffer that stays mapped, is in system memory there too and does not
remove the copy.

## A cheaper thing to try first

The hitching came from refresh times that were not good enough, and that part can be had
without a new renderer:

- **`VK_EXT_present_timing`**: Vulkan's own report of when a frame was shown. It is in
  the vendored registry. **To check on the tower**: whether the NVIDIA driver there offers
  it (one line in the log at start would say). If it does, the Vulkan renderer gets real
  presentation times and none of this document is needed for point 1.
- **DXGI for timing only**: a thread that waits on the monitor's refresh
  (`IDXGIOutput::WaitForVBlank`) and notes its time gives true refresh times for the
  monitor the window is on, about 150 lines, with the Vulkan renderer as it is. It does
  not say which frame was shown, but the pacer aims at refreshes, and those would then
  be real.

Either may make aiming at the refresh smooth on Windows. Neither gives tearing in a
window by the program's choice, nor a renderer without Vulkan.

## A possible order

1. **The cheap checks** above, on the tower: an hour or two. Decide after them whether
   points 2 and 3 and "no Vulkan" are worth a second renderer by themselves.
2. **The contract's one new call** (the history's changed range), with the Vulkan and
   Metal backends ignoring it. Linux and the Mac must behave exactly as before.
3. **`gpu_d3d11.zig` and its shim, to a first picture**: device, flip-model swapchain,
   the trace shader in HLSL, the history upload. `-Dgpu=d3d11` chooses it at build time,
   Vulkan stays the default on Windows. Shown: the traces on the simulator.
4. **Text, fills, review, the buckets**: the rest of what `gpu.zig` asks. Shown: the
   stored frame comparisons and the owner's eye, side by side with the Vulkan build.
5. **Timing**: frame statistics into `takePresented`, the waitable swapchain into
   `frame_ready`, tearing by flag. Shown: the pacer's figures against a photodiode or
   high-speed video, as `windows-port.md` asks for any latency claim on Windows.
6. **Decide the default** on Windows from what 5 measures, and whether the Vulkan path
   stays there as a choice.

Steps 2 to 4 risk nothing on Linux or the Mac beyond step 2's shared change.

## What cannot be known before it runs

- Whether DXGI's statistics are per frame enough for the pacer (they are per swapchain,
  read after the fact), in a window and fullscreen.
- What the copy of changed samples costs per frame beside the 0.4 ms the Vulkan frame
  takes on the rig.
- Whether aiming at the refresh with real times is as smooth, under load, as showing
  frames at once already is.
