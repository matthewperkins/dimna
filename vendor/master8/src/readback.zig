//! Pure: parse the text the Master-8 sends back for CHECK commands. Written against replies
//! captured from the real box on 2026-12-04 (`testdata/probe-2026-12-04-8N1/`):
//!
//!   H A E   A 1 / connection table / one line per channel:
//!           `TR 2   ; D2 0008. -3; L2 0100. -4; I2 0050. -3; M2 0400.  0`
//!   H c E   `OF 1   ` then `D1 0001. -3`, `L1 FFFF. FF`, `I1 ...`, `M1 ...`, one per line
//!   H X E   `=>1 2 3 4 5 6 7 8 ` then rows `5           *    |`
//!   H E     `TG 3.5.6. `, `TR 2.   `, `A  1.   `: channels per active mode, then the paradigm
//!
//! Lines end CR LF (stray bare LFs occur). Values are a 4-digit mantissa, a '.', and a signed
//! exponent: `0008. -3` = 8 ms. Unset values read `FFFF. FF`.
//!
//! In the connection table, rows are sources and columns targets (the header reads `=>`).
//! Verified 2026-12-04: after `X 7 8 E` the mark appeared in row 7, column 8.

const std = @import("std");
const protocol = @import("protocol.zig");
const Mode = protocol.Mode;
const Quantity = protocol.Quantity;

pub const Error = error{Malformed};

/// ' ' none, '+' exists but inactive, '*' operational.
pub const Link = enum { none, inactive, active };

pub const Params = struct {
    duration: ?Quantity = null,
    delay: ?Quantity = null,
    interval: ?Quantity = null,
    m: ?Quantity = null,

    pub fn get(p: Params, which: protocol.Param) ?Quantity {
        return switch (which) {
            .duration => p.duration,
            .delay => p.delay,
            .interval => p.interval,
            .m => p.m,
        };
    }

    fn set(p: *Params, which: protocol.Param, v: ?Quantity) void {
        switch (which) {
            .duration => p.duration = v,
            .delay => p.delay = v,
            .interval => p.interval = v,
            .m => p.m = v,
        }
    }
};

pub const ChannelState = struct {
    mode: Mode = .off,
    params: Params = .{},
};

/// links[src - 1][dst - 1].
pub const Links = [8][8]Link;

pub const Paradigm = struct {
    number: u8,
    links: Links,
    channels: [8]ChannelState,
};

pub const ChannelReply = struct {
    channel: u8,
    state: ChannelState,
};

pub const ModesReply = struct {
    paradigm: u8,
    /// Channels not listed are OFF.
    modes: [8]Mode,
};

/// `H A E`.
pub fn parseParadigm(text: []const u8) Error!Paradigm {
    var lines = Lines.init(text);
    var number: ?u8 = null;
    var links: ?Links = null;
    var channels: [8]ChannelState = @splat(.{});
    var seen: [8]bool = @splat(false);

    while (lines.next()) |line| {
        if (line.len >= 2 and line[0] == 'A' and number == null and std.mem.indexOfScalar(u8, line, ';') == null) {
            number = try paradigmNumber(line[1..]);
        } else if (std.mem.startsWith(u8, line, "=>")) {
            links = try parseTableRows(&lines);
        } else if (std.mem.indexOfScalar(u8, line, ';') != null) {
            const c = try parseChannelLine(line);
            channels[c.channel - 1] = c.state;
            seen[c.channel - 1] = true;
        } else return error.Malformed;
    }
    for (seen) |s| if (!s) return error.Malformed;
    return .{ .number = number orelse return error.Malformed, .links = links orelse return error.Malformed, .channels = channels };
}

/// `H c E`.
pub fn parseChannel(text: []const u8) Error!ChannelReply {
    var lines = Lines.init(text);
    const head = lines.next() orelse return error.Malformed;
    const ch, const mode = try modeAndChannel(head);
    var state: ChannelState = .{ .mode = mode };
    var got: u8 = 0;
    while (lines.next()) |line| {
        const which, const c, const v = try parseField(line);
        if (c != ch) return error.Malformed;
        state.params.set(which, v);
        got += 1;
    }
    if (got != 4) return error.Malformed;
    return .{ .channel = ch, .state = state };
}

