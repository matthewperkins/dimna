//! What is wrong in the config file, said so that the mistake can be found: the file, the
//! line, the table and key, the value as it stands in the file, and, for a name that is
//! not one of a known set (a key of a table, a source, a mode), the nearest name that is
//! ("did you mean ...") and the whole set when it is short.
//!
//! - `closest`, `suggest`: the nearest name. A suggestion is words in a message, never
//!   acted on: a misspelt key is not read as the key it resembles.
//! - `valueText`, `kindName`: a value as it was written, and what kind of thing it is.
//! - `checkTable`: every key of a table against the keys it has and their kinds.
//! - `Report` (`report`): the warnings of this start, logged as they come (on the
//!   terminal) and counted, the first kept for a notice in the window.

const std = @import("std");
const toml = @import("toml.zig");
const log = std.log.scoped(.config);

/// How many single-character changes (one put in, one left out, one replaced, two
/// neighbours swapped) turn `a` into `b`, letters' case aside. Names up to 48 bytes; longer
/// ones are far from anything.
pub fn distance(a: []const u8, b: []const u8) usize {
    const max = 48;
    if (a.len > max or b.len > max) return max;
    var rows: [3][max + 1]usize = undefined;
    for (0..b.len + 1) |j| rows[1][j] = j;
    for (a, 1..) |ca, i| {
        const prev2 = &rows[(i + 2) % 3];
        const prev = &rows[i % 3];
        const cur = &rows[(i + 1) % 3];
        cur[0] = i;
        for (b, 1..) |cb, j| {
            const same = std.ascii.toLower(ca) == std.ascii.toLower(cb);
            var d = @min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + @intFromBool(!same));
            if (i > 1 and j > 1 and std.ascii.toLower(ca) == std.ascii.toLower(b[j - 2]) and std.ascii.toLower(a[i - 2]) == std.ascii.toLower(cb))
                d = @min(d, prev2[j - 2] + 1);
            cur[j] = d;
        }
    }
    return rows[(a.len + 1) % 3][b.len];
}

/// The name of `names` nearest to `word`, if it is near enough to be what was meant: one
/// change for a word of up to 4 letters, two up to 8, three beyond; never when every
/// letter would have to change.
pub fn closest(word: []const u8, names: []const []const u8) ?[]const u8 {
    if (word.len == 0) return null;
    const allowed: usize = if (word.len <= 4) 1 else if (word.len <= 8) 2 else 3;
    var best: ?[]const u8 = null;
    var best_d: usize = allowed + 1;
    for (names) |name| {
        const d = distance(word, name);
        if (d < best_d and d < @max(word.len, name.len)) {
            best_d = d;
            best = name;
        }
    }
    return best;
}

/// The longest set of names that is listed whole.
pub const short_list = 10;

/// After a message that `word` is not one of `names`: " (did you mean 'x'?)" when one is
/// near, and "; it can be: a, b, c" when they are few. `quote`: the mark put around names
/// (`'` for keys, `"` for values that are strings in the file).
pub fn suggest(w: *std.Io.Writer, word: []const u8, names: []const []const u8, quote: u8) void {
    if (closest(word, names)) |name| w.print(" (did you mean {c}{s}{c}?)", .{ quote, name, quote }) catch return;
    if (names.len == 0 or names.len > short_list) return;
    w.writeAll("; it can be: ") catch return;
    for (names, 0..) |name, i| w.print("{s}{c}{s}{c}", .{ if (i > 0) ", " else "", quote, name, quote }) catch return;
}

