//! When to draw, and how the frames landed.
//!
//! Each frame is drawn `margin` before the next refresh, predicted from the presentation
//! times the compositor reports (or, free-running, whenever new samples have arrived). The
//! same reports say how old the newest sample was when its frame reached the screen (the
//! latency figure) and whether the frame landed at the refresh aimed at or one later. From
//! that the pacer widens the margin while frames keep landing late, and, fullscreen, leaves
//! one frame out to get direct scanout back to presenting at once (see main.zig's header
//! for both).
//!
//! The loop calls, in order: `presented` for each report, `due` to ask whether to draw now,
//! `begin` and `end` around a frame, and `second` once a second for the figures.

const std = @import("std");
const Presented = @import("window.zig").Presented;
const DrawResult = @import("gpu.zig").DrawResult;
const log = std.log.scoped(.dimna);

const skip_backoff_min: i128 = 250 * std.time.ns_per_ms;
/// Shown this long before the refresh aimed at: not held for it.
const early_ns: i128 = 250 * std.time.ns_per_us;
/// Frames held for a refresh are shown this nearly the same time after the one aimed at.
const alike_ns: i128 = 100 * std.time.ns_per_us;
/// So many frames early before the pacer takes frames to be shown at once, and so many
/// held alike before it takes them to be held for a refresh again. (Many more of the
/// latter: on the rig, frames shown at once came 1 ms late and alike for 9 frames on end
/// while the compositor was busy with the other monitor.)
const state_run: u32 = 4;
const held_run: u32 = 30;
/// A frame handed over less than this before the refresh it aimed at (or after it) has
/// overrun the margin.
const overrun_ms = 0.3;
/// The margin kept over the mean drawing time once frames overrun.
const overrun_room_ms = 1.0;

/// The mean, spread and range of some values, kept as sums.
pub const Spread = struct {
    n: u64 = 0,
    sum: f64 = 0,
    sum_sq: f64 = 0,
    least: f64 = std.math.inf(f64),
    most: f64 = -std.math.inf(f64),

    pub fn add(self: *Spread, v: f64) void {
        self.n += 1;
        self.sum += v;
        self.sum_sq += v * v;
        self.least = @min(self.least, v);
        self.most = @max(self.most, v);
    }

    pub fn mean(self: *const Spread) f64 {
        return if (self.n == 0) 0 else self.sum / @as(f64, @floatFromInt(self.n));
    }

    /// The standard deviation about the mean (of the values themselves, not an estimate
    /// for a larger population).
    pub fn sd(self: *const Spread) f64 {
        if (self.n == 0) return 0;
        const m = self.mean();
        return @sqrt(@max(0, self.sum_sq / @as(f64, @floatFromInt(self.n)) - m * m));
    }
};

test "Spread: the mean, standard deviation and range of what was added" {
    var s: Spread = .{};
    try std.testing.expectEqual(0, s.mean());
    try std.testing.expectEqual(0, s.sd());
    for ([_]f64{ 480, 512, 480, 544, 484 }) |v| s.add(v);
    try std.testing.expectEqual(5, s.n);
    try std.testing.expectApproxEqAbs(500, s.mean(), 1e-9);
    // Deviations -20, 12, -20, 44, -16: squares sum to 3136, a fifth of it is 627.2.
    try std.testing.expectApproxEqAbs(@sqrt(627.2), s.sd(), 1e-9);
    try std.testing.expectEqual(480, s.least);
    try std.testing.expectEqual(544, s.most);
}

