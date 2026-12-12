//! A protocol: what a 1401's DAC 0 plays through the amplifier's command input, sweep
//! after sweep, while sampling goes on without a gap. The first kind is `steps`: a family
//! of voltage steps, one level a sweep.
//!
//! A protocol is a small TOML file of its own, one protocol a file, in the protocols
//! folder (`~/dimna-protocols/`, or the config's top-level `protocol_dir`). It holds only
//! what to play, in mV at the cell and in ms, so that the same file serves another rig:
//!
//!   name = "IV steps"       # what the window calls it (optional: the file's name)
//!   kind = "steps"
//!   first_mv = -10          # the first sweep's step, at the cell, from the holding potential
//!   step_mv = 2             # each sweep's step is this much more than the one before
//!   count = 11              # how many levels
//!   pre_ms = 20             # before the step, at the holding potential
//!   step_ms = 100           # the step
//!   post_ms = 80            # after it (optional: 0)
//!   interval_ms = 500       # from one sweep's start to the next's
//!   repeats = 1             # the family so many times over (optional: 1)
//!
//! What the rig is (which DAC, how many mV at the cell a volt at the DAC is, which
//! channels carry the current and the command, and the DAC's limit) is the config's
//! `[ced1401]` tables, never a protocol's: a protocol file has no key that could raise or
//! pass the limit, and a key it does not have makes the whole file unusable.
//!
//! No I/O here but reading the folder (`Library.scan`, which never writes or creates
//! anything): the definition, what is wrong with a file (`parse`), whether this rig can
//! play it (`check`: the DAC's limit, and what the 1401's waveform memory allows), the
//! sweeps of a run cut from the samples and measured (`Family`), and the words of a run's
//! lines in events.tsv. How a run is played is `ced_source.zig`.

const std = @import("std");
const Io = std.Io;
const toml = @import("toml.zig");
const config_report = @import("config_report.zig");

pub const max_name = 48;
pub const max_path = 400;
/// The most bytes of a protocol file that are read: a file is a dozen lines.
pub const max_file_bytes = 8192;
/// The most sweeps in a run (levels times repeats).
pub const max_sweeps = 400;
/// The most samples a run's sweeps may come to (what the window keeps to draw them).
pub const max_family_samples = 16_000_000;
/// The folder protocols are looked for in when the config does not name one.
pub const default_dir = "~/dimna-protocols";

/// The steps are written into the 1401's memory while that memory plays, over and over
/// (`CedSource.syncStep`). A point is written no later than `guard_ms` before the 1401
/// comes to play it, and not until `settle_ms` after the sample it was last played on
/// has been fetched; `window_ms` is the least time there must be between a step's end
/// and the next thing played from the same memory (the step again, a pass later; or the
/// next sweep's step): how long the computer may stand still without the 1401 coming
/// round to a step it has already played.
pub const guard_ms = 50.0;
pub const settle_ms = 5.0;
pub const window_ms = 150.0;

pub const Kind = enum { steps };

/// A sentence for the user, kept by value.
pub const Message = struct {
    buf: [360]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Message) []const u8 {
        return self.buf[0..self.len];
    }
    pub fn set(self: *Message, comptime fmt: []const u8, args: anytype) void {
        const text: []const u8 = std.fmt.bufPrint(&self.buf, fmt, args) catch &self.buf;
        self.len = text.len;
    }
};

pub const Protocol = struct {
    name_buf: [max_name]u8 = undefined,
    name_len: usize = 0,
    kind: Kind = .steps,
    first_mv: f64 = 0,
    step_mv: f64 = 0,
    count: u32 = 1,
    pre_ms: f64 = 0,
    step_ms: f64 = 0,
    post_ms: f64 = 0,
    interval_ms: f64 = 0,
    repeats: u32 = 1,

    pub fn name(self: *const Protocol) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn setName(self: *Protocol, text: []const u8) void {
        self.name_len = @min(text.len, self.name_buf.len);
        @memcpy(self.name_buf[0..self.name_len], text[0..self.name_len]);
    }
    /// Sweeps in a run.
    pub fn sweeps(self: *const Protocol) usize {
        return @as(usize, self.count) * self.repeats;
    }
    /// The step of sweep `k` (from 0), in mV at the cell.
    pub fn levelMv(self: *const Protocol, k: usize) f64 {
        return self.first_mv + @as(f64, @floatFromInt(k % self.count)) * self.step_mv;
    }
};

/// The keys of a protocol file.
pub const keys = [_]config_report.Key{
    .{ .name = "name", .kind = .string },
    .{ .name = "kind", .kind = .string },
    .{ .name = "first_mv", .kind = .number },
    .{ .name = "step_mv", .kind = .number },
    .{ .name = "count", .kind = .number },
    .{ .name = "pre_ms", .kind = .number },
    .{ .name = "step_ms", .kind = .number },
    .{ .name = "post_ms", .kind = .number },
    .{ .name = "interval_ms", .kind = .number },
    .{ .name = "repeats", .kind = .number },
};
const kind_names = [_][]const u8{"steps"};

/// The protocol a file's `text` is. `fallback_name`: its name when the file gives none
/// (the file's name without ".toml"). After `error.BadProtocol`, `msg` says what is wrong
/// with the line it is on: such a file is not a protocol and cannot be run, whatever the
/// rest of it says. Nothing in it is guessed.
pub fn parse(arena: std.mem.Allocator, text: []const u8, fallback_name: []const u8, msg: *Message) error{ BadProtocol, OutOfMemory }!Protocol {
    var diag: toml.Diagnostics = .{};
    const doc = toml.parse(arena, text, &diag) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        msg.set("line {d} cannot be read: {s}. The line is: {s}", .{ diag.line, diag.what(), diag.text() });
        return error.BadProtocol;
    };
    var p: Protocol = .{};
    p.setName(fallback_name);
    var has: [keys.len]bool = @splat(false);
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    for (doc.entries) |e| {
        if (e.table.len != 0) {
            msg.set("line {d}: a protocol file has no tables, and this line is in [{s}]: what the rig is (the DAC, its limit, the channels) is in the config's [ced1401] tables", .{ e.line, e.table });
            return error.BadProtocol;
        }
        const k = e.key;
        const num: f64 = if (e.value == .number) e.value.number else std.math.nan(f64);
        const whole = num == @floor(num);
        for (keys, &has) |key, *h| {
            if (is(key.name, k)) h.* = true;
        }
        if (is(k, "name") and e.value == .string) {
            if (e.value.string.len == 0 or e.value.string.len > max_name) return bad(msg, "line {d}: name is empty or longer than {d} bytes", .{ e.line, max_name });
            p.setName(e.value.string);
        } else if (is(k, "kind") and e.value == .string) {
            p.kind = std.meta.stringToEnum(Kind, e.value.string) orelse {
                var hint_buf: [120]u8 = undefined;
                var w: Io.Writer = .fixed(&hint_buf);
                config_report.suggest(&w, e.value.string, &kind_names, '"');
                return bad(msg, "line {d}: kind = \"{s}\" is not a kind of protocol{s}", .{ e.line, e.value.string, w.buffered() });
            };
        } else if (is(k, "first_mv") and e.value == .number) {
            if (!(@abs(num) <= 1000)) return bad(msg, "line {d}: first_mv = {d} is not within 1000 mV", .{ e.line, num });
            p.first_mv = num;
        } else if (is(k, "step_mv") and e.value == .number) {
            if (!(@abs(num) <= 1000)) return bad(msg, "line {d}: step_mv = {d} is not within 1000 mV", .{ e.line, num });
            p.step_mv = num;
        } else if (is(k, "count") and e.value == .number) {
            if (!(num >= 1 and num <= max_sweeps and whole)) return bad(msg, "line {d}: count = {d} is not a whole number of levels from 1 to {d}", .{ e.line, num, max_sweeps });
            p.count = @intFromFloat(num);
        } else if (is(k, "repeats") and e.value == .number) {
            if (!(num >= 1 and num <= max_sweeps and whole)) return bad(msg, "line {d}: repeats = {d} is not a whole number from 1 to {d}", .{ e.line, num, max_sweeps });
            p.repeats = @intFromFloat(num);
        } else if (is(k, "pre_ms") and e.value == .number) {
            if (!(num >= 1 and num <= 60_000)) return bad(msg, "line {d}: pre_ms = {d} is not from 1 to 60000 ms", .{ e.line, num });
            p.pre_ms = num;
        } else if (is(k, "step_ms") and e.value == .number) {
            if (!(num >= 1 and num <= 60_000)) return bad(msg, "line {d}: step_ms = {d} is not from 1 to 60000 ms", .{ e.line, num });
            p.step_ms = num;
        } else if (is(k, "post_ms") and e.value == .number) {
            if (!(num >= 0 and num <= 60_000)) return bad(msg, "line {d}: post_ms = {d} is not from 0 to 60000 ms", .{ e.line, num });
            p.post_ms = num;
        } else if (is(k, "interval_ms") and e.value == .number) {
            if (!(num >= 1 and num <= 600_000)) return bad(msg, "line {d}: interval_ms = {d} is not from 1 to 600000 ms", .{ e.line, num });
            p.interval_ms = num;
        } else {
            var buf: [340]u8 = undefined;
            return bad(msg, "{s}", .{config_report.keyMistake(&buf, "a protocol file", e, &keys)});
        }
    }
    // Every key but the name, the time after the step and the repeats must be written.
    for (keys, has) |key, h| {
        if (h or is(key.name, "name") or is(key.name, "post_ms") or is(key.name, "repeats")) continue;
        return bad(msg, "the file has no {s}: a protocol needs kind, first_mv, step_mv, count, pre_ms, step_ms and interval_ms", .{key.name});
    }
    if (p.sweeps() > max_sweeps) return bad(msg, "count {d} times repeats {d} is {d} sweeps: at most {d}", .{ p.count, p.repeats, p.sweeps(), max_sweeps });
    if (p.interval_ms < p.pre_ms + p.step_ms + p.post_ms) return bad(msg, "interval_ms = {d} is less than a sweep (pre_ms + step_ms + post_ms = {d} ms)", .{ p.interval_ms, p.pre_ms + p.step_ms + p.post_ms });
    return p;
}

