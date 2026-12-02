//! Which sample a frame's right edge shows, for an even scroll (`steady_scroll`).
//!
//! Samples come in blocks, and a block's arrival varies by a millisecond or two. A frame
//! that shows whatever has come moves on by a whole number of blocks, a different number
//! each time, and a steady signal (mains hum) jumps about by that much. Here the right
//! edge follows the clock instead: sample rate times elapsed time, plus an offset that
//! keeps it just behind what has come at the moments frames are drawn. Frames drawn a
//! refresh apart then move on by a refresh's worth of samples, to within one.
//!
//! The price is that the edge is behind the newest sample by the spread of the arrivals
//! and a small guard (some 55 samples, 1.8 ms, with arrivals spread over 2 ms), and for a
//! second or so by more after a delivery that came late.
//!
//! Pure: times and sample numbers in, a sample number out.

const std = @import("std");

pub const Steady = struct {
    /// Samples per second, as the board is set. The host's clock and the board's differ
    /// by parts in a million; the offset follows that.
    fs: f64,
    started: bool = false,
    t0: i128 = 0,
    /// The offset in use: the edge is at `off + fs * (t - t0)`.
    off: f64 = 0,
    /// The least of "newest - fs * (t - t0)" over this stretch of `bucket_ns` and the
    /// one before: where the edge may be without passing the newest sample.
    cur_min: f64 = std.math.inf(f64),
    prev_min: f64 = std.math.inf(f64),
    bucket_start: i128 = 0,
    last_ns: i128 = 0,
    shown: i64 = 0,

    /// How long a late delivery is remembered: between one and two of these.
    pub const bucket_ns: i128 = 500 * std.time.ns_per_ms;
    /// The time over which the offset eases towards where it may be.
    pub const ease_s: f64 = 0.5;
    /// Samples kept between the edge and where it may be, so that an arrival a little
    /// later than any of the last second's does not knock the edge back.
    pub const guard: f64 = 16;

    /// The board's sample rate now. A change of it (acquisition restarted at another
    /// rate) starts afresh: the edge must move at the rate the samples come at.
    pub fn rate(self: *Steady, fs: f64) void {
        if (fs != self.fs) self.* = .{ .fs = fs };
    }

    /// The sample after the last one a frame drawn at `now` shows (as `newest` is the one
    /// after the last received). Never past `newest`, and never before what an earlier
    /// frame showed: when samples stop coming the picture stands still. `newest` going
    /// back (acquisition restarted) starts afresh.
    pub fn at(self: *Steady, now: i128, newest: i64) i64 {
        if (newest <= 0) {
            self.* = .{ .fs = self.fs };
            return 0;
        }
        if (!self.started or newest < self.shown) {
            self.* = .{ .fs = self.fs, .started = true, .t0 = now, .bucket_start = now, .last_ns = now };
            self.cur_min = @floatFromInt(newest);
            self.off = self.cur_min - guard;
            self.shown = newest;
            return newest;
        }
        const tau = @as(f64, @floatFromInt(now - self.t0)) * 1e-9 * self.fs;
        const room = @as(f64, @floatFromInt(newest)) - tau;
        if (now - self.bucket_start >= bucket_ns) {
            self.prev_min = self.cur_min;
            self.cur_min = room;
            self.bucket_start = now;
        } else self.cur_min = @min(self.cur_min, room);
        const want = @min(self.cur_min, self.prev_min) - guard;
        // (A time a little before the last one, as an aimed-at refresh can be: no easing.)
        const dt = @max(0, @as(f64, @floatFromInt(now - self.last_ns)) * 1e-9);
        self.last_ns = now;
        self.off += (want - self.off) * (1 - @exp(-dt / ease_s));
        // Past what has come: back at once, the samples are not there.
        self.off = @min(self.off, room);
        const edge: i64 = @intFromFloat(@floor(self.off + tau));
        self.shown = @max(self.shown, @min(newest, edge));
        return self.shown;
    }
};

/// A stand-in for the board and the loop: blocks of `block` samples that arrive `late`
/// after their last sample was taken, and what has come by a given time. `ppm`: how much
/// faster the board's clock runs than the host's.
const Feed = struct {
    fs: f64 = 30000,
    block: i64 = 32,
    ppm: f64 = 0,

    fn newestAt(self: Feed, t_ns: i128, late_ns: i128) i64 {
        const t = @as(f64, @floatFromInt(t_ns - late_ns)) * 1e-9;
        if (t <= 0) return 0;
        const taken: i64 = @intFromFloat(t * self.fs * (1 + self.ppm * 1e-6));
        return @divFloor(taken, self.block) * self.block;
    }
};

const refresh_ns: i128 = 16_680_000;

/// Frames a refresh apart for `frames` frames, deliveries late by 0.3 to 2.3 ms; returns
/// the least and most a frame moved on by after the first `settle` frames.
fn run(s: *Steady, feed: Feed, frames: usize, settle: usize, plain: bool) !struct { least: i64, most: i64 } {
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var least: i64 = std.math.maxInt(i64);
    var most: i64 = 0;
    var prev: i64 = 0;
    for (0..frames) |i| {
        const now: i128 = 1_000_000_000 + @as(i128, @intCast(i)) * refresh_ns;
        const late: i128 = 300_000 + rand.uintLessThan(u32, 2_000_000);
        const newest = feed.newestAt(now, late);
        const shown = if (plain) newest else s.at(now, newest);
        try std.testing.expect(shown <= newest);
        try std.testing.expect(shown >= prev);
        if (i > settle) {
            least = @min(least, shown - prev);
            most = @max(most, shown - prev);
        }
        prev = shown;
    }
    return .{ .least = least, .most = most };
}

