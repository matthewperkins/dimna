//! The splash: for its first seconds the display shows dimna's icon, its version and a line
//! from the book the program is named after, a different one at each start.
//!
//! The lines are the tales of Kalila and Dimna in this program's own words, not quotations
//! from a translation. Which is next is kept as a count of starts in a file beside the
//! notes log (`countPath`).
//!
//! The display draws flat colour and text and no pictures, so the icon is drawn from its
//! own pixels: each row as runs of one colour (`iconRuns`).

const std = @import("std");

/// How long it stays, unless a key or a click sends it away sooner.
pub const seconds = 7;

pub const lines = [_][]const u8{
    "The lion wept for the bull only after he had killed him.",
    "Not every loud voice comes from a strong body.",
    "The sharp-sighted read what is hidden from what shows.",
    "A small thing, well understood, is the door to a large one.",
    "Do not tell the monkeys that a glow-worm is not a fire.",
    "Where mice eat iron, hawks carry off children.",
    "Great things are reached only by those who venture near them.",
    "Of the three fish, the one who waited to see was the one caught.",
    "The hare did not fight the lion. It showed him his reflection in the well.",
    "The tortoise held the stick until it opened its mouth to speak.",
    "The flea bit once and leapt away; it was the louse who was found.",
    "Do not pull the wedge from another's log.",
    "The sea took the sandpiper's eggs, and was made to give them back.",
    "A wise person attacks his enemy in a way that poses no danger.",
    "The crab felt the heron's kindness, and then saw the bones on the hill.",
    "A witness hidden in a tree speaks only until the fire is lit.",
    "The fox came for the blood between two rams, and was crushed.",
    "The man in the well tasted the honey and forgot the rats gnawing the branch.",
    "Dimna won his place by his tongue, and lost his life by it.",
    "Kalila said: I see where this ends. Dimna went on.",
};

/// The line for the `count`th start (from 0): each in turn, then from the first again.
pub fn line(count: u64) []const u8 {
    return lines[@intCast(count % lines.len)];
}

/// The count of starts from the file's text; 0 for a file that is missing, empty or not a
/// number (the first line is then shown, and the file written afresh).
pub fn parseCount(text: []const u8) u64 {
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10) catch 0;
}

/// The file that holds the count: `launches` in the folder of the notes log
/// (`state_home/dimna`, or `home/.local/state/dimna` without a state folder). Null if it
/// does not fit `buf` or neither folder is known.
pub fn countPath(buf: []u8, home: []const u8, state_home: []const u8) ?[]const u8 {
    if (state_home.len > 0) return std.fmt.bufPrint(buf, "{s}/dimna/launches", .{state_home}) catch null;
    if (home.len > 0) return std.fmt.bufPrint(buf, "{s}/.local/state/dimna/launches", .{home}) catch null;
    return null;
}

/// A stretch of one row of the icon in one colour.
pub const Run = struct { x: u16, y: u16, w: u16, colour: [4]u8 };

/// The picture `rgba` (`w` x `h`, four bytes a pixel) as runs of one colour, each pixel
/// laid over `onto` by its alpha so that soft edges and round corners come out right
/// on the splash's box. Pixels that come out as the backing itself are left out. The
/// caller frees the result.
pub fn iconRuns(gpa: std.mem.Allocator, rgba: []const u8, w: usize, h: usize, onto: [3]u8) ![]Run {
    var runs: std.ArrayList(Run) = .empty;
    errdefer runs.deinit(gpa);
    for (0..h) |y| {
        var open: ?Run = null;
        for (0..w) |x| {
            const p = rgba[(y * w + x) * 4 ..][0..4];
            const a: u32 = p[3];
            var c: [4]u8 = .{ 0, 0, 0, 255 };
            for (0..3) |k| c[k] = @intCast((@as(u32, p[k]) * a + @as(u32, onto[k]) * (255 - a) + 127) / 255);
            const blank = std.mem.eql(u8, c[0..3], &onto);
            if (open) |*r| {
                if (!blank and std.mem.eql(u8, &r.colour, &c)) {
                    r.w += 1;
                    continue;
                }
                try runs.append(gpa, r.*);
                open = null;
            }
            if (!blank) open = .{ .x = @intCast(x), .y = @intCast(y), .w = 1, .colour = c };
        }
        if (open) |r| try runs.append(gpa, r);
    }
    return runs.toOwnedSlice(gpa);
}

