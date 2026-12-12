//! Pure: typed Master-8 commands -> the keystroke strings the box takes, plus the limit checks
//! of the manual's Table 1. No I/O.
//!
//! Spaces are left out: the box ignores them (verified 2026-12-04), and fewer bytes is less to
//! go wrong. Time values are sent as the manual writes them: a decimal mantissa, ENTER, an
//! exponent of 0 (s), 3 (ms) or 6 (µs), ENTER.

const std = @import("std");

/// 1..8.
pub const Channel = u8;

pub const Mode = enum {
    off,
    free_run,
    train,
    trig,
    dc,
    gate,

    /// The front-panel key.
    pub fn key(m: Mode) u8 {
        return switch (m) {
            .off => 'O',
            .free_run => 'F',
            .train => 'N',
            .trig => 'G',
            .dc => 'C',
            .gate => 'T',
        };
    }

    /// The code the box prints for this mode in CHECK replies. OF, TR and TG were seen on
    /// the real box. FR, DC and GT are GUESSES until seen.
    pub fn code(m: Mode) []const u8 {
        return switch (m) {
            .off => "OF",
            .free_run => "FR",
            .train => "TR",
            .trig => "TG",
            .dc => "DC",
            .gate => "GT",
        };
    }

    pub fn fromCode(s: []const u8) ?Mode {
        for (std.enums.values(Mode)) |m| {
            if (std.mem.eql(u8, s, m.code())) return m;
        }
        return null;
    }
};

pub const Param = enum {
    duration,
    delay,
    interval,
    m,

    pub fn key(p: Param) u8 {
        return switch (p) {
            .duration => 'D',
            .delay => 'L',
            .interval => 'I',
            .m => 'M',
        };
    }

    pub fn fromKey(c: u8) ?Param {
        return switch (c) {
            'D' => .duration,
            'L' => .delay,
            'I' => .interval,
            'M' => .m,
            else => null,
        };
    }
};

/// A value as the box keeps and prints it: `m` × 10^`p` (seconds for times, a count for M).
/// The box prints `I4 1666. -5` for 16.66 ms: m = 1666, p = -5.
pub const Quantity = struct {
    m: u32,
    p: i8,

    /// null if not a whole number of nanoseconds or too large.
    pub fn toNanoseconds(q: Quantity) ?u64 {
        const shift: i32 = @as(i32, q.p) + 9;
        if (shift >= 0) {
            const f = std.math.powi(u64, 10, @intCast(shift)) catch return null;
            return std.math.mul(u64, q.m, f) catch null;
        }
        const d = std.math.powi(u64, 10, @intCast(-shift)) catch return null;
        if (q.m % d != 0) return null;
        return q.m / d;
    }

    pub fn toCount(q: Quantity) ?u64 {
        if (q.p < 0) {
            const d = std.math.powi(u64, 10, @intCast(-@as(i32, q.p))) catch return null;
            if (q.m % d != 0) return null;
            return q.m / d;
        }
        const f = std.math.powi(u64, 10, @intCast(q.p)) catch return null;
        return std.math.mul(u64, q.m, f) catch null;
    }
};

// ---------------------------------------------------------------- limits (Table 1)

pub const ns_per_us: u64 = 1_000;
pub const ns_per_ms: u64 = 1_000_000;
pub const ns_per_s: u64 = 1_000_000_000;

pub const limits = struct {
    pub const duration_min: u64 = 40 * ns_per_us;
    pub const delay_min: u64 = 100 * ns_per_us;
    pub const interval_min: u64 = 60 * ns_per_us;
    pub const time_max: u64 = 3999 * ns_per_s;
    pub const m_min: u32 = 1;
    /// The cp manual says 59,900; the SDK doc 59,990. Take the smaller.
    pub const m_max: u32 = 59_900;
    /// free-run and gate: Interval > Duration + 9 µs (else `Rc Err`).
    pub const free_run_gap: u64 = 9 * ns_per_us;
    /// train: Interval > Duration + 59 µs (else `Tc Err`).
    pub const train_gap: u64 = 59 * ns_per_us;
    /// A channel that triggers others: Interval > 500 µs (else `Cc Err`).
    pub const trigger_source_interval: u64 = 500 * ns_per_us;
    /// The box shows 4 mantissa digits.
    pub const max_digits = 4;
};