pub const Pacer = struct {
    /// Only a fullscreen window can be scanned out directly.
    fullscreen: bool,
    /// Free-running: draw whenever new samples have arrived, at most this often. Negative:
    /// one frame per refresh, drawn `margin_ms` before it.
    free_ms: f64,
    /// The margin was given (--margin-ms) and is not adapted.
    margin_fixed: bool,
    margin_ms: f64,
    /// DIMNA_FRAME_DEBUG=1: explain frames that land late. =2: also one line per frame.
    debug: bool,
    trace: bool,

    /// Acquisition time of the newest sample drawn in each frame, by frame tag.
    frame_acquired: [64]i128 = @splat(0),
    timing: [64]Timing = @splat(.{}),
    tag: u64 = 0,
    /// When the frame callback was seen, and the refresh the pending frame aims at.
    ready_seen_ns: i128 = 0,
    target_refresh_ns: i128 = 0,
    /// The last presentation time and the refresh period, from the compositor.
    last_present_ns: i128 = 0,
    refresh_ns: u32 = 0,
    /// The time of some refresh, from which the next ones are counted in whole periods.
    /// It follows the presentation times, except while frames are shown at once.
    grid_ns: i128 = 0,
    /// Frames are being shown as soon as they are handed over, not at a refresh (a
    /// compositor that tears whatever was asked for): their times say nothing of where
    /// the refreshes are, so the grid is left to run on by whole periods.
    at_once: bool = false,
    /// Consecutive frames shown before the refresh aimed at, and not before it.
    /// (not before it, and as long after it as the frame before, give or take whole periods).
    early_run: u32 = 0,
    timely_run: u32 = 0,
    /// How long after the refresh it aimed at the last such frame was shown.
    last_after_ns: i128 = 0,
    /// When the pending frame is due; 0: none planned.
    draw_at: i128 = 0,
    /// The newest sample of the last frame presented, and when it was drawn.
    drawn_newest: i64 = 0,
    last_draw_ns: i128 = 0,
    clock_checked: bool = false,

    misses: u64 = 0,
    misses_this_second: u32 = 0,
    /// The best latency of the last seconds: what a frame that lands on time achieves.
    best_ms: f64 = std.math.inf(f64),
    best_age: u32 = 0,
    clean_seconds: u32 = 0,
    /// This second: frames handed over less than `overrun_ms` before the refresh aimed at
    /// (or after it), and how long drawing took (sum, count).
    overruns_this_second: u32 = 0,
    draw_sum_ms: f64 = 0,
    draw_n: u32 = 0,

    // Recovery of immediate presentation: skip one frame when frames keep landing a
    // refresh after the one aimed at, and back off if that does not help.
    skip_frame: bool = false,
    skips: u64 = 0,
    skip_backoff_ns: i128 = skip_backoff_min,
    last_skip_ns: i128 = 0,
    /// Consecutive frames presented a refresh after the one aimed at, and on time.
    late_run: u32 = 0,
    good_run: u32 = 0,

    // This second.
    frames: u64 = 0,
    on_time_frames: u64 = 0,
    late_frames: u64 = 0,
    lat_sum: f64 = 0,
    lat_min: f64 = std.math.inf(f64),
    lat_max: f64 = 0,
    lat_n: f64 = 0,

    // Diagnostics only (with `debug`): GPU time per frame, and how draws ended.
    render_sum: f64 = 0,
    render_max: f64 = 0,
    render_n: f64 = 0,
    n_out_of_date: u64 = 0,
    n_busy: u64 = 0,
    n_resize: u64 = 0,
    /// How many samples each frame showed beyond the frame before it. An even scroll
    /// needs these alike; they differ by whole blocks when frames show whatever has come.
    advance: Spread = .{},
    drawn_shown: i64 = 0,

    /// Per-frame timing, to explain frames that land late.
    const Timing = struct {
        wake_late_ms: f64 = 0,
        draw_ms: f64 = 0,
        before_refresh_ms: f64 = 0,
        callback_to_draw_ms: f64 = 0,
        target_ns: i128 = 0,
    };

    /// The last second's figures.
    pub const Report = struct {
        frames: u64,
        /// Some frame's presentation was reported, so the latency figures mean something.
        valid: bool,
        avg_ms: f64,
        min_ms: f64,
        max_ms: f64,
        on_time: u64,
        late: u64,
        skips: u64,
        margin_ms: f64,
        refresh_ms: f64,
    };

    /// `margin_ms` and `free_ms` as given by the user; negative for "not given".
    /// `frame_debug`: `Env.frame_debug`.
    pub fn init(margin_ms: f64, free_ms: f64, fullscreen: bool, frame_debug: u8) Pacer {
        return .{
            .fullscreen = fullscreen,
            .free_ms = free_ms,
            .margin_fixed = margin_ms >= 0,
            .margin_ms = if (margin_ms >= 0) margin_ms else 3.0,
            .debug = frame_debug >= 1,
            .trace = frame_debug >= 2,
        };
    }

    /// How long the loop may sleep: up to 2 ms (new samples), less when a frame is due.
    pub fn waitMs(self: *const Pacer, now: i128) i32 {
        if (self.draw_at == 0) return 2;
        return @intCast(std.math.clamp(@divFloor(self.draw_at - now, std.time.ns_per_ms), 0, 2));
    }

    /// A frame reached the screen. `on_now_clock`: its time is on the clock `now` is read
    /// from (`Window.presentsOnNowClock`); `clock`: the presentation clock's number, for the
    /// warning when it is not.
    pub fn presented(self: *Pacer, p: Presented, now: i128, on_now_clock: bool, clock: i64) void {
        const acquired = self.frame_acquired[p.tag % self.frame_acquired.len];
        if (acquired != 0) {
            const ms = @as(f64, @floatFromInt(p.time_ns - acquired)) / 1e6;
            self.lat_sum += ms;
            self.lat_min = @min(self.lat_min, ms);
            self.lat_max = @max(self.lat_max, ms);
            self.lat_n += 1;
            const ft = self.timing[p.tag % self.timing.len];
            const after_target_ms = if (ft.target_ns != 0) @as(f64, @floatFromInt(p.time_ns - ft.target_ns)) / 1e6 else 0;
            if (ft.target_ns != 0) {
                self.draw_sum_ms += ft.draw_ms;
                self.draw_n += 1;
                if (ft.before_refresh_ms < overrun_ms) self.overruns_this_second += 1;
            }
            // Did it reach the screen at the refresh aimed at, or a refresh later?
            if (ft.target_ns != 0 and p.refresh_ns > 0) {
                if (p.time_ns - ft.target_ns > p.refresh_ns / 2) {
                    self.late_run += 1;
                    self.good_run = 0;
                    self.late_frames += 1;
                } else {
                    self.late_run = 0;
                    self.good_run += 1;
                    self.on_time_frames += 1;
                    // Two seconds of frames on time: the next loss is a new event.
                    if (self.good_run >= 120) self.skip_backoff_ns = skip_backoff_min;
                }
                // Recovery (see main.zig's header). Only a fullscreen window can be scanned
                // out directly, so only then is there something to recover.
                if (self.fullscreen and self.late_run >= 8 and now - self.last_skip_ns >= self.skip_backoff_ns) {
                    self.skip_frame = true;
                    self.last_skip_ns = now;
                    self.skip_backoff_ns = @min(self.skip_backoff_ns * 2, 8 * std.time.ns_per_s);
                    self.late_run = 0;
                }
            }
            if (self.trace) {
                std.debug.print(
                    "frame {d} lat {d:.2} before {d:.2} cb {d:.2} shown {d:.2}\n",
                    .{ p.tag, ms, ft.before_refresh_ms, ft.callback_to_draw_ms, after_target_ms },
                );
            }
            // Landed a refresh later than frames have been landing: it was drawn too
            // close to the deadline (or the desktop was busy).
            const refresh_ms = @as(f64, @floatFromInt(p.refresh_ns)) / 1e6;
            self.best_ms = @min(self.best_ms, ms);
            if (refresh_ms > 0 and ms > self.best_ms + 0.6 * refresh_ms) {
                if (self.debug) log.info(
                    "late frame {d}: latency {d:.1} ms; woke {d:.2} ms after its time, draw took {d:.2} ms, committed {d:.2} ms before the refresh aimed at, {d:.2} ms after the frame callback; presented {d:.2} ms after that refresh",
                    .{ p.tag, ms, ft.wake_late_ms, ft.draw_ms, ft.before_refresh_ms, ft.callback_to_draw_ms, after_target_ms },
                );
                self.misses += 1;
                self.misses_this_second += 1;
            }
        }
        self.refresh_ns = p.refresh_ns;
        self.last_present_ns = p.time_ns;
        // A frame handed over a margin before a refresh and shown before that refresh was
        // not held for it. One such frame can be a grid that was a little late, which
        // following the time puts right; a run of them is a compositor showing frames at
        // once. Following those would start each frame the hand-over time early: more
        // frames a second than refreshes, their spacing set by how long drawing took.
        const target = self.timing[p.tag % self.timing.len].target_ns;
        // Whether this time is to be taken for a refresh's.
        var follow = !self.at_once;
        if (target != 0) {
            // A refresh comes the same time after the one aimed at as the one before did
            // (or whole periods more). A frame shown at once but late does not: the draw
            // or the compositor was slow, as when the pointer moves and the compositor
            // is drawing the other monitor. Its time is no refresh's, in either state.
            const after = p.time_ns - target;
            const period: i128 = @max(p.refresh_ns, 1);
            const apart = @mod(after - self.last_after_ns, period);
            const alike = @min(apart, period - apart) < alike_ns;
            self.last_after_ns = after;
            if (!alike) follow = false;
            if (after < -early_ns) {
                self.early_run += 1;
                self.timely_run = 0;
            } else {
                self.timely_run = if (alike) self.timely_run + 1 else 1;
                self.early_run = 0;
            }
            const was = self.at_once;
            if (self.early_run >= state_run) self.at_once = true;
            if (self.timely_run >= held_run) self.at_once = false;
            if (self.debug and was != self.at_once) log.info("frame {d}: frames are {s}", .{
                p.tag,
                if (self.at_once) "shown at once, before the refresh aimed at; keeping an even beat" else "held for a refresh again; following its times",
            });
        }
        if (follow or self.grid_ns == 0) self.grid_ns = p.time_ns;
        if (!self.clock_checked) {
            self.clock_checked = true;
            if (!on_now_clock) log.warn("presentation clock is {d}, not CLOCK_MONOTONIC: latency figures will be off", .{clock});
        }
    }

    /// Whether to draw a frame now. `frame_ready`: the compositor has asked for one.
    /// `newest`: the sample after the last one received (0: none yet, nothing to draw).
    pub fn due(self: *Pacer, now: i128, frame_ready: bool, newest: i64) bool {
        if (frame_ready and self.draw_at == 0) {
            self.ready_seen_ns = now;
            self.target_refresh_ns = 0;
            // The next refresh after now, less the margin. Without presentation feedback
            // (or before the first), draw at once.
            self.draw_at = now;
            // (`grid_ns` can be slightly ahead of now: the compositor reports a flip it
            // has just queued. The arithmetic below handles that; drawing at once instead
            // would put two commits in one refresh and knock direct scanout into queueing.)
            if (self.refresh_ns > 0 and self.grid_ns > 0) {
                const period: i128 = self.refresh_ns;
                const next_refresh = self.grid_ns + (@divFloor(now - self.grid_ns, period) + 1) * period;
                const at = next_refresh - @as(i128, @intFromFloat(self.margin_ms * 1e6));
                // Already inside the margin: this refresh is lost anyway, so aim at the next.
                self.draw_at = if (at >= now) at else at + period;
                self.target_refresh_ns = if (at >= now) next_refresh else next_refresh + period;
            }
        }
        const free = self.free_ms >= 0;
        const time = if (free)
            newest != self.drawn_newest and @as(f64, @floatFromInt(now - self.last_draw_ns)) >= self.free_ms * 1e6
        else
            frame_ready and self.draw_at != 0 and now >= self.draw_at;
        if (!time) return false;
        if (self.skip_frame and !free and self.refresh_ns > 0) {
            // Leave this refresh out: with nothing committed the output goes idle, and the
            // next commit is taken at once again.
            self.skip_frame = false;
            self.skips += 1;
            self.draw_at += self.refresh_ns;
            if (self.target_refresh_ns != 0) self.target_refresh_ns += self.refresh_ns;
            return false;
        }
        return newest > 0;
    }

    /// A frame is about to be drawn; returns its tag (for `Window.beforePresent`).
    /// `acquired_ns`: when the newest sample it shows was acquired.
    pub fn begin(self: *Pacer, acquired_ns: i128) u64 {
        self.tag += 1;
        self.frame_acquired[self.tag % self.frame_acquired.len] = acquired_ns;
        return self.tag;
    }

    /// The frame begun at `now` was handed over at `done`. `newest`: the sample after the
    /// last received; `shown`: the one after the last the frame shows (the same, unless
    /// the scroll is steady). `render_ms`: the GPU's time for it, when that is being
    /// measured.
    pub fn end(self: *Pacer, now: i128, done: i128, result: DrawResult, newest: i64, shown: i64, render_ms: ?f64) void {
        if (render_ms) |r| {
            self.render_sum += r;
            self.render_max = @max(self.render_max, r);
            self.render_n += 1;
        }
        self.timing[self.tag % self.timing.len] = .{
            .wake_late_ms = @as(f64, @floatFromInt(now - self.draw_at)) / 1e6,
            .draw_ms = @as(f64, @floatFromInt(done - now)) / 1e6,
            .before_refresh_ms = if (self.target_refresh_ns != 0) @as(f64, @floatFromInt(self.target_refresh_ns - done)) / 1e6 else 0,
            .callback_to_draw_ms = @as(f64, @floatFromInt(now - self.ready_seen_ns)) / 1e6,
            .target_ns = self.target_refresh_ns,
        };
        switch (result) {
            .presented => {
                self.frames += 1;
                if (self.debug and self.drawn_shown > 0 and shown > self.drawn_shown)
                    self.advance.add(@floatFromInt(shown - self.drawn_shown));
                self.drawn_shown = shown;
                self.drawn_newest = newest;
                self.last_draw_ns = now;
            },
            .out_of_date => self.n_out_of_date += 1,
            .busy => self.n_busy += 1,
        }
        self.draw_at = 0;
    }

    /// Once a second: the second's figures, and the margin adapted to them.
    pub fn second(self: *Pacer) Report {
        const refresh_ms = @as(f64, @floatFromInt(self.refresh_ns)) / 1e6;
        const report: Report = .{
            .frames = self.frames,
            .valid = self.lat_n > 0,
            .avg_ms = if (self.lat_n > 0) self.lat_sum / self.lat_n else 0,
            .min_ms = if (self.lat_n > 0) self.lat_min else 0,
            .max_ms = self.lat_max,
            .on_time = self.on_time_frames,
            .late = self.late_frames,
            .skips = self.skips,
            .margin_ms = self.margin_ms,
            .refresh_ms = refresh_ms,
        };
        self.on_time_frames = 0;
        self.late_frames = 0;
        if (self.debug) {
            log.info(
                "  GPU time per frame: avg {d:.2} ms, max {d:.2} ms; draw results so far: out of date {d}, busy {d}, swapchain rebuilds {d}",
                .{
                    if (self.render_n > 0) self.render_sum / self.render_n else 0,
                    self.render_max,
                    self.n_out_of_date,
                    self.n_busy,
                    self.n_resize,
                },
            );
            self.render_sum = 0;
            self.render_max = 0;
            self.render_n = 0;
            if (self.advance.n > 0) log.info(
                "  samples each frame moved on by: avg {d:.1}, SD {d:.1}, least {d:.0}, most {d:.0}, over {d} frames",
                .{ self.advance.mean(), self.advance.sd(), self.advance.least, self.advance.most, self.advance.n },
            );
            self.advance = .{};
        }
        // A change of regime moves every frame by a refresh: that is not lateness.
        if (self.lat_n > 0 and refresh_ms > 0 and @abs(self.lat_min - self.best_ms) > 0.6 * refresh_ms) {
            self.best_ms = self.lat_min;
            self.misses_this_second = 0;
        }
        // Adapt the margin to sustained lateness only. A few late frames now and then come
        // from the desktop (a window moved, a resize), and a wider margin would not have
        // saved them: widen when at least 5 frames in a second were late, and return
        // towards 3 ms after 3 clean seconds.
        // (Not fullscreen: there, frames a refresh late are a lost direct-scanout state,
        // which a wider margin does not prevent and the skip recovers.)
        //
        // Drawing that takes longer than the margin is another matter, fullscreen or not:
        // the frame is handed over after the refresh it aimed at. A compositor that holds
        // frames shows it a refresh late; one that shows them at once shows it part-way
        // down the screen, a tear that moves with every frame's drawing time (seen on the
        // rig with 128 rows: drawn in 4.4 ms and more, handed over 1.4 ms after the
        // refresh, 2026-12-02). So when 5 frames in a second were handed over later than
        // `overrun_ms` before their refresh, the margin becomes the mean drawing time and
        // `overrun_room_ms` if that is more than it was (no more: a few slow frames a second
        // among quick ones walked it to its limit when it grew each time, seen on the rig);
        // and it does not come back below that while drawing takes as long.
        // The drawing time is the loop's: the card's own is in it only with
        // DIMNA_FRAME_DEBUG, which waits for the card.
        const cap = @max(3.0, 0.5 * refresh_ms);
        const draw_ms = if (self.draw_n > 0) self.draw_sum_ms / @as(f64, @floatFromInt(self.draw_n)) else 0;
        const late = !self.fullscreen and self.misses_this_second >= 5;
        const clean = self.overruns_this_second == 0 and (self.fullscreen or self.misses_this_second == 0);
        if (!self.margin_fixed) {
            if (self.overruns_this_second >= 5) {
                self.margin_ms = @min(@max(self.margin_ms, draw_ms + overrun_room_ms), cap);
                self.clean_seconds = 0;
            } else if (late) {
                self.margin_ms = @min(self.margin_ms + 0.5, cap);
                self.clean_seconds = 0;
            } else if (clean) {
                self.clean_seconds += 1;
                if (self.clean_seconds >= 3 and self.margin_ms > 3.0 and self.margin_ms - 0.5 >= draw_ms + overrun_room_ms) {
                    self.margin_ms = @max(3.0, self.margin_ms - 0.5);
                    self.clean_seconds = 0;
                }
            } else self.clean_seconds = 0;
        }
        self.overruns_this_second = 0;
        self.draw_sum_ms = 0;
        self.draw_n = 0;
        self.misses_this_second = 0;
        // Forget the best now and then, so a change of regime (direct scanout lost to
        // an overlapping window, say) is not counted as lateness for ever.
        self.best_age += 1;
        if (self.best_age >= 5) {
            self.best_age = 0;
            self.best_ms = if (self.lat_n > 0) self.lat_min else std.math.inf(f64);
        }
        self.frames = 0;
        self.lat_sum = 0;
        self.lat_min = std.math.inf(f64);
        self.lat_max = 0;
        self.lat_n = 0;
        return report;
    }
};