fn bad(msg: *Message, comptime fmt: []const u8, args: anytype) error{BadProtocol} {
    msg.set(fmt, args);
    return error.BadProtocol;
}

/// What a protocol is played on: the config's rig, and what the 1401 gave.
pub const Rig = struct {
    /// Samples a second of each channel, as the 1401's clock gives them.
    sample_rate: f64,
    /// The samples the 1401 plays over and over (`CedSource.region_len`).
    region_samples: usize,
    /// The most DAC 0 may give, either sign, in mV at the DAC; and mV at the cell for a
    /// volt at the DAC.
    dac_limit_mv: u32,
    command_mv_per_v: f64,
};

/// A protocol's times in samples at a rig's rate.
pub const Timing = struct {
    pre: usize,
    step: usize,
    post: usize,
    interval: usize,

    /// Samples in a sweep.
    pub fn sweep(self: Timing) usize {
        return self.pre + self.step + self.post;
    }
};

pub fn samples(ms: f64, rate: f64) usize {
    return @intFromFloat(@round(ms / 1000 * rate));
}

/// The largest step, of either sign, the rig's limit allows in mV at the cell.
pub fn limitAtCell(rig: Rig) f64 {
    return @as(f64, @floatFromInt(rig.dac_limit_mv)) / 1000 * rig.command_mv_per_v;
}

/// Sweep `k`'s step in mV at the DAC. One that is the limit but for the arithmetic's
/// last digit is the limit.
pub fn dacMv(p: *const Protocol, rig: Rig, k: usize) f64 {
    const mv = p.levelMv(k) / rig.command_mv_per_v * 1000;
    const limit: f64 = @floatFromInt(rig.dac_limit_mv);
    if (@abs(mv) > limit and @abs(mv) <= limit + 1e-6) return std.math.sign(mv) * limit;
    return mv;
}

/// Whether `rig` can play `p`, and its times in samples if so. Null: it is refused whole,
/// and `msg` says why: a level beyond the DAC's limit (which level, and what the limit
/// allows at the cell), or times the 1401's waveform memory cannot play.
pub fn check(p: *const Protocol, rig: Rig, msg: *Message) ?Timing {
    const t: Timing = .{
        .pre = samples(p.pre_ms, rig.sample_rate),
        .step = samples(p.step_ms, rig.sample_rate),
        .post = samples(p.post_ms, rig.sample_rate),
        .interval = samples(p.interval_ms, rig.sample_rate),
    };
    // No way from the DAC to the cell: nothing is played.
    if (!(rig.command_mv_per_v > 0)) {
        msg.set("refused: the amplifier's external command input is off, so nothing from the DAC reaches the cell. Nothing of this protocol is played", .{});
        return null;
    }
    // The limit first: it is what must never be passed.
    const allowed = limitAtCell(rig);
    for (0..p.count) |k| {
        const dac = dacMv(p, rig, k);
        if (@abs(dac) <= @as(f64, @floatFromInt(rig.dac_limit_mv))) continue;
        const level = p.levelMv(k);
        if (rig.dac_limit_mv == 0) {
            msg.set("refused: sweep {d} is {s}{d} mV at the cell, and no output is allowed: dac_limit_mv of [ced1401] is 0", .{ k + 1, plus(level), level });
        } else msg.set("refused: sweep {d} is {s}{d} mV at the cell ({d:.1} mV at the DAC). dac_limit_mv = {d} at {d} mV/V allows {d} to +{d} mV at the cell. Nothing of this protocol is played", .{
            k + 1, plus(level), level, dac, rig.dac_limit_mv, rig.command_mv_per_v, -allowed, allowed,
        });
        return null;
    }
    const ms_per_sample = 1000 / rig.sample_rate;
    if (t.pre < 8 or t.step < 8) {
        msg.set("refused: pre_ms and step_ms must each be 8 samples or more ({d:.2} ms at {d:.0} Hz)", .{ 8 * ms_per_sample, rig.sample_rate });
        return null;
    }
    if (t.interval < t.sweep()) {
        msg.set("refused: interval_ms = {d} is less than a sweep ({d} ms)", .{ p.interval_ms, p.pre_ms + p.step_ms + p.post_ms });
        return null;
    }
    const window = samples(window_ms, rig.sample_rate);
    if (rig.region_samples < t.step + window) {
        const longest = @as(f64, @floatFromInt(rig.region_samples -| window)) * ms_per_sample;
        msg.set("refused: step_ms = {d} is longer than the 1401 plays here: at most {d:.0} ms (the stretch of memory it plays over and over is {d:.0} ms, less {d} ms to change it in; wave_s of [ced1401] makes it longer)", .{
            p.step_ms, @floor(longest), @as(f64, @floatFromInt(rig.region_samples)) * ms_per_sample, window_ms,
        });
        return null;
    }
    if (t.interval < t.step + window) {
        msg.set("refused: interval_ms = {d} leaves less than {d} ms between one step's end and the next sweep's step: with step_ms = {d} the shortest interval is {d} ms", .{ p.interval_ms, window_ms, p.step_ms, p.step_ms + window_ms });
        return null;
    }
    if (p.sweeps() * t.sweep() > max_family_samples) {
        msg.set("refused: {d} sweeps of {d} samples are more than the {d} samples a run may hold", .{ p.sweeps(), t.sweep(), max_family_samples });
        return null;
    }
    return t;
}

pub fn plus(v: f64) []const u8 {
    return if (v > 0) "+" else "";
}