/// Windows, where the splash is a window of its own (splash_win32.zig): whether it goes
/// now. Asked to; or its time is up and the display is there; or a minute has passed,
/// whatever dimna is doing.
pub fn windowOver(elapsed_ms: u64, ready_now: bool, asked: bool) bool {
    if (asked) return true;
    if (elapsed_ms >= 60_000) return true;
    return ready_now and elapsed_ms >= seconds * 1000;
}

/// The icon's own cream: the box of every splash, which the icon's round corners melt into.
pub const backing: [3]u8 = .{ 248, 230, 178 };

/// What colours a terminal takes.
pub const TermColour = enum { none, ansi256, truecolour };

/// From the environment: `NO_COLOR` set to anything means none; `COLORTERM` of
/// "truecolor" or "24bit" means all of them; a `TERM` with "256color" the 256; else none.
pub fn termColour(no_color: ?[]const u8, colorterm: ?[]const u8, term: ?[]const u8) TermColour {
    if (no_color) |v| if (v.len > 0) return .none;
    if (colorterm) |v| if (std.mem.eql(u8, v, "truecolor") or std.mem.eql(u8, v, "24bit")) return .truecolour;
    if (term) |v| if (std.mem.indexOf(u8, v, "256color") != null) return .ansi256;
    return .none;
}

/// The size of the icon in a terminal, in characters (a character is about twice as tall
/// as wide, so this is square on the screen).
pub const art_cols = 56;
pub const art_rows = 26;
const backing_lum = (@as(u32, backing[0]) * 299 + @as(u32, backing[1]) * 587 + @as(u32, backing[2]) * 114) / 1000;
/// From dark to light: the denser the character, the darker that part of the icon.
const ramp = "@%#*+=-:. ";

fn sgr256(c: [3]u8) u8 {
    const q = struct {
        fn f(v: u8) u8 {
            return @intCast((@as(u32, v) * 5 + 127) / 255);
        }
    }.f;
    return 16 + 36 * q(c[0]) + 6 * q(c[1]) + q(c[2]);
}