/// A stand-in for the loop and the compositor: frames are drawn when due and handed over
/// `draw_ns` later, then shown either at once (`at_once_after` later) or at the first of
/// the screen's refreshes (every `real_ns`, from `phase`) that is `lead_ns` or more away.
const Sim = struct {
    pacer: Pacer = .init(-1, -1, false, 0),
    now: i128 = 1_000_000_000,
    /// What the compositor reports as the period, and what the screen really does.
    reported_ns: u32 = 16_666_667,
    real_ns: i128 = 16_666_667,
    phase: i128 = 5_000_000,
    draw_ns: i128 = 1_300_000,
    lead_ns: i128 = 1_000_000,
    shows_at_once: bool = false,
    at_once_after: i128 = 800_000,
    /// The last frame: the refresh it aimed at and when it was shown.
    target: i128 = 0,
    shown: i128 = 0,
    /// When its drawing was done (the frame handed over).
    done: i128 = 0,
    newest: i64 = 1,

    fn frame(self: *Sim) void {
        _ = self.pacer.due(self.now, true, self.newest);
        self.now = @max(self.now, self.pacer.draw_at);
        std.debug.assert(self.pacer.due(self.now, true, self.newest));
        self.target = self.pacer.target_refresh_ns;
        const tag = self.pacer.begin(self.now);
        const done = self.now + self.draw_ns;
        self.done = done;
        self.pacer.end(self.now, done, .presented, self.newest, self.newest, null);
        self.newest += 500;
        self.shown = if (self.shows_at_once)
            done + self.at_once_after
        else
            self.phase + (@divFloor(done + self.lead_ns - self.phase - 1, self.real_ns) + 1) * self.real_ns;
        // The report comes, and with it the next frame callback.
        self.now = self.shown + 100_000;
        self.pacer.presented(.{ .tag = tag, .time_ns = self.shown, .refresh_ns = self.reported_ns }, self.now, true, 1);
    }
};