/// `H X E`.
pub fn parseConnections(text: []const u8) Error!Links {
    var lines = Lines.init(text);
    const head = lines.next() orelse return error.Malformed;
    if (!std.mem.startsWith(u8, head, "=>")) return error.Malformed;
    const links = try parseTableRows(&lines);
    if (lines.next() != null) return error.Malformed;
    return links;
}

/// `H E`.
pub fn parseModes(text: []const u8) Error!ModesReply {
    var lines = Lines.init(text);
    var modes: [8]Mode = @splat(.off);
    var paradigm: ?u8 = null;
    while (lines.next()) |line| {
        if (line.len < 3) return error.Malformed;
        const list = std.mem.trim(u8, line[2..], " ");
        if (line[0] == 'A' and line[1] == ' ') {
            paradigm = try paradigmNumber(list);
            continue;
        }
        const mode = Mode.fromCode(line[0..2]) orelse return error.Malformed;
        // `3.5.6.`: digits each followed by '.'
        var i: usize = 0;
        while (i < list.len) : (i += 1) {
            const c = list[i];
            if (c == '.') continue;
            if (c < '1' or c > '8') return error.Malformed;
            modes[c - '1'] = mode;
        }
    }
    return .{ .paradigm = paradigm orelse return error.Malformed, .modes = modes };
}

/// A value: `0008. -3`, `1000.  0`, `FFFF. FF` (unset -> null).
pub fn parseQuantity(text: []const u8) Error!?Quantity {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    const mant = it.next() orelse return error.Malformed;
    const exp = it.next() orelse return error.Malformed;
    if (it.next() != null) return error.Malformed;
    if (std.mem.eql(u8, mant, "FFFF.") and std.mem.eql(u8, exp, "FF")) return null;

    var m: u32 = 0;
    var digits: u8 = 0;
    var frac: i8 = 0;
    var after_point = false;
    for (mant) |c| switch (c) {
        '0'...'9' => {
            m = m * 10 + (c - '0');
            digits += 1;
            if (after_point) frac += 1;
        },
        '.' => {
            if (after_point) return error.Malformed;
            after_point = true;
        },
        else => return error.Malformed,
    };
    if (digits == 0 or digits > 6) return error.Malformed;
    const e = std.fmt.parseInt(i8, exp, 10) catch return error.Malformed;
    return .{ .m = m, .p = e - frac };
}

/// Whether `text` is a whole reply to the CHECK `keys` (spaces ignored), so the reader can
/// stop waiting. False for anything it does not know: the caller then waits for silence.
pub fn complete(keys: []const u8, text: []const u8) bool {
    var k: [8]u8 = undefined;
    var n: usize = 0;
    for (keys) |c| if (c != ' ') {
        if (n == k.len) return false;
        k[n] = c;
        n += 1;
    };
    const cmd = k[0..n];
    if (!std.mem.endsWith(u8, text, "\r\n")) return false;
    if (std.mem.eql(u8, cmd, "HAE")) {
        // 8 channel lines, the last one for channel 8.
        return std.mem.count(u8, text, ";") == 32 and std.mem.find(u8, text, "M8 ") != null;
    }
    if (std.mem.eql(u8, cmd, "HXE") or std.mem.eql(u8, cmd, "HXXE")) {
        return std.mem.find(u8, text, "  - - - - - - - - \r\n") != null;
    }
    if (std.mem.eql(u8, cmd, "HE")) {
        // Ends with the paradigm line `A  1.   `.
        const trimmed = std.mem.trimEnd(u8, text, "\r\n ");
        const line_start = if (std.mem.findScalarLast(u8, trimmed, '\n')) |i| i + 1 else 0;
        return std.mem.startsWith(u8, trimmed[line_start..], "A ");
    }
    if (cmd.len == 3 and cmd[0] == 'H' and cmd[1] >= '1' and cmd[1] <= '8' and cmd[2] == 'E') {
        // The M line, then an empty line.
        var mline: [3]u8 = .{ 'M', cmd[1], ' ' };
        return std.mem.find(u8, text, &mline) != null and std.mem.endsWith(u8, text, "\r\n\r\n");
    }
    return false;
}

