//! The config file dimna writes where there is none: every setting, commented out, with
//! its default or an example (`config_template.toml`), so that what can be set is found in
//! the file itself. Written once, by `main.zig` at start, and never over a file that is
//! there.
//!
//! In the template a line that begins with "#" and no space is a setting to uncomment; one
//! that begins with "# " is an explanation. The tests hold it to that, and to naming every
//! key the config's readers know.

const std = @import("std");
const dimna = @import("dimna");

pub const text = @embedFile("config_template.toml");

/// The template with its settings switched on: the "#" taken from every line that begins
/// with one and no space. In `buf`.
fn uncommented(buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const setting = line.len >= 2 and line[0] == '#' and line[1] != ' ';
        w.print("{s}\n", .{if (setting) line[1..] else line}) catch unreachable;
    }
    return w.buffered();
}

/// Whether the template has a setting line for `key` (`#key = ...`).
fn offers(key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < key.len + 2 or line[0] != '#') continue;
        if (std.mem.startsWith(u8, line[1..], key) and std.mem.startsWith(u8, line[1 + key.len ..], " =")) return true;
    }
    return false;
}

const testing = std.testing;

test "as written, the template sets nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc = try dimna.toml.parse(arena.allocator(), text, null);
    try testing.expectEqual(0, doc.entries.len);
    // Every line is empty, an explanation or a setting: nothing that is neither.
    var lines = std.mem.splitScalar(u8, text, '\n');
    var settings: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try testing.expectEqual('#', line[0]);
        if (line.len >= 2 and line[1] != ' ') settings += 1;
    }
    try testing.expect(settings > 50);
}

test "with every setting switched on, the template is a config the readers take" {
    const args_mod = @import("args.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var buf: [2 * text.len]u8 = undefined;
    const on = uncommented(&buf);
    var diag: dimna.toml.Diagnostics = .{};
    const doc = dimna.toml.parse(arena.allocator(), on, &diag) catch |e| {
        std.debug.print("the template, uncommented: syntax error on line {d}\n", .{diag.line});
        return e;
    };
    // The top-level keys and the [board] table, as the program reads them at start.
    const a = try args_mod.parseArgs(&.{}, doc);
    try testing.expectEqualStrings("~/dimna-recordings", a.record_dir);
    try testing.expectEqualStrings("DP-2", a.monitor);
    try testing.expectEqual(30000, a.settings.sample_rate);
    try testing.expectEqual(128, a.audio_period);
    // The tables are there, with the keys the docs show.
    try testing.expectEqualStrings("camera", doc.string("ttl", 0, "line1").?);
    try testing.expectEqualStrings("lick", doc.string("notes", 0, "preset1").?);
    try testing.expectEqualStrings("A1", doc.string("probe", 0, "headstage").?);
    try testing.expectEqualStrings("A1", doc.string("panel", 0, "source").?);
    try testing.expectEqualStrings("ttl", doc.string("panel", 1, "source").?);
}

test "the template offers every key the config's readers know" {
    // The keys, as the readers spell them in their source: the top level's in
    // gui/args.zig, [board]'s in board_config.zig, a panel's in panels.zig. The texts
    // looked for are split so that this file does not count as one of them.
    const Source = struct { path: []const u8, before: []const u8, least: usize };
    const sources = [_]Source{
        .{ .path = "gui/args.zig", .before = "e.key" ++ ", \"", .least = 15 },
        .{ .path = "board_config.zig", .before = "is(k" ++ ", \"", .least = 9 },
        .{ .path = "panels.zig", .before = "(table, i" ++ ", \"", .least = 12 },
    };
    const gpa = testing.allocator;
    const io = testing.io;
    // `src`, found as the tests of os.zig and ft600.zig find it: in the folder the tests
    // were started in, or the nearest above it.
    var up_buf: [3 * 16 + 3]u8 = undefined;
    var src = for (0..16) |depth| {
        const p = up_buf[0 .. 3 * depth + 3];
        for (0..depth) |k| @memcpy(p[3 * k ..][0..3], "../");
        @memcpy(p[3 * depth ..], "src");
        var d = std.Io.Dir.cwd().openDir(io, p, .{}) catch continue;
        if (d.access(io, "gui/config_template.toml", .{})) |_| break d else |_| d.close(io);
    } else {
        std.debug.print("no src/ holding gui/config_template.toml in the current folder or above it\n", .{});
        return error.TestUnexpectedResult;
    };
    defer src.close(io);
    var missing: usize = 0;
    for (sources) |source| {
        const code = try src.readFileAlloc(io, source.path, gpa, .limited(16 << 20));
        defer gpa.free(code);
        var found: usize = 0;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, source.before)) |at| {
            const start = at + source.before.len;
            const end = std.mem.indexOfScalarPos(u8, code, start, '"') orelse break;
            pos = end;
            const key = code[start..end];
            found += 1;
            if (!offers(key)) {
                std.debug.print("config_template.toml has no line for '{s}' (src/{s})\n", .{ key, source.path });
                missing += 1;
            }
        }
        // The spelling looked for is the one the reader uses.
        testing.expect(found >= source.least) catch |e| {
            std.debug.print("src/{s}: only {d} keys found\n", .{ source.path, found });
            return e;
        };
    }
    try testing.expectEqual(0, missing);
}
