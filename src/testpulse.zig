//! What a test pulse says about a cell in voltage clamp: a small square step of the command
//! potential, repeated, and from the current it draws the resistance, the capacitance and
//! the access resistance. No I/O here: samples in, numbers out.
//!
//! The cell is taken to be an access (series) resistance Ra into a membrane resistance Rm
//! and a capacitance Cm in parallel. A step of dV then draws
//!
//!   I(t) = dV / (Ra + Rm)  +  dV * (1/Ra - 1/(Ra + Rm)) * exp(-t / tau),
//!   tau = Cm * Ra * Rm / (Ra + Rm)
//!
//! above the holding current. From one period of the current (a single pulse, or better the
//! mean of many, aligned on the command's rising edge):
//!
//! - **holding current**: the mean just before the step.
//! - **resistance** R = dV / dI, with dI the mean near the end of the step less the holding
//!   current, and dV measured on the command channel itself, not assumed. It is Ra + Rm.
//! - **tau and the transient's size**: a straight line through ln(I - I_steady) over the
//!   samples from `fit_skip` after the step until the transient is a twentieth of what it
//!   was there (weighted by the square of its size, as a fit of a logarithm must be).
//! - **access resistance** Ra = dV / I(0+), where I(0+) is that line taken back to the
//!   moment of the step, plus dI. The first samples are left out of the fit because they
//!   hold what the model does not: the pipette's and the amplifier's fast capacitance, and
//!   the amplifier's filter. The transient's peak sample is given too (`access_peak_mohm`),
//!   for comparison: with any fast capacitance uncompensated it reads low.
//! - **capacitance** from the transient's charge Q (the samples before the fit begins by
//!   the trapezium rule, the rest as the fitted exponential's area):
//!   Q = dV * Cm * (Rm / (Ra + Rm))^2, so Cm = Q / dV * (R / (R - Ra))^2.
//! - **noise**: the rms of the current just before each step about its own mean.
//!
//! Limits, plainly:
//!
//! - One pulse is not a measurement at whole-cell resistances: 5 mV on 500 megohms is 10 pA,
//!   about the noise of the recording. `Meter` averages the current of `average` pulses
//!   before measuring, which is what should be shown.
//! - Ra depends on where the step is taken to be in time: an error of one sample is a
//!   factor exp(dt / tau) (16% at 20 kHz and tau 0.33 ms). The step is taken to be at the
//!   first sample of the current on which the command channel is high, moved by
//!   `Settings.edge_offset` samples; what an amplifier's filter delays is not known here.
//! - With tau shorter than about two samples there is nothing to fit, and with the
//!   transient not over by the end of the step the steady current is not steady: `fit_ok`
//!   is then false and Ra, tau and the capacitance are not given (NaN).
//! - Mains hum does not average away when one of its harmonics is a multiple of the pulse's
//!   rate: it then adds the same few pA to every pulse of a window, and drifts slowly from
//!   window to window. Seen on the rig: 60 Hz mains, a 20 ms pulse (50 Hz), and the 300 Hz
//!   and 900 Hz harmonics (1.7 and 1.8 pA) moved the resistance of 25-pulse windows by up
//!   to 12% with stretches of 3 ms, and by 3% with the stretches of 5 ms used now. Where
//!   the mains is 50 Hz a period of 20 ms is the worst there is: every harmonic stands
//!   still against the pulse and the error does not even drift. If the resistance
//!   matters, choose a period whose rate shares no low harmonic with the mains (21 ms,
//!   say). Not tried on the rig.
//! - A seal (no cell: tens of gigohms, femtoamps) gives a resistance and no transient to
//!   fit; that is what `fit_ok` false with `ok` true looks like.

const std = @import("std");

pub const Settings = struct {
    /// Samples a second, of each channel.
    sample_rate: f64,
    /// pA for one count of the current channel, and mV at the cell for one count of the
    /// command channel.
    pa_per_count: f64,
    mv_per_count: f64,
    /// The least step of the command, in mV at the cell, that is taken for a pulse: under
    /// it, what moves the command channel is its noise.
    min_step_mv: f64 = 0.2,
    /// Samples after the step left out of the fit.
    fit_skip: usize = 3,
    /// Where the step is, in samples after the first sample on which the command is high.
    edge_offset: f64 = 0,
    /// The step goes down from the holding potential (a negative amplitude): the edge
    /// that begins it is the falling one. With half the period at each level the command
    /// alone cannot say which of its two edges begins the step; whoever plays it does.
    /// The step's mV and pA then come out negative, the holding current as it is, and the
    /// resistances, the capacitance and tau the same as for the step upwards.
    negative: bool = false,
};

pub const Result = struct {
    /// A step was found and the current rose with it: the resistance means something.
    ok: bool = false,
    /// The transient could be fitted: tau, the access resistance and the capacitance too.
    fit_ok: bool = false,
    /// Pulses averaged.
    pulses: usize = 0,
    /// The step of the command, mV at the cell, and how long it lasts, in samples.
    step_mv: f64 = 0,
    step_samples: usize = 0,
    holding_pa: f64 = 0,
    /// The steady current of the step above the holding current.
    step_pa: f64 = 0,
    /// dV / dI: Ra + Rm, megohms.
    resistance_mohm: f64 = std.math.nan(f64),
    tau_ms: f64 = std.math.nan(f64),
    /// From the fitted transient taken back to the step.
    access_mohm: f64 = std.math.nan(f64),
    /// From the largest sample of the transient: low when fast capacitance adds to it.
    access_peak_mohm: f64 = std.math.nan(f64),
    /// From the transient's charge, pF.
    capacitance_pf: f64 = std.math.nan(f64),
    /// rms of the current before the step, pA: of single pulses (`Meter`), or of the
    /// waveform given (`analyse`).
    noise_pa: f64 = 0,
    /// Samples the fit used.
    fit_points: usize = 0,
};