/// "11 sweeps, -10 to +10 mV, 100 ms, every 500 ms".
pub fn summary(buf: []u8, p: *const Protocol) []const u8 {
    var w: Io.Writer = .fixed(buf);
    const last = p.levelMv(p.count - 1);
    w.print("{d} sweep{s}", .{ p.sweeps(), if (p.sweeps() == 1) "" else "s" }) catch {};
    if (p.repeats > 1) w.print(" ({d} x {d})", .{ p.repeats, p.count }) catch {};
    if (p.count > 1) {
        w.print(", {s}{d} to {s}{d} mV", .{ plus(p.first_mv), p.first_mv, plus(last), last }) catch {};
    } else w.print(", {s}{d} mV", .{ plus(p.first_mv), p.first_mv }) catch {};
    w.print(", {d} ms, every {d} ms", .{ p.step_ms, p.interval_ms }) catch {};
    return w.buffered();
}

// --- a protocol's values changed in the window (the patch display's Protocol section) ---

/// Two protocols play the same: every value but the name.
pub fn sameValues(a: *const Protocol, b: *const Protocol) bool {
    return a.kind == b.kind and a.first_mv == b.first_mv and a.step_mv == b.step_mv and a.count == b.count and
        a.pre_ms == b.pre_ms and a.step_ms == b.step_ms and a.post_ms == b.post_ms and a.interval_ms == b.interval_ms and a.repeats == b.repeats;
}

/// The values of a `steps` protocol that the window changes.
pub const Field = enum { first_mv, step_mv, count, step_ms, interval_ms, pre_ms, post_ms };

/// One of the values the window changes.
pub fn fieldValue(p: *const Protocol, field: Field) f64 {
    return switch (field) {
        .first_mv => p.first_mv,
        .step_mv => p.step_mv,
        .count => @floatFromInt(p.count),
        .step_ms => p.step_ms,
        .interval_ms => p.interval_ms,
        .pre_ms => p.pre_ms,
        .post_ms => p.post_ms,
    };
}

/// `p` with one value as it was typed, if a protocol file may hold that value (the
/// ranges of `parse`); else null, with what it may be in `msg`. Whether the rig plays
/// the result is `check`'s to say.
pub fn withValue(p: Protocol, field: Field, v: f64, msg: *Message) ?Protocol {
    var out = p;
    if (!std.math.isFinite(v)) {
        msg.set("not taken: that is not a number", .{});
        return null;
    }
    switch (field) {
        .first_mv, .step_mv => {
            if (@abs(v) > 1000) {
                msg.set("not taken: {d} mV. A level or a step is within -1000 to +1000 mV", .{v});
                return null;
            }
            if (field == .first_mv) out.first_mv = v else out.step_mv = v;
        },
        .count => {
            const most = @max(1, max_sweeps / @max(1, p.repeats));
            if (v != @floor(v) or v < 1 or v > @as(f64, @floatFromInt(most))) {
                msg.set("not taken: {d} steps. The count is a whole number from 1 to {d}", .{ v, most });
                return null;
            }
            out.count = @intFromFloat(v);
        },
        .step_ms, .pre_ms, .post_ms, .interval_ms => {
            const least: f64 = if (field == .post_ms) 0 else 1;
            const most: f64 = if (field == .interval_ms) 600_000 else 60_000;
            if (v < least or v > most) {
                msg.set("not taken: {d} ms. This time is {d} to {d} ms", .{ v, least, most });
                return null;
            }
            switch (field) {
                .step_ms => out.step_ms = v,
                .pre_ms => out.pre_ms = v,
                .post_ms => out.post_ms = v,
                else => out.interval_ms = v,
            }
        },
    }
    return out;
}

test "a typed value is taken only if a protocol file may hold it" {
    const p: Protocol = .{ .first_mv = -10, .step_mv = 2, .count = 11, .pre_ms = 20, .step_ms = 100, .post_ms = 80, .interval_ms = 500 };
    var msg: Message = .{};
    try testing.expectEqual(-100, withValue(p, .first_mv, -100, &msg).?.first_mv);
    try testing.expectEqual(2.5, withValue(p, .step_mv, 2.5, &msg).?.step_mv);
    try testing.expectEqual(40, withValue(p, .count, 40, &msg).?.count);
    try testing.expectEqual(0, withValue(p, .post_ms, 0, &msg).?.post_ms);
    try testing.expectEqual(4000, withValue(p, .interval_ms, 4000, &msg).?.interval_ms);
    try testing.expectEqual(4000, fieldValue(&withValue(p, .interval_ms, 4000, &msg).?, .interval_ms));
    try testing.expect(withValue(p, .first_mv, 1001, &msg) == null);
    try testing.expectEqualStrings("not taken: 1001 mV. A level or a step is within -1000 to +1000 mV", msg.get());
    try testing.expect(withValue(p, .count, 401, &msg) == null);
    try testing.expectEqualStrings("not taken: 401 steps. The count is a whole number from 1 to 400", msg.get());
    try testing.expect(withValue(p, .count, 2.5, &msg) == null);
    try testing.expect(withValue(p, .count, 0, &msg) == null);
    try testing.expect(withValue(p, .step_ms, 0, &msg) == null);
    try testing.expect(withValue(p, .pre_ms, 60_001, &msg) == null);
    try testing.expectEqualStrings("not taken: 60001 ms. This time is 1 to 60000 ms", msg.get());
    try testing.expect(withValue(p, .interval_ms, std.math.nan(f64), &msg) == null);
}

/// The longest step the rig plays, in whole ms (`check` refuses a longer one).
pub fn longestStepMs(rig: Rig) f64 {
    const window = samples(window_ms, rig.sample_rate);
    return @floor(@as(f64, @floatFromInt(rig.region_samples -| window)) * 1000 / rig.sample_rate);
}

/// The next time up or down from `ms`: with `fine`, by one of its leading digit (1000,
/// 2000, 3000 ...; 900 below 1000); else along 10, 20, 50, 100 ... . Within `least` and
/// `most`, and never 0 unless `least` is.
pub fn steppedMs(ms: f64, by: i32, fine: bool, least: f64, most: f64) f64 {
    if (by == 0) return ms;
    // Already at the limit or (a file's value) beyond it: no further up.
    if (by > 0 and ms >= most) return ms;
    var to = ms;
    if (fine) {
        const of = if (by > 0) @max(ms, 10) else @max(ms - 0.5, 10);
        const unit = std.math.pow(f64, 10, @floor(@log10(of)));
        to = if (by > 0) @floor(ms / unit + 1e-9) * unit + unit else @ceil(ms / unit - 1e-9) * unit - unit;
    } else {
        // 1, 2, 5 of each power of ten from 10 ms.
        var list: [20]f64 = undefined;
        for (&list, 0..) |*v, i| v.* = ([_]f64{ 1, 2, 5 })[i % 3] * std.math.pow(f64, 10, @floatFromInt(1 + i / 3));
        if (by > 0) {
            to = for (list) |v| {
                if (v > ms + 1e-9) break v;
            } else ms;
        } else {
            to = least;
            for (list) |v| {
                if (v < ms - 1e-9) to = @max(least, v);
            }
        }
    }
    if (to < 10 and least < 10 and by < 0) to = least;
    // The limit itself is a value: the last step up ends on it.
    return std.math.clamp(to, @min(least, ms), @max(most, @min(ms, most)));
}

