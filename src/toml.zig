//! A reader for the subset of TOML that dimna's config file uses:
//!
//!   key = "string" | number | true | false | [number, number, ...]
//!   [table]            keys that follow belong to it
//!   [[table]]          a new element of an array of tables
//!   # comment
//!
//! Strings are basic strings with \" and \\ escapes. Anything else is a syntax error with a
//! line number. (dimna only reads config; meta.toml is written by `record.zig`.)
//!
//! `parseWith(.., .{ .extended = true })` reads a little more, for protocol files (which
//! carry prose): a text over several lines in `"""` (a `\` at a line's end joins it to the
//! next, as in TOML), a list of texts, a list over several lines, and a table on one line
//! in `{ }` of numbers, texts and true / false. The config is read without them, as ever.

const std = @import("std");

pub const Value = union(enum) {
    string: []const u8,
    number: f64,
    boolean: bool,
    numbers: []const f64,
    /// A list of texts (extended only).
    strings: []const []const u8,
    /// `{ key = value, ... }` on one line (extended only): numbers, texts, true or false.
    table: []const Pair,
};

pub const Pair = struct {
    key: []const u8,
    value: Value,
};

pub const Options = struct {
    /// Multi-line texts, lists of texts and lists over several lines, tables in { }.
    extended: bool = false,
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
                c = try escaped(text[i], diag);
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

fn escaped(c: u8, diag: ?*Diagnostics) Error!u8 {
    return switch (c) {
        '"' => '"',
        '\\' => '\\',
        'n' => '\n',
        't' => '\t',
        else => bad(diag, "\\{c} in a text: only \\\", \\\\, \\n and \\t are read (a \\ itself is written \\\\)", .{c}),
    };
}

/// Where the `"""` that closes a text over several lines is in `text`, its escapes passed
/// over; null if it is not there.
fn tripleClose(text: []const u8) ?usize {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
        } else if (std.mem.startsWith(u8, text[i..], "\"\"\"")) return i;
    }
    return null;
}

/// The text between `"""` and `"""`, as it reads: a line break just after the opening
/// one dropped, a `\` at a line's end joining it to the next line's first character
/// that is not a space, and the escapes of a text.
fn multilineString(arena: std.mem.Allocator, raw: []const u8, diag: ?*Diagnostics) Error![]const u8 {
    var body = raw;
    if (std.mem.startsWith(u8, body, "\r\n")) body = body[2..] else if (std.mem.startsWith(u8, body, "\n")) body = body[1..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c == '\r') continue;
        if (c != '\\') {
            try out.append(arena, c);
            continue;
        }
        i += 1;
        if (i >= body.len) return bad(diag, "a text in \"\"\" ends with a \\", .{});
        // A \ with nothing but spaces after it on its line: the line goes on in the next.
        var j = i;
        while (j < body.len and (body[j] == ' ' or body[j] == '\t')) j += 1;
        if (j < body.len and (body[j] == '\n' or body[j] == '\r')) {
            while (j < body.len and std.ascii.isWhitespace(body[j])) j += 1;
            i = j -% 1;
            continue;
        }
        try out.append(arena, try escaped(body[i], diag));
    }
    return out.toOwnedSlice(arena);
}

/// Splits `text` at the commas that are not in a text.
fn splitTopLevel(arena: std.mem.Allocator, text: []const u8, diag: ?*Diagnostics) Error![]const []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var in_string = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string) {
            if (c == '\\') i += 1 else if (c == '"') in_string = false;
        } else if (c == '"') {
            in_string = true;
        } else if (c == ',') {
            try parts.append(arena, std.mem.trim(u8, text[start..i], " \t\r\n"));
            start = i + 1;
        }
    }
    if (in_string) return bad(diag, "a text in the list or table is not closed with a \"", .{});
    const last = std.mem.trim(u8, text[start..], " \t\r\n");
    if (last.len > 0) try parts.append(arena, last);
    return parts.toOwnedSlice(arena);
}

/// A list in [ ] (its brackets taken off): of numbers, or of texts; not of both.
fn parseList(arena: std.mem.Allocator, inner: []const u8, diag: ?*Diagnostics) Error!Value {
    const parts = try splitTopLevel(arena, inner, diag);
    var numbers: std.ArrayList(f64) = .empty;
    var strings: std.ArrayList([]const u8) = .empty;
    for (parts) |part| {
        if (part.len == 0) return bad(diag, "two commas with nothing between them in a list", .{});
        if (part[0] == '"') {
            const v = try parseValue(arena, part, diag);
            try strings.append(arena, v.string);
        } else try numbers.append(arena, std.fmt.parseFloat(f64, part) catch return bad(diag, "'{s}' in a list is not a number or a text in quotes", .{part}));
        if (numbers.items.len > 0 and strings.items.len > 0) return bad(diag, "a list holds numbers or texts, not both", .{});
    }
    if (strings.items.len > 0) return .{ .strings = try strings.toOwnedSlice(arena) };
    return .{ .numbers = try numbers.toOwnedSlice(arena) };
}

