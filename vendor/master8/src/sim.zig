//! A fake Master-8: takes the same keystrokes, keeps the same state, and answers CHECKs in the
//! format captured from the real box (`testdata/probe-2026-12-04-8N1/`). Everything except the
//! physical port can be tested against it.
//!
//! What the real box does that this one GUESSES (to be checked on hardware, then fixed here):
//! - How it stores a mantissa with a decimal point. Taken here as shifting the point away:
//!   `1.4 E 3` -> `0014. -4`, which matches `I4 1666. -5` seen on the box.
//! - What happens on a limit violation besides the `Xc Err` display: here the setting is
//!   refused and the old value kept.
//! - An exponent ENTER with no digits: taken as exponent 0.
//! - Whether `Z a b E` disconnects like `X X a b E`: taken as yes.
//! - The `B 1` echo: not modelled (nothing was echoed in the probe).

const std = @import("std");
const protocol = @import("protocol.zig");
const readback = @import("readback.zig");
const Mode = protocol.Mode;
const Quantity = protocol.Quantity;
const Param = protocol.Param;

pub const paradigm_count = 8;

pub const ParadigmState = struct {
    channels: [8]readback.ChannelState = @splat(.{}),
    /// links[src - 1][dst - 1]: the link exists. Whether it is operational is derived.
    links: [8][8]bool = @splat(@splat(false)),
};

pub const Event = union(enum) {
    /// A manual trigger key on a channel in TRIG or TRAIN (the box ignores it otherwise).
    trigger: u8,
    /// A digit key on a DC channel toggles its output.
    dc_toggle: u8,
    /// The box would show `<letter><channel> Err`.
    err: struct { letter: u8, channel: u8 },
    paradigm_switch: u8,
};