/// Measures one period: `current` (pA) and `command` (mV at the cell), of one length, the
/// edge that begins the step at sample `pre` (the first sample on which the command is at
/// the step's level): the rising edge, or with `s.negative` the falling one. The samples
/// before `pre` are the end of the time between steps.
pub fn analyse(current: []const f64, command: []const f64, pre: usize, s: Settings) Result {
    // A step downwards is measured as the step upwards it is the mirror of.
    var r = analyseUp(.{ .x = current, .sign = if (s.negative) -1 else 1 }, .{ .x = command, .sign = if (s.negative) -1 else 1 }, pre, s);
    if (s.negative) {
        r.step_mv = -r.step_mv;
        r.step_pa = -r.step_pa;
        r.holding_pa = -r.holding_pa;
    }
    return r;
}

/// A waveform, or its mirror image about 0.
const Signed = struct {
    x: []const f64,
    sign: f64,

    fn at(self: Signed, i: usize) f64 {
        return self.sign * self.x[i];
    }
    fn meanOf(self: Signed, from: usize, n: usize) f64 {
        return self.sign * mean(self.x[from..][0..n]);
    }
};

fn analyseUp(current: Signed, command: Signed, pre: usize, s: Settings) Result {
    var r: Result = .{ .pulses = 1 };
    const n = current.x.len;
    if (command.x.len != n or pre < 4 or pre + 8 > n) return r;
    var lo = command.at(0);
    var hi = command.at(0);
    for (0..n) |i| {
        lo = @min(lo, command.at(i));
        hi = @max(hi, command.at(i));
    }
    const mid = (lo + hi) / 2;
    if (!(command.at(pre) >= mid and command.at(pre - 1) < mid)) return r;
    var high: usize = 0;
    while (pre + high < n and command.at(pre + high) >= mid) high += 1;
    r.step_samples = high;
    if (high < 8) return r;

    // Before the step: all of it but the two samples next to the edge. The end of the
    // step: its second half (at most 1024 samples), again but the last two. Long
    // stretches, because what disturbs the step's few pA is hum, not white noise: see
    // the limits above.
    const base = current.x[0 .. pre - 2];
    const steady_n = @min(1024, high / 2) - 2;
    const steady_at = pre + high - 2 - steady_n;
    r.holding_pa = current.meanOf(0, pre - 2);
    r.noise_pa = rms(base, mean(base));
    r.step_pa = current.meanOf(steady_at, steady_n) - r.holding_pa;
    r.step_mv = command.meanOf(steady_at, steady_n) - command.meanOf(0, pre - 2);
    // A square pulse: its two levels are nearly as far apart as the command ever goes. A
    // flat command's noise is not (a spike crosses the middle; the levels are one).
    if (!(r.step_mv >= s.min_step_mv) or !(r.step_mv >= 0.5 * (hi - lo))) return r;
    if (!(r.step_pa > 0)) return r;
    r.ok = true;
    r.resistance_mohm = r.step_mv / r.step_pa * 1000;

    // The transient: what is above the steady current, from the step on.
    const level = r.holding_pa + r.step_pa;
    const dt = 1 / s.sample_rate;
    var peak: f64 = 0;
    for (pre..pre + @min(20, steady_at - pre)) |i| peak = @max(peak, current.at(i) - level);
    if (peak + r.step_pa > 0) r.access_peak_mohm = r.step_mv / (peak + r.step_pa) * 1000;

    const k0 = s.fit_skip;
    if (pre + k0 + 3 > steady_at) return r;
    const y0 = current.at(pre + k0) - level;
    // Nothing above the noise to fit (a seal, or a transient gone within `fit_skip`).
    if (!(y0 > 4 * r.noise_pa / @sqrt(@as(f64, @floatFromInt(base.len))) and y0 > 0.02 * r.step_pa)) return r;
    var sw: f64 = 0;
    var sx: f64 = 0;
    var sy: f64 = 0;
    var sxx: f64 = 0;
    var sxy: f64 = 0;
    var points: usize = 0;
    var k = k0;
    while (pre + k < steady_at) : (k += 1) {
        const y = current.at(pre + k) - level;
        if (!(y > 0.05 * y0)) break;
        const w = y * y;
        const x: f64 = @floatFromInt(k);
        const ln = @log(y);
        sw += w;
        sx += w * x;
        sy += w * ln;
        sxx += w * x * x;
        sxy += w * x * ln;
        points += 1;
    }
    r.fit_points = points;
    const det = sw * sxx - sx * sx;
    if (points < 3 or !(det > 0)) return r;
    const slope = (sw * sxy - sx * sy) / det;
    const intercept = (sy - slope * sx) / sw;
    if (!(slope < 0)) return r;
    const tau = -dt / slope;
    // The transient at the step, and at the first fitted sample.
    const at_step = @exp(intercept + slope * s.edge_offset);
    const at_k0 = @exp(intercept + slope * @as(f64, @floatFromInt(k0)));
    const access = r.step_mv / (at_step + r.step_pa) * 1000;
    if (!(access > 0 and access < r.resistance_mohm)) return r;
    // Not over (five time constants) before the stretch taken as steady begins: the
    // steady current and the baseline are not what they are taken to be.
    if (5 * tau > @as(f64, @floatFromInt(steady_at - pre)) * dt) return r;

    // Charge, pA s = pC: the head by the trapezium rule, the tail as the fit's area.
    var q = at_k0 * tau;
    for (0..k0) |i| q += (current.at(pre + i) - level + current.at(pre + i + 1) - level) / 2 * dt;
    // A step before the first sample that shows it: that part too, from the fit's value at
    // the step to the first sample.
    if (s.edge_offset < 0) q += (at_step + current.at(pre) - level) / 2 * -s.edge_offset * dt;
    const share = r.resistance_mohm / (r.resistance_mohm - access);
    r.fit_ok = true;
    r.tau_ms = tau * 1000;
    r.access_mohm = access;
    r.capacitance_pf = q / r.step_mv * 1000 * share * share;
    return r;
}

