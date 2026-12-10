// SPDX-License-Identifier: GPL-2.0-or-later
//
// Uses a protocol that comes from CED's GPL Linux driver for the 1401 by way of the Python
// prototype ced1401.py; see the head of src/ced1401.zig.

//! Linux: runs dimna's CED 1401 driver (src/ced1401.zig) against a real Power1401 and says
//! what it saw. **It talks to the device.** Only one program can hold a 1401; run nothing
//! else on it meanwhile.
//!
//!     zig build ced1401-probe          (makes zig-out/bin/ced1401-probe)
//!     zig-out/bin/ced1401-probe
//!
//! Everything it sends goes through `Ced1401.send` and its allowed list: status and ERR,
//! reading commands, `ADCMEM` sampling to the 1401's memory on internal clocks, `TOHOST`,
//! and `ADCMEM,K;`. It loads no command file: if `ADCMEM` is not in the 1401 it stops. No
//! output of the 1401 is driven.
//!
//! What it does: (1) identity; (2) a sweep of ADC 0, 1 s at 10 kHz; (3) continuous sampling,
//! ADC 0 at 10 kHz for 30 s and ADC 0 to 3 at 25 kHz for 10 s; (4) what `ADCMEM,?;` says
//! after a kill, the largest position seen, and how a block of more than 4 MB arrives (a
//! sweep of 2 200 000 points at 250 kHz); (5) a reader that stalls for 1.5 s on a 1 s buffer.
//!
//! On any error, or an ERR that is not 0,0, it sends `ADCMEM,K;`, prints status and ERR, and
//! ends with a failure.
//!
//!     ced1401-probe look     status, characters waiting, ERR; starts nothing
//!     ced1401-probe drain    reads the block endpoint until it is quiet, then as `look`.
//!                            Sends nothing but that `look`. NEVER RUN: written for a 1401
//!                            left in state 2 (waiting to send a block), and not tried.
//!
//! Run on a Power1401 (serial 0267). 2026-12-09: steps 1 to 3 passed; step 4c, then one
//! TOHOST of 4 400 000 bytes, failed: the 1401 asked for 205 696 bytes and sent more, the
//! read overflowed, and the 1401 stayed in state 2 until it was switched off and on.
//! `Ced1401.tohost` has asked for pieces of 40 000 bytes since. 2026-12-10, run in full by
//! the owner's side: the 4.4 MB sweep arrived in pieces of 40 000 bytes, and the stalled
//! reader got Overrun with sampling stopped. `drain` has still never been run.

const std = @import("std");
const dimna = @import("dimna");
const usb = dimna.usb;
const os = dimna.os;
const ced1401 = dimna.ced1401;
const Ced1401 = ced1401.Ced1401;
const Stream = ced1401.Stream;

const print = std.debug.print;
const gpa = std.heap.page_allocator;

/// Mean, standard deviation and range of one channel.
const Stats = struct {
    n: f64 = 0,
    sum: f64 = 0,
    sum_sq: f64 = 0,
    min: i16 = std.math.maxInt(i16),
    max: i16 = std.math.minInt(i16),

    fn add(self: *Stats, v: i16) void {
        const x: f64 = @floatFromInt(v);
        self.n += 1;
        self.sum += x;
        self.sum_sq += x * x;
        self.min = @min(self.min, v);
        self.max = @max(self.max, v);
    }
    fn mean(self: Stats) f64 {
        return self.sum / self.n;
    }
    fn sd(self: Stats) f64 {
        const m = self.mean();
        return @sqrt(@max(self.sum_sq / self.n - m * m, 0));
    }
};

/// Block requests since the last `clearRequests`, as the driver's hook reported them.
const Request = struct { code: u8, area: u8, offset: usize, size: usize };
var requests: [64]Request = undefined;
var n_requests: usize = 0;

fn noteRequest(code: u8, area: u8, offset: usize, size: usize) void {
    if (n_requests < requests.len) requests[n_requests] = .{ .code = code, .area = area, .offset = offset, .size = size };
    n_requests += 1;
}

