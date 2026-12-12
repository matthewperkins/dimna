//! A protocol: what a 1401's DAC 0 plays through the amplifier's command input, sweep
//! after sweep, while sampling goes on without a gap. Two kinds: `steps`, a family of
//! voltage steps from the holding, one level a sweep; and `segments`, a family whose
//! sweeps are each a list of up to eight segments at potentials at the cell (below).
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
//! A `segments` file (`kind = "segments"`) gives the potentials the cell is to see, in
//! mV, and the holding it expects; dimna takes the amplifier's holding off them at Run
//! to get the command it plays (`Plan`):
//!
//!   name = "T-type: recovery"   # optional, as above
//!   kind = "segments"
//!   purpose = "..."            # optional: a line about it, shown; never acted on
//!   holding_mv = -100          # the holding the levels are written for
//!   sweeps = 9                 # the family's sweeps (optional where a list gives it)
//!   interval_ms = 5000         # from one sweep's start to the next's
//!   repeats = 1                # optional
//!   order = "shuffled"         # optional: "in order" (the default) or "shuffled"
//!   seed = 7                   # optional, with "shuffled": the same seed, the same order
//!
//!   [[segment]]                # up to eight, played one after the other
//!   name = "gap"               # optional
//!   level_mv = -100            # mV at the cell, or "hold" (the amplifier's holding)
//!   level_step_mv = 0          # optional: added each sweep of the family
//!   duration_ms = 20           # ms; duration_step_ms, optional, added each sweep
//!
//! A level or a duration may also be one value a sweep: a list (`duration_ms = [2, 5,
//! 10, 20]`), or spaced in equal ratios (`duration_ms = { log_from = 2, log_to = 1000 }`,
//! with `n = 9` if it is to say how many). A list, and an `n`, is as long as the family
//! (`sweeps`): where `sweeps` is not written the first of them gives it. `[hints]` and
//! `purpose` are read and kept in the file; nothing is done with them.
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

pub const max_name = 96;
pub const max_path = 400;
/// The most bytes of a protocol file that are read: a file of steps is a dozen lines, one
/// of segments with its hints a few pages.
pub const max_file_bytes = 65536;
/// The most segments in a sweep, values written out in lists (all of a file's together),
/// and bytes of a segment's name and of a protocol's purpose.
pub const max_segments = 8;
pub const max_list_values = 256;
pub const max_segment_name = 24;
pub const max_purpose = 240;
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

pub const Kind = enum { steps, segments };

/// How a segment's level or its duration goes from one sweep of the family to the next.
pub const Values = union(enum) {
    /// `first`, and `step` more each sweep: `first + j * step` for the family's sweep j
    /// (from 0).
    linear: struct { first: f64, step: f64 = 0 },
    /// Written out, one value a sweep: `len` of them from `at` in `Protocol.list_values`.
    list: struct { at: u16, len: u16 },
    /// From `from` to `to` in equal ratios over the family's sweeps (`from` and `to` of
    /// one sign).
    log: struct { from: f64, to: f64 },

    pub fn eql(a: Values, b: Values, pa: *const Protocol, pb: *const Protocol) bool {
        return switch (a) {
            .linear => |x| b == .linear and x.first == b.linear.first and x.step == b.linear.step,
            .log => |x| b == .log and x.from == b.log.from and x.to == b.log.to,
            .list => |x| b == .list and std.mem.eql(f64, pa.list_values[x.at..][0..x.len], pb.list_values[b.list.at..][0..b.list.len]),
        };
    }

    /// Whether it is the same in every sweep of a family of `n`.
    pub fn constant(self: Values, p: *const Protocol, n: usize) bool {
        for (1..n) |j| if (p.valueOf(self, j) != p.valueOf(self, 0)) return false;
        return true;
    }
};

pub const Order = enum {
    /// The family's sweeps in their order, each repeat the same.
    in_order,
    /// Each pass through the family in another order (`shuffle`).
    shuffled,
};

pub const Segment = struct {
    name_buf: [max_segment_name]u8 = @splat(0),
    name_len: u8 = 0,
    /// At the amplifier's holding (a command of 0), whatever that is; `level` is then not
    /// used.
    hold: bool = false,
    /// mV at the cell; ms.
    level: Values = .{ .linear = .{ .first = 0 } },
    duration: Values = .{ .linear = .{ .first = 0 } },

    pub fn name(self: *const Segment) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn setName(self: *Segment, text: []const u8) void {
        self.name_len = @intCast(@min(text.len, self.name_buf.len));
        @memcpy(self.name_buf[0..self.name_len], text[0..self.name_len]);
    }
};

/// A sentence for the user, kept by value.
pub const Message = struct {
    buf: [512]u8 = undefined,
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
    /// The family's sweeps: a `steps` file's `count`, a `segments` file's `sweeps`.
    count: u32 = 1,
    pre_ms: f64 = 0,
    step_ms: f64 = 0,
    post_ms: f64 = 0,
    interval_ms: f64 = 0,
    repeats: u32 = 1,

    // `segments` only.
    /// The holding the levels are written for, in mV.
    holding_mv: f64 = 0,
    segments: [max_segments]Segment = @splat(.{}),
    n_segments: u8 = 0,
    list_values: [max_list_values]f64 = @splat(0),
    n_list: u16 = 0,
    order: Order = .in_order,
    /// The file's seed for `shuffled`; null: one is chosen at Run (and recorded).
    seed: ?u64 = null,
    purpose_buf: [max_purpose]u8 = @splat(0),
    purpose_len: u8 = 0,

    pub fn purpose(self: *const Protocol) []const u8 {
        return self.purpose_buf[0..self.purpose_len];
    }
    pub fn segs(self: *const Protocol) []const Segment {
        return self.segments[0..self.n_segments];
    }
    /// The value of `v` in the family's sweep `j` (from 0).
    pub fn valueOf(self: *const Protocol, v: Values, j: usize) f64 {
        return switch (v) {
            .linear => |l| l.first + @as(f64, @floatFromInt(j)) * l.step,
            .list => |l| self.list_values[l.at + @min(j, l.len -| 1)],
            .log => |l| if (self.count <= 1) l.from else l.from * std.math.pow(f64, l.to / l.from, @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(self.count - 1))),
        };
    }
    /// Segment `i`'s level in the family's sweep `j`, mV at the cell; null: at the holding.
    pub fn segmentLevel(self: *const Protocol, i: usize, j: usize) ?f64 {
        const sg = &self.segments[i];
        return if (sg.hold) null else self.valueOf(sg.level, j);
    }
    pub fn segmentMs(self: *const Protocol, i: usize, j: usize) f64 {
        return self.valueOf(self.segments[i].duration, j);
    }
    /// The family's sweep `j` in ms, its segments together.
    pub fn sweepMs(self: *const Protocol, j: usize) f64 {
        var ms: f64 = 0;
        for (0..self.n_segments) |i| ms += self.segmentMs(i, j);
        return ms;
    }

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
const kind_names = [_][]const u8{ "steps", "segments" };

/// The keys of a `segments` file: at the top, of a `[[segment]]`, of a log spacing, and
/// of `[solutions]`.
pub const segment_file_keys = [_]config_report.Key{
    .{ .name = "name", .kind = .string },
    .{ .name = "kind", .kind = .string },
    .{ .name = "purpose", .kind = .string },
    .{ .name = "holding_mv", .kind = .number },
    .{ .name = "sweeps", .kind = .number },
    .{ .name = "interval_ms", .kind = .number },
    .{ .name = "repeats", .kind = .number },
    .{ .name = "order", .kind = .string },
    .{ .name = "seed", .kind = .number },
};
pub const segment_keys = [_]config_report.Key{
    .{ .name = "name", .kind = .string },
    .{ .name = "level_mv", .kind = .any },
    .{ .name = "level_step_mv", .kind = .number },
    .{ .name = "duration_ms", .kind = .any },
    .{ .name = "duration_step_ms", .kind = .number },
};
const log_keys = [_][]const u8{ "log_from", "log_to", "n" };
const order_names = [_][]const u8{ "in order", "shuffled" };
const table_names = [_][]const u8{ "segment", "hints" };