pub const Error = error{
    /// Channel not 1..8 (or GATE on a channel other than 1, 2).
    BadChannel,
    /// Outside Table 1.
    OutOfRange,
    /// Needs more than 4 significant digits, or finer than 1 µs. The box would round it.
    NotRepresentable,
};

/// The settings of one channel, for the cross-parameter checks. Times in ns; null = unset.
pub const Settings = struct {
    mode: Mode = .off,
    duration: ?u64 = null,
    delay: ?u64 = null,
    interval: ?u64 = null,
    m: ?u32 = null,
    /// It has internal connections to other channels.
    triggers_others: bool = false,
};

/// A rule broken, named as the box names it on its display: `<letter><channel> Err`.
pub const Violation = struct {
    /// D, L, I, M (a value out of range) or R, T, C (a cross-parameter rule).
    letter: u8,
    what: []const u8,
};

/// The first rule `s` breaks, or null. Unset values are not checked.
pub fn check(s: Settings) ?Violation {
    if (s.duration) |d| if (d < limits.duration_min or d > limits.time_max)
        return .{ .letter = 'D', .what = "duration must be 40 µs to 3999 s" };
    if (s.delay) |l| {
        if (l < limits.delay_min or l > limits.time_max)
            return .{ .letter = 'L', .what = "delay must be 100 µs to 3999 s" };
        if (s.duration) |d| if (l * 10_000 <= d)
            return .{ .letter = 'L', .what = "delay must be more than duration / 10,000" };
    }
    if (s.interval) |i| if (i < limits.interval_min or i > limits.time_max)
        return .{ .letter = 'I', .what = "interval must be 60 µs to 3999 s" };
    if (s.m) |m| if (m < limits.m_min or m > limits.m_max or (m > 9999 and m % 10 != 0))
        return .{ .letter = 'M', .what = "M must be 1 to 59,900 (a multiple of 10 above 9,999)" };

    if (s.interval) |i| if (s.duration) |d| switch (s.mode) {
        .free_run, .gate => if (i <= d + limits.free_run_gap)
            return .{ .letter = 'R', .what = "interval must be more than duration + 9 µs" },
        .train => if (i <= d + limits.train_gap)
            return .{ .letter = 'T', .what = "in TRAIN, interval must be more than duration + 59 µs" },
        else => {},
    };
    if (s.triggers_others) if (s.interval) |i| switch (s.mode) {
        .free_run, .train, .gate => if (i <= limits.trigger_source_interval)
            return .{ .letter = 'C', .what = "a channel that triggers others needs interval > 500 µs" },
        else => {},
    };
    return null;
}

// ---------------------------------------------------------------- keystrokes

/// A short keystroke string, kept by value.
pub const Keys = struct {
    buf: [32]u8 = undefined,
    len: u8 = 0,

    pub fn slice(k: *const Keys) []const u8 {
        return k.buf[0..k.len];
    }

    fn add(k: *Keys, s: []const u8) void {
        @memcpy(k.buf[k.len..][0..s.len], s);
        k.len += @intCast(s.len);
    }

    fn of(s: []const u8) Keys {
        var k: Keys = .{};
        k.add(s);
        return k;
    }
};

pub const check_all = "HAE";
pub const check_connections = "HXE";
pub const check_modes = "HE";
pub const echo_on = "B1E";
pub const echo_off = "B0E";
pub const clear_display = "Y";
/// OFF, ALL, ENTER: every channel of the current paradigm to OFF.
pub const all_off = "OAE";

fn digit(ch: Channel) Error!u8 {
    if (ch < 1 or ch > 8) return error.BadChannel;
    return '0' + ch;
}

