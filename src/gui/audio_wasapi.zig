//! The spike audio monitor through WASAPI: Windows' default output device in shared mode
//! (other programs keep their sound), a thread of its own that waits for the device's
//! event and writes what it asks for, each piece made by `AudioOut.render`. The Windows
//! backend of `audio_out.zig`; the COM calls are in `wasapi_shim.c`.
//!
//! Written and compiled on Linux for `x86_64-windows`; **not yet run on Windows**
//! (docs/plans/windows-port.md). What is assumed and not seen is marked "to check".
//!
//! What differs from ALSA on the rig:
//!
//! - **The format is the mixer's**, not ours: its rate becomes `fs_out` (the feeder
//!   resamples to it, as it does to any rate) and stereo goes to its first two channels.
//! - **The period** is the nearest the mixer allows to the one asked for (`audio_period`):
//!   a multiple of its fundamental period, between its least and most. Windows 10 offers
//!   that choice; many sound drivers allow nothing under the usual 10 ms (480 frames), and
//!   then that is the period. Two periods are kept waiting in the device, as on ALSA.
//! - **The latency reported** counts what waits in the device's buffer. The mixer's and
//!   the hardware's own delay after that is not in it (Windows has a figure for the
//!   stream, not read here): to check by the measurement the Mac's got.
//! - **If the default device changes or is unplugged**, the stream ends and the monitor is
//!   silent until dimna is started again; it does not move to the new device.

const std = @import("std");
const c = @import("wasapi_shim");
const audio_out = @import("audio_out.zig");
const AudioOut = audio_out.AudioOut;
const log = std.log.scoped(.audio);

/// The open device.
pub const Device = struct {
    handle: *c.DimnaWasapi,
    period: u32,
};

/// Opens the default output device and starts its stream, with periods of `period_frames`
/// or the nearest the mixer allows. Sets `out.fs_out`, `out.max_request` and
/// `out.device_buffer` to what the device took.
pub fn open(out: *AudioOut, period_frames: u32) !Device {
    var info: c.DimnaWasapiInfo = undefined;
    var handle: ?*c.DimnaWasapi = null;
    if (c.dimna_wasapi_probe(&handle, &info) != 0) {
        logFailure(&info);
        return error.NoDevice;
    }
    errdefer c.dimna_wasapi_close(handle);
    const period = pickPeriod(period_frames, info.period_fundamental, info.period_min, info.period_max);
    if (c.dimna_wasapi_start(handle, period, &info) != 0) {
        logFailure(&info);
        return error.DeviceParams;
    }
    if (info.period != period_frames) log.info("the sound mixer runs at periods of {d} frames, not the {d} asked for (it allows {d} to {d}, in steps of {d})", .{
        info.period, period_frames, info.period_min, info.period_max, info.period_fundamental,
    });
    out.fs_out = @floatFromInt(info.rate);
    out.max_request.store(info.period, .monotonic);
    out.device_buffer = info.buffer;
    return .{ .handle = handle.?, .period = info.period };
}

fn logFailure(info: *const c.DimnaWasapiInfo) void {
    log.warn("sound output: {s} failed (0x{x:0>8})", .{ c.dimna_wasapi_step_name(info.failed_step), @as(u32, @bitCast(@as(i32, @truncate(info.hresult)))) });
}

/// The period to ask the mixer for, in frames: the multiple of `fundamental` nearest to
/// `want` from above, kept between `min` and `max`. 0 (the mixer's usual period) where the
/// mixer gave no choice (`fundamental` 0).
fn pickPeriod(want: u32, fundamental: u32, min: u32, max: u32) u32 {
    if (fundamental == 0 or max == 0 or min > max) return 0;
    const up = std.math.divCeil(u32, @max(want, 1), fundamental) catch return 0;
    const rounded = std.math.mul(u32, up, fundamental) catch max;
    return std.math.clamp(rounded, min, max);
}

pub fn close(dev: Device) void {
    c.dimna_wasapi_close(dev.handle);
}

/// The output thread: each time the device wants sound, what it wants made by `render` (a
/// period at a time) and written, until `out.stop_flag` is set or the device stops.
pub fn outputLoop(out: *AudioOut) void {
    const dev = out.alsa.?;
    if (c.dimna_wasapi_thread() == 0) log.info("the sound thread did not get Windows' scheduling for audio; it runs as an ordinary thread", .{});
    const period: usize = dev.period;
    const buf = out.gpa.alloc(f32, period * 2) catch return;
    defer out.gpa.free(buf);
    var hresult: c_long = 0;
    while (!out.stop_flag.load(.acquire)) {
        // The wait also ends, with nothing to write, five times a second: to see the stop.
        const room = c.dimna_wasapi_room(dev.handle, 200, &hresult);
        if (room < 0) return stopped(out, hresult);
        var todo: usize = @intCast(room);
        while (todo > 0) {
            const n = @min(todo, period);
            out.render(buf, n);
            const waiting = c.dimna_wasapi_write(dev.handle, buf.ptr, @intCast(n), &hresult);
            if (waiting < 0) return stopped(out, hresult);
            out.device_delay.store(@intCast(waiting), .monotonic);
            todo -= n;
        }
    }
}

fn stopped(out: *AudioOut, hresult: c_long) void {
    log.warn("the audio device stopped (0x{x:0>8})", .{@as(u32, @bitCast(@as(i32, @truncate(hresult))))});
    out.shared.running.store(false, .release);
}

test "the period asked of the mixer: a multiple of its step, within its limits" {
    const expectEqual = std.testing.expectEqual;
    // A driver that allows short periods: 128 asked, in steps of 32 from 128 to 480.
    try expectEqual(128, pickPeriod(128, 32, 128, 480));
    try expectEqual(160, pickPeriod(129, 32, 128, 480));
    try expectEqual(128, pickPeriod(64, 32, 128, 480));
    try expectEqual(480, pickPeriod(1024, 32, 128, 480));
    // The usual driver: 480 and nothing else.
    try expectEqual(480, pickPeriod(128, 480, 480, 480));
    // No choice offered, or limits that make no sense: the mixer's usual period.
    try expectEqual(0, pickPeriod(128, 0, 0, 0));
    try expectEqual(0, pickPeriod(128, 32, 480, 128));
    try expectEqual(32, pickPeriod(0, 32, 32, 480));
}