/// The protocol a file's `text` is. `fallback_name`: its name when the file gives none
/// (the file's name without ".toml"). After `error.BadProtocol`, `msg` says what is wrong
/// with the line it is on: such a file is not a protocol and cannot be run, whatever the
/// rest of it says. Nothing in it is guessed.
pub fn parse(arena: std.mem.Allocator, text: []const u8, fallback_name: []const u8, msg: *Message) error{ BadProtocol, OutOfMemory }!Protocol {
    var diag: toml.Diagnostics = .{};
    const doc = toml.parseWith(arena, text, &diag, .{ .extended = true }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        msg.set("line {d} cannot be read: {s}. The line is: {s}", .{ diag.line, diag.what(), diag.text() });
        return error.BadProtocol;
    };
    if (doc.string("", 0, "kind")) |k| if (std.mem.eql(u8, k, "segments")) return parseSegments(doc, fallback_name, msg);
    var p: Protocol = .{};
    p.setName(fallback_name);
    var has: [keys.len]bool = @splat(false);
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

/// How a segment is named in a message: `segment 3 "gap"`, or `segment 3`.
pub fn segmentLabel(buf: []u8, p: *const Protocol, i: usize) []const u8 {
    const n = p.segments[i].name();
    return (if (n.len > 0) std.fmt.bufPrint(buf, "segment {d} \"{s}\"", .{ i + 1, n }) else std.fmt.bufPrint(buf, "segment {d}", .{i + 1})) catch "a segment";
}

/// A list's or a log spacing's length, where it says one, and where it was said: for
/// `sweeps` when the file leaves it out.
const Given = struct { n: usize, line: usize, what_buf: [64]u8 = undefined, what_len: usize = 0 };

/// A `segments` file (`parse` has seen its kind).
fn parseSegments(doc: toml.Document, fallback_name: []const u8, msg: *Message) error{BadProtocol}!Protocol {
    var p: Protocol = .{ .kind = .segments };
    p.setName(fallback_name);
    var has: [segment_file_keys.len]bool = @splat(false);
    var sweeps_line: usize = 0;
    var sweeps_given: ?usize = null;
    const n_seg = doc.count("segment");
    if (n_seg == 0) return bad(msg, "a segments protocol has no [[segment]]: it needs one or more (up to {d}), each with level_mv and duration_ms", .{max_segments});
    if (n_seg > max_segments) return bad(msg, "{d} [[segment]]s: a sweep has at most {d}", .{ n_seg, max_segments });
    p.n_segments = @intCast(n_seg);
    var seg_has: [max_segments][segment_keys.len]bool = @splat(@splat(false));
    // The step keys and the lines of the main values, for messages after all is read.
    var step_lines: [max_segments][2]usize = @splat(.{ 0, 0 });
    var step_values: [max_segments][2]f64 = @splat(.{ 0, 0 });
    var value_lines: [max_segments][2]usize = @splat(.{ 0, 0 });
    var given: ?Given = null;
    for (doc.entries) |e| {
        const k = e.key;
        const num: f64 = if (e.value == .number) e.value.number else std.math.nan(f64);
        const whole = num == @floor(num);
        if (std.mem.eql(u8, e.table, "hints")) {
            // Documentation: texts, or lists of texts. Never acted on.
            if (e.value != .string and e.value != .strings) return bad(msg, "line {d}: [hints] holds texts (or lists of texts): {s} is {s}", .{ e.line, k, config_report.Kind.of(e.value).name() });
            continue;
        }
        if (std.mem.eql(u8, e.table, "segment")) {
            const i = e.index;
            const sg = &p.segments[i];
            for (segment_keys, &seg_has[i]) |key, *h| {
                if (is(key.name, k)) h.* = true;
            }
            if (is(k, "name") and e.value == .string) {
                if (e.value.string.len > max_segment_name) return bad(msg, "line {d}: segment {d}'s name is longer than {d} bytes", .{ e.line, i + 1, max_segment_name });
                sg.setName(e.value.string);
            } else if (is(k, "level_mv")) {
                value_lines[i][0] = e.line;
                if (e.value == .string and is(e.value.string, "hold")) {
                    sg.hold = true;
                } else if (e.value == .string) {
                    return bad(msg, "line {d}: level_mv = \"{s}\": a level is a number of mV at the cell, \"hold\", a list of numbers, or {{ log_from = .., log_to = .. }}", .{ e.line, e.value.string });
                } else sg.level = try valuesOf(&p, e, "level_mv", 1000, " mV", &given, msg);
            } else if (is(k, "duration_ms")) {
                value_lines[i][1] = e.line;
                if (e.value == .string) return bad(msg, "line {d}: duration_ms = \"{s}\": a duration is a number of ms, a list of numbers, or {{ log_from = .., log_to = .. }}", .{ e.line, e.value.string });
                sg.duration = try valuesOf(&p, e, "duration_ms", 60_000, " ms", &given, msg);
                switch (sg.duration) {
                    .linear => |l| if (l.first < 0) return bad(msg, "line {d}: duration_ms = {d} is less than 0", .{ e.line, l.first }),
                    .list => |l| for (p.list_values[l.at..][0..l.len]) |v| if (v < 0) return bad(msg, "line {d}: duration_ms lists {d}: a duration is 0 ms or more", .{ e.line, v }),
                    .log => {},
                }
            } else if ((is(k, "level_step_mv") or is(k, "duration_step_ms")) and e.value == .number) {
                const lv = is(k, "level_step_mv");
                if (!(@abs(num) <= (if (lv) @as(f64, 1000) else 60_000))) return bad(msg, "line {d}: {s} = {d} is not within {d}{s}", .{ e.line, k, num, @as(f64, if (lv) 1000 else 60_000), if (lv) " mV" else " ms" });
                // Put with its value once all is read (the value may come after it).
                step_lines[i][if (lv) 0 else 1] = e.line;
                step_values[i][if (lv) 0 else 1] = num;
            } else {
                var buf: [340]u8 = undefined;
                return bad(msg, "{s}", .{config_report.keyMistake(&buf, "a [[segment]]", e, &segment_keys)});
            }
            continue;
        }
        if (e.table.len != 0) {
            var hint_buf: [120]u8 = undefined;
            var w: Io.Writer = .fixed(&hint_buf);
            config_report.suggest(&w, e.table, &table_names, '\'');
            return bad(msg, "line {d}: a protocol file has no table [{s}]{s}: its tables are [[segment]] and [hints]; what the rig is (the DAC, its limit, the channels) is in the config's [ced1401] tables", .{ e.line, e.table, w.buffered() });
        }
        for (segment_file_keys, &has) |key, *h| {
            if (is(key.name, k)) h.* = true;
        }
        if (is(k, "name") and e.value == .string) {
            if (e.value.string.len == 0 or e.value.string.len > max_name) return bad(msg, "line {d}: name is empty or longer than {d} bytes", .{ e.line, max_name });
            p.setName(e.value.string);
        } else if (is(k, "kind") and e.value == .string) {
            // segments: `parse` has looked.
        } else if (is(k, "purpose") and e.value == .string) {
            if (e.value.string.len > max_purpose) return bad(msg, "line {d}: purpose is longer than {d} bytes (a line; [hints] holds the rest)", .{ e.line, max_purpose });
            p.purpose_len = @intCast(e.value.string.len);
            @memcpy(p.purpose_buf[0..p.purpose_len], e.value.string);
        } else if (is(k, "holding_mv") and e.value == .number) {
            if (!(@abs(num) <= 200)) return bad(msg, "line {d}: holding_mv = {d} is not within 200 mV", .{ e.line, num });
            p.holding_mv = num;
        } else if (is(k, "sweeps") and e.value == .number) {
            if (!(num >= 1 and num <= max_sweeps and whole)) return bad(msg, "line {d}: sweeps = {d} is not a whole number of sweeps from 1 to {d}", .{ e.line, num, max_sweeps });
            sweeps_given = @intFromFloat(num);
            sweeps_line = e.line;
        } else if (is(k, "repeats") and e.value == .number) {
            if (!(num >= 1 and num <= max_sweeps and whole)) return bad(msg, "line {d}: repeats = {d} is not a whole number from 1 to {d}", .{ e.line, num, max_sweeps });
            p.repeats = @intFromFloat(num);
        } else if (is(k, "interval_ms") and e.value == .number) {
            if (!(num >= 1 and num <= 600_000)) return bad(msg, "line {d}: interval_ms = {d} is not from 1 to 600000 ms", .{ e.line, num });
            p.interval_ms = num;
        } else if (is(k, "order") and e.value == .string) {
            if (is(e.value.string, "in order")) {
                p.order = .in_order;
            } else if (is(e.value.string, "shuffled")) {
                p.order = .shuffled;
            } else {
                var hint_buf: [120]u8 = undefined;
                var w: Io.Writer = .fixed(&hint_buf);
                config_report.suggest(&w, e.value.string, &order_names, '"');
                return bad(msg, "line {d}: order = \"{s}\" is not an order of sweeps{s}", .{ e.line, e.value.string, w.buffered() });
            }
        } else if (is(k, "seed") and e.value == .number) {
            if (!(num >= 0 and num <= 9_007_199_254_740_991 and whole)) return bad(msg, "line {d}: seed = {d} is not a whole number from 0 to 9007199254740991", .{ e.line, num });
            p.seed = @intFromFloat(num);
        } else {
            var buf: [340]u8 = undefined;
            return bad(msg, "{s}", .{config_report.keyMistake(&buf, "a segments protocol file", e, &segment_file_keys)});
        }
    }
    for (segment_file_keys, has) |key, h| {
        if (h or !(is(key.name, "holding_mv") or is(key.name, "interval_ms"))) continue;
        return bad(msg, "the file has no {s}: a segments protocol needs holding_mv, interval_ms and its [[segment]]s", .{key.name});
    }
    if (p.seed != null and p.order != .shuffled) return bad(msg, "seed is for order = \"shuffled\", and the sweeps are played in order", .{});
    // Each segment: a level (or "hold") and a duration; a step only with a single value.
    for (0..n_seg) |i| {
        var lb: [48]u8 = undefined;
        const label = segmentLabel(&lb, &p, i);
        const sg = &p.segments[i];
        if (!seg_has[i][1]) return bad(msg, "{s} has no level_mv: a number of mV at the cell, or \"hold\"", .{label});
        if (!seg_has[i][3]) return bad(msg, "{s} has no duration_ms", .{label});
        if (step_lines[i][0] != 0) {
            if (sg.hold) return bad(msg, "line {d}: {s} is at \"hold\", and level_step_mv steps a level: a level in mV and a step, or \"hold\" alone", .{ step_lines[i][0], label });
            if (sg.level != .linear) return bad(msg, "line {d}: level_step_mv goes with a single level_mv, and {s}'s is a list or a spacing: one value a sweep already", .{ step_lines[i][0], label });
        }
        if (step_lines[i][1] != 0 and sg.duration != .linear) return bad(msg, "line {d}: duration_step_ms goes with a single duration_ms, and {s}'s is a list or a spacing: one value a sweep already", .{ step_lines[i][1], label });
        if (step_lines[i][0] != 0) sg.level.linear.step = step_values[i][0];
        if (step_lines[i][1] != 0) sg.duration.linear.step = step_values[i][1];
    }
    // The family's length: `sweeps`, or the first list's.
    if (sweeps_given) |n| {
        if (given) |g| if (g.n != n) return bad(msg, "line {d}: {s} gives {d} values, and sweeps = {d} (line {d}): one value a sweep of the family", .{ g.line, g.what_buf[0..g.what_len], g.n, n, sweeps_line });
        p.count = @intCast(n);
    } else if (given) |g| {
        p.count = @intCast(g.n);
    } else return bad(msg, "the file has no sweeps: a segments protocol needs it, unless a list of values in a segment gives it", .{});
    if (p.sweeps() > max_sweeps) return bad(msg, "sweeps {d} times repeats {d} is {d} sweeps: at most {d}", .{ p.count, p.repeats, p.sweeps(), max_sweeps });
    // A log spacing with no n, or a list, is as long as the family.
    for (0..n_seg) |i| {
        var lb: [48]u8 = undefined;
        const label = segmentLabel(&lb, &p, i);
        for ([_]Values{ p.segments[i].level, p.segments[i].duration }, 0..) |v, which| {
            if (which == 0 and p.segments[i].hold) continue;
            if (v == .list and v.list.len != p.count) {
                var why_buf: [120]u8 = undefined;
                const why = if (sweeps_given) |n|
                    std.fmt.bufPrint(&why_buf, "sweeps = {d}, line {d}", .{ n, sweeps_line }) catch ""
                else
                    std.fmt.bufPrint(&why_buf, "as {s} on line {d} gives it", .{ given.?.what_buf[0..given.?.what_len], given.?.line }) catch "";
                return bad(msg, "line {d}: {s}'s {s} lists {d} values, and the family has {d} sweeps ({s}): one value a sweep", .{
                    value_lines[i][which], label, if (which == 0) "level_mv" else "duration_ms", v.list.len, p.count, why,
                });
            }
        }
    }
    // Every level and duration in every sweep, as a file may hold it.
    for (0..p.count) |j| for (0..n_seg) |i| {
        var lb: [48]u8 = undefined;
        const label = segmentLabel(&lb, &p, i);
        if (p.segmentLevel(i, j)) |level| if (!(@abs(level) <= 1000)) return bad(msg, "{s} is {d} mV in sweep {d}: a level is within 1000 mV", .{ label, level, j + 1 });
        const ms = p.segmentMs(i, j);
        if (!(ms >= 0 and ms <= 60_000)) return bad(msg, "{s} is {d} ms in sweep {d}: a duration is from 0 to 60000 ms", .{ label, ms, j + 1 });
    };
    for (0..p.count) |j| {
        if (p.interval_ms < p.sweepMs(j)) return bad(msg, "interval_ms = {d} is less than sweep {d} ({d} ms: its segments' durations together)", .{ p.interval_ms, j + 1, p.sweepMs(j) });
    }
    return p;
}

/// A level's or a duration's value (`key`) of a `[[segment]]`: a number (its step may be
/// read before or after it), a list, or `{ log_from, log_to, n }`. `most`: the largest
/// value either way. A list or an `n` is noted in `given` (the first of them).
fn valuesOf(p: *Protocol, e: toml.Entry, key: []const u8, most: f64, unit: []const u8, given: *?Given, msg: *Message) error{BadProtocol}!Values {
    var lb: [48]u8 = undefined;
    const label = segmentLabel(&lb, p, e.index);
    switch (e.value) {
        .number => |n| {
            if (!(@abs(n) <= most)) return bad(msg, "line {d}: {s} = {d} is not within {d}{s}", .{ e.line, key, n, most, unit });
            return .{ .linear = .{ .first = n } };
        },
        .numbers => |list| {
            if (list.len == 0) return bad(msg, "line {d}: {s} = []: a list holds one value a sweep", .{ e.line, key });
            if (list.len > max_sweeps) return bad(msg, "line {d}: {s} lists {d} values: at most {d} sweeps", .{ e.line, key, list.len, max_sweeps });
            if (@as(usize, p.n_list) + list.len > max_list_values) return bad(msg, "line {d}: {s}: more than {d} values in lists in the file, all together", .{ e.line, key, max_list_values });
            for (list) |v| if (!(@abs(v) <= most)) return bad(msg, "line {d}: {s} lists {d}, which is not within {d}{s}", .{ e.line, key, v, most, unit });
            const at = p.n_list;
            @memcpy(p.list_values[at..][0..list.len], list);
            p.n_list += @intCast(list.len);
            noteGiven(given, list.len, e.line, label, key);
            return .{ .list = .{ .at = at, .len = @intCast(list.len) } };
        },
        .table => |pairs| {
            var from: ?f64 = null;
            var to: ?f64 = null;
            for (pairs) |pair| {
                const v: f64 = if (pair.value == .number) pair.value.number else return bad(msg, "line {d}: {s}'s {s} takes a number", .{ e.line, key, pair.key });
                if (std.mem.eql(u8, pair.key, "log_from")) {
                    from = v;
                } else if (std.mem.eql(u8, pair.key, "log_to")) {
                    to = v;
                } else if (std.mem.eql(u8, pair.key, "n")) {
                    if (!(v >= 1 and v <= max_sweeps and v == @floor(v))) return bad(msg, "line {d}: {s}'s n = {d} is not a whole number of sweeps from 1 to {d}", .{ e.line, key, v, max_sweeps });
                    noteGiven(given, @intFromFloat(v), e.line, label, key);
                    if (given.*.?.n != @as(usize, @intFromFloat(v))) return bad(msg, "line {d}: {s}'s {s} has n = {d}, and {s} (line {d}) gives {d} values: one value a sweep, so they must agree", .{ e.line, label, key, v, given.*.?.what_buf[0..given.*.?.what_len], given.*.?.line, given.*.?.n });
                } else {
                    var hint_buf: [120]u8 = undefined;
                    var w: Io.Writer = .fixed(&hint_buf);
                    config_report.suggest(&w, pair.key, &log_keys, '\'');
                    return bad(msg, "line {d}: {s} = {{ {s} = .. }}: a spacing has no '{s}'{s}", .{ e.line, key, pair.key, pair.key, w.buffered() });
                }
            }
            const a = from orelse return bad(msg, "line {d}: {s} in {{ }} needs log_from and log_to", .{ e.line, key });
            const b = to orelse return bad(msg, "line {d}: {s} in {{ }} needs log_from and log_to", .{ e.line, key });
            if (!(@abs(a) <= most and @abs(b) <= most)) return bad(msg, "line {d}: {s} from {d} to {d}: not within {d}{s}", .{ e.line, key, a, b, most, unit });
            if (std.mem.eql(u8, unit, " ms") and !(a > 0 and b > 0)) return bad(msg, "line {d}: {s} from {d} to {d} in equal ratios: both must be more than 0 ms", .{ e.line, key, a, b });
            if (!(a * b > 0)) return bad(msg, "line {d}: {s} from {d} to {d} in equal ratios: both must be of one sign, and not 0", .{ e.line, key, a, b });
            return .{ .log = .{ .from = a, .to = b } };
        },
        else => return bad(msg, "line {d}: {s} takes a number, a list of numbers in [ ], or {{ log_from = .., log_to = .. }}", .{ e.line, key }),
    }
}

fn noteGiven(given: *?Given, n: usize, line: usize, label: []const u8, key: []const u8) void {
    if (given.* != null) return;
    var g: Given = .{ .n = n, .line = line };
    const what = std.fmt.bufPrint(&g.what_buf, "{s}'s {s}", .{ label, key }) catch "a list";
    g.what_len = what.len;
    given.* = g;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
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
    return commandDacMv(p.levelMv(k), rig);
}

/// A command of `command_mv` (mV at the cell, from the holding) in mV at the DAC. One
/// that is the limit but for the arithmetic's last digit is the limit.
pub fn commandDacMv(command_mv: f64, rig: Rig) f64 {
    const mv = command_mv / rig.command_mv_per_v * 1000;
    const limit: f64 = @floatFromInt(rig.dac_limit_mv);
    if (@abs(mv) > limit and @abs(mv) <= limit + 1e-6) return std.math.sign(mv) * limit;
    return mv;
}

/// Whether `rig` can play `p`, and its times in samples if so. Null: it is refused whole,
/// and `msg` says why: a level beyond the DAC's limit (which level, and what the limit
/// allows at the cell), or times the 1401's waveform memory cannot play.
pub fn check(p: *const Protocol, rig: Rig, msg: *Message) ?Timing {
    return checkAt(p, rig, p.holding_mv, msg);
}

/// `check`, with the amplifier's holding the run is to be played from: a `segments`
/// protocol's command is its level less that holding (`steps` take no notice of it).
/// Null holding: not known, and a `segments` protocol is refused.
pub fn checkAt(p: *const Protocol, rig: Rig, holding_mv: ?f64, msg: *Message) ?Timing {
    if (p.kind == .segments) return checkSegments(p, rig, holding_mv, msg);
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

/// Which segments of a `segments` protocol the sweeps' screen and the I-V are of.
pub const Roles = struct {
    /// The segment whose level changes from sweep to sweep: its steady current against
    /// its level is the I-V. Null: no level changes (a family of durations), and there
    /// is no I-V.
    iv: ?usize,
    /// Where the sweeps' time is 0: the I-V's segment, else the first not at the holding.
    marked: usize,
    /// The last segment at the holding before `marked`: the current before the step.
    baseline: ?usize,
};

pub fn roles(p: *const Protocol) Roles {
    if (p.kind == .steps) return .{ .iv = 1, .marked = 1, .baseline = 0 };
    var r: Roles = .{ .iv = null, .marked = 0, .baseline = null };
    for (p.segs(), 0..) |*sg, i| {
        if (!sg.hold and !sg.level.constant(p, p.count)) {
            r.iv = i;
            break;
        }
    }
    r.marked = r.iv orelse for (p.segs(), 0..) |*sg, i| {
        if (!sg.hold) break i;
    } else 0;
    var i = r.marked;
    while (i > 0) {
        i -= 1;
        if (p.segments[i].hold) {
            r.baseline = i;
            break;
        }
    }
    return r;
}

/// The family's sweep `j` of a `segments` protocol in samples at `rate`: each segment's
/// first sample from the sweep's, and its length. Returns the sweep's length.
pub fn segmentSamples(p: *const Protocol, j: usize, rate: f64, start: []u32, len: []u32) usize {
    var at: usize = 0;
    for (0..p.n_segments) |i| {
        const n = samples(@max(0, p.segmentMs(i, j)), rate);
        start[i] = @intCast(at);
        len[i] = @intCast(n);
        at += n;
    }
    return at;
}

fn checkSegments(p: *const Protocol, rig: Rig, holding_mv: ?f64, msg: *Message) ?Timing {
    if (!(rig.command_mv_per_v > 0)) {
        msg.set("refused: the amplifier's external command input is off, so nothing from the DAC reaches the cell. Nothing of this protocol is played", .{});
        return null;
    }
    const holding = holding_mv orelse {
        msg.set("refused: this protocol's levels are potentials at the cell, and the amplifier's holding is not known: they cannot be played as written. Nothing of this protocol is played", .{});
        return null;
    };
    const allowed = limitAtCell(rig);
    const limit: f64 = @floatFromInt(rig.dac_limit_mv);
    // The holding as the amplifier reads it (-70.01 mV, say), to a hundredth in what
    // is said; the commands are worked out from it as it is.
    const hold_said = roundTo(holding, 2);
    // The limit first: it is what must never be passed.
    for (0..p.count) |j| for (0..p.n_segments) |i| {
        const level = p.segmentLevel(i, j) orelse continue;
        const command = level - holding;
        const dac = commandDacMv(command, rig);
        if (@abs(dac) <= limit) continue;
        const command_said = roundTo(command, 2);
        var lb: [48]u8 = undefined;
        if (rig.dac_limit_mv == 0) {
            msg.set("refused: sweep {d}, {s} is {d} mV at the cell, {s}{d} mV from the holding of {d} mV, and no output is allowed: dac_limit_mv of [ced1401] is 0", .{ j + 1, segmentLabel(&lb, p, i), level, plus(command), command_said, hold_said });
        } else msg.set("refused: sweep {d}, {s} is {d} mV at the cell: {s}{d} mV from the holding of {d} mV ({d:.1} mV at the DAC). dac_limit_mv = {d} at {d} mV/V allows {d} to +{d} mV from the holding ({d} to {d} mV at the cell). Nothing of this protocol is played", .{
            j + 1, segmentLabel(&lb, p, i), level, plus(command), command_said, hold_said, dac, rig.dac_limit_mv, rig.command_mv_per_v, -allowed, allowed, roundTo(holding - allowed, 2), roundTo(holding + allowed, 2),
        });
        return null;
    };
    const ms_per_sample = 1000 / rig.sample_rate;
    const window = samples(window_ms, rig.sample_rate);
    const interval = samples(p.interval_ms, rig.sample_rate);
    var start: [max_segments]u32 = undefined;
    var len: [max_segments]u32 = undefined;
    var longest: usize = 0;
    var longest_j: usize = 0;
    for (0..p.count) |j| {
        const n = segmentSamples(p, j, rig.sample_rate, &start, &len);
        if (n < 8) {
            msg.set("refused: sweep {d} is {d:.2} ms in all: a sweep is 8 samples or more ({d:.2} ms at {d:.0} Hz)", .{ j + 1, p.sweepMs(j), 8 * ms_per_sample, rig.sample_rate });
            return null;
        }
        if (n > longest) {
            longest = n;
            longest_j = j;
        }
    }
    if (rig.region_samples < longest + window) {
        const most = @as(f64, @floatFromInt(rig.region_samples -| window)) * ms_per_sample;
        msg.set("refused: sweep {d} is {d} ms in all, longer than the 1401 plays here: at most {d:.0} ms (the stretch of memory it plays over and over is {d:.0} ms, less {d} ms to change it in; wave_s of [ced1401] makes it longer)", .{
            longest_j + 1, p.sweepMs(longest_j), @floor(most), @as(f64, @floatFromInt(rig.region_samples)) * ms_per_sample, window_ms,
        });
        return null;
    }
    if (interval < longest + window) {
        msg.set("refused: interval_ms = {d} leaves less than {d} ms between the end of sweep {d} ({d} ms) and the next sweep: the shortest interval for this family is {d} ms", .{
            p.interval_ms, window_ms, longest_j + 1, p.sweepMs(longest_j), @ceil(@as(f64, @floatFromInt(longest + window)) * ms_per_sample),
        });
        return null;
    }
    if (p.sweeps() * longest > max_family_samples) {
        msg.set("refused: {d} sweeps of {d} samples are more than the {d} samples a run may hold", .{ p.sweeps(), longest, max_family_samples });
        return null;
    }
    // The sweeps' screen's times: those of the longest sweep, from its marked segment.
    _ = segmentSamples(p, longest_j, rig.sample_rate, &start, &len);
    const m = roles(p).marked;
    return .{ .pre = start[m], .step = len[m], .post = longest - start[m] - len[m], .interval = interval };
}

// --- what is played, sweep by sweep ---------------------------------------------------------

/// The order the sweeps of a run are played in: `out[k]` is the family's sweep (from 0)
/// played k-th, for `out.len == p.sweeps()`. In order: 0, 1, 2 ... again each repeat.
/// Shuffled: each pass through the family (each repeat) in an order of its own, made
/// from `seed` by a generator written out here (splitmix64, and Fisher and Yates'
/// shuffle), so that a seed gives the same order in every version of dimna.
pub fn playOrder(p: *const Protocol, seed: u64, out: []u16) void {
    const n = p.count;
    for (out, 0..) |*o, k| o.* = @intCast(k % n);
    if (p.order != .shuffled) return;
    var state = seed;
    var pass: usize = 0;
    while (pass * n < out.len) : (pass += 1) {
        const part = out[pass * n ..][0..@min(n, out.len - pass * n)];
        var i = part.len;
        while (i > 1) {
            i -= 1;
            const j: usize = @intCast(splitmix64(&state) % (i + 1));
            std.mem.swap(u16, &part[i], &part[j]);
        }
    }
}

fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// A run's sweeps as they are played: for each, the family's sweep it is, and each of
/// its segments' first sample, length and command. A `steps` protocol is three segments
/// (before, the step, after). Made at Run, for the 1401's source to play and for the
/// sweeps to be measured and drawn; it does not change while the run plays.
pub const Plan = struct {
    gpa: std.mem.Allocator,
    /// Sweeps played, and segments a sweep.
    n: usize,
    segs: usize,
    /// The family's sweep (from 0) played k-th.
    family: []u16,
    /// For played sweep k and segment i, at `k * segs + i`: its first sample from the
    /// sweep's, its samples, its command (mV at the cell, from the holding), and its
    /// level (a `segments` protocol's mV at the cell; the command for `steps`).
    start: []u32,
    len: []u32,
    command_mv: []f64,
    level_mv: []f64,
    /// Each played sweep's samples, and the most of them.
    sweep_len: []u32,
    longest: usize,
    roles: Roles,
    /// What the commands were made from: the amplifier's holding (`segments`).
    holding_mv: f64,
    seed: u64,

    /// `holding_mv`: the amplifier's holding the run is played from (a `segments`
    /// protocol's levels have it taken off).
    pub fn init(gpa: std.mem.Allocator, p: *const Protocol, rate: f64, holding_mv: f64, seed: u64) !Plan {
        const n = p.sweeps();
        const segs: usize = if (p.kind == .steps) 3 else p.n_segments;
        var self: Plan = .{ .gpa = gpa, .n = n, .segs = segs, .family = &.{}, .start = &.{}, .len = &.{}, .command_mv = &.{}, .level_mv = &.{}, .sweep_len = &.{}, .longest = 0, .roles = roles(p), .holding_mv = holding_mv, .seed = seed };
        errdefer self.deinit();
        self.family = try gpa.alloc(u16, n);
        self.start = try gpa.alloc(u32, n * segs);
        self.len = try gpa.alloc(u32, n * segs);
        self.command_mv = try gpa.alloc(f64, n * segs);
        self.level_mv = try gpa.alloc(f64, n * segs);
        self.sweep_len = try gpa.alloc(u32, n);
        playOrder(p, seed, self.family);
        for (0..n) |k| {
            const j = self.family[k];
            const at = k * segs;
            if (p.kind == .steps) {
                const lens = [3]usize{ samples(p.pre_ms, rate), samples(p.step_ms, rate), samples(p.post_ms, rate) };
                var from: usize = 0;
                for (0..3) |i| {
                    self.start[at + i] = @intCast(from);
                    self.len[at + i] = @intCast(lens[i]);
                    self.command_mv[at + i] = if (i == 1) p.levelMv(k) else 0;
                    self.level_mv[at + i] = self.command_mv[at + i];
                    from += lens[i];
                }
                self.sweep_len[k] = @intCast(from);
            } else {
                self.sweep_len[k] = @intCast(segmentSamples(p, j, rate, self.start[at..][0..segs], self.len[at..][0..segs]));
                for (0..segs) |i| {
                    const level = p.segmentLevel(i, j);
                    self.level_mv[at + i] = level orelse holding_mv;
                    self.command_mv[at + i] = if (level) |v| v - holding_mv else 0;
                }
            }
            self.longest = @max(self.longest, self.sweep_len[k]);
        }
        return self;
    }

    pub fn deinit(self: *Plan) void {
        self.gpa.free(self.family);
        self.gpa.free(self.start);
        self.gpa.free(self.len);
        self.gpa.free(self.command_mv);
        self.gpa.free(self.level_mv);
        self.gpa.free(self.sweep_len);
    }

    /// The segment of played sweep `k` that sample `off` (from the sweep's first) is in;
    /// null after its last.
    pub fn segmentAt(self: *const Plan, k: usize, off: usize) ?usize {
        if (off >= self.sweep_len[k]) return null;
        const at = k * self.segs;
        var i: usize = self.segs;
        while (i > 0) {
            i -= 1;
            if (self.len[at + i] > 0 and off >= self.start[at + i]) return i;
        }
        return null;
    }
};

/// "11 sweeps, -10 to +10 mV, 100 ms, every 500 ms".
pub fn summary(buf: []u8, p: *const Protocol) []const u8 {
    if (p.kind == .segments) return segmentsSummary(buf, p);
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

/// The amplifier's holding is the file's when they are this close: the 700B sets its
/// holding in steps of about 0.033 mV, so -70 mV set reads back as -70.010 mV, say.
pub const same_holding_mv = 0.05;

/// The amplifier's holding `amp_mv` is the `holding_mv` the file is written for.
pub fn holdingIsFiles(p: *const Protocol, amp_mv: f64) bool {
    return @abs(amp_mv - p.holding_mv) < same_holding_mv;
}

/// A segment's level or duration as a file writes it, with no spaces (for a line of
/// events.tsv): `-40`, `-110+10/sweep`, `[2,5,10]`, `log(2,1000)`. A list too long for
/// the line is `list(40)`: the sweeps' own lines have every value.
pub fn writeValues(w: *Io.Writer, p: *const Protocol, v: Values) void {
    switch (v) {
        .linear => |l| {
            w.print("{d}", .{l.first}) catch {};
            if (l.step != 0) w.print("{s}{d}/sweep", .{ if (l.step > 0) "+" else "", l.step }) catch {};
        },
        .log => |l| w.print("log({d},{d})", .{ l.from, l.to }) catch {},
        .list => |l| {
            const values = p.list_values[l.at..][0..l.len];
            var len: usize = 2;
            for (values) |x| {
                var b: [32]u8 = undefined;
                const t: []const u8 = std.fmt.bufPrint(&b, "{d},", .{x}) catch &b;
                len += t.len;
            }
            if (len > 200) {
                w.print("list({d})", .{l.len}) catch {};
                return;
            }
            w.writeAll("[") catch {};
            for (values, 0..) |x, i| w.print("{s}{d}", .{ if (i > 0) "," else "", x }) catch {};
            w.writeAll("]") catch {};
        },
    }
}

/// "16 sweeps from -100 mV: gap 20 to 3020 ms, every 5000 ms": what changes from sweep
/// to sweep, segment by segment, and how ("(list)", "(log)"); "shuffled" when it is.
pub fn segmentsSummary(buf: []u8, p: *const Protocol) []const u8 {
    var w: Io.Writer = .fixed(buf);
    w.print("{d} sweep{s}", .{ p.sweeps(), if (p.sweeps() == 1) "" else "s" }) catch {};
    if (p.repeats > 1) w.print(" ({d} x {d})", .{ p.repeats, p.count }) catch {};
    w.print(" from {d} mV:", .{p.holding_mv}) catch {};
    var any = false;
    for (p.segs(), 0..) |*sg, i| {
        for ([_]bool{ true, false }) |level| {
            if (level and sg.hold) continue;
            const v = if (level) sg.level else sg.duration;
            if (v.constant(p, p.count)) continue;
            var lb: [48]u8 = undefined;
            const label = if (sg.name_len > 0) sg.name() else segmentLabel(&lb, p, i);
            const a = p.valueOf(v, 0);
            const b = p.valueOf(v, p.count - 1);
            w.print("{s} {s}", .{ if (any) "," else "", label }) catch {};
            if (level) {
                w.print(" {s}{d} to {s}{d} mV", .{ plus(a), roundTo(a, 2), plus(b), roundTo(b, 2) }) catch {};
            } else w.print(" {d} to {d} ms", .{ roundTo(a, 2), roundTo(b, 2) }) catch {};
            switch (v) {
                .list => w.writeAll(" (list)") catch {},
                .log => w.writeAll(" (log)") catch {},
                .linear => {},
            }
            any = true;
        }
    }
    if (!any) w.print(" {d} segment{s}", .{ p.n_segments, if (p.n_segments == 1) "" else "s" }) catch {};
    w.print(", every {d} ms", .{p.interval_ms}) catch {};
    if (p.order == .shuffled) w.writeAll(", shuffled") catch {};
    return w.buffered();
}

/// `v` to `places` decimals, for a summary.
pub fn roundTo(v: f64, places: u5) f64 {
    const k = std.math.pow(f64, 10, @floatFromInt(places));
    const r = @round(v * k) / k;
    return if (r == 0) 0 else r;
}

// --- a protocol's values changed in the window (the patch display's Protocol section) ---

/// Two protocols play the same: every value but the name.
pub fn sameValues(a: *const Protocol, b: *const Protocol) bool {
    if (a.kind == .segments or b.kind == .segments) {
        if (a.kind != b.kind or a.count != b.count or a.repeats != b.repeats or a.interval_ms != b.interval_ms or a.holding_mv != b.holding_mv or
            a.order != b.order or a.seed != b.seed or a.n_segments != b.n_segments) return false;
        for (a.segs(), b.segs()) |*x, *y| {
            if (x.hold != y.hold or !std.mem.eql(u8, x.name(), y.name()) or !x.duration.eql(y.duration, a, b)) return false;
            if (!x.hold and !x.level.eql(y.level, a, b)) return false;
        }
        return true;
    }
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
    /// What a `segments` run is played from: the amplifier's holding as read at Run
    /// (null: not known, and the run is refused), and the seed of a shuffled order (the
    /// file's, or one chosen at Run: `chooseSeed`).
    holding_mv: ?f64 = null,
    seed: u64 = 0,

    /// The seed of the run: the file's, else `entropy` (the clock, say).
    pub fn chooseSeed(self: *Request, entropy: u64) void {
        self.seed = self.p.seed orelse (entropy & 0x1f_ffff_ffff_ffff);
    }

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
    /// The step asked for, in mV at the cell, from the holding: a `segments`
    /// protocol's command in its marked segment (`Roles.marked`).
    level_mv: f64 = 0,
    /// The family's sweep (from 0) it is: shuffled, not its place in the run.
    family: u16 = 0,
    /// Its own samples (the sweeps of a family are kept as long as its longest), and
    /// where its current before the step, and its steady current, are measured (from
    /// its first sample; an empty stretch: not measured).
    len: u32 = 0,
    base: [2]u32 = .{ 0, 0 },
    steady: [2]u32 = .{ 0, 0 },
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
    /// A level changes from sweep to sweep (`Roles.iv`): the steady currents against it
    /// are an I-V. False: a family of durations, say; `fit` gives nothing.
    iv: bool = true,
    /// The least and the greatest command of any segment of any sweep, 0 among them;
    /// and of the sweeps' `level_mv`.
    command_range: [2]f64 = .{ 0, 0 },
    level_range: [2]f64 = .{ 0, 0 },

    pub const Options = struct {
        channels: usize,
        current_index: usize,
        command_index: usize,
        pa_per_count: f64,
        mv_per_count: f64,
    };

    /// The sweeps of `plan` (which is not kept), `t.sweep()` samples of each.
    pub fn init(gpa: std.mem.Allocator, plan: *const Plan, t: Timing, start: i64, o: Options) !Family {
        const n = plan.n;
        const cur = try gpa.alloc(i16, n * t.sweep());
        errdefer gpa.free(cur);
        const cmd = try gpa.alloc(i16, n * t.sweep());
        errdefer gpa.free(cmd);
        const sweeps = try gpa.alloc(Sweep, n);
        const r = plan.roles;
        var lo: f64 = 0;
        var hi: f64 = 0;
        var level_lo: f64 = std.math.inf(f64);
        var level_hi: f64 = -std.math.inf(f64);
        for (sweeps, 0..) |*s, k| {
            const at = k * plan.segs;
            const m = at + r.marked;
            s.* = .{ .level_mv = plan.command_mv[m], .family = plan.family[k], .len = plan.sweep_len[k] };
            s.steady = .{ plan.start[m] + plan.len[m] / 2, plan.start[m] + plan.len[m] };
            if (r.baseline) |b| s.base = .{ plan.start[at + b] + plan.len[at + b] / 2, plan.start[at + b] + plan.len[at + b] };
            for (plan.command_mv[at..][0..plan.segs]) |c| {
                lo = @min(lo, c);
                hi = @max(hi, c);
            }
            level_lo = @min(level_lo, s.level_mv);
            level_hi = @max(level_hi, s.level_mv);
        }
        return .{ .gpa = gpa, .t = t, .start = start, .channels = o.channels, .current_index = o.current_index, .command_index = o.command_index, .pa_per_count = o.pa_per_count, .mv_per_count = o.mv_per_count, .cur = cur, .cmd = cmd, .sweeps = sweeps, .iv = r.iv != null, .command_range = .{ lo, hi }, .level_range = .{ level_lo, level_hi } };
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
            if (s.filled == s.base[1] and s.base[1] > s.base[0] and !s.broken) {
                // The time before the step is all there: its second half, as `measure`
                // takes it again when the step is over.
                s.baseline_pa = mean(self.current(k)[s.base[0]..s.base[1]]) * self.pa_per_count;
                s.baseline_known = true;
            }
            if (s.filled == @max(s.steady[1], 1) and !s.broken) {
                self.measure(k);
                measured += 1;
            }
        }
        return measured;
    }

    fn measure(self: *Family, k: usize) void {
        const cur = self.current(k);
        const cmd = self.command(k);
        const s = &self.sweeps[k];
        // The DAC's step shows on the ADC a sample or two after it is played, never
        // before: both stretches end where the waveform's own does.
        const base = s.base;
        const steady = s.steady;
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
        if (!self.iv) return null;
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
    var plan = try Plan.init(testing.allocator, &p, 20_000, 0, 0);
    defer plan.deinit();
    var fam = try Family.init(testing.allocator, &plan, t, start, .{ .channels = 2, .current_index = 0, .command_index = 1, .pa_per_count = 0.5, .mv_per_count = 0.01 });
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
    var gap = try Family.init(testing.allocator, &plan, t, 0, .{ .channels = 2, .current_index = 0, .command_index = 1, .pa_per_count = 0.5, .mv_per_count = 0.01 });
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

pub const segments_example =
    \\name = "T-type: recovery, log-spaced gaps"
    \\kind = "segments"
    \\purpose = "Recovery of T-type current at -100 mV"
    \\holding_mv = -100
    \\interval_ms = 3000
    \\order = "shuffled"
    \\seed = 7
    \\
    \\[[segment]]
    \\name = "baseline"
    \\level_mv = "hold"
    \\duration_ms = 50
    \\
    \\[[segment]]
    \\name = "P1"
    \\level_mv = -40
    \\duration_ms = 150
    \\
    \\[[segment]]
    \\name = "gap"
    \\level_mv = -100
    \\duration_ms = { log_from = 2, log_to = 1000, n = 9 }
    \\
    \\[[segment]]
    \\name = "P2"
    \\level_mv = -40
    \\duration_ms = 150
    \\
    \\[[segment]]
    \\name = "return"
    \\level_mv = "hold"
    \\duration_ms = 300
    \\
    \\[hints]
    \\isolates = """
    \\Two pulses, \
    \\a growing gap."""
    \\block = ["TTA-P2", "Ni2+"]
    \\
;

test "a segments file: its segments, a spacing that gives the family's length, the order, and what is said of it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var msg: Message = .{};
    const p = try parse(a, segments_example, "x", &msg);
    try testing.expectEqual(Kind.segments, p.kind);
    try testing.expectEqualStrings("T-type: recovery, log-spaced gaps", p.name());
    try testing.expectEqualStrings("Recovery of T-type current at -100 mV", p.purpose());
    try testing.expectEqual(5, p.n_segments);
    try testing.expectEqual(9, p.count);
    try testing.expectEqual(9, p.sweeps());
    try testing.expectEqual(-100, p.holding_mv);
    try testing.expectEqual(Order.shuffled, p.order);
    try testing.expectEqual(7, p.seed.?);
    try testing.expect(p.segments[0].hold);
    try testing.expectEqualStrings("gap", p.segments[2].name());
    try testing.expectEqual(null, p.segmentLevel(0, 3));
    try testing.expectEqual(-40.0, p.segmentLevel(1, 3).?);
    // 2 to 1000 ms in equal ratios: 2, 4.35, 9.46 ... 1000.
    try testing.expectApproxEqAbs(2.0, p.segmentMs(2, 0), 1e-9);
    try testing.expectApproxEqAbs(1000.0, p.segmentMs(2, 8), 1e-9);
    try testing.expectApproxEqRel(@sqrt(2.0 * 1000.0), p.segmentMs(2, 4), 1e-9);
    try testing.expectApproxEqRel(2.0 * std.math.pow(f64, 500, 1.0 / 8.0), p.segmentMs(2, 1), 1e-9);
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings("9 sweeps from -100 mV: gap 2 to 1000 ms (log), every 3000 ms, shuffled", summary(&buf, &p));
    // No I-V: no level changes; the sweeps' time is 0 at P1, the first off the holding.
    const r = roles(&p);
    try testing.expectEqual(null, r.iv);
    try testing.expectEqual(1, r.marked);
    try testing.expectEqual(0, r.baseline.?);
    try testing.expect(sameValues(&p, &p));
    var q = p;
    q.list_values[0] = 1;
    try testing.expect(sameValues(&p, &q));
    q.segments[2].duration = .{ .log = .{ .from = 2, .to = 999 } };
    try testing.expect(!sameValues(&p, &q));

    // A list gives the family's length; a step goes with a single level.
    const listed = try parse(a,
        \\kind = "segments"
        \\holding_mv = -90
        \\interval_ms = 2000
        \\repeats = 2
        \\[[segment]]
        \\level_mv = "hold"
        \\duration_ms = 100
        \\[[segment]]
        \\name = "prepulse"
        \\level_step_mv = 10
        \\level_mv = -110
        \\duration_ms = [100, 200, 400]
        \\[[segment]]
        \\name = "test"
        \\level_mv = [-40, -45, -50]
        \\duration_ms = 200
    , "listed", &msg);
    try testing.expectEqual(3, listed.count);
    try testing.expectEqual(6, listed.sweeps());
    try testing.expectEqual(-90.0, listed.segmentLevel(1, 2).?);
    try testing.expectEqual(400.0, listed.segmentMs(1, 2));
    try testing.expectEqual(-50.0, listed.segmentLevel(2, 2).?);
    try testing.expectEqualStrings("listed", listed.name());
    try testing.expectEqualStrings("6 sweeps (2 x 3) from -90 mV: prepulse -110 to -90 mV, prepulse 100 to 400 ms (list), test -40 to -50 mV (list), every 2000 ms", summary(&buf, &listed));
    try testing.expectEqual(1, roles(&listed).iv.?);
    try testing.expectEqual(0, roles(&listed).baseline.?);
}

test "what is wrong in a segments file is said with its line and the segment, and the file is no protocol" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Case = struct { from: []const u8, to: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{ .from = "duration_ms = { log_from = 2, log_to = 1000, n = 9 }", .to = "duration_ms = [2, 5, 10, 20, 50, 100, 200, 500]\nduration_step_ms = 1", .says = "duration_step_ms goes with a single duration_ms, and segment 3 \"gap\"'s is a list" },
        .{ .from = "interval_ms = 3000", .to = "interval_ms = 3000\nsweeps = 10", .says = "line 23: segment 3 \"gap\"'s duration_ms gives 9 values, and sweeps = 10 (line 6): one value a sweep of the family" },
        .{ .from = "duration_ms = { log_from = 2, log_to = 1000, n = 9 }", .to = "duration_ms = [2, 5, 10, 20, 50, 100, 200, 500, 1000]", .says = "" },
        .{ .from = "name = \"P2\"\nlevel_mv = -40", .to = "name = \"P2\"\nlevel_mv = [-40, -40]", .says = "line 26: segment 4 \"P2\"'s level_mv lists 2 values, and the family has 9 sweeps (as segment 3 \"gap\"'s duration_ms on line 22 gives it): one value a sweep" },
        .{ .from = "{ log_from = 2, log_to = 1000, n = 9 }", .to = "{ log_from = 2, log_too = 1000, n = 9 }", .says = "a spacing has no 'log_too' (did you mean 'log_to'?)" },
        .{ .from = "{ log_from = 2, log_to = 1000, n = 9 }", .to = "{ log_from = 0, log_to = 1000, n = 9 }", .says = "both must be more than 0 ms" },
        .{ .from = "{ log_from = 2, log_to = 1000, n = 9 }", .to = "20", .says = "the file has no sweeps: a segments protocol needs it, unless a list of values in a segment gives it" },
        .{ .from = "{ log_from = 2, log_to = 1000, n = 9 }", .to = "20\nduration_step_ms = 200", .says = "the file has no sweeps" },
        .{ .from = "level_mv = \"hold\"\nduration_ms = 50", .to = "level_mv = \"hld\"\nduration_ms = 50", .says = "line 11: level_mv = \"hld\": a level is a number of mV at the cell, \"hold\"" },
        .{ .from = "level_mv = \"hold\"\nduration_ms = 50", .to = "level_mv = \"hold\"\nlevel_step_mv = 5\nduration_ms = 50", .says = "segment 1 \"baseline\" is at \"hold\", and level_step_mv steps a level" },
        .{ .from = "name = \"P1\"\nlevel_mv = -40", .to = "name = \"P1\"\nlevel_mv = -1040", .says = "line 16: level_mv = -1040 is not within 1000 mV" },
        .{ .from = "name = \"P1\"\nlevel_mv = -40\nduration_ms = 150", .to = "name = \"P1\"\nlevel_mv = -40\nduration_ms = 150\nlevel_step_mv = -200", .says = "segment 2 \"P1\" is -1040 mV in sweep 6: a level is within 1000 mV" },
        .{ .from = "name = \"P1\"\nlevel_mv = -40", .to = "name = \"P1\"\nlevel_mv = -40\nlevle_mv = 2", .says = "a [[segment]] has no key 'levle_mv' (it is given 2) (did you mean 'level_mv'?)" },
        .{ .from = "name = \"P1\"\nlevel_mv = -40\n", .to = "name = \"P1\"\n", .says = "segment 2 \"P1\" has no level_mv" },
        .{ .from = "holding_mv = -100\n", .to = "", .says = "the file has no holding_mv" },
        .{ .from = "order = \"shuffled\"", .to = "order = \"shuffle\"", .says = "order = \"shuffle\" is not an order of sweeps (did you mean \"shuffled\"?)" },
        .{ .from = "order = \"shuffled\"", .to = "order = \"in order\"", .says = "seed is for order = \"shuffled\"" },
        .{ .from = "interval_ms = 3000", .to = "interval_ms = 1500", .says = "interval_ms = 1500 is less than sweep 9 (1650 ms: its segments' durations together)" },
        .{ .from = "[hints]", .to = "[hint]", .says = "a protocol file has no table [hint] (did you mean 'hints'?)" },
        .{ .from = "block = [\"TTA-P2\", \"Ni2+\"]", .to = "block = 3", .says = "[hints] holds texts (or lists of texts): block is a number" },
        .{ .from = "seed = 7", .to = "seed = 7\ndac_limit_mv = 5000", .says = "a segments protocol file has no key 'dac_limit_mv'" },
    };
    for (cases) |c| {
        const text = try std.mem.replaceOwned(u8, arena_state.allocator(), segments_example, c.from, c.to);
        try testing.expect(!std.mem.eql(u8, text, segments_example));
        var msg: Message = .{};
        if (c.says.len == 0) {
            _ = try parse(arena_state.allocator(), text, "x", &msg);
            continue;
        }
        testing.expectError(error.BadProtocol, parse(arena_state.allocator(), text, "x", &msg)) catch |e| {
            std.debug.print("for {s}: parsed\n", .{c.to});
            return e;
        };
        if (std.mem.indexOf(u8, msg.get(), c.says) == null) {
            std.debug.print("for {s}\nsaid: {s}\nwanted: {s}\n", .{ c.to, msg.get(), c.says });
            return error.TestUnexpectedResult;
        }
    }
}

test "a segments protocol at the rig: the command is the level less the amplifier's holding; the limit, the stretch and the interval say which sweep and segment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var msg: Message = .{};
    const p = try parse(a, segments_example, "x", &msg);
    // 20 mV/V and 500 mV at the DAC: 10 mV either way from the holding. P1 is -40 mV at
    // the cell, 60 mV from -100: refused, naming it.
    const rig: Rig = .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 500, .command_mv_per_v = 20 };
    try testing.expect(checkAt(&p, rig, -100, &msg) == null);
    try testing.expectEqualStrings("refused: sweep 1, segment 2 \"P1\" is -40 mV at the cell: +60 mV from the holding of -100 mV (3000.0 mV at the DAC). dac_limit_mv = 500 at 20 mV/V allows -10 to +10 mV from the holding (-110 to -90 mV at the cell). Nothing of this protocol is played", msg.get());
    const wide: Rig = .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 5000, .command_mv_per_v = 20 };
    const t = checkAt(&p, wide, -100, &msg).?;
    // The longest sweep (a gap of 1000 ms) is 1650 ms; time 0 at P1.
    try testing.expectEqual(Timing{ .pre = 1000, .step = 3000, .post = 29_000, .interval = 60_000 }, t);
    try testing.expectEqual(33_000, t.sweep());
    try testing.expect(checkAt(&p, wide, null, &msg) == null);
    try testing.expect(std.mem.startsWith(u8, msg.get(), "refused: this protocol's levels are potentials at the cell, and the amplifier's holding is not known"));
    // Played from -70 instead: P1 is +30 from it, still within 100 mV.
    try testing.expect(checkAt(&p, wide, -70, &msg) != null);
    try testing.expect(checkAt(&p, wide, 70, &msg) == null);
    try testing.expect(std.mem.indexOf(u8, msg.get(), "sweep 1, segment 2 \"P1\" is -40 mV at the cell: -110 mV from the holding of 70 mV (-5500.0 mV at the DAC)") != null);
    // Off: nothing reaches the cell.
    try testing.expect(checkAt(&p, .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 5000, .command_mv_per_v = 0 }, -100, &msg) == null);
    // A stretch of 1.5 s: the sweep of 1650 ms is too long. An interval of 1700 ms
    // leaves 50 ms after it.
    try testing.expect(checkAt(&p, .{ .sample_rate = 20_000, .region_samples = 30_000, .dac_limit_mv = 5000, .command_mv_per_v = 20 }, -100, &msg) == null);
    try testing.expectEqualStrings("refused: sweep 9 is 1650 ms in all, longer than the 1401 plays here: at most 1350 ms (the stretch of memory it plays over and over is 1500 ms, less 150 ms to change it in; wave_s of [ced1401] makes it longer)", msg.get());
    var tight = p;
    tight.interval_ms = 1700;
    try testing.expect(checkAt(&tight, wide, -100, &msg) == null);
    try testing.expectEqualStrings("refused: interval_ms = 1700 leaves less than 150 ms between the end of sweep 9 (1650 ms) and the next sweep: the shortest interval for this family is 1800 ms", msg.get());
    tight.interval_ms = 1800;
    try testing.expect(checkAt(&tight, wide, -100, &msg) != null);

    // The plan: shuffled with seed 7, each sweep's segments and commands from -70 mV.
    var plan = try Plan.init(testing.allocator, &p, 20_000, -70, 7);
    defer plan.deinit();
    try testing.expectEqual(9, plan.n);
    try testing.expectEqual(5, plan.segs);
    var seen: [9]bool = @splat(false);
    var in_order = true;
    for (plan.family, 0..) |j, k| {
        seen[j] = true;
        in_order = in_order and j == k;
        const at = k * 5;
        try testing.expectEqual(0, plan.command_mv[at]);
        try testing.expectEqual(-70, plan.level_mv[at]);
        try testing.expectEqual(30, plan.command_mv[at + 1]);
        try testing.expectEqual(-30, plan.command_mv[at + 2]);
        try testing.expectEqual(-100, plan.level_mv[at + 2]);
        try testing.expectEqual(samples(p.segmentMs(2, j), 20_000), plan.len[at + 2]);
        try testing.expectEqual(1000 + 3000, plan.start[at + 2]);
        try testing.expectEqual(plan.start[at + 4] + 6000, plan.sweep_len[k]);
        try testing.expectEqual(1, plan.segmentAt(k, 1000).?);
        try testing.expectEqual(0, plan.segmentAt(k, 999).?);
        try testing.expectEqual(null, plan.segmentAt(k, plan.sweep_len[k]));
    }
    try testing.expect(!in_order);
    for (seen) |b| try testing.expect(b);
    try testing.expectEqual(33_000, plan.longest);
    // The same seed, the same order; another, another.
    var again = try Plan.init(testing.allocator, &p, 20_000, -100, 7);
    defer again.deinit();
    try testing.expectEqualSlices(u16, plan.family, again.family);
    var order: [9]u16 = undefined;
    playOrder(&p, 8, &order);
    try testing.expect(!std.mem.eql(u16, plan.family, &order));
    // Written out here so that it never changes: seed 7 gives this order.
    try testing.expectEqualSlices(u16, &.{ 2, 6, 5, 1, 7, 8, 0, 4, 3 }, plan.family);
    // Repeats: each pass a whole family in its own order.
    var twice = p;
    twice.repeats = 2;
    var order2: [18]u16 = undefined;
    playOrder(&twice, 7, &order2);
    for (0..2) |pass| {
        var got: [9]bool = @splat(false);
        for (order2[pass * 9 ..][0..9]) |j| got[j] = true;
        for (got) |b| try testing.expect(b);
    }
    try testing.expect(!std.mem.eql(u16, order2[0..9], order2[9..18]));
}

