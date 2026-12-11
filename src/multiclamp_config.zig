//! The MultiClamp 700B as the config file has it: the `[multiclamp]` table.
//!
//!   [multiclamp]
//!   channel = 1          # which of the amplifier's two channels the rig records (1 or 2)
//!   serial = "00123456"  # optional: only the amplifier with this serial number is read
//!   primary = "Im1"      # optional: the [[ced1401.channel]] that carries the amplifier's
//!                        # primary output (without it: the test pulse's `current`)
//!
//! The table being there (with its `channel` line) makes dimna read the amplifier. It is
//! only ever read: nothing in this table, and nothing anywhere in dimna, sets anything on
//! it (multiclamp.zig). Without the table, or with a mistake in it, dimna runs as it does
//! with no amplifier.

const std = @import("std");
const toml = @import("toml.zig");
const config_report = @import("config_report.zig");

pub const table = "multiclamp";

pub const Config = struct {
    channel: u8 = 1,
    serial_buf: [16]u8 = undefined,
    serial_len: usize = 0,
    primary_buf: [24]u8 = undefined,
    primary_len: usize = 0,

    /// The serial number the amplifier must have; "": any.
    pub fn serial(self: *const Config) []const u8 {
        return self.serial_buf[0..self.serial_len];
    }
    /// The name of the channel that carries the primary output; "": not said.
    pub fn primary(self: *const Config) []const u8 {
        return self.primary_buf[0..self.primary_len];
    }
};

pub const keys = [_]config_report.Key{
    .{ .name = "channel", .kind = .number },
    .{ .name = "serial", .kind = .string },
    .{ .name = "primary", .kind = .string },
};

pub const Diagnostics = struct {
    buf: [480]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buf[0..self.len];
    }
    fn fail(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{BadMulticlampConfig} {
        const text = std.fmt.bufPrint(&self.buf, fmt, args) catch blk: {
            const fallback = "bad [multiclamp] table";
            @memcpy(self.buf[0..fallback.len], fallback);
            break :blk self.buf[0..fallback.len];
        };
        self.len = text.len;
        return error.BadMulticlampConfig;
    }
};

/// The `[multiclamp]` table of `doc`; null when there is none. After
/// `error.BadMulticlampConfig`, `diag` says what was wrong.
pub fn read(doc: toml.Document, diag: *Diagnostics) error{BadMulticlampConfig}!?Config {
    var c: Config = .{};
    var present = false;
    var has_channel = false;
    for (doc.entries) |e| {
        if (!std.mem.eql(u8, e.table, table)) continue;
        present = true;
        const k = e.key;
        if (std.mem.eql(u8, k, "channel") and e.value == .number) {
            const n = e.value.number;
            if (n != 1 and n != 2) return diag.fail("line {d}: [multiclamp]: channel = {d} is not 1 or 2 (the amplifier's two channels)", .{ e.line, n });
            c.channel = @intFromFloat(n);
            has_channel = true;
        } else if (std.mem.eql(u8, k, "serial") and e.value == .string) {
            const s = e.value.string;
            if (s.len == 0 or s.len > c.serial_buf.len) return diag.fail("line {d}: [multiclamp]: serial = \"{s}\" is not a serial number of 1 to {d} characters", .{ e.line, s, c.serial_buf.len });
            @memcpy(c.serial_buf[0..s.len], s);
            c.serial_len = s.len;
        } else if (std.mem.eql(u8, k, "primary") and e.value == .string) {
            const s = e.value.string;
            if (s.len == 0 or s.len > c.primary_buf.len) return diag.fail("line {d}: [multiclamp]: primary = \"{s}\" is not a channel's name of 1 to {d} bytes", .{ e.line, s, c.primary_buf.len });
            @memcpy(c.primary_buf[0..s.len], s);
            c.primary_len = s.len;
        } else {
            var buf: [400]u8 = undefined;
            return diag.fail("{s}", .{config_report.keyMistake(&buf, "[multiclamp]", e, &keys)});
        }
    }
    if (!present) return null;
    if (!has_channel) return diag.fail("[multiclamp] has no channel (1 or 2: which of the amplifier's channels the rig records)", .{});
    return c;
}