fn mean(x: []const f64) f64 {
    var sum: f64 = 0;
    for (x) |v| sum += v;
    return sum / @as(f64, @floatFromInt(x.len));
}

fn rms(x: []const f64, about: f64) f64 {
    var sum: f64 = 0;
    for (x) |v| sum += (v - about) * (v - about);
    return @sqrt(sum / @as(f64, @floatFromInt(x.len)));
}

/// Takes the frames of a recording as they come, finds the pulses on the command channel,
/// and gives one `Result` for every `average` pulses, measured on their mean. It also
/// watches that every rising edge of the command is exactly one period after the last.
/// The durations of the step the display offers, in ms (the period is twice each).
pub const durations_ms = [_]f64{ 1, 2, 5, 10, 20, 50, 100, 200 };

/// A period of `ms` at `rate`, in samples; null if it cannot be played (not a whole,
/// even number of samples from 64 to `most`).
pub fn periodSamples(ms: f64, rate: f64, most: usize) ?usize {
    const points = @round(ms / 1000 * rate);
    if (!(points >= 64 and points <= @as(f64, @floatFromInt(most)))) return null;
    const n: usize = @intFromFloat(points);
    return if (n % 2 == 0) n else null;
}

/// The length, in samples, of the stretch that is played over and over so that the
/// period can be changed while it plays: a multiple of `period` and of as many of the
/// periods of `durations_ms` as fit in `most` samples, taken from the shortest up. Every
/// period that divides it starts in step with every other at each pass.
pub fn region(period: usize, rate: f64, most: usize) usize {
    var len = period;
    for (durations_ms) |d| {
        const q = periodSamples(2 * d, rate, most) orelse continue;
        const both = len / std.math.gcd(len, q) * q;
        if (both <= most) len = both;
    }
    return len;
}

test "region: at 20 kHz every offered period from 4 ms divides 400 ms; an odd one keeps what fits" {
    try testing.expectEqual(8000, region(400, 20_000, 16_384));
    for ([_]usize{ 80, 200, 400, 800, 2000, 4000, 8000 }) |q| try testing.expectEqual(0, 8000 % q);
    // 21 ms: with 4 and 10 ms it is 420 ms; nothing longer fits.
    try testing.expectEqual(8400, region(420, 20_000, 16_384));
    try testing.expectEqual(null, periodSamples(2, 20_000, 16_384));
    try testing.expectEqual(null, periodSamples(1000, 20_000, 16_384));
    try testing.expectEqual(400, periodSamples(20, 20_000, 16_384).?);
}