test "a family of segments: every sweep measured at its own times, the I-V of the segment whose level changes; none where only a duration does" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var msg: Message = .{};
    const p = try parse(a,
        \\kind = "segments"
        \\holding_mv = -70
        \\interval_ms = 600
        \\order = "shuffled"
        \\seed = 3
        \\[[segment]]
        \\level_mv = "hold"
        \\duration_ms = 20
        \\[[segment]]
        \\name = "pre"
        \\level_mv = -80
        \\duration_ms = [10, 30, 20]
        \\[[segment]]
        \\name = "test"
        \\level_mv = [-75, -65, -60]
        \\duration_ms = 100
        \\[[segment]]
        \\level_mv = "hold"
        \\duration_ms = 50
    , "f", &msg);
    const rig: Rig = .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 500, .command_mv_per_v = 20 };
    const t = checkAt(&p, rig, -70, &msg).?;
    var plan = try Plan.init(testing.allocator, &p, 20_000, -70, 3);
    defer plan.deinit();
    try testing.expectEqual(plan.longest, t.sweep());
    const start: i64 = 1000;
    var fam = try Family.init(testing.allocator, &plan, t, start, .{ .channels = 2, .current_index = 0, .command_index = 1, .pa_per_count = 0.5, .mv_per_count = 0.01 });
    defer fam.deinit();
    try testing.expect(fam.iv);
    try testing.expectEqual([2]f64{ -10, 10 }, fam.command_range);
    // A resistor of 500 megohms: 2 pA a mV of command, 3 pA standing.
    var block: [2 * 64]i16 = undefined;
    var n: i64 = 0;
    while (n < start + 3 * 12_000) : (n += 64) {
        for (0..64) |j| {
            const d = n + @as(i64, @intCast(j)) - start;
            var mv: f64 = 0;
            if (d >= 0 and @divFloor(d, 12_000) < 3) {
                const k: usize = @intCast(@divFloor(d, 12_000));
                if (plan.segmentAt(k, @intCast(@mod(d, 12_000)))) |i| mv = plan.command_mv[k * plan.segs + i];
            }
            block[2 * j] = @intFromFloat(@round((3 + mv * 2) / 0.5));
            block[2 * j + 1] = @intFromFloat(@round(mv / 0.01));
        }
        _ = fam.feed(n, &block);
    }
    try testing.expectEqual(3, fam.measuredCount());
    for (fam.sweeps, 0..) |s, k| {
        const j = plan.family[k];
        try testing.expectEqual(j, s.family);
        try testing.expectApproxEqAbs(p.segmentLevel(2, j).? + 70, s.level_mv, 1e-9);
        try testing.expectApproxEqAbs(s.level_mv, s.step_mv, 0.001);
        try testing.expectApproxEqAbs(s.level_mv * 2, s.steady_pa, 0.26);
        try testing.expectApproxEqAbs(3.0, s.baseline_pa, 0.01);
        // Its step at its own time: after its own pre.
        try testing.expectEqual(400 + plan.len[k * 4 + 1] + 1000, s.steady[0]);
    }
    try testing.expectApproxEqRel(500.0, fam.fit().?.mohm.?, 0.01);

    // Only a duration changes: no I-V.
    var dur = try parse(a, segments_example, "x", &msg);
    dur.order = .in_order;
    var plan2 = try Plan.init(testing.allocator, &dur, 20_000, -100, 0);
    defer plan2.deinit();
    var fam2 = try Family.init(testing.allocator, &plan2, checkAt(&dur, .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 5000, .command_mv_per_v = 20 }, -100, &msg).?, 0, .{ .channels = 2, .current_index = 0, .command_index = 1, .pa_per_count = 0.5, .mv_per_count = 0.01 });
    defer fam2.deinit();
    try testing.expect(!fam2.iv);
    try testing.expect(fam2.fit() == null);
}