/// `p` with one value a step up or down (`by` +1 or -1), as the window's steppers move
/// it. Levels: 1 mV, or 5 with `coarse`; the count: 1, or 5; times: along 10, 20, 50 ...,
/// or with `coarse` by one of the leading digit. Every value stays what a file may hold
/// (`parse`), and the step no longer than `longest_step_ms`; whether the rig plays the
/// result is `check`'s to say.
pub fn stepped(p: Protocol, field: Field, by: i32, coarse: bool, longest_step_ms: f64) Protocol {
    var out = p;
    const sign: f64 = if (by > 0) 1 else -1;
    switch (field) {
        .first_mv, .step_mv => {
            const unit: f64 = if (coarse) 5 else 1;
            const v = if (field == .first_mv) p.first_mv else p.step_mv;
            // To the next whole unit that way.
            const to = std.math.clamp(if (by > 0) @floor(v / unit + 1e-9) * unit + unit else @ceil(v / unit - 1e-9) * unit - unit, -1000, 1000);
            if (field == .first_mv) out.first_mv = to else out.step_mv = to;
        },
        .count => {
            const most: i64 = @intCast(max_sweeps / @max(1, p.repeats));
            const unit: i64 = if (coarse) 5 else 1;
            out.count = @intCast(std.math.clamp(@as(i64, p.count) + @as(i64, @intFromFloat(sign)) * unit, 1, @max(1, most)));
        },
        .step_ms => out.step_ms = steppedMs(p.step_ms, by, coarse, 10, @max(10, @min(60_000, longest_step_ms))),
        .interval_ms => out.interval_ms = steppedMs(p.interval_ms, by, coarse, 10, 600_000),
        .pre_ms => out.pre_ms = steppedMs(p.pre_ms, by, coarse, 10, 60_000),
        .post_ms => out.post_ms = steppedMs(p.post_ms, by, coarse, 0, 60_000),
    }
    return out;
}

test "a value a step up or down: whole mV, 1-2-5 times and the limit itself, the count within 400 sweeps" {
    var p: Protocol = .{ .first_mv = -10, .step_mv = 2, .count = 11, .pre_ms = 20, .step_ms = 100, .post_ms = 80, .interval_ms = 500 };
    try testing.expectEqual(-9, stepped(p, .first_mv, 1, false, 3850).first_mv);
    try testing.expectEqual(-15, stepped(p, .first_mv, -1, true, 3850).first_mv);
    try testing.expectEqual(5, stepped(p, .step_mv, 1, true, 3850).step_mv);
    try testing.expectEqual(1, stepped(p, .step_mv, -1, false, 3850).step_mv);
    // From a value between: to the next whole one that way.
    p.first_mv = -7.5;
    try testing.expectEqual(-7, stepped(p, .first_mv, 1, false, 3850).first_mv);
    try testing.expectEqual(-8, stepped(p, .first_mv, -1, false, 3850).first_mv);
    try testing.expectEqual(-5, stepped(p, .first_mv, 1, true, 3850).first_mv);
    p.first_mv = 1000;
    try testing.expectEqual(1000, stepped(p, .first_mv, 1, false, 3850).first_mv);
    // The count: 1 to 400 sweeps in all.
    try testing.expectEqual(12, stepped(p, .count, 1, false, 3850).count);
    try testing.expectEqual(6, stepped(p, .count, -1, true, 3850).count);
    p.count = 1;
    try testing.expectEqual(1, stepped(p, .count, -1, false, 3850).count);
    p.count = 398;
    try testing.expectEqual(400, stepped(p, .count, 1, true, 3850).count);
    p.repeats = 2;
    p.count = 200;
    try testing.expectEqual(200, stepped(p, .count, 1, false, 3850).count);
    // Times along 10, 20, 50 ...; the longest step the rig plays is the last one up.
    try testing.expectEqual(200, stepped(p, .step_ms, 1, false, 3850).step_ms);
    try testing.expectEqual(50, stepped(p, .step_ms, -1, false, 3850).step_ms);
    p.step_ms = 2000;
    try testing.expectEqual(3850, stepped(p, .step_ms, 1, false, 3850).step_ms);
    p.step_ms = 3850;
    try testing.expectEqual(3850, stepped(p, .step_ms, 1, false, 3850).step_ms);
    try testing.expectEqual(2000, stepped(p, .step_ms, -1, false, 3850).step_ms);
    p.step_ms = 10;
    try testing.expectEqual(10, stepped(p, .step_ms, -1, false, 3850).step_ms);
    // Finer: one of the leading digit.
    p.step_ms = 1000;
    try testing.expectEqual(2000, stepped(p, .step_ms, 1, true, 3850).step_ms);
    try testing.expectEqual(900, stepped(p, .step_ms, -1, true, 3850).step_ms);
    p.step_ms = 3000;
    try testing.expectEqual(3850, stepped(p, .step_ms, 1, true, 3850).step_ms);
    p.step_ms = 150;
    try testing.expectEqual(200, stepped(p, .step_ms, 1, true, 3850).step_ms);
    try testing.expectEqual(100, stepped(p, .step_ms, -1, true, 3850).step_ms);
    // The interval: as far as a file may say.
    p.interval_ms = 4000;
    try testing.expectEqual(5000, stepped(p, .interval_ms, 1, false, 3850).interval_ms);
    try testing.expectEqual(3000, stepped(p, .interval_ms, -1, true, 3850).interval_ms);
    p.interval_ms = 600_000;
    try testing.expectEqual(600_000, stepped(p, .interval_ms, 1, false, 3850).interval_ms);
    // After the step may be nothing; before it not.
    p.post_ms = 10;
    try testing.expectEqual(0, stepped(p, .post_ms, -1, false, 3850).post_ms);
    try testing.expectEqual(10, stepped(stepped(p, .post_ms, -1, false, 3850), .post_ms, 1, false, 3850).post_ms);
    p.pre_ms = 10;
    try testing.expectEqual(10, stepped(p, .pre_ms, -1, false, 3850).pre_ms);
    // A file's step longer than the rig plays comes down to what it does.
    p.step_ms = 5000;
    try testing.expectEqual(2000, stepped(p, .step_ms, -1, false, 3850).step_ms);
    try testing.expectEqual(5000, stepped(p, .step_ms, 1, false, 3850).step_ms);
    try testing.expectEqual(3850, longestStepMs(.{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 500, .command_mv_per_v = 20 }));
    try testing.expect(sameValues(&p, &p));
    var q = p;
    q.setName("another");
    try testing.expect(sameValues(&p, &q));
    q.post_ms += 1;
    try testing.expect(!sameValues(&p, &q));
}

// --- a run, as it is asked for and as it is told of -------------------------------------