test "complete: the captured replies, and every cut of them" {
    const cases = .{
        .{ "HAE", fixture_all },
        .{ "H1E", fixture_ch1 },
        .{ "HXE", fixture_conn },
        .{ "HE", fixture_modes },
    };
    inline for (cases) |c| {
        try testing.expect(complete(c[0], c[1]));
        for (0..c[1].len - 1) |cut| {
            // A reply cut short must never look complete... except where only trailing
            // line breaks are missing and the content is all there, which never happens
            // mid-reply in the captures. Check strictly:
            if (complete(c[0], c[1][0..cut])) {
                std.debug.print("{s} complete at {d} of {d}\n", .{ c[0], cut, c[1].len });
                return error.TestUnexpectedResult;
            }
        }
    }
}

// ---------------------------------------------------------------- helpers

/// Non-empty lines, split at CR and LF, trailing spaces kept (the table needs its columns).
const Lines = struct {
    it: std.mem.TokenIterator(u8, .any),

    fn init(text: []const u8) Lines {
        return .{ .it = std.mem.tokenizeAny(u8, text, "\r\n") };
    }

    fn next(l: *Lines) ?[]const u8 {
        while (l.it.next()) |line| {
            if (std.mem.trim(u8, line, " ").len > 0) return line;
        }
        return null;
    }
};

fn paradigmNumber(s: []const u8) Error!u8 {
    const t = std.mem.trim(u8, s, " .");
    const n = std.fmt.parseInt(u8, t, 10) catch return error.Malformed;
    if (n < 1 or n > 8) return error.Malformed;
    return n;
}

/// The 8 rows after the `=>` header, and the `  - - - -` footer.
fn parseTableRows(lines: *Lines) Error!Links {
    var links: Links = @splat(@splat(.none));
    for (0..8) |r| {
        const row = lines.next() orelse return error.Malformed;
        if (row.len < 17 or row[0] != '1' + @as(u8, @intCast(r))) return error.Malformed;
        for (0..8) |c| {
            links[r][c] = switch (row[2 + 2 * c]) {
                ' ' => .none,
                '+' => .inactive,
                '*' => .active,
                else => return error.Malformed,
            };
        }
    }
    const foot = lines.next() orelse return error.Malformed;
    if (std.mem.indexOf(u8, foot, "- -") == null) return error.Malformed;
    return links;
}

/// `TR 2   `
fn modeAndChannel(s: []const u8) Error!struct { u8, Mode } {
    const t = std.mem.trim(u8, s, " ");
    if (t.len != 4 or t[2] != ' ') return error.Malformed;
    const mode = Mode.fromCode(t[0..2]) orelse return error.Malformed;
    const ch = t[3];
    if (ch < '1' or ch > '8') return error.Malformed;
    return .{ ch - '0', mode };
}

/// `D2 0008. -3`
fn parseField(s: []const u8) Error!struct { protocol.Param, u8, ?Quantity } {
    const t = std.mem.trim(u8, s, " ");
    if (t.len < 4) return error.Malformed;
    const which = protocol.Param.fromKey(t[0]) orelse return error.Malformed;
    if (t[1] < '1' or t[1] > '8' or t[2] != ' ') return error.Malformed;
    return .{ which, t[1] - '0', try parseQuantity(t[3..]) };
}