pub fn checkChannel(ch: Channel) Error!Keys {
    return Keys.of(&.{ 'H', try digit(ch), 'E' });
}

pub fn setMode(ch: Channel, mode: Mode) Error!Keys {
    if (mode == .gate and ch > 2) return error.BadChannel; // GATE exists on channels 1, 2 only
    return Keys.of(&.{ mode.key(), try digit(ch), 'E' });
}

/// A single digit triggers the channel by hand (TRIG/TRAIN), or toggles DC.
pub fn trigger(ch: Channel) Error!Keys {
    return Keys.of(&.{try digit(ch)});
}

/// Internal link: a pulse on `src` triggers `dst`.
pub fn connect(src: Channel, dst: Channel) Error!Keys {
    return Keys.of(&.{ 'X', try digit(src), try digit(dst), 'E' });
}

/// `X X a b E`, the manual's form. (The key table also lists Z for DISCONNECT; untried.)
pub fn disconnect(src: Channel, dst: Channel) Error!Keys {
    return Keys.of(&.{ 'X', 'X', try digit(src), try digit(dst), 'E' });
}

/// Switch paradigm. Wait about 100 ms before the next command. Needs the user's confirmation.
pub fn paradigm(p: u8) Error!Keys {
    if (p < 1 or p > 8) return error.BadChannel;
    return Keys.of(&.{ 'A', '0' + p, 'E' });
}

/// Duration, delay or interval of `ch`, in nanoseconds.
pub fn setTime(param: Param, ch: Channel, ns: u64) Error!Keys {
    std.debug.assert(param != .m);
    const min = switch (param) {
        .duration => limits.duration_min,
        .delay => limits.delay_min,
        .interval => limits.interval_min,
        .m => unreachable,
    };
    if (ns < min or ns > limits.time_max) return error.OutOfRange;
    var k: Keys = .{};
    k.add(&.{ param.key(), try digit(ch) });
    var tmp: [16]u8 = undefined;
    const txt = try formatTime(ns, &tmp);
    k.add(txt.mantissa);
    k.add(&.{ 'E', txt.exponent, 'E' });
    return k;
}

/// M (pulses per train) of `ch`. Above 9,999 it goes as n/10 with exponent 1.
pub fn setM(ch: Channel, n: u32) Error!Keys {
    if (n < limits.m_min or n > limits.m_max) return error.OutOfRange;
    var k: Keys = .{};
    k.add(&.{ 'M', try digit(ch) });
    var tmp: [8]u8 = undefined;
    if (n <= 9999) {
        k.add(std.fmt.bufPrint(&tmp, "{d}", .{n}) catch unreachable);
        k.add("E0E");
    } else {
        if (n % 10 != 0) return error.NotRepresentable;
        k.add(std.fmt.bufPrint(&tmp, "{d}", .{n / 10}) catch unreachable);
        k.add("E1E");
    }
    return k;
}

pub const TimeText = struct {
    mantissa: []const u8,
    /// '0' (s), '3' (ms) or '6' (µs).
    exponent: u8,
};

/// Picks the largest unit in which the value is at least 1, writes it exactly with at most 4
/// significant digits, or fails rather than let the box round it.
pub fn formatTime(ns: u64, buf: []u8) Error!TimeText {
    if (ns == 0) return error.OutOfRange;
    const unit: u64, const exponent: u8, const frac_width: u8 =
        if (ns >= ns_per_s) .{ ns_per_s, '0', 9 } else if (ns >= ns_per_ms) .{ ns_per_ms, '3', 6 } else .{ ns_per_us, '6', 3 };
    const whole = ns / unit;
    var frac = ns % unit;
    var width = frac_width;
    if (exponent == '6' and frac != 0) return error.NotRepresentable; // finer than 1 µs
    while (width > 0 and frac % 10 == 0) : (width -= 1) frac /= 10;
    if (frac == 0) width = 0;

    const whole_digits = std.fmt.count("{d}", .{whole});
    if (whole_digits + width > limits.max_digits) return error.NotRepresentable;
    const s = if (width == 0)
        std.fmt.bufPrint(buf, "{d}", .{whole}) catch return error.NotRepresentable
    else
        std.fmt.bufPrint(buf, "{d}.{d:0>[2]}", .{ whole, frac, width }) catch return error.NotRepresentable;
    return .{ .mantissa = s, .exponent = exponent };
}