/// A protocol to run, with where it came from: what the 1401's source is handed.
pub const Request = struct {
    /// What is played: the file's values, or (from the patch display) those values as
    /// they were changed in the window.
    p: Protocol = .{},
    path_buf: [max_path]u8 = undefined,
    path_len: usize = 0,
    /// Of the file as it was read, whatever was changed in the window afterwards.
    sha256: [32]u8 = @splat(0),
    /// `p` is not what the file says: `file_p` is.
    edited: bool = false,
    file_p: Protocol = .{},

    pub fn path(self: *const Request) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const State = enum(u8) {
    /// No protocol has been asked for.
    idle,
    running,
    completed,
    stopped,
    /// Asked for and not started: `Status.message` says why.
    refused,
};

/// Why a run ended before its last sweep.
pub const StopReason = enum(u8) {
    none,
    /// The Protocol section's Stop: the step is taken out of the memory that plays.
    stop,
    /// F12: the 1401's waveform stopped outright, DAC 0 set to 0 V.
    kill,
    /// The test pulse was switched on.
    test_pulse,
    /// The computer was late writing a step: nothing is played out of its place.
    late,
    /// Sampling ended (a read error, or dimna closing).
    sampling_ended,
    /// Writing to the 1401 failed.
    write_failed,

    pub fn words(self: StopReason) []const u8 {
        return switch (self) {
            .none => "",
            .stop => "Stop was pressed",
            .kill => "all output was stopped (F12)",
            .test_pulse => "the test pulse was switched on",
            .late => "the computer was late writing the next step",
            .sampling_ended => "sampling ended",
            .write_failed => "writing to the 1401 failed",
        };
    }
};

/// A run as the 1401's source tells of it (published for the window's thread).
pub const Status = struct {
    /// Counts the runs asked for, begun or refused: a new number is a new run.
    run: u32 = 0,
    state: State = .idle,
    reason: StopReason = .none,
    /// The first sample of the first sweep; sweep k begins at `start + k * interval`.
    start: i64 = 0,
    timing: Timing = .{ .pre = 0, .step = 0, .post = 0, .interval = 0 },
    sweeps: u32 = 0,
    /// Sweeps whose first sample has been taken.
    begun: u32 = 0,
    /// The sample at which the run ended.
    ended: i64 = 0,
    message: Message = .{},
};

/// The value of `key` in an event's text made of `key=value` words (a value in quotes may
/// hold spaces), without the quotes; null if the key is not there.
pub fn value(text: []const u8, key: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and text[i] == ' ') i += 1;
        const start = i;
        while (i < text.len and text[i] != ' ' and text[i] != '=') i += 1;
        const word = text[start..i];
        if (i >= text.len or text[i] != '=') continue;
        i += 1;
        var v: []const u8 = undefined;
        if (i < text.len and text[i] == '"') {
            const close = std.mem.indexOfScalarPos(u8, text, i + 1, '"') orelse text.len;
            v = text[i + 1 .. close];
            i = @min(close + 1, text.len);
        } else {
            const from = i;
            while (i < text.len and text[i] != ' ') i += 1;
            v = text[from..i];
        }
        if (std.mem.eql(u8, word, key)) return v;
    }
    return null;
}

// --- the sweeps of a run, cut from the samples and measured -----------------------------

pub const Sweep = struct {
    /// Samples of it kept so far, from its first.
    filled: usize = 0,
    /// A sample of it never came (a gap): it is not measured.
    broken: bool = false,
    measured: bool = false,
    /// `baseline_pa` is known: from the sample the step is played on, before the step
    /// is over (the holding current while a family runs; gui/patch.zig).
    baseline_known: bool = false,
    /// The step asked for, in mV at the cell.
    level_mv: f64 = 0,
    /// The current before the step (the second half of the time before it), the steady
    /// current in the step (the mean of its second half) less that, and the step as the
    /// command channel shows it, measured over the same stretches.
    baseline_pa: f64 = 0,
    steady_pa: f64 = 0,
    step_mv: f64 = 0,
};

/// The straight line through a family's steady currents against its steps.
pub const Fit = struct {
    /// Sweeps it is of.
    n: usize,
    /// pA per mV (nS), and the current at a step of 0.
    slope_ns: f64,
    offset_pa: f64,
    /// The slope as a resistance in megohms: null when the line does not rise.
    mohm: ?f64,
};

pub const Family = struct {
    gpa: std.mem.Allocator,
    t: Timing,
    start: i64,
    channels: usize,
    current_index: usize,
    command_index: usize,
    pa_per_count: f64,
    mv_per_count: f64,
    /// Every sweep's current and command, as the ADC gave them: sweep k at `k * t.sweep()`.
    cur: []i16,
    cmd: []i16,
    sweeps: []Sweep,
    /// Sweeps of which a sample has come.
    begun: usize = 0,
    stopped_at: ?i64 = null,
    /// The least and the greatest count of the current kept so far (0, 0 with none).
    cur_min: i16 = 0,
    cur_max: i16 = 0,

    pub const Options = struct {
        channels: usize,
        current_index: usize,
        command_index: usize,
        pa_per_count: f64,
        mv_per_count: f64,
    };

    pub fn init(gpa: std.mem.Allocator, p: *const Protocol, t: Timing, start: i64, o: Options) !Family {
        const n = p.sweeps();
        const cur = try gpa.alloc(i16, n * t.sweep());
        errdefer gpa.free(cur);
        const cmd = try gpa.alloc(i16, n * t.sweep());
        errdefer gpa.free(cmd);
        const sweeps = try gpa.alloc(Sweep, n);
        for (sweeps, 0..) |*s, k| s.* = .{ .level_mv = p.levelMv(k) };
        return .{ .gpa = gpa, .t = t, .start = start, .channels = o.channels, .current_index = o.current_index, .command_index = o.command_index, .pa_per_count = o.pa_per_count, .mv_per_count = o.mv_per_count, .cur = cur, .cmd = cmd, .sweeps = sweeps };
    }

    pub fn deinit(self: *Family) void {
        self.gpa.free(self.cur);
        self.gpa.free(self.cmd);
        self.gpa.free(self.sweeps);
    }

    /// Frames as acquisition gave them, the first being sample `first`. Returns how many
    /// sweeps were measured by them.
    /// The run was stopped at this sample: nothing from it on is a sweep's, and a sweep
    /// cut short by it is not measured.
    pub fn stopAt(self: *Family, sample: i64) void {
        self.stopped_at = sample;
    }

    pub fn feed(self: *Family, first: i64, frames: []const i16) usize {
        const n = frames.len / self.channels;
        const len = self.t.sweep();
        var measured: usize = 0;
        for (0..n) |i| {
            const d = first + @as(i64, @intCast(i)) - self.start;
            if (d < 0) continue;
            if (self.stopped_at) |end| if (first + @as(i64, @intCast(i)) >= end) break;
            const k: usize = @intCast(@divFloor(d, @as(i64, @intCast(self.t.interval))));
            if (k >= self.sweeps.len) break;
            const off: usize = @intCast(@mod(d, @as(i64, @intCast(self.t.interval))));
            if (off >= len) continue;
            const s = &self.sweeps[k];
            self.begun = @max(self.begun, k + 1);
            if (off != s.filled) {
                // Not the sample that follows the last one kept: some never came.
                if (off > s.filled) s.broken = true;
                continue;
            }
            const c = frames[i * self.channels + self.current_index];
            self.cur_min = @min(self.cur_min, c);
            self.cur_max = @max(self.cur_max, c);
            self.cur[k * len + off] = c;
            self.cmd[k * len + off] = frames[i * self.channels + self.command_index];
            s.filled += 1;
            if (s.filled == self.t.pre and self.t.pre >= 2 and !s.broken) {
                // The time before the step is all there: its second half, as `measure`
                // takes it again when the step is over.
                s.baseline_pa = mean(self.current(k)[self.t.pre / 2 .. self.t.pre]) * self.pa_per_count;
                s.baseline_known = true;
            }
            if (s.filled == self.t.pre + self.t.step and !s.broken) {
                self.measure(k);
                measured += 1;
            }
        }
        return measured;
    }

    fn measure(self: *Family, k: usize) void {
        const t = self.t;
        const cur = self.current(k);
        const cmd = self.command(k);
        const s = &self.sweeps[k];
        // The DAC's step shows on the ADC a sample or two after it is played, never
        // before: both stretches end where the waveform's own does.
        const base = .{ t.pre / 2, t.pre };
        const steady = .{ t.pre + t.step / 2, t.pre + t.step };
        s.baseline_pa = mean(cur[base[0]..base[1]]) * self.pa_per_count;
        s.steady_pa = mean(cur[steady[0]..steady[1]]) * self.pa_per_count - s.baseline_pa;
        s.step_mv = (mean(cmd[steady[0]..steady[1]]) - mean(cmd[base[0]..base[1]])) * self.mv_per_count;
        s.measured = true;
    }

    fn mean(v: []const i16) f64 {
        var sum: f64 = 0;
        for (v) |x| sum += @floatFromInt(x);
        return sum / @as(f64, @floatFromInt(@max(v.len, 1)));
    }

    /// What has come of sweep `k`: its current and its command, in ADC counts.
    pub fn current(self: *const Family, k: usize) []const i16 {
        return self.cur[k * self.t.sweep() ..][0..self.sweeps[k].filled];
    }
    pub fn command(self: *const Family, k: usize) []const i16 {
        return self.cmd[k * self.t.sweep() ..][0..self.sweeps[k].filled];
    }

    /// Sweeps measured so far.
    pub fn measuredCount(self: *const Family) usize {
        var n: usize = 0;
        for (self.sweeps) |s| n += @intFromBool(s.measured);
        return n;
    }

    /// The least-squares line through the measured sweeps' steady currents against their
    /// steps as the command channel showed them. Null with fewer than two sweeps, or with
    /// steps that are all one size. It is the slope of the family, nothing more: where
    /// the current is not a straight line of the potential it is the best line through it.
    pub fn fit(self: *const Family) ?Fit {
        var n: f64 = 0;
        var sx: f64 = 0;
        var sy: f64 = 0;
        for (self.sweeps) |s| {
            if (!s.measured) continue;
            n += 1;
            sx += s.step_mv;
            sy += s.steady_pa;
        }
        if (n < 2) return null;
        const mx = sx / n;
        const my = sy / n;
        var sxx: f64 = 0;
        var sxy: f64 = 0;
        for (self.sweeps) |s| {
            if (!s.measured) continue;
            sxx += (s.step_mv - mx) * (s.step_mv - mx);
            sxy += (s.step_mv - mx) * (s.steady_pa - my);
        }
        // Steps that differ by less than a hundredth of a mV in all are one step.
        if (!(sxx > 1e-4)) return null;
        const slope = sxy / sxx;
        return .{
            .n = @intFromFloat(n),
            .slope_ns = slope,
            .offset_pa = my - slope * mx,
            // 1 mV over 1 pA is a gigohm.
            .mohm = if (slope > 0) 1000 / slope else null,
        };
    }
};