/// `TR 2   ; D2 0008. -3; L2 0100. -4; I2 0050. -3; M2 0400.  0`
fn parseChannelLine(line: []const u8) Error!ChannelReply {
    var parts = std.mem.splitScalar(u8, line, ';');
    const ch, const mode = try modeAndChannel(parts.next().?);
    var state: ChannelState = .{ .mode = mode };
    var got: u8 = 0;
    while (parts.next()) |p| {
        const which, const c, const v = try parseField(p);
        if (c != ch) return error.Malformed;
        state.params.set(which, v);
        got += 1;
    }
    if (got != 4) return error.Malformed;
    return .{ .channel = ch, .state = state };
}

// ---------------------------------------------------------------- tests on the real captures

const testing = std.testing;
const fixture_all = @embedFile("fixture/check-all");
const fixture_ch1 = @embedFile("fixture/check-ch1");
const fixture_conn = @embedFile("fixture/check-conn");
const fixture_modes = @embedFile("fixture/check-modes");

fn q(m: u32, p: i8) ?Quantity {
    return .{ .m = m, .p = p };
}

test "H A E from the real box" {
    const p = try parseParadigm(fixture_all);
    try testing.expectEqual(@as(u8, 1), p.number);
    try testing.expectEqual(Link.active, p.links[4][5]); // 5 -> 6
    var count: usize = 0;
    for (p.links) |row| for (row) |l| {
        if (l != .none) count += 1;
    };
    try testing.expectEqual(@as(usize, 1), count);

    const ch2 = p.channels[1];
    try testing.expectEqual(Mode.train, ch2.mode);
    try testing.expectEqual(q(8, -3), ch2.params.duration);
    try testing.expectEqual(q(100, -4), ch2.params.delay);
    try testing.expectEqual(q(50, -3), ch2.params.interval);
    try testing.expectEqual(q(400, 0), ch2.params.m);
    try testing.expectEqual(@as(?u64, 8_000_000), ch2.params.duration.?.toNanoseconds());

    try testing.expectEqual(q(1666, -5), p.channels[3].params.interval);
    try testing.expectEqual(Mode.off, p.channels[6].mode);
    try testing.expectEqual(@as(?Quantity, null), p.channels[6].params.duration);
    try testing.expectEqual(Mode.trig, p.channels[2].mode);
}

test "H 1 E from the real box" {
    const c = try parseChannel(fixture_ch1);
    try testing.expectEqual(@as(u8, 1), c.channel);
    try testing.expectEqual(Mode.off, c.state.mode);
    try testing.expectEqual(q(1, -3), c.state.params.duration);
    try testing.expectEqual(@as(?Quantity, null), c.state.params.delay);
    try testing.expectEqual(q(20, -3), c.state.params.interval);
    try testing.expectEqual(@as(?u64, 1000), c.state.params.m.?.toCount());
}

test "H X E from the real box" {
    const links = try parseConnections(fixture_conn);
    try testing.expectEqual(Link.active, links[4][5]);
    try testing.expectEqual(Link.none, links[5][4]);
}

test "H E from the real box" {
    const r = try parseModes(fixture_modes);
    try testing.expectEqual(@as(u8, 1), r.paradigm);
    const want = [8]Mode{ .off, .train, .trig, .off, .trig, .trig, .off, .off };
    try testing.expectEqualSlices(Mode, &want, &r.modes);
}

test "H A E and H E agree" {
    const p = try parseParadigm(fixture_all);
    const r = try parseModes(fixture_modes);
    for (p.channels, r.modes) |c, m| try testing.expectEqual(c.mode, m);
}

test "malformed input is refused, not guessed" {
    try testing.expectError(error.Malformed, parseParadigm(fixture_all[0 .. fixture_all.len / 2]));
    try testing.expectError(error.Malformed, parseChannel("\r\nOF 1   \r\nD1 0001. -3\r\n"));
    try testing.expectError(error.Malformed, parseQuantity("00x8. -3"));
    try testing.expectError(error.Malformed, parseConnections("garbage"));
    try testing.expectEqual(@as(?Quantity, null), try parseQuantity("FFFF. FF"));
    try testing.expectEqual(q(1400, -6), try parseQuantity("1.400 -3"));
}