/// A table in { } on one line (its braces taken off): `key = value` pairs, each value a
/// number, a text, or true or false.
fn parseInlineTable(arena: std.mem.Allocator, inner: []const u8, diag: ?*Diagnostics) Error!Value {
    const parts = try splitTopLevel(arena, inner, diag);
    var pairs: std.ArrayList(Pair) = .empty;
    for (parts) |part| {
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return bad(diag, "'{s}' in {{ }} is not key = value", .{part});
        const key = std.mem.trim(u8, part[0..eq], " \t");
        if (key.len == 0) return bad(diag, "no key before an = in {{ }}", .{});
        const vt = std.mem.trim(u8, part[eq + 1 ..], " \t");
        if (vt.len > 0 and (vt[0] == '[' or vt[0] == '{')) return bad(diag, "{s} in {{ }} is a number, a text or true or false: not a list or a table", .{key});
        const v = try parseValue(arena, vt, diag);
        for (pairs.items) |p| if (std.mem.eql(u8, p.key, key)) return bad(diag, "'{s}' is set twice in {{ }}", .{key});
        try pairs.append(arena, .{ .key = try arena.dupe(u8, key), .value = v });
    }
    return .{ .table = try pairs.toOwnedSlice(arena) };
}

/// Whether the brackets of a list are closed in `text`, texts passed over.
fn bracketsClosed(text: []const u8) bool {
    var depth: i32 = 0;
    var in_string = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_string) {
            if (c == '\\') i += 1 else if (c == '"') in_string = false;
        } else if (c == '"') {
            in_string = true;
        } else if (c == '[') {
            depth += 1;
        } else if (c == ']') depth -= 1;
    }
    return depth <= 0 and !in_string;
}

/// Parses `text`. Everything returned lives in `arena`. After `error.Syntax`, `diag` (if
/// given) holds the line of the error, the line itself and what is wrong with it. A
/// `[table]` that is there twice and a key that is set twice in one table are errors: which
/// of the two was meant cannot be known.
pub fn parse(arena: std.mem.Allocator, text: []const u8, diag: ?*Diagnostics) Error!Document {
    return parseWith(arena, text, diag, .{});
}