/// Prints status and ERR after `what`; an ERR that is not 0,0 is an error.
fn check(ced: *Ced1401, what: []const u8) !void {
    const st = try ced.status();
    const e = try ced.err();
    print("   [{s}] status ({d},{d}), ERR {d},{d}\n", .{ what, st.state, st.err, e.code, e.detail });
    if (!e.none()) return error.DeviceError;
}

fn query(ced: *Ced1401, text: []const u8) !void {
    var buf: [128]u8 = undefined;
    print("   {s} -> {s}\n", .{ text, try ced.queryLine(text, &buf) });
}

fn identity(ced: *Ced1401) !void {
    print("\n1. identity\n", .{});
    var stale: [256]u8 = undefined;
    const waiting = try ced.readChars(&stale, 200, .{});
    if (waiting.len > 0) print("   characters already waiting: {d} bytes: {x}\n", .{ waiting.len, waiting });
    try check(ced, "start");
    try query(ced, "MEMTOP,?;");
    try query(ced, "GAIN,M,0;");
    try query(ced, "INFO,S,28;");
    // The bare name then ERR; with no file given, nothing is loaded if it is missing.
    const loaded_now = ced.load("ADCMEM", null) catch |e| {
        if (e == error.CommandNotLoaded) print("   ADCMEM is NOT loaded (ERR 255). Not loading it; stopping.\n", .{});
        return e;
    };
    std.debug.assert(!loaded_now);
    print("   ADCMEM is loaded\n", .{});
}

fn sweepOnce(ced: *Ced1401) !void {
    print("\n2. a sweep: ADC 0, 10 kHz, 1 s\n", .{});
    try check(ced, "before");
    const n = 10_000;
    const out = try gpa.alloc(i16, n);
    defer gpa.free(out);
    const r = try ced.sweep(&.{0}, 10_000, n, .C, null, out);
    var s: Stats = .{};
    for (out) |v| s.add(v);
    print("   {d} samples, sampling took {d:.4} s, rate {d:.3} Hz\n", .{ n, @as(f64, @floatFromInt(r.took_ns)) / 1e9, r.rate });
    print("   mean {d:.2}, sd {d:.2}, min {d}, max {d}\n", .{ s.mean(), s.sd(), s.min, s.max });
    try check(ced, "after");
}

fn streamRun(ced: *Ced1401, channels: []const u8, rate_hz: f64, seconds: f64) !void {
    print("\n3. a stream: {d} channel(s) at {d} Hz each for {d} s, 4 s buffer, a fetch every 20 ms\n", .{ channels.len, rate_hz, seconds });
    try check(ced, "before");
    const k = channels.len;
    var stream = try Stream.start(ced, channels, rate_hz, .{});
    const out = try gpa.alloc(i16, stream.size / 2);
    defer gpa.free(out);
    var stats: [ced1401.max_channels]Stats = @splat(.{});
    var total: u64 = 0;
    var fetches: u64 = 0;
    var largest: usize = 0;
    var first_frames: u64 = 0;
    var t_first: i128 = 0;
    var t_last: i128 = 0;
    var longest_gap_ns: i128 = 0;
    var t_before = os.nowNs();
    const t_end = t_before + @as(i128, @intFromFloat(seconds * 1e9));
    while (os.nowNs() < t_end) {
        os.sleepNs(20 * std.time.ns_per_ms);
        const got = try stream.next(out);
        longest_gap_ns = @max(longest_gap_ns, stream.t_prev - t_before);
        t_before = stream.t_prev;
        if (got == 0) continue;
        for (out[0 .. got * k], 0..) |v, i| stats[i % k].add(v);
        total += got;
        fetches += 1;
        largest = @max(largest, got);
        if (fetches == 1) {
            first_frames = got;
            t_first = stream.t_prev;
        }
        t_last = stream.t_prev;
    }
    try stream.stop();
    // 4a: what the status is after a kill.
    var buf: [64]u8 = undefined;
    print("   after ADCMEM,K;  ADCMEM,?; -> {s}\n", .{try ced.queryLine("ADCMEM,?;", &buf)});

    const span_s = @as(f64, @floatFromInt(t_last - t_first)) / 1e9;
    const measured = @as(f64, @floatFromInt(total - first_frames)) / span_s;
    print("   actual rate by the dividers {d:.4} Hz; buffer {d} bytes\n", .{ stream.rate, stream.size });
    print("   {d} frames in {d} fetches, largest {d} frames, longest time between position queries {d:.1} ms\n", .{ total, fetches, largest, @as(f64, @floatFromInt(longest_gap_ns)) / 1e6 });
    print("   {d:.3} frames/s by the host clock between first and last fetch ({d:.3} s): {d:.0} ppm from the dividers' rate\n", .{ measured, span_s, (measured / stream.rate - 1) * 1e6 });
    print("   largest ADCMEM,P; seen {d} of buffer {d} ({s})\n", .{ stream.max_position, stream.size, if (stream.max_position == stream.size) "EQUAL to the size" else "below the size" });
    for (channels, stats[0..k]) |c, s| print("   ADC {d}: mean {d:.2}, sd {d:.2}, min {d}, max {d}\n", .{ c, s.mean(), s.sd(), s.min, s.max });
    try check(ced, "after");
}