pub const Meter = struct {
    settings: Settings,
    /// Samples in a period of the pulse, and pulses in a window.
    period: usize,
    average: usize,
    /// Channels in a frame, and which of them are the current and the command.
    channels: usize,
    current_index: usize,
    command_index: usize,

    /// Samples kept before each edge (the baseline).
    pre: usize,
    /// Frames waiting, as counts: `len` of them, the first being frame `first` of the run.
    cur: []i16,
    cmd: []i16,
    len: usize = 0,
    first: u64 = 0,
    sum_cur: []f64,
    sum_cmd: []f64,
    /// Each pulse of the last window: its steady current above its own baseline, pA.
    pulse_pa: []f64,

    /// Over the whole run: rising edges seen, how many were not one period after the one
    /// before, and windows measured.
    edges: u64 = 0,
    misplaced: u64 = 0,
    windows: u64 = 0,
    last_edge: ?u64 = null,

    pub const Options = struct {
        settings: Settings,
        period: usize,
        average: usize = 25,
        channels: usize,
        current_index: usize,
        command_index: usize,
    };

    pub fn init(gpa: std.mem.Allocator, o: Options) !Meter {
        std.debug.assert(o.period >= 32 and o.average >= 1 and o.current_index < o.channels and o.command_index < o.channels);
        // A quarter of a period before each edge (half of the time between steps).
        const pre = @min(1024, o.period / 4);
        const room = (o.average + 2) * o.period;
        const cur = try gpa.alloc(i16, room);
        errdefer gpa.free(cur);
        const cmd = try gpa.alloc(i16, room);
        errdefer gpa.free(cmd);
        const sum_cur = try gpa.alloc(f64, o.period);
        errdefer gpa.free(sum_cur);
        const sum_cmd = try gpa.alloc(f64, o.period);
        errdefer gpa.free(sum_cmd);
        return .{
            .settings = o.settings,
            .period = o.period,
            .average = o.average,
            .channels = o.channels,
            .current_index = o.current_index,
            .command_index = o.command_index,
            .pre = pre,
            .cur = cur,
            .cmd = cmd,
            .sum_cur = sum_cur,
            .sum_cmd = sum_cmd,
            .pulse_pa = try gpa.alloc(f64, o.average),
        };
    }

    pub fn deinit(self: *Meter, gpa: std.mem.Allocator) void {
        gpa.free(self.cur);
        gpa.free(self.cmd);
        gpa.free(self.sum_cur);
        gpa.free(self.sum_cmd);
        gpa.free(self.pulse_pa);
    }

    /// Forgets the frames waiting and the run's counts: for a new run, numbered from 0.
    pub fn reset(self: *Meter) void {
        self.len = 0;
        self.first = 0;
        self.edges = 0;
        self.misplaced = 0;
        self.windows = 0;
        self.last_edge = null;
    }

    /// Takes `frames` (whole frames, channel after channel). `on_window` is called with
    /// each window that completes, in order. Allocates nothing.
    pub fn feed(self: *Meter, frames: []const i16, ctx: anytype, comptime on_window: fn (@TypeOf(ctx), *const Meter, *const Result) void) void {
        var rest = frames;
        while (rest.len >= self.channels) {
            const room = self.cur.len - self.len;
            const take = @min(room, rest.len / self.channels);
            for (0..take) |i| {
                self.cur[self.len + i] = rest[i * self.channels + self.current_index];
                self.cmd[self.len + i] = rest[i * self.channels + self.command_index];
            }
            self.len += take;
            rest = rest[take * self.channels ..];
            while (self.window()) |r| on_window(ctx, self, &r);
        }
    }

    /// A window, if the frames waiting hold one; they are then dropped up to the next.
    fn window(self: *Meter) ?Result {
        const need = (self.average + 1) * self.period + self.pre;
        if (self.len < need) return null;
        var lo = self.cmd[0];
        var hi = self.cmd[0];
        for (self.cmd[0..self.len]) |v| {
            lo = @min(lo, v);
            hi = @max(hi, v);
        }
        // No pulse on the command channel (it moves less than 8 counts): nothing to
        // measure in this stretch.
        if (@as(i32, hi) - lo < 8) {
            self.drop(self.len - self.pre);
            self.windows += 1;
            return .{};
        }
        const mid: i32 = @divFloor(@as(i32, lo) + hi, 2);
        const down = self.settings.negative;
        @memset(self.sum_cur, 0);
        @memset(self.sum_cmd, 0);
        var found: usize = 0;
        var noise2: f64 = 0;
        var last: usize = 0;
        var u = self.pre;
        while (u + self.period - self.pre <= self.len and found < self.average) : (u += 1) {
            // The edge that begins the step: up through the middle, or down through it.
            const begins = if (down) self.cmd[u - 1] > mid and self.cmd[u] <= mid else self.cmd[u - 1] < mid and self.cmd[u] >= mid;
            if (!begins) continue;
            const at = self.first + u;
            if (self.last_edge == null or at > self.last_edge.?) {
                if (self.last_edge) |e| {
                    if (at - e != self.period) self.misplaced += 1;
                }
                self.last_edge = at;
                self.edges += 1;
            }
            const seg_cur = self.cur[u - self.pre ..][0..self.period];
            const seg_cmd = self.cmd[u - self.pre ..][0..self.period];
            for (self.sum_cur, self.sum_cmd, seg_cur, seg_cmd) |*sc, *sm, c, m| {
                sc.* += @floatFromInt(c);
                sm.* += @floatFromInt(m);
            }
            // This pulse alone: its baseline's scatter, and its steady current.
            var b: f64 = 0;
            for (seg_cur[0 .. self.pre - 2]) |c| b += @floatFromInt(c);
            b /= @floatFromInt(self.pre - 2);
            var v2: f64 = 0;
            for (seg_cur[0 .. self.pre - 2]) |c| v2 += (@as(f64, @floatFromInt(c)) - b) * (@as(f64, @floatFromInt(c)) - b);
            noise2 += v2 / @as(f64, @floatFromInt(self.pre - 2));
            self.pulse_pa[found] = b; // completed below, once the step's length is known
            found += 1;
            last = u;
            // Nothing rises again within a quarter of a period.
            u += self.period / 4;
        }
        if (found < self.average) {
            // Edges are missing where there should be `average`: said, not papered over.
            self.misplaced += 1;
            self.drop(self.len - self.pre);
            self.windows += 1;
            return .{};
        }
        const n: f64 = @floatFromInt(found);
        for (self.sum_cur, self.sum_cmd) |*c, *m| {
            c.* = c.* / n * self.settings.pa_per_count;
            m.* = m.* / n * self.settings.mv_per_count;
        }
        var r = analyse(self.sum_cur, self.sum_cmd, self.pre, self.settings);
        r.pulses = found;
        r.noise_pa = @sqrt(noise2 / n) * self.settings.pa_per_count;
        self.windows += 1;
        // The next window's first pulse begins `pre` before the edge after the last used.
        self.drop(last + self.period - self.pre - 1);
        return r;
    }

    fn drop(self: *Meter, n: usize) void {
        const k = @min(n, self.len);
        std.mem.copyForwards(i16, self.cur[0 .. self.len - k], self.cur[k..self.len]);
        std.mem.copyForwards(i16, self.cmd[0 .. self.len - k], self.cmd[k..self.len]);
        self.len -= k;
        self.first += k;
    }
};