/// `2ms`, `500us`, `500µs`, `1.5s`, `40 us` -> nanoseconds. Exact decimal arithmetic.
pub fn parseTime(text: []const u8) error{BadTime}!u64 {
    const s = std.mem.trim(u8, text, " ");
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    const num = s[0..i];
    const unit = std.mem.trim(u8, s[i..], " ");
    const scale: u64 = if (std.mem.eql(u8, unit, "s"))
        ns_per_s
    else if (std.mem.eql(u8, unit, "ms"))
        ns_per_ms
    else if (std.mem.eql(u8, unit, "us") or std.mem.eql(u8, unit, "µs"))
        ns_per_us
    else
        return error.BadTime;
    if (num.len == 0) return error.BadTime;

    var whole: u64 = 0;
    var frac: u64 = 0;
    var frac_scale: u64 = 1;
    var point = false;
    for (num) |c| {
        if (c == '.') {
            if (point) return error.BadTime;
            point = true;
            continue;
        }
        const d = c - '0';
        if (point) {
            frac = frac * 10 + d;
            frac_scale *= 10;
            if (frac_scale > ns_per_s) return error.BadTime;
        } else {
            whole = std.math.add(u64, std.math.mul(u64, whole, 10) catch return error.BadTime, d) catch return error.BadTime;
        }
    }
    const w = std.math.mul(u64, whole, scale) catch return error.BadTime;
    const f = frac * scale;
    if (f % frac_scale != 0) return error.BadTime; // below 1 ns
    return w + f / frac_scale;
}

/// Nanoseconds for people: `2 ms`, `16.66 ms`, `100 us`, `1.5 s`.
pub fn formatNs(ns: u64, buf: []u8) []const u8 {
    const unit: u64, const name: []const u8 =
        if (ns >= ns_per_s) .{ ns_per_s, "s" } else if (ns >= ns_per_ms) .{ ns_per_ms, "ms" } else if (ns >= ns_per_us) .{ ns_per_us, "us" } else .{ 1, "ns" };
    const whole = ns / unit;
    var frac = ns % unit;
    var width: u8 = switch (unit) {
        ns_per_s => 9,
        ns_per_ms => 6,
        ns_per_us => 3,
        else => 0,
    };
    while (width > 0 and frac % 10 == 0) : (width -= 1) frac /= 10;
    if (frac == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ whole, name }) catch "?";
    return std.fmt.bufPrint(buf, "{[0]d}.{[1]d:0>[2]} {[3]s}", .{ whole, frac, width, name }) catch "?";
}

// ---------------------------------------------------------------- tests

test "parse and format times" {
    try testing.expectEqual(@as(u64, 2 * ns_per_ms), try parseTime("2ms"));
    try testing.expectEqual(@as(u64, 500 * ns_per_us), try parseTime("500 us"));
    try testing.expectEqual(@as(u64, 1_500 * ns_per_ms), try parseTime("1.5s"));
    try testing.expectEqual(@as(u64, 16_660 * ns_per_us), try parseTime("16.66ms"));
    try testing.expectError(error.BadTime, parseTime("2"));
    try testing.expectError(error.BadTime, parseTime("2 min"));
    var b: [32]u8 = undefined;
    try testing.expectEqualStrings("16.66 ms", formatNs(16_660 * ns_per_us, &b));
    try testing.expectEqualStrings("100 us", formatNs(100 * ns_per_us, &b));
    try testing.expectEqualStrings("1.5 s", formatNs(1_500 * ns_per_ms, &b));
}

const testing = std.testing;

fn expectKeys(expected: []const u8, got: Error!Keys) !void {
    const k = try got;
    try testing.expectEqualStrings(expected, k.slice());
}