fn bigSweep(ced: *Ced1401) !void {
    print("\n4c. more than 4 MB fetched: ADC 0, 250 kHz, 2 200 000 points (4 400 000 bytes), in pieces of {d}\n", .{Ced1401.tohost_max});
    try check(ced, "before");
    const n = 2_200_000;
    const out = try gpa.alloc(i16, n);
    defer gpa.free(out);
    n_requests = 0;
    ced.on_block_request = noteRequest;
    defer ced.on_block_request = null;
    const result = ced.sweep(&.{0}, 250_000, n, .C, null, out);
    print("   block requests: {d}\n", .{n_requests});
    for (requests[0..@min(n_requests, requests.len)], 0..) |r, i| {
        print("   {d}: code {d}, area {d}, offset {d}, size {d}\n", .{ i, r.code, r.area, r.offset, r.size });
    }
    const r = try result;
    var s: Stats = .{};
    for (out) |v| s.add(v);
    print("   {d} samples, sampling took {d:.4} s, rate {d:.3} Hz\n", .{ n, @as(f64, @floatFromInt(r.took_ns)) / 1e9, r.rate });
    print("   mean {d:.2}, sd {d:.2}, min {d}, max {d}\n", .{ s.mean(), s.sd(), s.min, s.max });
    try check(ced, "after");
}

fn stall(ced: *Ced1401) !void {
    print("\n5. a stalled reader: ADC 0 at 10 kHz, 1 s buffer, 1.5 s between two fetches\n", .{});
    try check(ced, "before");
    var stream = try Stream.start(ced, &.{0}, 10_000, .{ .buffer_s = 1.0 });
    const out = try gpa.alloc(i16, stream.size / 2);
    defer gpa.free(out);
    var total: usize = 0;
    for (0..5) |_| {
        os.sleepNs(20 * std.time.ns_per_ms);
        total += try stream.next(out);
    }
    print("   {d} frames in 5 fetches, then nothing for 1.5 s\n", .{total});
    os.sleepNs(1500 * std.time.ns_per_ms);
    if (stream.next(out)) |got| {
        print("   NO overrun: the fetch gave {d} frames\n", .{got});
        try stream.stop();
        return error.NoOverrun;
    } else |e| {
        print("   the fetch after the stall: error.{s}; stream running: {}\n", .{ @errorName(e), stream.running });
        if (e != error.Overrun) return e;
    }
    // That the kill arrived: the status, and a position that stands still.
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    var c: [64]u8 = undefined;
    const status = try ced.queryLine("ADCMEM,?;", &a);
    const p1 = try ced.queryLine("ADCMEM,P;", &b);
    os.sleepNs(100 * std.time.ns_per_ms);
    const p2 = try ced.queryLine("ADCMEM,P;", &c);
    print("   ADCMEM,?; -> {s}; ADCMEM,P; -> {s}, and 100 ms later {s} ({s})\n", .{ status, p1, p2, if (std.mem.eql(u8, p1, p2)) "sampling has stopped" else "STILL SAMPLING" });
    if (!std.mem.eql(u8, p1, p2)) return error.StillSampling;
    try check(ced, "after");
}