/// The splash for a terminal: `title` and `saying`, then the icon `rgba` (`w` x `h`, four
/// bytes a pixel) in characters, `art_cols` by `art_rows`. With colours, each character
/// is tinted with the icon's colour at its place, on the icon's cream, so that it reads
/// the same on a dark terminal and a light one; without, plain characters.
pub fn writeArt(out: *std.Io.Writer, rgba: []const u8, w: usize, h: usize, mode: TermColour, title: []const u8, saying: []const u8) !void {
    const reset = "\x1b[0m";
    if (mode == .none) try out.print("\n  {s}\n  {s}\n\n", .{ title, saying }) else try out.print("\n  \x1b[1m{s}{s}\n  {s}\n\n", .{ title, reset, saying });
    for (0..art_rows) |cy| {
        var row: [art_cols]u8 = undefined;
        var tint: [art_cols][3]u8 = undefined;
        for (0..art_cols) |cx| {
            const x0 = cx * w / art_cols;
            const x1 = @max(x0 + 1, (cx + 1) * w / art_cols);
            const y0 = cy * h / art_rows;
            const y1 = @max(y0 + 1, (cy + 1) * h / art_rows);
            var lum: u64 = 0;
            var sum: [3]u64 = .{ 0, 0, 0 };
            var inked: u64 = 0;
            for (y0..y1) |y| for (x0..x1) |x| {
                const p = rgba[(y * w + x) * 4 ..][0..4];
                const a: u32 = p[3];
                var c: [3]u32 = undefined;
                var far = false;
                for (0..3) |k| {
                    c[k] = (@as(u32, p[k]) * a + @as(u32, backing[k]) * (255 - a) + 127) / 255;
                    if (@abs(@as(i32, @intCast(c[k])) - @as(i32, backing[k])) > 40) far = true;
                }
                lum += (c[0] * 299 + c[1] * 587 + c[2] * 114) / 1000;
                // The tint is of what is drawn there, not of the cream around it.
                if (far) {
                    for (0..3) |k| sum[k] += c[k];
                    inked += 1;
                }
            };
            const n = (x1 - x0) * (y1 - y0);
            // The cream is the lightest there is: a space.
            row[cx] = ramp[@min(ramp.len - 1, lum / n * ramp.len / backing_lum)];
            tint[cx] = if (inked > 0)
                .{ @intCast(sum[0] / inked), @intCast(sum[1] / inked), @intCast(sum[2] / inked) }
            else
                .{ backing[0] / 4 * 3, backing[1] / 4 * 3, backing[2] / 4 * 3 };
        }
        switch (mode) {
            .none => try out.print("{s}\n", .{std.mem.trimEnd(u8, &row, " ")}),
            .ansi256, .truecolour => {
                if (mode == .truecolour) try out.print("\x1b[48;2;{d};{d};{d}m", .{ backing[0], backing[1], backing[2] }) else try out.print("\x1b[48;5;{d}m", .{sgr256(backing)});
                var last: ?[3]u8 = null;
                for (row, tint) |ch, c| {
                    if (ch != ' ' and (last == null or !std.mem.eql(u8, &last.?, &c))) {
                        if (mode == .truecolour) try out.print("\x1b[38;2;{d};{d};{d}m", .{ c[0], c[1], c[2] }) else try out.print("\x1b[38;5;{d}m", .{sgr256(c)});
                        last = c;
                    }
                    try out.writeByte(ch);
                }
                try out.print("{s}\n", .{reset});
            },
        }
    }
    try out.writeByte('\n');
}

const testing = std.testing;

test "each start shows the next line, and after the last the first again" {
    try testing.expect(lines.len >= 20);
    for (lines, 0..) |l, i| {
        try testing.expectEqualStrings(l, line(i));
        try testing.expectEqualStrings(l, line(i + lines.len));
        // One row of the display's font at any likely width, and no two alike.
        try testing.expect(l.len > 0 and l.len <= 80);
        for (lines[0..i]) |earlier| try testing.expect(!std.mem.eql(u8, earlier, l));
    }
}

test "the count of starts: a number, or 0 for anything else" {
    try testing.expectEqual(17, parseCount("17\n"));
    try testing.expectEqual(0, parseCount(""));
    try testing.expectEqual(0, parseCount("seventeen"));
    try testing.expectEqual(0, parseCount("-3"));
}

test "the count is kept beside the notes log" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/s/dimna/launches", countPath(&buf, "/home/a", "/s").?);
    try testing.expectEqualStrings("/home/a/.local/state/dimna/launches", countPath(&buf, "/home/a", "").?);
    try testing.expectEqual(null, countPath(&buf, "", ""));
    try testing.expectEqual(null, countPath(&buf, "", "/a-folder-whose-name-is-too-long-for-the-buffer-that-was-given-for-it"));
}