test "drawing that takes longer than the margin: the margin grows to hold it, and comes back when drawing is quick again" {
    for ([_]bool{ true, false }) |at_once| {
        var sim: Sim = .{ .shows_at_once = at_once, .draw_ns = 4_400_000 };
        sim.pacer.fullscreen = at_once;
        // Handed over 1.4 ms after the refresh aimed at, every frame.
        for (0..60) |_| sim.frame();
        try std.testing.expect(sim.done > sim.target);
        _ = sim.pacer.second();
        // 4.4 ms of drawing and 1 ms of room.
        try std.testing.expectApproxEqAbs(5.4, sim.pacer.margin_ms, 0.01);
        for (0..5) |_| {
            for (0..60) |_| {
                sim.frame();
                try std.testing.expect(sim.target - sim.done >= 900_000);
            }
            _ = sim.pacer.second();
        }
        // It stays while drawing takes as long.
        try std.testing.expectApproxEqAbs(5.4, sim.pacer.margin_ms, 0.01);
        // Quick again: back to 3 ms, half a millisecond every three seconds.
        sim.draw_ns = 1_300_000;
        for (0..18) |_| {
            for (0..60) |_| sim.frame();
            _ = sim.pacer.second();
        }
        try std.testing.expectEqual(3.0, sim.pacer.margin_ms);
    }
}