test "frames a refresh apart move on by a refresh of samples, to within one, whatever the blocks' arrival" {
    // The property is worth having: showing whatever has come moves on by whole blocks.
    var unused: Steady = .{ .fs = 30000 };
    const plain = try run(&unused, .{}, 600, 120, true);
    try std.testing.expect(plain.most - plain.least >= 64);

    // 16.68 ms at 30 kHz is 500.4 samples.
    var s: Steady = .{ .fs = 30000 };
    const got = try run(&s, .{}, 600, 120, false);
    try std.testing.expect(got.least >= 500);
    try std.testing.expect(got.most <= 501);
}

test "a board clock 100 parts in a million off the host's: still even, to within two samples" {
    for ([_]f64{ 100, -100 }) |ppm| {
        var s: Steady = .{ .fs = 30000 };
        const got = try run(&s, .{ .ppm = ppm }, 1200, 120, false);
        try std.testing.expect(got.least >= 499);
        try std.testing.expect(got.most <= 502);
    }
}

test "the edge is behind the newest sample by about the spread of the arrivals, not more" {
    var s: Steady = .{ .fs = 30000 };
    const feed: Feed = .{};
    var prng: std.Random.DefaultPrng = .init(7);
    const rand = prng.random();
    var behind: f64 = 0;
    var n: f64 = 0;
    for (0..600) |i| {
        const now: i128 = 1_000_000_000 + @as(i128, @intCast(i)) * refresh_ns;
        const newest = feed.newestAt(now, 300_000 + rand.uintLessThan(u32, 2_000_000));
        const shown = s.at(now, newest);
        if (i > 120) {
            behind += @floatFromInt(newest - shown);
            n += 1;
        }
    }
    // Arrivals spread over 2 ms (60 samples) and a block (32), and the guard (16): about
    // half of the spread and the guard behind on average, never all of it.
    try std.testing.expect(behind / n > 36);
    try std.testing.expect(behind / n < 108);
}

test "samples stop coming: the picture stands still, then goes on from where it was and catches up" {
    var s: Steady = .{ .fs = 30000 };
    const feed: Feed = .{};
    var prev: i64 = 0;
    var stood: usize = 0;
    var last_behind: i64 = 0;
    for (0..400) |i| {
        const now: i128 = 1_000_000_000 + @as(i128, @intCast(i)) * refresh_ns;
        // Frames 200 to 202: nothing new comes (a delivery 50 ms late).
        const seen = if (i >= 200 and i <= 202) 199 else i;
        const newest = feed.newestAt(1_000_000_000 + @as(i128, @intCast(seen)) * refresh_ns, 1_000_000);
        const shown = s.at(now, newest);
        try std.testing.expect(shown <= newest);
        try std.testing.expect(shown >= prev);
        if (i >= 201 and i <= 202 and shown == prev) stood += 1;
        // After it: no jump of more than a refresh and a block at once.
        if (i > 203) try std.testing.expect(shown - prev <= 500 + 64);
        prev = shown;
        last_behind = newest - shown;
    }
    try std.testing.expectEqual(2, stood);
    // Three seconds later the lost ground (1500 samples) has been made up.
    try std.testing.expect(last_behind < 108);
}

test "acquisition restarted at another sample rate: even at the new rate" {
    var s: Steady = .{ .fs = 30000 };
    _ = try run(&s, .{}, 300, 120, false);
    // 16.68 ms is 83.4 samples at 5 kHz and 417 at 25 kHz.
    s.rate(5000);
    const slow = try run(&s, .{ .fs = 5000 }, 600, 120, false);
    try std.testing.expect(slow.least >= 83);
    try std.testing.expect(slow.most <= 84);
    s.rate(25000);
    const fast = try run(&s, .{ .fs = 25000 }, 600, 120, false);
    try std.testing.expect(fast.least >= 416);
    try std.testing.expect(fast.most <= 418);
    // The same rate again changes nothing.
    const shown = s.shown;
    s.rate(25000);
    try std.testing.expectEqual(shown, s.shown);
}

test "acquisition restarted (sample numbers from 0 again): starts afresh" {
    var s: Steady = .{ .fs = 30000 };
    _ = s.at(1_000_000_000, 90_000);
    _ = s.at(1_016_680_000, 90_480);
    // Seen empty in between, and not.
    try std.testing.expectEqual(0, s.at(1_033_360_000, 0));
    try std.testing.expectEqual(64, s.at(1_050_040_000, 64));
    try std.testing.expect(s.at(1_066_720_000, 576) <= 576);
    var t: Steady = .{ .fs = 30000 };
    _ = t.at(1_000_000_000, 90_000);
    _ = t.at(1_016_680_000, 90_480);
    try std.testing.expectEqual(64, t.at(1_050_040_000, 64));
    try std.testing.expect(t.at(1_066_720_000, 576) <= 576);
}