test "manual examples" {
    try expectKeys("F3E", setMode(3, .free_run));
    try expectKeys("D21.4E3E", setTime(.duration, 2, 1_400_000)); // D 2 1.4 E 3 E
    try expectKeys("I12E0E", setTime(.interval, 1, 2 * ns_per_s)); // I 1 2 E 0 E
    try expectKeys("8", trigger(8));
    try expectKeys("X25E", connect(2, 5));
    try expectKeys("XX25E", disconnect(2, 5));
    try expectKeys("A3E", paradigm(3));
    try expectKeys("H7E", checkChannel(7));
    try testing.expectEqualStrings("OAE", all_off);
}

test "time formatting picks the unit and stays exact" {
    var b: [16]u8 = undefined;
    const cases = .{
        .{ 250 * ns_per_ms, "250", '3' },
        .{ 40 * ns_per_us, "40", '6' },
        .{ 16_660 * ns_per_us, "16.66", '3' },
        .{ 1_500 * ns_per_ms, "1.5", '0' },
        .{ 3999 * ns_per_s, "3999", '0' },
        .{ 999 * ns_per_us, "999", '6' },
    };
    inline for (cases) |c| {
        const r = try formatTime(c[0], &b);
        try testing.expectEqualStrings(c[1], r.mantissa);
        try testing.expectEqual(@as(u8, c[2]), r.exponent);
    }
    try testing.expectError(error.NotRepresentable, formatTime(1_234_500, &b)); // 1.2345 ms: 5 digits
    try testing.expectError(error.NotRepresentable, formatTime(40_500, &b)); // 40.5 µs
}

test "limits" {
    try testing.expectError(error.OutOfRange, setTime(.duration, 1, 39 * ns_per_us));
    try testing.expectError(error.OutOfRange, setTime(.delay, 1, 99 * ns_per_us));
    try testing.expectError(error.OutOfRange, setTime(.interval, 1, 4000 * ns_per_s));
    try testing.expectError(error.BadChannel, setMode(9, .trig));
    try testing.expectError(error.BadChannel, setMode(3, .gate));
    try expectKeys("T2E", setMode(2, .gate));
    try expectKeys("M7400E0E", setM(7, 400));
    try expectKeys("M75990E1E", setM(7, 59_900));
    try testing.expectError(error.NotRepresentable, setM(7, 12_345));
    try testing.expectError(error.OutOfRange, setM(7, 0));
}

test "cross-parameter rules" {
    try testing.expect(check(.{ .mode = .free_run, .duration = 100 * ns_per_us, .interval = 109 * ns_per_us }).?.letter == 'R');
    try testing.expect(check(.{ .mode = .free_run, .duration = 100 * ns_per_us, .interval = 110 * ns_per_us }) == null);
    try testing.expect(check(.{ .mode = .train, .duration = 8 * ns_per_ms, .interval = 8 * ns_per_ms + 59 * ns_per_us }).?.letter == 'T');
    try testing.expect(check(.{ .mode = .train, .duration = 8 * ns_per_ms, .interval = 50 * ns_per_ms, .m = 400 }) == null);
    try testing.expect(check(.{ .mode = .free_run, .duration = 100 * ns_per_us, .interval = 400 * ns_per_us, .triggers_others = true }).?.letter == 'C');
    try testing.expect(check(.{ .mode = .trig, .duration = 10 * ns_per_us }).?.letter == 'D');
}

test "quantity" {
    const q: Quantity = .{ .m = 1666, .p = -5 }; // I4 1666. -5
    try testing.expectEqual(@as(?u64, 16_660_000), q.toNanoseconds());
    try testing.expectEqual(@as(?u64, 1000), (Quantity{ .m = 1000, .p = 0 }).toCount());
    try testing.expectEqual(@as(?u64, 59_900), (Quantity{ .m = 5990, .p = 1 }).toCount());
    try testing.expectEqual(Mode.trig, Mode.fromCode("TG").?);
}