// --- the protocols folder ----------------------------------------------------------------

pub const max_entries = 32;

pub const Entry = struct {
    /// The file's name in the folder, and its whole path.
    file_buf: [96]u8 = undefined,
    file_len: usize = 0,
    request: Request = .{},
    /// False: the file is not a protocol (`message` says what is wrong, with its line).
    /// It can never be run.
    usable: bool = false,
    message: Message = .{},

    pub fn file(self: *const Entry) []const u8 {
        return self.file_buf[0..self.file_len];
    }
    /// What the window calls it: the protocol's name, or the file's for one that is not
    /// a protocol.
    pub fn label(self: *const Entry) []const u8 {
        return if (self.usable) self.request.p.name() else self.file();
    }
};

/// The protocol files of a folder, as they were when it was last looked at.
pub const Library = struct {
    entries: [max_entries]Entry = undefined,
    n: usize = 0,
    /// The folder is not there (or cannot be opened). It is never made here.
    missing: bool = true,
    /// It holds more `.toml` files than are listed.
    more: bool = false,
    scans: u32 = 0,

    pub fn slice(self: *const Library) []const Entry {
        return self.entries[0..self.n];
    }

    /// Reads the folder `dir` anew: every `*.toml` file in it, in the order of their
    /// names. Only reads: the folder is not created and nothing is written in it.
    pub fn scan(self: *Library, gpa: std.mem.Allocator, io: Io, dir_path: []const u8) void {
        self.n = 0;
        self.more = false;
        self.missing = true;
        self.scans += 1;
        if (dir_path.len == 0) return;
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        self.missing = false;
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind == .directory or !std.mem.endsWith(u8, e.name, ".toml") or e.name.len > self.entries[0].file_buf.len) continue;
            if (self.n == max_entries) {
                self.more = true;
                break;
            }
            const entry = &self.entries[self.n];
            entry.* = .{};
            entry.file_len = e.name.len;
            @memcpy(entry.file_buf[0..e.name.len], e.name);
            self.n += 1;
        }
        std.mem.sort(Entry, self.entries[0..self.n], {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.file(), b.file());
            }
        }.lessThan);
        for (self.entries[0..self.n]) |*entry| {
            var path_buf: [max_path]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ std.mem.trimEnd(u8, dir_path, "/"), entry.file() }) catch {
                entry.message.set("its path is longer than {d} bytes", .{max_path});
                continue;
            };
            load(gpa, io, path, entry);
        }
    }

    /// The entry whose protocol is named `name`, or whose file is `name` or `name`.toml.
    pub fn find(self: *const Library, name: []const u8) ?*const Entry {
        for (self.entries[0..self.n]) |*e| {
            if (e.usable and std.mem.eql(u8, e.request.p.name(), name)) return e;
        }
        for (self.entries[0..self.n]) |*e| {
            const f = e.file();
            if (std.mem.eql(u8, f, name) or (f.len == name.len + 5 and std.mem.startsWith(u8, f, name))) return e;
        }
        return null;
    }
};

/// Reads the protocol file at `path` into `entry` (whose file name, if it has none yet,
/// becomes the path's last part): the protocol, the path and the file's SHA-256, or what
/// is wrong with it.
pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8, entry: *Entry) void {
    if (entry.file_len == 0) {
        const base = std.fs.path.basename(path);
        entry.file_len = @min(base.len, entry.file_buf.len);
        @memcpy(entry.file_buf[0..entry.file_len], base[0..entry.file_len]);
    }
    entry.usable = false;
    entry.request = .{};
    if (path.len > max_path) {
        entry.message.set("its path is longer than {d} bytes", .{max_path});
        return;
    }
    entry.request.path_len = path.len;
    @memcpy(entry.request.path_buf[0..path.len], path);
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes)) catch |e| {
        if (e == error.StreamTooLong) {
            entry.message.set("the file is more than {d} bytes: not a protocol file", .{max_file_bytes});
        } else entry.message.set("the file cannot be read: {t}", .{e});
        return;
    };
    defer gpa.free(text);
    std.crypto.hash.sha2.Sha256.hash(text, &entry.request.sha256, .{});
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const file = entry.file();
    const stem = if (std.mem.endsWith(u8, file, ".toml")) file[0 .. file.len - 5] else file;
    entry.request.p = parse(arena_state.allocator(), text, stem, &entry.message) catch |e| {
        if (e == error.OutOfMemory) entry.message.set("out of memory reading the file", .{});
        return;
    };
    entry.message.len = 0;
    entry.usable = true;
}

/// `dir` with a leading `~` replaced by `home`. Null: it begins with `~` and there is no
/// home, or it does not fit.
pub fn expandDir(buf: []u8, dir: []const u8, home: ?[]const u8) ?[]const u8 {
    if (dir.len > 0 and dir[0] == '~' and (dir.len == 1 or dir[1] == '/' or dir[1] == '\\')) {
        return std.fmt.bufPrint(buf, "{s}{s}", .{ home orelse return null, dir[1..] }) catch null;
    }
    return std.fmt.bufPrint(buf, "{s}", .{dir}) catch null;
}

// --- tests -------------------------------------------------------------------------------

const testing = std.testing;

pub const example =
    \\name = "IV steps"
    \\kind = "steps"
    \\first_mv = -10
    \\step_mv = 2
    \\count = 11
    \\pre_ms = 20
    \\step_ms = 100
    \\post_ms = 80
    \\interval_ms = 500
    \\repeats = 1
    \\
;

const rig_20k: Rig = .{ .sample_rate = 20_000, .region_samples = 16_000, .dac_limit_mv = 500, .command_mv_per_v = 20 };