fn run(ced: *Ced1401) !void {
    try identity(ced);
    try sweepOnce(ced);
    try streamRun(ced, &.{0}, 10_000, 30);
    try streamRun(ced, &.{ 0, 1, 2, 3 }, 25_000, 10);
    try bigSweep(ced);
    try stall(ced);
}

/// `ced1401-probe look`: status, any characters waiting, and ERR, each said whether it
/// worked or not. Starts nothing.
fn look(ced: *Ced1401) void {
    if (ced.status()) |st| print("status ({d},{d})\n", .{ st.state, st.err }) else |e| print("status: error.{s}\n", .{@errorName(e)});
    var waiting: [256]u8 = undefined;
    if (ced.readChars(&waiting, 200, .{})) |w| print("characters waiting: {d} bytes: {x}\n", .{ w.len, w }) else |e| print("characters waiting: error.{s}\n", .{@errorName(e)});
    if (ced.err()) |e| print("ERR {d},{d}\n", .{ e.code, e.detail }) else |e| print("ERR: error.{s}\n", .{@errorName(e)});
    if (ced.status()) |st| print("status ({d},{d})\n", .{ st.state, st.err }) else |e| print("status: error.{s}\n", .{@errorName(e)});
}

pub fn main(init: std.process.Init) !u8 {
    var args = init.minimal.args.iterate();
    _ = args.skip();
    const look_only = if (args.next()) |a| std.mem.eql(u8, a, "look") else false;
    var found: [4]usb.Described = undefined;
    const n = usb.findAny(ced1401.vendor_id, &.{ced1401.product_id}, &found);
    print("1401s ({x:0>4}:{x:0>4}): {d}\n", .{ ced1401.vendor_id, ced1401.product_id, n });
    if (n != 1) {
        print("this tool wants exactly one\n", .{});
        return 1;
    }
    const model = ced1401.modelType(found[0].bcd_device);
    print("\"{s}\", serial {s}, bcdDevice {x:0>4}: type {d}, {s}, command files {s}; bus {d} device {d}, {d} Mbit/s\n", .{
        found[0].product(),       found[0].serial(),              found[0].bcd_device,   model,
        ced1401.modelName(model), &ced1401.commandFileExt(model), found[0].location.bus, found[0].location.dev,
        found[0].location.speed,
    });
    const locs = [1]usb.Location{found[0].location};
    var dev = usb.Device.open(locs[0]) catch |e| {
        print("not opened: {s}\n", .{@errorName(e)});
        return 1;
    };
    defer dev.close();
    dev.claimInterface(0) catch |e| {
        print("interface 0 not given: {s} (Busy: another program has the 1401)\n", .{@errorName(e)});
        return 1;
    };
    defer dev.releaseInterface(0);

    var transport: ced1401.UsbTransport = .{ .dev = dev };
    var ced: Ced1401 = .{ .transport = .{ .usb = &transport } };
    if (look_only) {
        look(&ced);
        return 0;
    }
    run(&ced) catch |e| {
        print("\nFAILED: error.{s}. Sending ADCMEM,K; and stopping.\n", .{@errorName(e)});
        ced.send("ADCMEM,K;") catch |k| print("   ADCMEM,K; not sent: {s}\n", .{@errorName(k)});
        // Whatever is still on its way (a reply, a block request) is read and dropped.
        _ = ced.readChars(null, 300, .{}) catch {};
        look(&ced);
        return 1;
    };
    print("\nleft idle:\n", .{});
    try check(&ced, "end");
    print("done\n", .{});
    return 0;
}