/// `value` as it would be written in the file: "text", 12.5, true, [1, 2]. Cut with "..."
/// when it does not fit `buf`.
pub fn valueText(buf: []u8, value: toml.Value) []const u8 {
    std.debug.assert(buf.len >= 8);
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 3]);
    const whole = blk: {
        switch (value) {
            .string => |s| w.print("\"{s}\"", .{s}) catch break :blk false,
            .number => |n| w.print("{d}", .{n}) catch break :blk false,
            .boolean => |b| w.print("{}", .{b}) catch break :blk false,
            .numbers => |list| {
                w.writeAll("[") catch break :blk false;
                for (list, 0..) |n, i| w.print("{s}{d}", .{ if (i > 0) ", " else "", n }) catch break :blk false;
                w.writeAll("]") catch break :blk false;
            },
            .strings => |list| {
                w.writeAll("[") catch break :blk false;
                for (list, 0..) |t, i| w.print("{s}\"{s}\"", .{ if (i > 0) ", " else "", t }) catch break :blk false;
                w.writeAll("]") catch break :blk false;
            },
            .table => |pairs| {
                w.writeAll("{ ") catch break :blk false;
                for (pairs, 0..) |p, i| {
                    var inner: [64]u8 = undefined;
                    w.print("{s}{s} = {s}", .{ if (i > 0) ", " else "", p.key, valueText(&inner, p.value) }) catch break :blk false;
                }
                w.writeAll(" }") catch break :blk false;
            },
        }
        break :blk true;
    };
    if (whole) return w.buffered();
    const n = w.buffered().len;
    @memcpy(buf[n..][0..3], "...");
    return buf[0 .. n + 3];
}

pub const Kind = enum {
    string,
    number,
    boolean,
    numbers,
    strings,
    table,
    /// Read by its own code, which says what is wrong with it.
    any,

    pub fn of(value: toml.Value) Kind {
        return switch (value) {
            .string => .string,
            .number => .number,
            .boolean => .boolean,
            .numbers => .numbers,
            .strings => .strings,
            .table => .table,
        };
    }

    /// As in "x takes a number".
    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .string => "a text in quotes",
            .number => "a number",
            .boolean => "true or false",
            .numbers => "a list of numbers in [ ]",
            .strings => "a list of texts in [ ]",
            .table => "a table in { }",
            .any => "a value",
        };
    }
};

/// A key a table has: its name, what kind of value it takes, and for a number the range
/// it is kept to (when both are given).
pub const Key = struct {
    name: []const u8,
    kind: Kind,
    min: ?f64 = null,
    max: ?f64 = null,
};

/// What is wrong with entry `e` of a table whose keys are `keys`, given that its reader
/// did not take it: there is no such key (with the one that may have been meant, and all
/// of them when they are few), or it takes another kind of value. `label`: the table as
/// it is written, "[board]". Begins with the line.
pub fn keyMistake(buf: []u8, label: []const u8, e: toml.Entry, keys: []const Key) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var value_buf: [80]u8 = undefined;
    const value = valueText(&value_buf, e.value);
    const key = for (keys) |*k| {
        if (std.mem.eql(u8, k.name, e.key)) break k;
    } else {
        var names_buf: [64][]const u8 = undefined;
        const n = @min(keys.len, names_buf.len);
        for (keys[0..n], names_buf[0..n]) |k, *name| name.* = k.name;
        w.print("line {d}: {s} has no key '{s}' (it is given {s})", .{ e.line, label, e.key, value }) catch {};
        suggest(&w, e.key, names_buf[0..n], '\'');
        return w.buffered();
    };
    if (key.kind != .any and key.kind != Kind.of(e.value)) {
        w.print("line {d}: {s}: {s} = {s}: {s} takes {s}, and this is {s}", .{ e.line, label, e.key, value, e.key, key.kind.name(), Kind.of(e.value).name() }) catch {};
    } else w.print("line {d}: {s}: {s} = {s} cannot be used", .{ e.line, label, e.key, value }) catch {};
    return w.buffered();
}

/// In a warning's text, between the mistake and what dimna does about it: logged as
/// ". ", and where a notice in the window goes to its second line.
pub const then = "\x1e\x1e";