// --- tests -----------------------------------------------------------------------------

const testing = std.testing;
const gaussian = @import("ced1401_fake.zig").gaussian;

/// A model cell clamped to a square pulse, sampled as the rig samples it: the current in
/// counts of a +-5 V ADC at `pa_per_v`, the command in counts at `mv_per_v`.
const Synth = struct {
    ra: f64 = 10,
    rm: f64 = 500,
    cm: f64 = 33,
    step_mv: f64 = 5,
    holding_pa: f64 = 0,
    noise_pa: f64 = 0,
    rate: f64 = 20_000,
    period: usize = 400,
    /// The step happens this fraction of a sample before the first sample that shows it.
    lead: f64 = 0,
    pa_per_v: f64 = 2000,
    mv_per_v: f64 = 20,
    /// The first pulse's rising edge.
    first_edge: usize = 137,

    const v_per_count = 5.0 / 32768.0;

    fn settings(self: *const Synth) Settings {
        return .{ .sample_rate = self.rate, .pa_per_count = v_per_count * self.pa_per_v, .mv_per_count = v_per_count * self.mv_per_v, .edge_offset = -self.lead, .negative = self.step_mv < 0 };
    }

    /// Frame `i`: current and command, in counts.
    fn frame(self: *const Synth, i: usize) [2]i16 {
        const tau = self.cm * 1e-12 * (self.ra * self.rm / (self.ra + self.rm)) * 1e6;
        const dt = 1 / self.rate;
        const half = self.period / 2;
        const phase = (i + self.period - self.first_edge % self.period) % self.period;
        const up = phase < half;
        // Since the last edge, of either sign (the one before has died away: tau << half).
        const since = (@as(f64, @floatFromInt(if (up) phase else phase - half)) + self.lead) * dt;
        const jump = self.step_mv * (1 / self.ra - 1 / (self.ra + self.rm)) * 1000 * @exp(-since / tau);
        var pa = self.holding_pa + (if (up) self.step_mv / (self.ra + self.rm) * 1000 + jump else -jump);
        if (i < self.first_edge) pa = self.holding_pa;
        pa += self.noise_pa * gaussian(i);
        const high = up and i >= self.first_edge;
        return .{
            @intFromFloat(std.math.clamp(@round(pa / self.pa_per_v / v_per_count), -32768, 32767)),
            @intFromFloat(@round(if (high) self.step_mv / self.mv_per_v / v_per_count else 0)),
        };
    }
};

const Collected = struct {
    results: [160]Result = undefined,
    n: usize = 0,

    fn add(self: *Collected, meter: *const Meter, r: *const Result) void {
        _ = meter;
        self.results[self.n] = r.*;
        self.n += 1;
    }
};

fn run(synth: Synth, frames: usize, average: usize, out: *Collected) !Meter {
    var meter = try Meter.init(testing.allocator, .{ .settings = synth.settings(), .period = synth.period, .average = average, .channels = 2, .current_index = 0, .command_index = 1 });
    errdefer meter.deinit(testing.allocator);
    // In pieces of odd sizes, as fetches come.
    var buf: [2 * 419]i16 = undefined;
    var i: usize = 0;
    while (i < frames) {
        const n = @min(buf.len / 2 - i % 7, frames - i);
        for (0..n) |k| {
            const f = synth.frame(i + k);
            buf[2 * k] = f[0];
            buf[2 * k + 1] = f[1];
        }
        meter.feed(buf[0 .. 2 * n], out, Collected.add);
        i += n;
    }
    return meter;
}

test "a noiseless model cell: resistance, access, capacitance and tau as they were put in" {
    const cells = [_]Synth{
        .{}, // the rig's model cell, about
        .{ .ra = 20, .rm = 200, .cm = 40, .holding_pa = -150 },
        .{ .ra = 5, .rm = 1000, .cm = 30, .step_mv = 10 },
        .{ .ra = 15, .rm = 100, .cm = 50, .rate = 50_000, .period = 1000 },
    };
    for (cells) |cell| {
        var got: Collected = .{};
        var meter = try run(cell, 30 * cell.period, 25, &got);
        defer meter.deinit(testing.allocator);
        try testing.expectEqual(1, got.n);
        const r = got.results[0];
        errdefer std.debug.print("{any}\n", .{r});
        try testing.expect(r.ok and r.fit_ok);
        try testing.expectEqual(25, r.pulses);
        try testing.expectEqual(cell.period / 2, r.step_samples);
        // The step is the DAC's nearest count: within a count's worth (0.003 mV).
        try testing.expectApproxEqAbs(cell.step_mv, r.step_mv, 0.004);
        try testing.expectApproxEqAbs(cell.holding_pa, r.holding_pa, 0.2);
        // Counts are 0.3 pA; a 10 pA step read to a count is 1.5% at worst.
        try testing.expectApproxEqRel(cell.ra + cell.rm, r.resistance_mohm, 0.02);
        const tau_ms = cell.cm * 1e-12 * (cell.ra * cell.rm / (cell.ra + cell.rm)) * 1e6 * 1000;
        try testing.expectApproxEqRel(tau_ms, r.tau_ms, 0.01);
        try testing.expectApproxEqRel(cell.ra, r.access_mohm, 0.02);
        try testing.expectApproxEqRel(cell.cm, r.capacitance_pf, 0.03);
        // With nothing but the model in the current, the peak is as good.
        try testing.expectApproxEqRel(cell.ra, r.access_peak_mohm, 0.01);
        try testing.expectEqual(0, meter.misplaced);
        try testing.expectEqual(25, meter.edges);
    }
}

