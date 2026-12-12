//! The A.M.P.I. Master-8 as the config file has it: the `[master8]` table.
//!
//!   [master8]
//!   port = "/dev/master8"      # its serial port: /dev/ttyUSB0, /dev/master8 (the udev
//!                              # rule's name), COM3 on Windows
//!   # baud = 19200             # 19200 (as the box is usually set) or 9600
//!   # What is wired to it, as words for the window and the recording; a channel or an
//!   # input not named is taken as wired to nothing that is said:
//!   # ext1 = "1401 digital output 0"   # what drives EXT 1 (it triggers channel 1)
//!   # ext2 = ""                        # EXT 2 (channel 2)
//!   # out1 = "ADC 2"                   # where channel 1's output goes; out2 ... out8
//!
//! The table being there (with its `port` line) makes dimna read the box. On connecting
//! dimna sends it nothing but read-backs (master8.zig); a channel is set only at a press
//! in the window. Without the table, or with a mistake in it, dimna runs as it does with
//! no Master-8, and sends nothing to any serial port.

const std = @import("std");
const toml = @import("toml.zig");
const config_report = @import("config_report.zig");

pub const table = "master8";

/// The longest port name, and the longest words for a wire.
pub const max_port = 64;
pub const max_wire = 40;

pub const Wire = struct {
    buf: [max_wire]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Wire) []const u8 {
        return self.buf[0..self.len];
    }
    fn set(self: *Wire, s: []const u8) void {
        @memcpy(self.buf[0..s.len], s);
        self.len = s.len;
    }
};

pub const Config = struct {
    port_buf: [max_port]u8 = undefined,
    port_len: usize = 0,
    baud: u32 = 19200,
    /// What drives EXT 1 and EXT 2.
    ext: [2]Wire = @splat(.{}),
    /// Where each channel's output goes.
    out: [8]Wire = @splat(.{}),

    pub fn port(self: *const Config) []const u8 {
        return self.port_buf[0..self.port_len];
    }

    /// Whether the config says anything of what is wired to the box.
    pub fn wiringSaid(self: *const Config) bool {
        for (&self.ext) |*w| if (w.len > 0) return true;
        for (&self.out) |*w| if (w.len > 0) return true;
        return false;
    }

    pub fn withPort(p: []const u8) Config {
        var c: Config = .{};
        @memcpy(c.port_buf[0..p.len], p);
        c.port_len = p.len;
        return c;
    }
};

pub const keys = [_]config_report.Key{
    .{ .name = "port", .kind = .string },
    .{ .name = "baud", .kind = .number },
    .{ .name = "ext1", .kind = .string },
    .{ .name = "ext2", .kind = .string },
    .{ .name = "out1", .kind = .string },
    .{ .name = "out2", .kind = .string },
    .{ .name = "out3", .kind = .string },
    .{ .name = "out4", .kind = .string },
    .{ .name = "out5", .kind = .string },
    .{ .name = "out6", .kind = .string },
    .{ .name = "out7", .kind = .string },
    .{ .name = "out8", .kind = .string },
};

pub const Diagnostics = struct {
    buf: [480]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buf[0..self.len];
    }
    fn fail(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{BadMaster8Config} {
        const text = std.fmt.bufPrint(&self.buf, fmt, args) catch blk: {
            const fallback = "bad [master8] table";
            @memcpy(self.buf[0..fallback.len], fallback);
            break :blk self.buf[0..fallback.len];
        };
        self.len = text.len;
        return error.BadMaster8Config;
    }
};

/// The `[master8]` table of `doc`; null when there is none. After
/// `error.BadMaster8Config`, `diag` says what was wrong.
pub fn read(doc: toml.Document, diag: *Diagnostics) error{BadMaster8Config}!?Config {
    var c: Config = .{};
    var present = false;
    var has_port = false;
    for (doc.entries) |e| {
        if (!std.mem.eql(u8, e.table, table)) continue;
        present = true;
        const k = e.key;
        if (std.mem.eql(u8, k, "port") and e.value == .string) {
            const s = e.value.string;
            if (s.len == 0 or s.len > max_port) return diag.fail("line {d}: [master8]: port = \"{s}\" is not a port's name of 1 to {d} bytes", .{ e.line, s, max_port });
            @memcpy(c.port_buf[0..s.len], s);
            c.port_len = s.len;
            has_port = true;
        } else if (std.mem.eql(u8, k, "baud") and e.value == .number) {
            const n = e.value.number;
            if (n != 19200 and n != 9600) return diag.fail("line {d}: [master8]: baud = {d} is not 19200 or 9600 (the rates the box is likely set to; its front panel says which)", .{ e.line, n });
            c.baud = @intFromFloat(n);
        } else if (wireOf(&c, k)) |w| {
            if (e.value != .string) {
                var buf: [400]u8 = undefined;
                return diag.fail("{s}", .{config_report.keyMistake(&buf, "[master8]", e, &keys)});
            }
            const s = e.value.string;
            if (s.len > max_wire) return diag.fail("line {d}: [master8]: {s} = \"{s}\" is longer than {d} bytes", .{ e.line, k, s, max_wire });
            w.set(s);
        } else {
            var buf: [400]u8 = undefined;
            return diag.fail("{s}", .{config_report.keyMistake(&buf, "[master8]", e, &keys)});
        }
    }
    if (!present) return null;
    if (!has_port) return diag.fail("[master8] has no port (its serial port: \"/dev/ttyUSB0\", \"/dev/master8\", or \"COM3\" on Windows)", .{});
    return c;
}