/// The warnings of one start.
pub const Report = struct {
    /// The config file, for the messages. "": said as "the config".
    path: []const u8 = "",
    count: usize = 0,
    /// The first warning, without the file's name: the mistake, then ". " and what dimna
    /// does about it (if the warning says).
    first_buf: [640]u8 = undefined,
    first_len: usize = 0,
    /// Where the mistake ends in it.
    first_mistake_len: usize = 0,

    pub fn first(self: *const Report) []const u8 {
        return self.first_buf[0..self.first_len];
    }

    /// The first warning's mistake alone, and what is done about it alone ("" if not said).
    pub fn firstMistake(self: *const Report) []const u8 {
        return self.first_buf[0..self.first_mistake_len];
    }
    pub fn firstConsequence(self: *const Report) []const u8 {
        return if (self.first_mistake_len + 2 <= self.first_len) self.first_buf[self.first_mistake_len + 2 .. self.first_len] else "";
    }

    pub fn file(self: *const Report) []const u8 {
        return if (self.path.len > 0) self.path else "the config";
    }

    /// Logs a warning that begins with the file's name, and counts it. `fmt`: the
    /// mistake, then `then`, then what dimna does about it (which may be left out).
    pub fn warn(self: *Report, comptime fmt: []const u8, args: anytype) void {
        var buf: [640]u8 = undefined;
        // Too long for the buffer: as much as fits.
        const raw: []const u8 = std.fmt.bufPrint(&buf, fmt, args) catch &buf;
        // `then` becomes ". " (the same length, so in place).
        const text = buf[0..raw.len];
        const mistake_len = std.mem.indexOf(u8, text, then) orelse text.len;
        if (mistake_len < text.len) @memcpy(text[mistake_len..][0..then.len], ". ");
        log.warn("{s}: {s}", .{ self.file(), text });
        if (self.count == 0) {
            self.first_len = text.len;
            self.first_mistake_len = mistake_len;
            @memcpy(self.first_buf[0..text.len], text);
        }
        self.count += 1;
    }
};

/// `text` in two parts for two lines: the first of at most `max` bytes, cut after a
/// word; the second the rest (which a line's own limit may cut).
pub fn split(text: []const u8, max: usize) [2][]const u8 {
    if (text.len <= max) return .{ text, "" };
    const at = std.mem.lastIndexOfScalar(u8, text[0..max], ' ') orelse max;
    return .{ text[0..at], std.mem.trimStart(u8, text[at..], " ") };
}

/// This start's warnings about the config. Written while the config is read, on the one
/// thread there is then.
pub var report: Report = .{};

/// Every entry of `doc`'s table `table` against `keys`: a key that is not one of them, a
/// value of the wrong kind, a number outside its range. Each is a warning in `into`
/// saying the key is not in force. `label`: the table as it is written, "[[panel]]";
/// `numbered`: an array of tables, whose elements are counted from 1 in the message.
/// `extra`: names that are keys too but are not offered (retired ones). Returns how many
/// warnings it gave.
pub fn checkTable(into: *Report, doc: toml.Document, table: []const u8, label: []const u8, numbered: bool, keys: []const Key, extra: []const []const u8) usize {
    var names_buf: [64][]const u8 = undefined;
    const n_names = @min(keys.len, names_buf.len);
    for (keys[0..n_names], names_buf[0..n_names]) |k, *name| name.* = k.name;
    const names = names_buf[0..n_names];
    var given: usize = 0;
    for (doc.entries) |e| {
        if (!std.mem.eql(u8, e.table, table)) continue;
        var where_buf: [96]u8 = undefined;
        const where = if (numbered)
            std.fmt.bufPrint(&where_buf, "{s} table {d}", .{ label, e.index + 1 }) catch label
        else
            label;
        var value_buf: [80]u8 = undefined;
        const value = valueText(&value_buf, e.value);
        const key = for (keys) |*k| {
            if (std.mem.eql(u8, k.name, e.key)) break k;
        } else {
            const retired = for (extra) |x| {
                if (std.mem.eql(u8, x, e.key)) break true;
            } else false;
            if (retired) continue;
            var hint_buf: [400]u8 = undefined;
            var w: std.Io.Writer = .fixed(&hint_buf);
            suggest(&w, e.key, names, '\'');
            into.warn("line {d}: {s} has no key '{s}' (it is given {s}){s}" ++ then ++ "The line is ignored: that setting is NOT in force", .{ e.line, where, e.key, value, w.buffered() });
            given += 1;
            continue;
        };
        if (key.kind != .any and key.kind != Kind.of(e.value)) {
            into.warn("line {d}: {s}: {s} = {s}: {s} takes {s}, and this is {s}" ++ then ++ "The line is ignored: that setting is NOT in force", .{
                e.line, where, e.key, value, e.key, key.kind.name(), Kind.of(e.value).name(),
            });
            given += 1;
        } else if (e.value == .number and key.min != null and key.max != null and !(e.value.number >= key.min.? and e.value.number <= key.max.?)) {
            into.warn("line {d}: {s}: {s} = {s} is not from {d} to {d}: the nearest of those is used", .{ e.line, where, e.key, value, key.min.?, key.max.? });
            given += 1;
        }
    }
    return given;
}