test "noise as on the rig: one pulse says nothing, 25 averaged are within a few percent" {
    const cell: Synth = .{ .ra = 10, .rm = 505, .cm = 34, .noise_pa = 10 };
    var got: Collected = .{};
    var meter = try run(cell, 1_200_000, 25, &got);
    defer meter.deinit(testing.allocator);
    // 60 s of 20 ms periods: 3000 pulses, 119 or 120 windows of 25.
    try testing.expect(got.n >= 119 and got.n <= 120);
    try testing.expectEqual(0, meter.misplaced);
    var r_lo: f64 = 1e9;
    var r_hi: f64 = 0;
    var r_sum: f64 = 0;
    var ra_sum: f64 = 0;
    var ra_lo: f64 = 1e9;
    var ra_hi: f64 = 0;
    var cm_sum: f64 = 0;
    var cm_lo: f64 = 1e9;
    var cm_hi: f64 = 0;
    for (got.results[0..got.n]) |r| {
        try testing.expect(r.ok and r.fit_ok);
        // The noise is found again (single pulses' baselines).
        try testing.expectApproxEqRel(10.0, r.noise_pa, 0.1);
        r_lo = @min(r_lo, r.resistance_mohm);
        r_hi = @max(r_hi, r.resistance_mohm);
        r_sum += r.resistance_mohm;
        ra_sum += r.access_mohm;
        ra_lo = @min(ra_lo, r.access_mohm);
        ra_hi = @max(ra_hi, r.access_mohm);
        cm_sum += r.capacitance_pf;
        cm_lo = @min(cm_lo, r.capacitance_pf);
        cm_hi = @max(cm_hi, r.capacitance_pf);
    }
    const n: f64 = @floatFromInt(got.n);
    // The step is 9.7 pA and each window's two means carry about 0.26 pA of noise: 4% a
    // window (one sd), so every window within 15% and the mean of 120 within 2%.
    try testing.expectApproxEqRel(515.0, r_sum / n, 0.02);
    try testing.expect(r_lo > 515.0 * 0.85 and r_hi < 515.0 * 1.15);
    // The transient is thousands of pA: access and capacitance barely feel the noise.
    try testing.expectApproxEqRel(10.0, ra_sum / n, 0.02);
    try testing.expect(ra_lo > 9.5 and ra_hi < 10.5);
    try testing.expectApproxEqRel(34.0, cm_sum / n, 0.03);
    try testing.expect(cm_lo > 32 and cm_hi < 36);

    // One pulse alone: the resistance is anything.
    var single: Collected = .{};
    var m1 = try run(cell, 40 * 400, 1, &single);
    defer m1.deinit(testing.allocator);
    var wild: usize = 0;
    for (single.results[0..single.n]) |r| {
        if (!r.ok or @abs(r.resistance_mohm - 515) > 0.1 * 515) wild += 1;
    }
    try testing.expect(single.n >= 37 and wild > single.n / 3);
}

test "where the step is taken to be matters to the access resistance, and to nothing else" {
    // The step half a sample before the first sample that shows it. Told so, the answer
    // is right; not told, the access reads exp(0.5 dt / tau) too high (8% here).
    const cell: Synth = .{ .lead = 0.5 };
    var got: Collected = .{};
    var meter = try run(cell, 30 * 400, 25, &got);
    defer meter.deinit(testing.allocator);
    try testing.expectApproxEqRel(10.0, got.results[0].access_mohm, 0.02);

    var untold = try Meter.init(testing.allocator, .{ .settings = cell.settings(), .period = 400, .channels = 2, .current_index = 0, .command_index = 1 });
    defer untold.deinit(testing.allocator);
    untold.settings.edge_offset = 0;
    var frames: [2 * 30 * 400]i16 = undefined;
    for (0..30 * 400) |i| {
        const f = cell.frame(i);
        frames[2 * i] = f[0];
        frames[2 * i + 1] = f[1];
    }
    var other: Collected = .{};
    untold.feed(&frames, &other, Collected.add);
    const tau = 33e-12 * (10.0 * 500.0 / 510.0) * 1e6;
    try testing.expectApproxEqRel(10.0 * @exp(0.5 / 20_000.0 / tau), other.results[0].access_mohm, 0.02);
    try testing.expectApproxEqRel(got.results[0].resistance_mohm, other.results[0].resistance_mohm, 1e-9);
    try testing.expectApproxEqRel(got.results[0].tau_ms, other.results[0].tau_ms, 1e-9);
    try testing.expectApproxEqRel(33.0, got.results[0].capacitance_pf, 0.03);
    // Not told, the charge of that half sample is missed: the capacitance reads 7% low.
    try testing.expectApproxEqRel(33.0 * 0.93, other.results[0].capacitance_pf, 0.02);
}

