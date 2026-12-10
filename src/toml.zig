//! A reader for the subset of TOML that dimna's config file uses:
//!
//!   key = "string" | number | true | false | [number, number, ...]
//!   [table]            keys that follow belong to it
//!   [[table]]          a new element of an array of tables
//!   # comment
//!
//! Strings are basic strings with \" and \\ escapes. Anything else is a syntax error with a
//! line number. (dimna only reads config; meta.toml is written by `record.zig`.)

const std = @import("std");

pub const Value = union(enum) {
    string: []const u8,
    number: f64,
    boolean: bool,
    numbers: []const f64,
};

pub const Entry = struct {
    /// "" for top-level keys, else the table's name.
    table: []const u8,
    /// Which `[[table]]` element this key belongs to (0 for `[table]` and the top level).
    index: usize,
    key: []const u8,
    value: Value,
    line: usize,
};

pub const Document = struct {
    entries: []const Entry,

    /// The value of a top-level or `[table]` key, if present with that type.
    pub fn get(self: Document, table: []const u8, index: usize, key: []const u8) ?Value {
        for (self.entries) |e| {
            if (e.index == index and std.mem.eql(u8, e.table, table) and std.mem.eql(u8, e.key, key)) return e.value;
        }
        return null;
    }
    pub fn string(self: Document, table: []const u8, index: usize, key: []const u8) ?[]const u8 {
        return switch (self.get(table, index, key) orelse return null) {
            .string => |s| s,
            else => null,
        };
    }
    pub fn number(self: Document, table: []const u8, index: usize, key: []const u8) ?f64 {
        return switch (self.get(table, index, key) orelse return null) {
            .number => |n| n,
            else => null,
        };
    }
    pub fn boolean(self: Document, table: []const u8, index: usize, key: []const u8) ?bool {
        return switch (self.get(table, index, key) orelse return null) {
            .boolean => |b| b,
            else => null,
        };
    }
    pub fn numbers(self: Document, table: []const u8, index: usize, key: []const u8) ?[]const f64 {
        return switch (self.get(table, index, key) orelse return null) {
            .numbers => |n| n,
            else => null,
        };
    }
    /// The entry of a key, for its line; null if it is not there.
    pub fn entry(self: Document, table: []const u8, index: usize, key: []const u8) ?*const Entry {
        for (self.entries) |*e| {
            if (e.index == index and std.mem.eql(u8, e.table, table) and std.mem.eql(u8, e.key, key)) return e;
        }
        return null;
    }
    /// How many `[[table]]` elements there are.
    pub fn count(self: Document, table: []const u8) usize {
        var n: usize = 0;
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.table, table)) n = @max(n, e.index + 1);
        }
        return n;
    }
};

pub const Error = error{ Syntax, OutOfMemory };

/// What `parse` found wrong, for the caller's message. The caller owns it and passes a
/// pointer (or null when the line does not matter).
pub const Diagnostics = struct {
    /// After `error.Syntax`, the line of the error (1-based).
    line: usize = 0,
    /// What is wrong with it, in words; and the line itself, as it is in the file.
    what_buf: [160]u8 = undefined,
    what_len: usize = 0,
    text_buf: [120]u8 = undefined,
    text_len: usize = 0,

    pub fn what(self: *const Diagnostics) []const u8 {
        return if (self.what_len > 0) self.what_buf[0..self.what_len] else "not a line dimna can read";
    }

    /// The line, cut if it is long.
    pub fn text(self: *const Diagnostics) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    fn say(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        const said: []const u8 = std.fmt.bufPrint(&self.what_buf, fmt, args) catch "";
        self.what_len = said.len;
    }
};

/// `error.Syntax`, with what is wrong said in `diag` (if there is one).
fn bad(diag: ?*Diagnostics, comptime fmt: []const u8, args: anytype) Error {
    if (diag) |d| d.say(fmt, args);
    return error.Syntax;
}

fn stripComment(line: []const u8) []const u8 {
    var in_string = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\') i += 1 else if (c == '"') in_string = false;
        } else if (c == '"') {
            in_string = true;
        } else if (c == '#') return line[0..i];
    }
    return line;
}