/// `parse`, with `options`.
pub fn parseWith(arena: std.mem.Allocator, text: []const u8, diag: ?*Diagnostics, options: Options) Error!Document {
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
        const value_text = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const start_line = line_no;
        const value: Value = if (!options.extended) try parseValue(arena, value_text, diag) else if (std.mem.startsWith(u8, value_text, "\"\"\"")) blk: {
            // From the raw line: a # in the text is the text's.
            const raw_eq = std.mem.indexOfScalar(u8, raw, '=').?;
            const open = std.mem.indexOfPos(u8, raw, raw_eq, "\"\"\"").? + 3;
            var body: std.ArrayList(u8) = .empty;
            var rest = raw[open..];
            while (true) {
                if (tripleClose(rest)) |close| {
                    try body.appendSlice(arena, rest[0..close]);
                    const after = std.mem.trim(u8, stripComment(rest[close + 3 ..]), " \t\r");
                    if (after.len > 0) return bad(diag, "something after the \"\"\" that closes the text", .{});
                    break;
                }
                try body.appendSlice(arena, rest);
                try body.append(arena, '\n');
                rest = lines.next() orelse {
                    if (diag) |d| d.line = start_line;
                    return bad(diag, "the text that starts with \"\"\" is never closed with \"\"\"", .{});
                };
                line_no += 1;
            }
            break :blk .{ .string = try multilineString(arena, body.items, diag) };
        } else if (value_text.len > 0 and value_text[0] == '[') blk: {
            var list: std.ArrayList(u8) = .empty;
            try list.appendSlice(arena, value_text);
            while (!bracketsClosed(list.items)) {
                const next = lines.next() orelse {
                    if (diag) |d| d.line = start_line;
                    return bad(diag, "the list that starts with [ is never closed with a ]", .{});
                };
                line_no += 1;
                try list.append(arena, '\n');
                try list.appendSlice(arena, std.mem.trim(u8, stripComment(next), " \t\r"));
            }
            const whole = std.mem.trim(u8, list.items, " \t\r\n");
            if (whole[whole.len - 1] != ']') return bad(diag, "something after the ] that closes the list", .{});
            break :blk try parseList(arena, whole[1 .. whole.len - 1], diag);
        } else if (value_text.len > 0 and value_text[0] == '{') blk: {
            if (value_text[value_text.len - 1] != '}') return bad(diag, "the table that starts with {{ is not closed with a }} on the same line", .{});
            break :blk try parseInlineTable(arena, value_text[1 .. value_text.len - 1], diag);
        } else try parseValue(arena, value_text, diag);
        for (entries.items) |*e| {
            if (e.index == index and std.mem.eql(u8, e.table, table) and std.mem.eql(u8, e.key, key))
                return bad(diag, "'{s}' is set twice{s}{s}{s} (first on line {d}): which is meant cannot be known", .{
                    key, if (table.len > 0) " in [" else "", table, if (table.len > 0) "]" else "", e.line,
                });
        }
        try entries.append(arena, .{ .table = table, .index = index, .key = try arena.dupe(u8, key), .value = value, .line = start_line });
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

test "extended: texts over several lines, lists of texts and over several lines, tables in { }; the plain reader takes none of them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text =
        \\purpose = "short" # a comment
        \\isolates = """
        \\The first line, \
        \\   joined; a # is the text's.
        \\A second line with \"quotes\"."""
        \\inline = """on one line"""   # after it
        \\block = [
        \\  "one, with a comma", # a comment
        \\  "two",
        \\]
        \\levels = [-110, -100,
        \\   -90]
        \\[[segment]]
        \\duration_ms = { log_from = 2, log_to = 1000, n = 9 }
        \\level_mv = "hold"
    ;
    var diag: Diagnostics = .{};
    const doc = try parseWith(a, text, &diag, .{ .extended = true });
    try testing.expectEqualStrings("short", doc.string("", 0, "purpose").?);
    try testing.expectEqualStrings("The first line, joined; a # is the text's.\nA second line with \"quotes\".", doc.string("", 0, "isolates").?);
    try testing.expectEqual(2, doc.entry("", 0, "isolates").?.line);
    try testing.expectEqualStrings("on one line", doc.string("", 0, "inline").?);
    const block = doc.get("", 0, "block").?.strings;
    try testing.expectEqual(2, block.len);
    try testing.expectEqualStrings("one, with a comma", block[0]);
    try testing.expectEqualStrings("two", block[1]);
    try testing.expectEqualSlices(f64, &.{ -110, -100, -90 }, doc.numbers("", 0, "levels").?);
    const t = doc.get("segment", 0, "duration_ms").?.table;
    try testing.expectEqual(3, t.len);
    try testing.expectEqualStrings("log_from", t[0].key);
    try testing.expectEqual(2, t[0].value.number);
    try testing.expectEqual(9, t[2].value.number);
    try testing.expectEqual(14, doc.entry("segment", 0, "duration_ms").?.line);
    try testing.expectEqualStrings("hold", doc.string("segment", 0, "level_mv").?);

    // What is wrong is said with the line it begins on.
    const cases = [_]struct { text: []const u8, line: usize, what: []const u8 }{
        .{ .text = "a = 1\nb = \"\"\"never\nclosed\n", .line = 2, .what = "the text that starts with \"\"\" is never closed with \"\"\"" },
        .{ .text = "a = [1,\n2\n", .line = 1, .what = "the list that starts with [ is never closed with a ]" },
        .{ .text = "a = [1, \"x\"]", .line = 1, .what = "a list holds numbers or texts, not both" },
        .{ .text = "a = { b = 1, b = 2 }", .line = 1, .what = "'b' is set twice in { }" },
        .{ .text = "a = { b = 1", .line = 1, .what = "the table that starts with { is not closed with a } on the same line" },
        .{ .text = "a = { b = [1] }", .line = 1, .what = "b in { } is a number, a text or true or false: not a list or a table" },
        .{ .text = "a = \"\"\"x\"\"\" y", .line = 1, .what = "something after the \"\"\" that closes the text" },
    };
    for (cases) |c| {
        var d: Diagnostics = .{};
        try testing.expectError(error.Syntax, parseWith(a, c.text, &d, .{ .extended = true }));
        try testing.expectEqual(c.line, d.line);
        try testing.expectEqualStrings(c.what, d.what());
    }
    // The config's reader: as before.
    try testing.expectError(error.Syntax, parse(a, "a = \"\"\"x\"\"\"", null));
    try testing.expectError(error.Syntax, parse(a, "a = [\"x\"]", null));
    try testing.expectError(error.Syntax, parse(a, "a = { b = 1 }", null));
    var d: Diagnostics = .{};
    try testing.expectError(error.Syntax, parse(a, "a = [1,\n2]", &d));
    try testing.expectEqualStrings("the list that starts with [ is not closed with a ] on the same line", d.what());
}