test "fast capacitance in the first samples: the peak reads low, the fit does not" {
    // 3 pF more that charges within a sample: all of its charge in the first sample.
    const cell: Synth = .{};
    var cur: [400]f64 = undefined;
    var cmd: [400]f64 = undefined;
    const s = cell.settings();
    const shifted: Synth = .{ .first_edge = 64 };
    for (0..400) |i| {
        const f = shifted.frame(i + 400);
        cur[i] = @as(f64, @floatFromInt(f[0])) * s.pa_per_count;
        cmd[i] = @as(f64, @floatFromInt(f[1])) * s.mv_per_count;
    }
    // 3 pF * 5 mV = 15 fC in one 50 us sample: 300 pA more on the peak sample.
    cur[64] += 300;
    const r = analyse(&cur, &cmd, 64, s);
    try testing.expect(r.fit_ok);
    try testing.expectApproxEqRel(10.0, r.access_mohm, 0.02);
    try testing.expect(r.access_peak_mohm < 6.5);
    // The charge counts the extra: 33 pF and half of the 3 pF spike's trapezium.
    try testing.expectApproxEqRel(33.0, r.capacitance_pf, 0.08);
}

test "a transient not over within the step is not fitted" {
    // tau 1.8 ms and a step of 10 ms: the last quarter of the step is not steady yet.
    const cell: Synth = .{ .ra = 20, .rm = 200, .cm = 100 };
    var got: Collected = .{};
    var meter = try run(cell, 30 * 400, 25, &got);
    defer meter.deinit(testing.allocator);
    try testing.expect(got.results[0].ok and !got.results[0].fit_ok);
    try testing.expect(std.math.isNan(got.results[0].access_mohm) and std.math.isNan(got.results[0].capacitance_pf));
}

test "a flat command with noise on it is not a pulse" {
    // The pulse switched off, as the rig's command channel then reads: around -13 counts,
    // a few counts of noise, now and then a spike of ten. Nothing is measured from it.
    var meter = try Meter.init(testing.allocator, .{ .settings = (Synth{}).settings(), .period = 400, .channels = 2, .current_index = 0, .command_index = 1 });
    defer meter.deinit(testing.allocator);
    var got: Collected = .{};
    var frames: [2 * 4000]i16 = undefined;
    var i: usize = 0;
    while (i < 120_000) : (i += 4000) {
        for (0..4000) |k| {
            const n = i + k;
            frames[2 * k] = @intFromFloat(@round(-6 + 30 * gaussian(n)));
            frames[2 * k + 1] = @intFromFloat(@round(-13 + 2.5 * gaussian(n + 1_000_000) + @as(f64, if (n % 397 == 0) 10 else 0)));
        }
        meter.feed(&frames, &got, Collected.add);
    }
    try testing.expect(got.n >= 5);
    for (got.results[0..got.n]) |r| try testing.expect(!r.ok and !r.fit_ok);
    // A step under the least that is a pulse (0.1 mV at 20 mV/V is 33 counts): not one.
    const tiny: Synth = .{ .step_mv = 0.1 };
    got = .{};
    var m2 = try run(tiny, 30 * 400, 25, &got);
    defer m2.deinit(testing.allocator);
    try testing.expect(!got.results[0].ok);
}

test "no pulse, a seal, and a command that misses a beat" {
    // No pulse on the command: windows with nothing in them, and no edge counted.
    var flat: Synth = .{ .step_mv = 0 };
    var got: Collected = .{};
    var meter = try run(flat, 60 * 400, 25, &got);
    try testing.expect(got.n >= 1);
    for (got.results[0..got.n]) |r| try testing.expect(!r.ok and !r.fit_ok);
    try testing.expectEqual(0, meter.edges);
    meter.deinit(testing.allocator);

    // A seal: 20 gigohms and nothing to fit. The resistance is given, the rest is not.
    flat = .{ .ra = 0.001, .rm = 20_000, .cm = 0.001, .step_mv = 10, .pa_per_v = 20 };
    got = .{};
    meter = try run(flat, 30 * 400, 25, &got);
    try testing.expectEqual(1, got.n);
    try testing.expect(got.results[0].ok and !got.results[0].fit_ok);
    try testing.expectApproxEqRel(20_000.0, got.results[0].resistance_mohm, 0.05);
    try testing.expect(std.math.isNan(got.results[0].access_mohm));
    meter.deinit(testing.allocator);

    // A pulse one sample late, once: counted as misplaced (twice: late, then early).
    const cell: Synth = .{};
    meter = try Meter.init(testing.allocator, .{ .settings = cell.settings(), .period = 400, .channels = 2, .current_index = 0, .command_index = 1 });
    defer meter.deinit(testing.allocator);
    got = .{};
    var frames: [2 * 60 * 400]i16 = undefined;
    for (0..60 * 400) |i| {
        // From frame 4000 to 4400 everything is a sample late.
        const f = cell.frame(if (i >= 4000 and i < 4400) i - 1 else i);
        frames[2 * i] = f[0];
        frames[2 * i + 1] = f[1];
    }
    meter.feed(&frames, &got, Collected.add);
    try testing.expectEqual(2, got.n);
    try testing.expectEqual(2, meter.misplaced);
}