test "a protocol file: read, summed up, and its times in samples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var msg: Message = .{};
    const p = try parse(arena_state.allocator(), example, "iv-steps", &msg);
    try testing.expectEqualStrings("IV steps", p.name());
    try testing.expectEqual(11, p.sweeps());
    try testing.expectEqual(-10.0, p.levelMv(0));
    try testing.expectEqual(0.0, p.levelMv(5));
    try testing.expectEqual(10.0, p.levelMv(10));
    var buf: [120]u8 = undefined;
    try testing.expectEqualStrings("11 sweeps, -10 to +10 mV, 100 ms, every 500 ms", summary(&buf, &p));
    const t = check(&p, rig_20k, &msg).?;
    try testing.expectEqual(Timing{ .pre = 400, .step = 2000, .post = 1600, .interval = 10_000 }, t);
    try testing.expectEqual(4000, t.sweep());
    // Exactly the limit, at both ends.
    try testing.expectEqual(-500.0, dacMv(&p, rig_20k, 0));
    try testing.expectEqual(500.0, dacMv(&p, rig_20k, 10));
    // No name in the file: the file's; the optional keys left out; repeats go round.
    const q = try parse(arena_state.allocator(), "kind = \"steps\"\nfirst_mv = 1\nstep_mv = 1\ncount = 2\npre_ms = 10\nstep_ms = 20\ninterval_ms = 400\nrepeats = 3\n", "two", &msg);
    try testing.expectEqualStrings("two", q.name());
    try testing.expectEqual(6, q.sweeps());
    try testing.expectEqual(2.0, q.levelMv(3));
    try testing.expectEqualStrings("6 sweeps (3 x 2), +1 to +2 mV, 20 ms, every 400 ms", summary(&buf, &q));
}

test "what is wrong in a protocol file is said with its line, and the file is no protocol" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Case = struct { from: []const u8, to: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{ .from = "step_mv = 2", .to = "stp_mv = 2", .says = "line 4: a protocol file has no key 'stp_mv' (it is given 2) (did you mean 'step_mv'?); it can be: 'name', 'kind', 'first_mv', 'step_mv', 'count', 'pre_ms', 'step_ms', 'post_ms', 'interval_ms', 'repeats'" },
        .{ .from = "step_mv = 2", .to = "step_mv = \"2\"", .says = "line 4: a protocol file: step_mv = \"2\": step_mv takes a number, and this is a text in quotes" },
        .{ .from = "step_mv = 2", .to = "step_mv = 2 mV", .says = "line 4 cannot be read" },
        .{ .from = "kind = \"steps\"", .to = "kind = \"step\"", .says = "line 2: kind = \"step\" is not a kind of protocol (did you mean \"steps\"?)" },
        .{ .from = "count = 11", .to = "count = 1.5", .says = "line 5: count = 1.5 is not a whole number of levels" },
        .{ .from = "count = 11", .to = "count = 0", .says = "line 5: count = 0 is not" },
        .{ .from = "repeats = 1", .to = "repeats = 100", .says = "count 11 times repeats 100 is 1100 sweeps: at most 400" },
        .{ .from = "pre_ms = 20", .to = "pre_ms = 0", .says = "line 6: pre_ms = 0 is not from 1 to 60000 ms" },
        .{ .from = "interval_ms = 500", .to = "interval_ms = 150", .says = "interval_ms = 150 is less than a sweep (pre_ms + step_ms + post_ms = 200 ms)" },
        .{ .from = "step_ms = 100\n", .to = "", .says = "the file has no step_ms" },
        .{ .from = "kind = \"steps\"\n", .to = "", .says = "the file has no kind" },
        // Nothing of the rig can be said in a protocol: not the limit, not the scale.
        .{ .from = "repeats = 1", .to = "dac_limit_mv = 5000", .says = "line 10: a protocol file has no key 'dac_limit_mv' (it is given 5000)" },
        .{ .from = "repeats = 1", .to = "command_mv_per_v = 2000", .says = "a protocol file has no key 'command_mv_per_v'" },
        .{ .from = "repeats = 1", .to = "[ced1401]\ndac_limit_mv = 5000", .says = "line 11: a protocol file has no tables, and this line is in [ced1401]" },
    };
    for (cases) |c| {
        const text = try std.mem.replaceOwned(u8, arena_state.allocator(), example, c.from, c.to);
        try testing.expect(!std.mem.eql(u8, text, example));
        var msg: Message = .{};
        try testing.expectError(error.BadProtocol, parse(arena_state.allocator(), text, "x", &msg));
        if (std.mem.indexOf(u8, msg.get(), c.says) == null) {
            std.debug.print("for {s}\nsaid: {s}\nwanted: {s}\n", .{ c.to, msg.get(), c.says });
            return error.TestUnexpectedResult;
        }
    }
}

test "a rig refuses a protocol whole: a level beyond the DAC's limit, or times its memory cannot play" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var msg: Message = .{};
    const Case = struct { from: []const u8, to: []const u8, rig: Rig = rig_20k, says: []const u8 };
    const cases = [_]Case{
        // One level of twelve is 11 mV: which, and what the limit allows.
        .{ .from = "first_mv = -10", .to = "first_mv = -9", .says = "refused: sweep 11 is +11 mV at the cell (550.0 mV at the DAC). dac_limit_mv = 500 at 20 mV/V allows -10 to +10 mV at the cell. Nothing of this protocol is played" },
        .{ .from = "first_mv = -10", .to = "first_mv = -11", .says = "refused: sweep 1 is -11 mV at the cell (-550.0 mV at the DAC)" },
        .{ .from = "repeats = 1", .to = "repeats = 2", .rig = .{ .sample_rate = 20_000, .region_samples = 16_000, .dac_limit_mv = 0, .command_mv_per_v = 20 }, .says = "refused: sweep 1 is -10 mV at the cell, and no output is allowed: dac_limit_mv of [ced1401] is 0" },
        .{ .from = "repeats = 1", .to = "repeats = 2", .rig = .{ .sample_rate = 20_000, .region_samples = 16_000, .dac_limit_mv = 300, .command_mv_per_v = 20 }, .says = "refused: sweep 1 is -10 mV at the cell (-500.0 mV at the DAC). dac_limit_mv = 300 at 20 mV/V allows -6 to +6 mV" },
        // 800 ms play over and over: a step of more than 650 ms cannot be changed in time.
        .{ .from = "step_ms = 100\npost_ms = 80\ninterval_ms = 500", .to = "step_ms = 700\npost_ms = 80\ninterval_ms = 2000", .says = "refused: step_ms = 700 is longer than the 1401 plays here: at most 650 ms (the stretch of memory it plays over and over is 800 ms, less 150 ms to change it in; wave_s of [ced1401] makes it longer)" },
        // With wave_s = 4: steps of up to 3850 ms.
        .{ .from = "step_ms = 100\npost_ms = 80\ninterval_ms = 500", .to = "step_ms = 3851\npost_ms = 80\ninterval_ms = 5000", .rig = .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 500, .command_mv_per_v = 20 }, .says = "at most 3850 ms (the stretch of memory it plays over and over is 4000 ms" },
        .{ .from = "step_ms = 100", .to = "step_ms = 300", .rig = .{ .sample_rate = 20_000, .region_samples = 8000, .dac_limit_mv = 500, .command_mv_per_v = 20 }, .says = "at most 250 ms" },
        .{ .from = "interval_ms = 500", .to = "interval_ms = 240", .says = "refused: interval_ms = 240 leaves less than 150 ms between one step's end and the next sweep's step: with step_ms = 100 the shortest interval is 250 ms" },
    };
    for (cases) |c| {
        const text = try std.mem.replaceOwned(u8, arena, example, c.from, c.to);
        const p = try parse(arena, text, "x", &msg);
        try testing.expect(check(&p, c.rig, &msg) == null);
        if (std.mem.indexOf(u8, msg.get(), c.says) == null) {
            std.debug.print("for {s}\nsaid: {s}\nwanted: {s}\n", .{ c.to, msg.get(), c.says });
            return error.TestUnexpectedResult;
        }
    }
    // The longest step and the shortest interval that are played.
    const long = try parse(arena, try std.mem.replaceOwned(u8, arena, example, "step_ms = 100\npost_ms = 80\ninterval_ms = 500", "step_ms = 650\npost_ms = 80\ninterval_ms = 800"), "x", &msg);
    try testing.expect(check(&long, rig_20k, &msg) != null);
    const quick = try parse(arena, try std.mem.replaceOwned(u8, arena, example, "interval_ms = 500", "interval_ms = 250"), "x", &msg);
    try testing.expect(check(&quick, rig_20k, &msg) != null);
    // Steps of a tenth of a mV: the level that is the limit but for the last digit is
    // the limit, and is played.
    const fine = try parse(arena, "kind = \"steps\"\nfirst_mv = 9.7\nstep_mv = 0.1\ncount = 4\npre_ms = 10\nstep_ms = 20\ninterval_ms = 400\n", "x", &msg);
    try testing.expect(check(&fine, rig_20k, &msg) != null);
    try testing.expect(@abs(dacMv(&fine, rig_20k, 3)) <= 500);
}