test "a margin given by the user is not changed by slow drawing" {
    var sim: Sim = .{ .shows_at_once = true, .draw_ns = 4_400_000, .pacer = .init(3, -1, true, 0) };
    for (0..3) |_| {
        for (0..60) |_| sim.frame();
        _ = sim.pacer.second();
    }
    try std.testing.expectEqual(3.0, sim.pacer.margin_ms);
}

test "frames shown at once: the beat stays one frame a refresh" {
    var sim: Sim = .{ .shows_at_once = true };
    for (0..20) |_| sim.frame();
    try std.testing.expect(sim.pacer.at_once);
    // From here every frame aims one reported period after the last, though each is
    // shown 0.9 ms before the refresh it aimed at.
    var last = sim.target;
    for (0..600) |_| {
        sim.frame();
        try std.testing.expectEqual(@as(i128, sim.reported_ns), sim.target - last);
        try std.testing.expect(sim.shown < sim.target);
        last = sim.target;
    }
}

test "frames held for the refresh: the grid follows the screen, not the reported period" {
    // The screen runs 80 ppm slower than reported: over 600 frames that is 0.8 ms, which
    // a grid counted on from the first frame would be out by.
    var sim: Sim = .{ .real_ns = 16_668_000 };
    for (0..600) |_| sim.frame();
    try std.testing.expect(!sim.pacer.at_once);
    for (0..60) |_| {
        sim.frame();
        // (Out by the 1.3 us the screen's period differs from the reported one, no more.)
        try std.testing.expect(@abs(sim.shown - sim.target) < 2_000);
    }
}