test "a step downwards: the same cell reads the same, with the step's mV and pA negative and the holding current as it is" {
    const cells = [_]Synth{
        .{},
        .{ .ra = 20, .rm = 200, .cm = 40, .holding_pa = -150 },
        .{ .ra = 5, .rm = 1000, .cm = 30, .step_mv = 10, .holding_pa = 40 },
        .{ .lead = 0.5 },
        .{ .step_mv = 1 },
        .{ .noise_pa = 3 },
    };
    for (cells) |up| {
        var down = up;
        down.step_mv = -up.step_mv;
        var got_up: Collected = .{};
        var got_down: Collected = .{};
        var m_up = try run(up, 30 * up.period, 25, &got_up);
        defer m_up.deinit(testing.allocator);
        var m_down = try run(down, 30 * down.period, 25, &got_down);
        defer m_down.deinit(testing.allocator);
        try testing.expectEqual(1, got_down.n);
        const p = got_up.results[0];
        const n = got_down.results[0];
        errdefer std.debug.print("up {any}\ndown {any}\n", .{ p, n });
        try testing.expect(n.ok and n.fit_ok and p.ok and p.fit_ok);
        try testing.expectEqual(25, n.pulses);
        try testing.expectEqual(down.period / 2, n.step_samples);
        // The signs: of the step and its current, as they are; of the resistances, positive.
        try testing.expectApproxEqAbs(down.step_mv, n.step_mv, 0.004);
        try testing.expect(n.step_pa < 0 and n.resistance_mohm > 0 and n.access_mohm > 0 and n.capacitance_pf > 0 and n.tau_ms > 0);
        try testing.expectApproxEqAbs(-p.step_pa, n.step_pa, @as(f64, if (up.noise_pa > 0) 0.6 else 0.35));
        try testing.expectApproxEqAbs(down.holding_pa, n.holding_pa, 0.3);
        // The same as upwards: the model is linear, and what differs is the counts'
        // rounding (and, with noise, the noise, which is the same sequence here).
        const tol: f64 = if (up.noise_pa > 0) 0.05 else 0.02;
        try testing.expectApproxEqRel(p.resistance_mohm, n.resistance_mohm, tol);
        try testing.expectApproxEqRel(p.access_mohm, n.access_mohm, tol);
        try testing.expectApproxEqRel(p.capacitance_pf, n.capacitance_pf, tol);
        try testing.expectApproxEqRel(p.tau_ms, n.tau_ms, tol);
        try testing.expectApproxEqRel(p.access_peak_mohm, n.access_peak_mohm, tol);
        try testing.expectApproxEqRel(up.ra + up.rm, n.resistance_mohm, @as(f64, if (up.step_mv == 1 or up.noise_pa > 0) 0.08 else 0.02));
        // Every edge that begins a step, one period after the last.
        try testing.expectEqual(0, m_down.misplaced);
        try testing.expectEqual(25, m_down.edges);
    }
}

test "a step downwards not said to be one is not measured as a step upwards half a period late" {
    // With half the period at each level, the rising edge of a negative pulse is its end.
    // Taken for a beginning (what happened before `negative`), the resistance came out
    // right and the holding current wrong by the step's current: here 9.8 pA.
    var cell: Synth = .{ .step_mv = -5, .holding_pa = 20 };
    var told: Collected = .{};
    var m1 = try run(cell, 30 * cell.period, 25, &told);
    defer m1.deinit(testing.allocator);
    try testing.expectApproxEqAbs(20, told.results[0].holding_pa, 0.3);
    try testing.expectApproxEqAbs(-5, told.results[0].step_mv, 0.004);
    var meter = try Meter.init(testing.allocator, .{ .settings = cell.settings(), .period = 400, .channels = 2, .current_index = 0, .command_index = 1 });
    defer meter.deinit(testing.allocator);
    meter.settings.negative = false;
    var untold: Collected = .{};
    var buf: [2 * 400]i16 = undefined;
    for (0..30) |blk| {
        for (0..400) |k| {
            const f = cell.frame(blk * 400 + k);
            buf[2 * k] = f[0];
            buf[2 * k + 1] = f[1];
        }
        meter.feed(&buf, &untold, Collected.add);
    }
    try testing.expect(untold.n >= 1 and untold.results[0].ok);
    try testing.expectApproxEqAbs(20 - 9.8, untold.results[0].holding_pa, 0.3);
    try testing.expectApproxEqAbs(5, untold.results[0].step_mv, 0.004);
}

test "the least step that is a pulse is 0.2 mV, of either sign" {
    for ([_]f64{ 0.1, -0.1, 0.3, -0.3 }) |mv| {
        // 0.3 mV at 20 mV/V is 98 counts; at 0.1 mV, 33: both move the command channel.
        var cell: Synth = .{ .step_mv = mv, .rm = 20, .ra = 5 };
        var got: Collected = .{};
        var meter = try run(cell, 30 * cell.period, 25, &got);
        defer meter.deinit(testing.allocator);
        try testing.expectEqual(1, got.n);
        try testing.expectEqual(@abs(mv) > 0.2, got.results[0].ok);
        try testing.expectApproxEqAbs(mv, got.results[0].step_mv, 0.004);
        _ = &cell;
    }
}