test "the words of an event's text are found by their keys" {
    const text = "start run=3 name=\"IV steps, long\" kind=steps first_mv=-10 path=/a b/c.toml";
    try testing.expectEqualStrings("3", value(text, "run").?);
    try testing.expectEqualStrings("IV steps, long", value(text, "name").?);
    try testing.expectEqualStrings("-10", value(text, "first_mv").?);
    try testing.expectEqualStrings("steps", value(text, "kind").?);
    try testing.expect(value(text, "step_mv") == null);
    try testing.expect(value(text, "start") == null);
}

test "a family: every sweep cut at its start, the steady currents measured, and the slope of the line through them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var msg: Message = .{};
    const p = try parse(arena_state.allocator(), example, "x", &msg);
    const t = check(&p, rig_20k, &msg).?;
    // 0.5 pA and 0.01 mV a count; a resistor of 500 megohms with 3 pA flowing whatever
    // the command; the step shows a sample late, as on the 1401.
    const start: i64 = 12_345;
    var fam = try Family.init(testing.allocator, &p, t, start, .{ .channels = 2, .current_index = 0, .command_index = 1, .pa_per_count = 0.5, .mv_per_count = 0.01 });
    defer fam.deinit();
    var block: [2 * 64]i16 = undefined;
    var n: i64 = 12_000;
    var measured: usize = 0;
    while (n < start + 11 * 10_000) {
        for (0..64) |j| {
            const d = n + @as(i64, @intCast(j)) - start;
            const k = @divFloor(d, 10_000);
            const off = @mod(d, 10_000);
            const mv: f64 = if (d >= 0 and k < 11 and off >= 401 and off < 2401) p.levelMv(@intCast(k)) else 0;
            block[2 * j] = @intFromFloat(@round((3 + mv / 500 * 1000) / 0.5));
            block[2 * j + 1] = @intFromFloat(@round(mv / 0.01));
        }
        measured += fam.feed(n, &block);
        n += 64;
        // A sweep's current before its step is known as soon as its step begins.
        if (n > start + 464 and n < start + 2000) try testing.expect(fam.sweeps[0].baseline_known and !fam.sweeps[0].measured);
        if (n > start + 464 and n < start + 2000) try testing.expectApproxEqAbs(3.0, fam.sweeps[0].baseline_pa, 0.01);
        if (n < start + 400) try testing.expect(!fam.sweeps[0].baseline_known);
    }
    try testing.expectEqual(11, measured);
    try testing.expectEqual(11, fam.begun);
    for (fam.sweeps, 0..) |s, k| {
        try testing.expect(s.measured and !s.broken);
        try testing.expectEqual(4000, s.filled);
        try testing.expectApproxEqAbs(p.levelMv(k), s.step_mv, 0.001);
        try testing.expectApproxEqAbs(p.levelMv(k) * 2, s.steady_pa, 0.26);
        try testing.expectApproxEqAbs(3.0, s.baseline_pa, 0.01);
    }
    // The command of sweep 3 is flat, then its step from the sample after `pre`.
    try testing.expectEqual(0, fam.command(3)[400]);
    try testing.expectEqual(-400, fam.command(3)[401]);
    const f = fam.fit().?;
    try testing.expectEqual(11, f.n);
    try testing.expectApproxEqRel(500.0, f.mohm.?, 0.01);
    try testing.expectApproxEqAbs(0.0, f.offset_pa, 0.2);

    // A sweep with a sample missing is not measured; the others are.
    var gap = try Family.init(testing.allocator, &p, t, 0, .{ .channels = 2, .current_index = 0, .command_index = 1, .pa_per_count = 0.5, .mv_per_count = 0.01 });
    defer gap.deinit();
    @memset(&block, 0);
    _ = gap.feed(0, &block);
    _ = gap.feed(128, &block);
    try testing.expect(gap.sweeps[0].broken and gap.sweeps[0].filled == 64 and !gap.sweeps[0].baseline_known);
    try testing.expect(gap.fit() == null);
}

test "the protocols folder: its files in order, one with a mistake unusable beside the others, nothing ever written; a folder that is not there" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "iv-steps.toml", .data = example });
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.toml", .data = "kind = \"steps\"\nfirst_mv = -10\nstp_mv = 2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "unnamed.toml", .data = "kind = \"steps\"\nfirst_mv = 1\nstep_mv = 1\ncount = 2\npre_ms = 10\nstep_ms = 20\ninterval_ms = 400\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not a protocol" });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(io, &path_buf)];

    const lib = try testing.allocator.create(Library);
    defer testing.allocator.destroy(lib);
    lib.* = .{};
    lib.scan(testing.allocator, io, dir);
    try testing.expect(!lib.missing and !lib.more);
    try testing.expectEqual(3, lib.n);
    const e = lib.slice();
    try testing.expectEqualStrings("broken.toml", e[0].file());
    try testing.expect(!e[0].usable);
    try testing.expectEqualStrings("broken.toml", e[0].label());
    try testing.expect(std.mem.indexOf(u8, e[0].message.get(), "line 3: a protocol file has no key 'stp_mv' (it is given 2) (did you mean 'step_mv'?)") != null);
    try testing.expect(e[1].usable and e[2].usable);
    try testing.expectEqualStrings("IV steps", e[1].label());
    try testing.expectEqualStrings("unnamed", e[2].label());
    try testing.expect(std.mem.endsWith(u8, e[1].request.path(), "/iv-steps.toml"));
    var want: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(example, &want, .{});
    try testing.expectEqual(want, e[1].request.sha256);
    // By the protocol's name, the file's name, or the file's name without .toml.
    try testing.expect(lib.find("IV steps").? == &e[1]);
    try testing.expect(lib.find("iv-steps").? == &e[1]);
    try testing.expect(lib.find("unnamed.toml").? == &e[2]);
    try testing.expect(lib.find("broken").? == &e[0]);
    try testing.expect(lib.find("nothing") == null);

    // The file mended while dimna runs: the next look has it.
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.toml", .data = example });
    lib.scan(testing.allocator, io, dir);
    try testing.expect(lib.slice()[0].usable);

    // Four entries in the folder, as there were: nothing was made in it.
    var it = tmp.dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    try testing.expectEqual(4, count);

    // A folder that is not there is not made.
    var missing_buf: [std.fs.max_path_bytes]u8 = undefined;
    const missing = try std.fmt.bufPrint(&missing_buf, "{s}/protocols", .{dir});
    lib.scan(testing.allocator, io, missing);
    try testing.expect(lib.missing and lib.n == 0);
    try testing.expectError(error.FileNotFound, tmp.dir.openDir(io, "protocols", .{}));
}

test "~ in the protocols folder is the home folder" {
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings("/home/someone/dimna-protocols", expandDir(&buf, default_dir, "/home/someone").?);
    try testing.expectEqualStrings("/data/protocols", expandDir(&buf, "/data/protocols", null).?);
    try testing.expect(expandDir(&buf, default_dir, null) == null);
}