test "the gallery (examples/protocols/gallery): every template is read as a protocol, and each passes the limits at its own holding on a 1401 at 20 kHz with wave_s = 4, at 100 mV/V and dac_limit_mv = 1500; those within 100 mV of their holding at 20 mV/V and 5000 too" {
    const io = testing.io;
    const dir = "examples/protocols/gallery";
    Io.Dir.cwd().access(io, dir, .{}) catch return error.SkipZigTest;
    const lib = try testing.allocator.create(Library);
    defer testing.allocator.destroy(lib);
    lib.* = .{};
    lib.scan(testing.allocator, io, dir);
    try testing.expectEqual(14, lib.n);
    for (lib.slice()) |*e| {
        if (!e.usable) {
            std.debug.print("{s}: {s}\n", .{ e.file(), e.message.get() });
            return error.TestUnexpectedResult;
        }
        const p = &e.request.p;
        try testing.expectEqual(Kind.segments, p.kind);
        try testing.expect(p.purpose().len > 0);
        var msg: Message = .{};
        const fast: Rig = .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 1500, .command_mv_per_v = 100 };
        _ = check(p, fast, &msg) orelse {
            std.debug.print("{s}: {s}\n", .{ e.file(), msg.get() });
            return error.TestUnexpectedResult;
        };
        var furthest: f64 = 0;
        for (0..p.count) |j| for (0..p.n_segments) |i| if (p.segmentLevel(i, j)) |v| {
            furthest = @max(furthest, @abs(v - p.holding_mv));
        };
        const slow: Rig = .{ .sample_rate = 20_000, .region_samples = 80_000, .dac_limit_mv = 5000, .command_mv_per_v = 20 };
        try testing.expectEqual(furthest <= 100, check(p, slow, &msg) != null);
    }
}