fn parseValue(arena: std.mem.Allocator, text: []const u8, diag: ?*Diagnostics) Error!Value {
    if (text.len == 0) return bad(diag, "nothing after the =", .{});
    if (text[0] == '"') {
        if (text.len < 2 or text[text.len - 1] != '"') return bad(diag, "the text that starts with \" is not closed with a \" at the end of the line", .{});
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i < text.len - 1) : (i += 1) {
            var c = text[i];
            if (c == '\\') {
                i += 1;
                if (i >= text.len - 1) return bad(diag, "the text is not closed: its last \" has a \\ before it", .{});
                c = switch (text[i]) {
                    '"' => '"',
                    '\\' => '\\',
                    'n' => '\n',
                    't' => '\t',
                    else => return bad(diag, "\\{c} in a text: only \\\", \\\\, \\n and \\t are read (a \\ itself is written \\\\)", .{text[i]}),
                };
            } else if (c == '"') return bad(diag, "a \" in the middle of a text (inside one it is written \\\"), or something after the text's end", .{});
            try out.append(arena, c);
        }
        return .{ .string = try out.toOwnedSlice(arena) };
    }
    if (std.mem.eql(u8, text, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, text, "false")) return .{ .boolean = false };
    if (text[0] == '[') {
        if (text[text.len - 1] != ']') return bad(diag, "the list that starts with [ is not closed with a ] on the same line", .{});
        var list: std.ArrayList(f64) = .empty;
        var it = std.mem.tokenizeAny(u8, text[1 .. text.len - 1], ", \t");
        while (it.next()) |tok| try list.append(arena, std.fmt.parseFloat(f64, tok) catch return bad(diag, "'{s}' in a list is not a number (lists hold numbers only)", .{tok}));
        return .{ .numbers = try list.toOwnedSlice(arena) };
    }
    return .{ .number = std.fmt.parseFloat(f64, text) catch
        return bad(diag, "'{s}' is not a number, true, false, a list in [ ] or a text in quotes (a text needs \" around it)", .{text}) };
}

/// Parses `text`. Everything returned lives in `arena`. After `error.Syntax`, `diag` (if
/// given) holds the line of the error, the line itself and what is wrong with it. A
/// `[table]` that is there twice and a key that is set twice in one table are errors: which
/// of the two was meant cannot be known.
pub fn parse(arena: std.mem.Allocator, text: []const u8, diag: ?*Diagnostics) Error!Document {
    var entries: std.ArrayList(Entry) = .empty;
    var table: []const u8 = "";
    var index: usize = 0;
    // Element counts of the arrays of tables seen so far.
    var counts: std.ArrayList(struct { name: []const u8, n: usize, array: bool, line: usize }) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw| {
        line_no += 1;
        if (diag) |d| {
            d.line = line_no;
            d.what_len = 0;
            const shown = std.mem.trim(u8, raw, " \t\r");
            d.text_len = @min(shown.len, d.text_buf.len);
            @memcpy(d.text_buf[0..d.text_len], shown[0..d.text_len]);
        }
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const array = std.mem.startsWith(u8, line, "[[");
            const open: usize = if (array) 2 else 1;
            if (line.len < 2 * open + 1 or !std.mem.endsWith(u8, line, if (array) "]]" else "]"))
                return bad(diag, "the table's name that starts with {s} is not closed with {s}", .{ if (array) "[[" else "[", if (array) "]]" else "]" });
            const name = std.mem.trim(u8, line[open .. line.len - open], " \t");
            if (name.len == 0 or name[0] == '[' or name[name.len - 1] == ']') return bad(diag, "a table's name is written [name] or [[name]], with as many ] as [", .{});
            const seen = for (counts.items) |*c| {
                if (std.mem.eql(u8, c.name, name)) break c;
            } else null;
            if (seen) |c| {
                if (!array or !c.array) return bad(diag, "the table [{s}] is here twice (first on line {d}): one table, all its keys under it{s}", .{
                    name, c.line, if (array != c.array) "; and it is written once with [ ] and once with [[ ]]" else "",
                });
                table = c.name;
                index = c.n;
                c.n += 1;
            } else {
                table = try arena.dupe(u8, name);
                index = 0;
                try counts.append(arena, .{ .name = table, .n = 1, .array = array, .line = line_no });
            }
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return bad(diag, "neither a [table] nor key = value: there is no =", .{});
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len == 0) return bad(diag, "no key before the =", .{});
        const value = try parseValue(arena, std.mem.trim(u8, line[eq + 1 ..], " \t"), diag);
        for (entries.items) |*e| {
            if (e.index == index and std.mem.eql(u8, e.table, table) and std.mem.eql(u8, e.key, key))
                return bad(diag, "'{s}' is set twice{s}{s}{s} (first on line {d}): which is meant cannot be known", .{
                    key, if (table.len > 0) " in [" else "", table, if (table.len > 0) "]" else "", e.line,
                });
        }
        try entries.append(arena, .{ .table = table, .index = index, .key = try arena.dupe(u8, key), .value = value, .line = line_no });
    }
    return .{ .entries = try entries.toOwnedSlice(arena) };
}

const testing = std.testing;

test "parses keys, tables and arrays of tables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const doc = try parse(arena_state.allocator(),
        \\# dimna config
        \\monitor = "DP-2"   # the neural display
        \\tearing = true
        \\margin_ms = 3.5
        \\
        \\[[panel]]
        \\name = "Port \"B\" # not a comment"
        \\source = "B1"
        \\rect = [0.0, 0.0, 0.5, 1]
        \\
        \\[[panel]]
        \\name = "Port A"
        \\rect = [0.5,0,0.5,1.0]
        \\scale = 250
        \\
        \\[audio]
        \\enabled = false
    , null);
    try testing.expectEqualStrings("DP-2", doc.string("", 0, "monitor").?);
    try testing.expectEqual(true, doc.boolean("", 0, "tearing").?);
    try testing.expectEqual(3.5, doc.number("", 0, "margin_ms").?);
    try testing.expectEqual(2, doc.count("panel"));
    try testing.expectEqualStrings("Port \"B\" # not a comment", doc.string("panel", 0, "name").?);
    try testing.expectEqualSlices(f64, &.{ 0.0, 0.0, 0.5, 1.0 }, doc.numbers("panel", 0, "rect").?);
    try testing.expectEqualStrings("Port A", doc.string("panel", 1, "name").?);
    try testing.expectEqual(250, doc.number("panel", 1, "scale").?);
    try testing.expectEqual(null, doc.string("panel", 1, "source"));
    try testing.expectEqual(false, doc.boolean("audio", 0, "enabled").?);
    try testing.expectEqual(null, doc.number("", 0, "monitor")); // wrong type
    try testing.expectEqual(0, doc.count("nothing"));
}