fn wireOf(c: *Config, k: []const u8) ?*Wire {
    if (k.len != 4) return null;
    const n = k[3];
    if (std.mem.startsWith(u8, k, "ext") and (n == '1' or n == '2')) return &c.ext[n - '1'];
    if (std.mem.startsWith(u8, k, "out") and n >= '1' and n <= '8') return &c.out[n - '1'];
    return null;
}

/// What dimna does about a mistake in the table, said after the mistake.
pub const not_read = "The Master-8 is not read: dimna runs as with none, and sends nothing to any serial port";

/// `read`, but a mistake does not stop dimna: it is a warning in `report`, and the box
/// is not read.
pub fn readLenient(doc: toml.Document, report: *config_report.Report) ?Config {
    var diag: Diagnostics = .{};
    return read(doc, &diag) catch {
        report.warn("{s}" ++ config_report.then ++ not_read, .{diag.message()});
        return null;
    };
}

const testing = std.testing;

test "the [master8] table: there or not, the wiring, and its mistakes with their lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostics = .{};
    try testing.expectEqual(null, try read(try toml.parse(arena, "[ced1401]\nsample_rate = 20000\n", null), &diag));
    var c = (try read(try toml.parse(arena, "[master8]\nport = \"/dev/master8\"\n", null), &diag)).?;
    try testing.expectEqualStrings("/dev/master8", c.port());
    try testing.expectEqual(19200, c.baud);
    try testing.expect(!c.wiringSaid());
    c = (try read(try toml.parse(arena, "[master8]\nport = \"COM3\"\nbaud = 9600\next1 = \"1401 digital output 0\"\nout1 = \"ADC 2\"\n", null), &diag)).?;
    try testing.expectEqual(9600, c.baud);
    try testing.expectEqualStrings("1401 digital output 0", c.ext[0].get());
    try testing.expectEqualStrings("ADC 2", c.out[0].get());
    try testing.expectEqualStrings("", c.out[1].get());
    try testing.expect(c.wiringSaid());

    const cases = [_]struct { text: []const u8, says: []const u8 }{
        .{ .text = "[master8]\nbaud = 19200\n", .says = "[master8] has no port (its serial port: \"/dev/ttyUSB0\", \"/dev/master8\", or \"COM3\" on Windows)" },
        .{ .text = "[master8]\nport = \"/dev/master8\"\nbaud = 115200\n", .says = "line 3: [master8]: baud = 115200 is not 19200 or 9600 (the rates the box is likely set to; its front panel says which)" },
        .{ .text = "[master8]\nport = \"\"\n", .says = "line 2: [master8]: port = \"\" is not a port's name of 1 to 64 bytes" },
        .{ .text = "[master8]\nport = \"/dev/master8\"\nout9 = \"ADC 3\"\n", .says = "line 3: [master8] has no key 'out9' (it is given \"ADC 3\") (did you mean 'out1'?)" },
        .{ .text = "[master8]\nport = \"/dev/master8\"\next1 = 0\n", .says = "line 3: [master8]: ext1 = 0: ext1 takes a text in quotes, and this is a number" },
        // Nothing that would set the box is a key.
        .{ .text = "[master8]\nport = \"/dev/master8\"\nmode1 = \"TRIG\"\n", .says = "line 3: [master8] has no key 'mode1' (it is given \"TRIG\")" },
    };
    for (cases) |case| {
        diag = .{};
        const doc = try toml.parse(arena, case.text, null);
        try testing.expectError(error.BadMaster8Config, read(doc, &diag));
        if (!std.mem.startsWith(u8, diag.message(), case.says)) {
            std.debug.print("says: {s}\nwant: {s}\n", .{ diag.message(), case.says });
            return error.TestUnexpectedResult;
        }
        var report: config_report.Report = .{ .path = "/x/config.toml" };
        try testing.expectEqual(null, readLenient(doc, &report));
        try testing.expectEqual(1, report.count);
        try testing.expectEqualStrings(not_read, report.firstConsequence());
    }
}