/// What dimna does about a mistake in the table, said after the mistake.
pub const not_read = "The amplifier is not read: dimna runs as with no amplifier (it is never set, with or without this table)";

/// `read`, but a mistake does not stop dimna: it is a warning in `report`, and the
/// amplifier is not read. A suggestion in the warning is words, never acted on.
pub fn readLenient(doc: toml.Document, report: *config_report.Report) ?Config {
    var diag: Diagnostics = .{};
    return read(doc, &diag) catch {
        report.warn("{s}" ++ config_report.then ++ not_read, .{diag.message()});
        return null;
    };
}

const testing = std.testing;

test "the [multiclamp] table: there or not, and its mistakes with their lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostics = .{};
    // No table: no amplifier.
    try testing.expectEqual(null, try read(try toml.parse(arena, "[ced1401]\nsample_rate = 20000\n", null), &diag));
    var c = (try read(try toml.parse(arena, "[multiclamp]\nchannel = 1\n", null), &diag)).?;
    try testing.expectEqual(1, c.channel);
    try testing.expectEqualStrings("", c.serial());
    try testing.expectEqualStrings("", c.primary());
    c = (try read(try toml.parse(arena, "[multiclamp]\nchannel = 2\nserial = \"00123456\"\nprimary = \"Im1\"\n", null), &diag)).?;
    try testing.expectEqual(2, c.channel);
    try testing.expectEqualStrings("00123456", c.serial());
    try testing.expectEqualStrings("Im1", c.primary());

    const cases = [_]struct { text: []const u8, says: []const u8 }{
        .{ .text = "[multiclamp]\nchannel = 3\n", .says = "line 2: [multiclamp]: channel = 3 is not 1 or 2 (the amplifier's two channels)" },
        .{ .text = "[multiclamp]\nchannel = \"1\"\n", .says = "line 2: [multiclamp]: channel = \"1\": channel takes a number, and this is a text in quotes" },
        .{ .text = "[multiclamp]\nchanel = 1\n", .says = "line 2: [multiclamp] has no key 'chanel' (it is given 1) (did you mean 'channel'?); it can be: 'channel', 'serial', 'primary'" },
        .{ .text = "[multiclamp]\nchannel = 1\nserial = 837402\n", .says = "line 3: [multiclamp]: serial = 837402: serial takes a text in quotes, and this is a number" },
        .{ .text = "[multiclamp]\nserial = \"00123456\"\n", .says = "[multiclamp] has no channel (1 or 2: which of the amplifier's channels the rig records)" },
        // Nothing that would set the amplifier is a key.
        .{ .text = "[multiclamp]\nchannel = 1\nmode = \"IC\"\n", .says = "line 3: [multiclamp] has no key 'mode' (it is given \"IC\"); it can be: 'channel', 'serial', 'primary'" },
        .{ .text = "[multiclamp]\nchannel = 1\nholding = -60\n", .says = "line 3: [multiclamp] has no key 'holding' (it is given -60); it can be: 'channel', 'serial', 'primary'" },
    };
    for (cases) |case| {
        diag = .{};
        const doc = try toml.parse(arena, case.text, null);
        try testing.expectError(error.BadMulticlampConfig, read(doc, &diag));
        try testing.expectEqualStrings(case.says, diag.message());
        // Lenient: a warning, and no amplifier.
        var report: config_report.Report = .{ .path = "/x/config.toml" };
        try testing.expectEqual(null, readLenient(doc, &report));
        try testing.expectEqual(1, report.count);
        try testing.expectEqualStrings(case.says, report.firstMistake());
        try testing.expectEqualStrings(not_read, report.firstConsequence());
    }
}