const testing = std.testing;

test "distance: a letter in, out, changed or swapped is one" {
    try testing.expectEqual(0, distance("scale", "scale"));
    try testing.expectEqual(0, distance("Scale", "scale"));
    try testing.expectEqual(1, distance("scael", "scale"));
    try testing.expectEqual(1, distance("scal", "scale"));
    try testing.expectEqual(1, distance("sccale", "scale"));
    try testing.expectEqual(1, distance("ced1402", "ced1401"));
    try testing.expectEqual(2, distance("trigger_chanel", "trigger_channel") + 1);
    try testing.expectEqual(5, distance("", "scale"));
    try testing.expectEqual(3, distance("abc", ""));
}

test "closest: near enough to be what was meant, or nothing" {
    const keys = [_][]const u8{ "span_s", "scale", "spacing", "mode", "trigger", "trigger_channel", "rect" };
    try testing.expectEqualStrings("scale", closest("scael", &keys).?);
    try testing.expectEqualStrings("trigger_channel", closest("trigger_chanel", &keys).?);
    try testing.expectEqualStrings("trigger_channel", closest("triger_channel", &keys).?);
    try testing.expectEqualStrings("span_s", closest("span_ms", &keys).?);
    try testing.expectEqualStrings("mode", closest("mod", &keys).?);
    try testing.expectEqual(null, closest("colour", &keys));
    try testing.expectEqual(null, closest("x", &keys));
    try testing.expectEqual(null, closest("", &keys));
    const sources = [_][]const u8{ "board", "ced1401" };
    try testing.expectEqualStrings("ced1401", closest("ced1402", &sources).?);
    try testing.expectEqualStrings("ced1401", closest("ced 1401", &sources).?);
    try testing.expectEqualStrings("board", closest("bord", &sources).?);
    try testing.expectEqual(null, closest("intan", &sources));
}

test "suggest: the nearest name, and all of them when they are few" {
    var buf: [200]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    suggest(&w, "triggerd", &.{ "scroll", "sweep", "triggered" }, '"');
    try testing.expectEqualStrings(" (did you mean \"triggered\"?); it can be: \"scroll\", \"sweep\", \"triggered\"", w.buffered());
    w = .fixed(&buf);
    suggest(&w, "fast", &.{ "scroll", "sweep", "triggered" }, '"');
    try testing.expectEqualStrings("; it can be: \"scroll\", \"sweep\", \"triggered\"", w.buffered());
    // A long set is not listed.
    const many = [_][]const u8{ "a1", "b1", "c1", "d1", "e1", "f1", "g1", "h1", "i1", "j1", "k1" };
    w = .fixed(&buf);
    suggest(&w, "a2", &many, '\'');
    try testing.expectEqualStrings(" (did you mean 'a1'?)", w.buffered());
    w = .fixed(&buf);
    suggest(&w, "zzzz", &many, '\'');
    try testing.expectEqualStrings("", w.buffered());
}