test "the icon as runs of one colour, laid over the backing by its alpha" {
    // 4 x 2: red, red, clear, blue / half-clear white, the backing's own colour, green, green.
    const rgba = [_]u8{
        255, 0,   0,   255, 255, 0,  0,  255, 9, 9,   9, 0,   0, 0,   255, 255,
        255, 255, 255, 128, 10,  20, 30, 255, 0, 255, 0, 255, 0, 255, 0,   255,
    };
    const runs = try iconRuns(testing.allocator, &rgba, 4, 2, .{ 10, 20, 30 });
    defer testing.allocator.free(runs);
    try testing.expectEqualSlices(Run, &.{
        .{ .x = 0, .y = 0, .w = 2, .colour = .{ 255, 0, 0, 255 } },
        .{ .x = 3, .y = 0, .w = 1, .colour = .{ 0, 0, 255, 255 } },
        .{ .x = 0, .y = 1, .w = 1, .colour = .{ 133, 138, 143, 255 } },
        .{ .x = 2, .y = 1, .w = 2, .colour = .{ 0, 255, 0, 255 } },
    }, runs);
}

test "the splash window stays for its time and until the display is there; a minute at most; not past a close" {
    try testing.expect(!windowOver(0, false, false));
    try testing.expect(!windowOver(6_999, true, false));
    try testing.expect(windowOver(7_000, true, false));
    // The board is slow to answer: it stays, still on top.
    try testing.expect(!windowOver(20_000, false, false));
    try testing.expect(windowOver(60_000, false, false));
    try testing.expect(windowOver(10, false, true));
}

test "a terminal's colours, from the environment" {
    try testing.expectEqual(TermColour.truecolour, termColour(null, "truecolor", "xterm-256color"));
    try testing.expectEqual(TermColour.truecolour, termColour("", "24bit", null));
    try testing.expectEqual(TermColour.ansi256, termColour(null, null, "xterm-256color"));
    try testing.expectEqual(TermColour.none, termColour(null, null, "xterm"));
    try testing.expectEqual(TermColour.none, termColour(null, null, null));
    // NO_COLOR wins over everything.
    try testing.expectEqual(TermColour.none, termColour("1", "truecolor", "xterm-256color"));
}

test "the icon in characters: dark is dense, each row its own line, tinted on cream when the terminal has colours" {
    // The left half black, the right half clear (the cream shows): 56 x 26 pixels, one a character.
    var rgba: [art_cols * art_rows * 4]u8 = @splat(0);
    for (0..art_rows) |y| for (0..art_cols / 2) |x| {
        rgba[(y * art_cols + x) * 4 + 3] = 255;
    };
    const dense: [art_cols / 2]u8 = @splat('@');
    const clear: [art_cols / 2]u8 = @splat(' ');
    var buf: [64 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try writeArt(&out, &rgba, art_cols, art_rows, .none, "dimna 1.2.3", "A line.");
    var it = std.mem.splitScalar(u8, out.buffered(), '\n');
    try testing.expectEqualStrings("", it.next().?);
    try testing.expectEqualStrings("  dimna 1.2.3", it.next().?);
    try testing.expectEqualStrings("  A line.", it.next().?);
    try testing.expectEqualStrings("", it.next().?);
    // Black is the densest character; the cream is a space, which is not written at a row's end.
    for (0..art_rows) |_| try testing.expectEqualStrings(&dense, it.next().?);
    try testing.expectEqualStrings("", it.next().?);
    try testing.expectEqualStrings("", it.next().?);
    try testing.expectEqual(null, it.next());

    // With colours: every row begins on the cream, names black once, and ends with a reset.
    out = .fixed(&buf);
    try writeArt(&out, &rgba, art_cols, art_rows, .truecolour, "dimna 1.2.3", "A line.");
    const row = "\x1b[48;2;248;230;178m\x1b[38;2;0;0;0m" ++ dense ++ clear ++ "\x1b[0m\n";
    try testing.expectEqual(art_rows, std.mem.count(u8, out.buffered(), row));
    out = .fixed(&buf);
    try writeArt(&out, &rgba, art_cols, art_rows, .ansi256, "dimna 1.2.3", "A line.");
    try testing.expectEqual(art_rows, std.mem.count(u8, out.buffered(), "\x1b[48;5;229m\x1b[38;5;16m@"));
}