test "reports the line of a syntax error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostics = .{};
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), "a = 1\nb = \"unterminated\nc = 2", &diag));
    try testing.expectEqual(2, diag.line);
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), "a = 1\n\n[[panel]\n", &diag));
    try testing.expectEqual(3, diag.line);
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), "rect = [0, x]", null));
}

test "two parses with different errors each report their own line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var first: Diagnostics = .{};
    var second: Diagnostics = .{};
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), "a = 1\nb = 2\nc = \n", &first));
    try testing.expectError(error.Syntax, parse(arena_state.allocator(), "= 1\n", &second));
    try testing.expectEqual(3, first.line);
    try testing.expectEqual(1, second.line);
}

test "a syntax error is said in words, with the line as it stands; a table or a key that is there twice is one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { text: []const u8, line: usize, what: []const u8, shown: []const u8 }{
        .{ .text = "a = 1\nname = \"Port A\nb = 2", .line = 2, .what = "the text that starts with \" is not closed with a \" at the end of the line", .shown = "name = \"Port A" },
        .{ .text = "rect = [0, 0, 1, 1", .line = 1, .what = "the list that starts with [ is not closed with a ] on the same line", .shown = "rect = [0, 0, 1, 1" },
        .{ .text = "\n\n[[panel]\nsource = \"A1\"", .line = 3, .what = "the table's name that starts with [[ is not closed with ]]", .shown = "[[panel]" },
        .{ .text = "[board\n", .line = 1, .what = "the table's name that starts with [ is not closed with ]", .shown = "[board" },
        .{ .text = "[board]]\n", .line = 1, .what = "a table's name is written [name] or [[name]], with as many ] as [", .shown = "[board]]" },
        .{ .text = "mode = scroll   # no quotes", .line = 1, .what = "'scroll' is not a number, true, false, a list in [ ] or a text in quotes (a text needs \" around it)", .shown = "mode = scroll   # no quotes" },
        .{ .text = "rect = [0, x]", .line = 1, .what = "'x' in a list is not a number (lists hold numbers only)", .shown = "rect = [0, x]" },
        .{ .text = "tearing", .line = 1, .what = "neither a [table] nor key = value: there is no =", .shown = "tearing" },
        .{ .text = "a = 1\nfont = ", .line = 2, .what = "nothing after the =", .shown = "font =" },
        .{ .text = "= 3", .line = 1, .what = "no key before the =", .shown = "= 3" },
        .{ .text = "record_dir = \"C:\\data\"", .line = 1, .what = "\\d in a text: only \\\", \\\\, \\n and \\t are read (a \\ itself is written \\\\)", .shown = "record_dir = \"C:\\data\"" },
        .{ .text = "[board]\naux = true\n[ttl]\nline1 = \"x\"\n[board]\nadc = true", .line = 5, .what = "the table [board] is here twice (first on line 1): one table, all its keys under it", .shown = "[board]" },
        .{ .text = "[[panel]]\nsource = \"A1\"\n[panel]\nscale = 2", .line = 3, .what = "the table [panel] is here twice (first on line 1): one table, all its keys under it; and it is written once with [ ] and once with [[ ]]", .shown = "[panel]" },
        .{ .text = "font_px = 14\nmode = \"sweep\"\nfont_px = 16", .line = 3, .what = "'font_px' is set twice (first on line 1): which is meant cannot be known", .shown = "font_px = 16" },
        .{ .text = "[[panel]]\nscale = 1\n[[panel]]\nscale = 2\nscale = 3", .line = 5, .what = "'scale' is set twice in [panel] (first on line 4): which is meant cannot be known", .shown = "scale = 3" },
    };
    for (cases) |c| {
        var diag: Diagnostics = .{};
        try testing.expectError(error.Syntax, parse(a, c.text, &diag));
        try testing.expectEqual(c.line, diag.line);
        try testing.expectEqualStrings(c.what, diag.what());
        try testing.expectEqualStrings(c.shown, diag.text());
    }
    // Two elements of an array of tables with the same key are not that.
    const doc = try parse(a, "[[panel]]\nscale = 1\n[[panel]]\nscale = 2\n[board]\naux = true", null);
    try testing.expectEqual(2, doc.count("panel"));
    try testing.expectEqual(4, doc.entry("panel", 1, "scale").?.line);
    try testing.expectEqual(null, doc.entry("panel", 2, "scale"));
}