test "frames shown at once, some of them late: the beat is kept" {
    var sim: Sim = .{ .shows_at_once = true };
    for (0..20) |_| sim.frame();
    var last = sim.target;
    // Runs of six slow frames, shown 1 to 3 ms after the refresh aimed at, unevenly.
    for (0..600) |i| {
        const slow = i % 50 < 6;
        sim.at_once_after = if (slow) 2_800_000 + @as(i128, @intCast(i * 700_001 % 2_000_000)) else 800_000;
        sim.frame();
        if (slow) try std.testing.expect(sim.shown > sim.target);
        try std.testing.expectEqual(@as(i128, sim.reported_ns), sim.target - last);
        last = sim.target;
    }
    try std.testing.expect(sim.pacer.at_once);
}

test "frames held for the refresh, one of them shown late: its time is not followed" {
    var sim: Sim = .{};
    for (0..20) |_| sim.frame();
    // The compositor misses with one frame and shows it 2.5 ms into the refresh (as when
    // it shows frames at once but late); the next frames are held as before.
    const phase = sim.phase;
    sim.phase += 2_500_000;
    sim.frame();
    try std.testing.expectEqual(sim.target + 2_500_000, sim.shown);
    sim.phase = phase;
    sim.frame();
    try std.testing.expectEqual(sim.target, sim.shown);
}