pub const Sim = struct {
    paradigms: [paradigm_count]ParadigmState = @splat(.{}),
    current: u8 = 1,
    echo: u8 = 0,
    /// Bytes the box would send to the PC.
    out: std.ArrayList(u8) = .empty,
    events: std.ArrayList(Event) = .empty,
    gpa: std.mem.Allocator,

    /// Keys typed since the last completed command.
    pending: [32]u8 = undefined,
    pending_len: u8 = 0,

    pub fn init(gpa: std.mem.Allocator) Sim {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Sim) void {
        s.out.deinit(s.gpa);
        s.events.deinit(s.gpa);
    }

    pub fn cur(s: *Sim) *ParadigmState {
        return &s.paradigms[s.current - 1];
    }

    /// Feed bytes as if they arrived on the serial line.
    pub fn feed(s: *Sim, bytes: []const u8) !void {
        for (bytes) |b| try s.key(b);
    }

    /// Takes what the box has sent so far.
    pub fn takeOutput(s: *Sim) ![]u8 {
        return s.out.toOwnedSlice(s.gpa);
    }

    fn key(s: *Sim, b: u8) !void {
        if (b == ' ') return;
        if (b == 'Y') { // CLEAR DISPLAY: abandon what is being typed
            s.pending_len = 0;
            return;
        }
        // A digit on its own is a manual trigger.
        if (s.pending_len == 0 and b >= '1' and b <= '8') {
            const ch = b - '0';
            const st = &s.cur().channels[ch - 1];
            switch (st.mode) {
                .trig, .train => try s.events.append(s.gpa, .{ .trigger = ch }),
                .dc => try s.events.append(s.gpa, .{ .dc_toggle = ch }),
                else => {},
            }
            return;
        }
        if (s.pending_len == s.pending.len) {
            s.pending_len = 0; // nonsense: drop it, as the box would show an error
            return;
        }
        s.pending[s.pending_len] = b;
        s.pending_len += 1;
        if (b == 'E') {
            if (try s.complete(s.pending[0..s.pending_len])) s.pending_len = 0;
        }
    }

    /// Tries to run `k` (ending in E). Returns false if more keys are needed.
    fn complete(s: *Sim, k: []const u8) !bool {
        const first = k[0];
        if (Param.fromKey(first)) |p| return s.param(p, k);
        return switch (first) {
            'F', 'N', 'G', 'C', 'T', 'O' => s.mode(k),
            'X', 'Z' => s.link(k),
            'A' => s.paradigmKey(k),
            'H' => s.check(k),
            'B' => blk: {
                if (k.len == 3 and k[1] >= '0' and k[1] <= '2') s.echo = k[1] - '0';
                break :blk true;
            },
            else => true, // unknown: dropped
        };
    }

    fn chan(c: u8) ?u8 {
        return if (c >= '1' and c <= '8') c - '0' else null;
    }

    fn mode(s: *Sim, k: []const u8) !bool {
        const m: Mode = switch (k[0]) {
            'F' => .free_run,
            'N' => .train,
            'G' => .trig,
            'C' => .dc,
            'T' => .gate,
            'O' => .off,
            else => unreachable,
        };
        if (k[0] == 'O' and k.len >= 3 and k[1] == 'A') {
            // O A E: all off. O A A E: clear paradigm. O A A A E: clear all paradigms.
            switch (k.len) {
                3 => for (&s.cur().channels) |*c| {
                    c.mode = .off;
                },
                4 => if (k[2] == 'A') {
                    s.cur().* = .{};
                },
                5 => if (k[2] == 'A' and k[3] == 'A') {
                    s.paradigms = @splat(.{});
                },
                else => {},
            }
            return true;
        }
        if (k.len != 3) return true;
        const ch = chan(k[1]) orelse return true;
        if (m == .gate and ch > 2) return true;
        var next = s.settingsOf(ch);
        next.mode = m;
        if (protocol.check(next)) |v| {
            try s.events.append(s.gpa, .{ .err = .{ .letter = v.letter, .channel = ch } });
            return true;
        }
        s.cur().channels[ch - 1].mode = m;
        return true;
    }

    /// `D c <mantissa> E <exponent> E`
    fn param(s: *Sim, p: Param, k: []const u8) !bool {
        const first_e = std.mem.indexOfScalar(u8, k, 'E').?;
        if (first_e == k.len - 1) return false; // still typing the exponent
        if (k.len < 4) return true;
        const ch = chan(k[1]) orelse return true;
        const mant = k[2..first_e];
        const exp_text = k[first_e + 1 .. k.len - 1];
        const exp: i8 = if (exp_text.len == 0) 0 else std.fmt.parseInt(i8, exp_text, 10) catch return true;

        // Shift the decimal point away: 1.4 E 3 -> m 14, p -4.
        var m: u32 = 0;
        var frac: i8 = 0;
        var point = false;
        var digits: u8 = 0;
        for (mant) |c| switch (c) {
            '0'...'9' => {
                m = m * 10 + (c - '0');
                digits += 1;
                if (point) frac += 1;
            },
            '.' => point = true,
            else => return true,
        };
        // Leading zeros do not count against the 4 digits.
        if (digits == 0 or m > 9999) {
            try s.events.append(s.gpa, .{ .err = .{ .letter = p.key(), .channel = ch } });
            return true;
        }
        // M takes the exponent as a power of ten up; times as a power down.
        const q: Quantity = if (p == .m) .{ .m = m, .p = exp - frac } else .{ .m = m, .p = -exp - frac };

        var next = s.settingsOf(ch);
        switch (p) {
            .m => next.m = std.math.cast(u32, q.toCount() orelse return true) orelse return true,
            else => {
                const ns = q.toNanoseconds() orelse return true;
                switch (p) {
                    .duration => next.duration = ns,
                    .delay => next.delay = ns,
                    .interval => next.interval = ns,
                    .m => unreachable,
                }
            },
        }
        if (protocol.check(next)) |v| {
            try s.events.append(s.gpa, .{ .err = .{ .letter = v.letter, .channel = ch } });
            return true;
        }
        const ps = &s.cur().channels[ch - 1].params;
        switch (p) {
            .duration => ps.duration = q,
            .delay => ps.delay = q,
            .interval => ps.interval = q,
            .m => ps.m = q,
        }
        return true;
    }

    /// `X a b E` connect; `X X a b E` or `Z a b E` disconnect; A for all.
    fn link(s: *Sim, k: []const u8) !bool {
        var body = k[1 .. k.len - 1];
        var on = k[0] == 'X';
        if (on and body.len > 0 and body[0] == 'X') {
            on = false;
            body = body[1..];
        }
        if (body.len != 2) return true;
        const srcs = rangeOf(body[0]) orelse return true;
        const dsts = rangeOf(body[1]) orelse return true;
        if (on and (srcs[0] != srcs[1] or dsts[0] != dsts[1])) return true; // connect is 1:1
        var a = srcs[0];
        while (a <= srcs[1]) : (a += 1) {
            var b = dsts[0];
            while (b <= dsts[1]) : (b += 1) {
                if (a != b) s.cur().links[a - 1][b - 1] = on;
            }
        }
        return true;
    }

    fn rangeOf(c: u8) ?[2]u8 {
        if (c == 'A') return .{ 1, 8 };
        const ch = chan(c) orelse return null;
        return .{ ch, ch };
    }

    /// `A p E` switch; `A s d E` copy.
    fn paradigmKey(s: *Sim, k: []const u8) !bool {
        if (k.len == 3) {
            const p = chan(k[1]) orelse return true;
            s.current = p;
            try s.events.append(s.gpa, .{ .paradigm_switch = p });
        } else if (k.len == 4) {
            const a = chan(k[1]) orelse return true;
            const b = chan(k[2]) orelse return true;
            s.paradigms[b - 1] = s.paradigms[a - 1];
        }
        return true;
    }

    fn check(s: *Sim, k: []const u8) !bool {
        var w = s.writer();
        defer s.out = w.toArrayList();
        const body = k[1 .. k.len - 1];
        if (body.len == 0) {
            try s.writeModes(&w.writer);
        } else if (std.mem.eql(u8, body, "A")) {
            try s.writeAll(&w.writer);
        } else if (std.mem.eql(u8, body, "X") or std.mem.eql(u8, body, "XX")) {
            try s.writeTable(&w.writer);
        } else if (body.len == 1) {
            if (chan(body[0])) |ch| try s.writeChannel(&w.writer, ch);
        }
        return true;
    }

    fn writer(s: *Sim) std.Io.Writer.Allocating {
        return .fromArrayList(s.gpa, &s.out);
    }

    // ------------------------------------------------ output in the box's format

    fn writeQuantity(w: *std.Io.Writer, v: ?Quantity) !void {
        if (v) |q| {
            // The box: `-3`, ` 0`. (Zig would print a padded signed zero as `+0`.)
            if (q.p < 0)
                try w.print("{d:0>4}. {d:>2}", .{ q.m, q.p })
            else
                try w.print("{d:0>4}. {d:>2}", .{ q.m, @as(u8, @intCast(q.p)) });
        } else try w.writeAll("FFFF. FF");
    }

    fn writeAll(s: *Sim, w: *std.Io.Writer) !void {
        try w.print("A {d}\r\n\n", .{s.current});
        try s.writeTable(w);
        try w.writeAll("\r\n");
        for (s.cur().channels, 1..) |c, ch| {
            try w.print("{s} {d}   ", .{ c.mode.code(), ch });
            inline for (.{ .duration, .delay, .interval, .m }) |p| {
                try w.print("; {c}{d} ", .{ @as(Param, p).key(), ch });
                try writeQuantity(w, c.params.get(p));
            }
            try w.writeAll("\r\n");
        }
    }

    fn writeChannel(s: *Sim, w: *std.Io.Writer, ch: u8) !void {
        const c = s.cur().channels[ch - 1];
        try w.print("\r\n{s} {d}   \r\n", .{ c.mode.code(), ch });
        inline for (.{ .duration, .delay, .interval, .m }) |p| {
            try w.print("{c}{d} ", .{ @as(Param, p).key(), ch });
            try writeQuantity(w, c.params.get(p));
            try w.writeAll("\r\n");
        }
        try w.writeAll("\r\n");
    }

    fn writeTable(s: *Sim, w: *std.Io.Writer) !void {
        try w.writeAll("\r\n=>1 2 3 4 5 6 7 8 \r\n");
        for (0..8) |a| {
            try w.print("{d} ", .{a + 1});
            for (0..8) |b| {
                const mark: u8 = if (!s.cur().links[a][b]) ' ' else if (s.operational(a, b)) '*' else '+';
                try w.writeByte(mark);
                if (b < 7) try w.writeByte(' ');
            }
            try w.writeAll("|\r\n");
        }
        try w.writeAll("  - - - - - - - - \r\n");
    }

    /// The manual: target in TRIG or TRAIN, source not OFF.
    fn operational(s: *Sim, a: usize, b: usize) bool {
        const p = s.cur();
        return p.channels[a].mode != .off and (p.channels[b].mode == .trig or p.channels[b].mode == .train);
    }

    fn writeModes(s: *Sim, w: *std.Io.Writer) !void {
        // Order seen on the box: TG before TR. The rest of the order is a guess.
        const order = [_]Mode{ .free_run, .gate, .dc, .trig, .train };
        for (order) |m| {
            var any = false;
            for (s.cur().channels) |c| if (c.mode == m) {
                any = true;
            };
            if (!any) continue;
            try w.print("\r\n{s} ", .{m.code()});
            var n: usize = 0;
            for (s.cur().channels, 1..) |c, ch| if (c.mode == m) {
                try w.print("{d}.", .{ch});
                n += 1;
            };
            // Padded to 4 characters after the code, as `2.  ` and `3.5.6.`
            var pad = 4 -| n * 2;
            while (pad > 0) : (pad -= 1) try w.writeByte(' ');
            try w.writeAll(" \r\n");
        }
        try w.print("\r\nA  {d}.   \r\n", .{s.current});
    }

    fn settingsOf(s: *Sim, ch: u8) protocol.Settings {
        const p = s.cur();
        const c = p.channels[ch - 1];
        var triggers = false;
        for (p.links[ch - 1]) |l| triggers = triggers or l;
        return .{
            .mode = c.mode,
            .duration = if (c.params.duration) |q| q.toNanoseconds() else null,
            .delay = if (c.params.delay) |q| q.toNanoseconds() else null,
            .interval = if (c.params.interval) |q| q.toNanoseconds() else null,
            .m = if (c.params.m) |q| std.math.cast(u32, q.toCount() orelse 0) else null,
            .triggers_others = triggers,
        };
    }

    /// Loads a paradigm parsed from a real `H A E` reply.
    pub fn load(s: *Sim, p: readback.Paradigm) void {
        s.current = p.number;
        const st = s.cur();
        st.channels = p.channels;
        for (p.links, 0..) |row, a| for (row, 0..) |l, b| {
            st.links[a][b] = l != .none;
        };
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn checkReply(s: *Sim, cmd: []const u8) ![]u8 {
    try s.feed(cmd);
    return s.takeOutput();
}

test "loaded from the real H A E, the sim answers byte for byte like the box" {
    var s = Sim.init(testing.allocator);
    defer s.deinit();
    s.load(try readback.parseParadigm(@embedFile("fixture/check-all")));

    const cases = .{
        .{ "HAE", @embedFile("fixture/check-all") },
        .{ "H1E", @embedFile("fixture/check-ch1") },
        .{ "HXE", @embedFile("fixture/check-conn") },
        .{ "HE", @embedFile("fixture/check-modes") },
        .{ "H A E", @embedFile("fixture/check-all") },
    };
    inline for (cases) |c| {
        const got = try checkReply(&s, c[0]);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(c[1], got);
    }
}

test "settings sent through protocol read back through readback" {
    var s = Sim.init(testing.allocator);
    defer s.deinit();
    try s.feed((try protocol.setTime(.duration, 7, 2 * protocol.ns_per_ms)).slice());
    try s.feed((try protocol.setTime(.interval, 7, 500 * protocol.ns_per_ms)).slice());
    try s.feed((try protocol.setMode(7, .free_run)).slice());
    try s.feed((try protocol.setTime(.duration, 8, 1_400 * protocol.ns_per_us)).slice());
    try s.feed((try protocol.setM(8, 400)).slice());
    try s.feed((try protocol.setMode(8, .trig)).slice());
    try s.feed((try protocol.connect(7, 8)).slice());

    const out = try checkReply(&s, protocol.check_all);
    defer testing.allocator.free(out);
    const p = try readback.parseParadigm(out);
    try testing.expectEqual(Mode.free_run, p.channels[6].mode);
    try testing.expectEqual(@as(?u64, 2_000_000), p.channels[6].params.duration.?.toNanoseconds());
    try testing.expectEqual(@as(?u64, 500_000_000), p.channels[6].params.interval.?.toNanoseconds());
    try testing.expectEqual(@as(?u64, 1_400_000), p.channels[7].params.duration.?.toNanoseconds());
    try testing.expectEqual(@as(?u64, 400), p.channels[7].params.m.?.toCount());
    try testing.expectEqual(readback.Link.active, p.links[6][7]);
    try testing.expectEqual(@as(usize, 0), s.events.items.len);
}

test "limits are enforced as errors, old value kept" {
    var s = Sim.init(testing.allocator);
    defer s.deinit();
    try s.feed("D7 2 E 3 E"); // 2 ms
    try s.feed("I7 2 E 3 E"); // fine while OFF
    try s.feed("F7E"); // free-run: interval must exceed duration + 9 µs
    try testing.expectEqual(Mode.off, s.cur().channels[6].mode);
    try testing.expectEqual(@as(u8, 'R'), s.events.items[0].err.letter);
    try s.feed("D7 30 E 6 E"); // 30 µs < 40 µs
    try testing.expectEqual(@as(u8, 'D'), s.events.items[1].err.letter);
    try testing.expectEqual(@as(?u64, 2_000_000), s.cur().channels[6].params.duration.?.toNanoseconds());
}

test "triggers, all off, disconnect" {
    var s = Sim.init(testing.allocator);
    defer s.deinit();
    try s.feed("G8E8");
    try testing.expectEqual(Event{ .trigger = 8 }, s.events.items[0]);
    try s.feed("7"); // OFF: ignored
    try testing.expectEqual(@as(usize, 1), s.events.items.len);
    try s.feed("X78E");
    try testing.expect(s.cur().links[6][7]);
    try s.feed("XX78E");
    try testing.expect(!s.cur().links[6][7]);
    try s.feed("OAE");
    try testing.expectEqual(Mode.off, s.cur().channels[7].mode);
}