test "valueText: as it was written" {
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("\"A1\"", valueText(&buf, .{ .string = "A1" }));
    try testing.expectEqualStrings("400", valueText(&buf, .{ .number = 400 }));
    try testing.expectEqualStrings("2.5", valueText(&buf, .{ .number = 2.5 }));
    try testing.expectEqualStrings("true", valueText(&buf, .{ .boolean = true }));
    try testing.expectEqualStrings("[0, 0.5, 1]", valueText(&buf, .{ .numbers = &.{ 0, 0.5, 1 } }));
    try testing.expectEqualStrings("\"a very long text tha...", valueText(&buf, .{ .string = "a very long text that does not fit" }));
}

test "checkTable: an unknown key, a wrong kind, a number out of range; each with its line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const doc = try toml.parse(arena_state.allocator(),
        \\[[thing]]
        \\size = 3
        \\[[thing]]
        \\sise = 4
        \\size = "big"
        \\name = 7
        \\old = 1
        \\[[thing]]
        \\size = 99
        \\colour = "red"
    , null);
    const keys = [_]Key{ .{ .name = "size", .kind = .number, .min = 1, .max = 16 }, .{ .name = "name", .kind = .string }, .{ .name = "shape", .kind = .any } };
    var r: Report = .{ .path = "/x/config.toml" };
    try testing.expectEqual(5, checkTable(&r, doc, "thing", "[[thing]]", true, &keys, &.{"old"}));
    try testing.expectEqual(5, r.count);
    try testing.expectEqualStrings(
        "line 4: [[thing]] table 2 has no key 'sise' (it is given 4) (did you mean 'size'?); it can be: 'size', 'name', 'shape'. The line is ignored: that setting is NOT in force",
        r.first(),
    );
    // The others, one at a time.
    var one: Report = .{};
    _ = checkTable(&one, try toml.parse(arena_state.allocator(), "[t]\nsize = \"big\"", null), "t", "[t]", false, &keys, &.{});
    try testing.expectEqualStrings("line 2: [t]: size = \"big\": size takes a number, and this is a text in quotes. The line is ignored: that setting is NOT in force", one.first());
    one = .{};
    _ = checkTable(&one, try toml.parse(arena_state.allocator(), "[t]\nsize = 99", null), "t", "[t]", false, &keys, &.{});
    try testing.expectEqualStrings("line 2: [t]: size = 99 is not from 1 to 16: the nearest of those is used", one.first());
    one = .{};
    try testing.expectEqual(0, checkTable(&one, try toml.parse(arena_state.allocator(), "[t]\nsize = 16\nname = \"a\"\nshape = 1", null), "t", "[t]", false, &keys, &.{}));
    try testing.expectEqualStrings("the config", one.file());
    // The mistake and what is done about it, apart (for the window's two lines).
    try testing.expectEqualStrings("line 4: [[thing]] table 2 has no key 'sise' (it is given 4) (did you mean 'size'?); it can be: 'size', 'name', 'shape'", r.firstMistake());
    try testing.expectEqualStrings("The line is ignored: that setting is NOT in force", r.firstConsequence());
    one = .{};
    one.warn("only a mistake", .{});
    try testing.expectEqualStrings("only a mistake", one.firstMistake());
    try testing.expectEqualStrings("", one.firstConsequence());
}

test "split: two lines, cut between words" {
    try testing.expectEqualStrings("short", split("short", 20)[0]);
    try testing.expectEqualStrings("", split("short", 20)[1]);
    const two = split("line 4: [[panel]] table 2 has no key 'sise'", 20);
    try testing.expectEqualStrings("line 4: [[panel]]", two[0]);
    try testing.expectEqualStrings("table 2 has no key 'sise'", two[1]);
    try testing.expectEqualStrings("abcdefgh", split("abcdefghij", 8)[0]);
    try testing.expectEqualStrings("ij", split("abcdefghij", 8)[1]);
}