test "early frames that agree are followed; a run of them is not" {
    var sim: Sim = .{};
    for (0..20) |_| sim.frame();
    // The screen's refreshes move 0.5 ms earlier (a change of mode, say): the frames after
    // are shown before the refresh aimed at, and when two have been, alike, the grid
    // takes their time.
    sim.phase -= 500_000;
    sim.frame();
    try std.testing.expect(sim.shown < sim.target);
    sim.frame();
    try std.testing.expect(sim.shown < sim.target);
    sim.frame();
    try std.testing.expectEqual(sim.target, sim.shown);
    try std.testing.expect(!sim.pacer.at_once);
}

test "back from frames shown at once to frames held for the refresh" {
    var sim: Sim = .{ .shows_at_once = true };
    for (0..100) |_| sim.frame();
    try std.testing.expect(sim.pacer.at_once);
    // The compositor takes to holding frames, and needs 4 ms: more than the margin, so
    // each frame is shown a refresh after the one aimed at.
    sim.shows_at_once = false;
    sim.lead_ns = 4_000_000;
    for (0..held_run + 1) |_| sim.frame();
    try std.testing.expect(!sim.pacer.at_once);
    for (0..60) |_| {
        sim.frame();
        try std.testing.expectEqual(sim.target + sim.real_ns, sim.shown);
    }
}
