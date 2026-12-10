//! The CED 1401 as the config file describes it: the `[ced1401]` table and one
//! `[[ced1401.channel]]` table for each ADC input sampled, in the order they are sampled
//! and recorded:
//!
//!   [ced1401]
//!   sample_rate = 20000        # Hz for each channel; the 1401 gives the nearest it can
//!   clock = "C"                # its internal clock: "C" 1 MHz, "H" 4 MHz, "T" 10 MHz
//!   buffer_s = 4.0             # the circular buffer in the 1401, in seconds of data
//!   poll_ms = 20               # how often dimna fetches what is new
//!   command_dir = "~/.local/share/ced1401/cmds"   # CED's command files (ADCMEM.ARN ...)
//!
//!   [[ced1401.channel]]
//!   input = 0                  # the ADC port, as numbered on the 1401's front panel
//!   name = "Im1"               # the channel's name on screen and in recordings
//!   signal = "MultiClamp ch1 membrane current"    # what it carries (optional)
//!   units = "pA"               # the units of that signal (optional, with per_volt)
//!   per_volt = 2000            # how many of them one volt at the input is
//!   scale = 500                # per row on the display at first, in `units` (optional;
//!                              # in volts for a channel with no units; else 5 V a row)
//!
//! With no channel table: ADC input 0, named "ADC0". A channel is always stored as volts
//! at the 1401's input; `units` and `per_volt` say how to read it as a current or a
//! potential, and are written to a recording's meta.toml. They come from this file, not
//! from the amplifier: dimna does not read the amplifier, so they are right only as long
//! as the amplifier's gain is what it was when they were written.

const std = @import("std");
const toml = @import("toml.zig");
const ced1401 = @import("ced1401.zig");

pub const table = "ced1401";
pub const channel_table = "ced1401.channel";

/// The longest name, signal and units kept.
pub const max_name = 24;
pub const max_signal = 96;
pub const max_units = 12;

/// What `read` found wrong, for the caller's message.
pub const Diagnostics = struct {
    buf: [200]u8 = undefined,
    len: usize = 0,

    /// After `error.BadCedConfig`, what was wrong.
    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buf[0..self.len];
    }

    fn fail(self: *Diagnostics, comptime fmt: []const u8, args: anytype) error{BadCedConfig} {
        const text = std.fmt.bufPrint(&self.buf, fmt, args) catch blk: {
            const fallback = "bad [ced1401] table";
            @memcpy(self.buf[0..fallback.len], fallback);
            break :blk self.buf[0..fallback.len];
        };
        self.len = text.len;
        return error.BadCedConfig;
    }
};

/// A piece of text of at most `max` bytes, kept by value.
fn Text(comptime max: usize) type {
    return struct {
        buf: [max]u8 = undefined,
        len: usize = 0,

        const Self = @This();
        pub fn get(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
        /// False (and nothing kept) if `s` is longer than `max`.
        pub fn set(self: *Self, s: []const u8) bool {
            if (s.len > max) return false;
            @memcpy(self.buf[0..s.len], s);
            self.len = s.len;
            return true;
        }
    };
}

pub const Channel = struct {
    input: u8 = 0,
    name: Text(max_name) = .{},
    signal: Text(max_signal) = .{},
    units: Text(max_units) = .{},
    per_volt: f64 = 0,
    /// What a row of the display spans at first, in `units` (volts with none). 0: not said.
    scale: f64 = 0,

    /// `scale` in volts at the input; 0 if not said.
    pub fn rowScaleVolts(self: *const Channel) f64 {
        return if (self.per_volt != 0) self.scale / @abs(self.per_volt) else self.scale;
    }
};

pub const Config = struct {
    /// Hz for each channel, as asked for.
    sample_rate: f64 = 10_000,
    clock: ced1401.ClockSource = .C,
    buffer_s: f64 = 4.0,
    poll_ms: u32 = 20,
    command_dir: Text(512) = default_dir,
    channels: [ced1401.max_channels]Channel = @splat(.{}),
    num_channels: usize = 0,

    const default_dir: Text(512) = dir: {
        var t: Text(512) = .{};
        std.debug.assert(t.set("~/.local/share/ced1401/cmds"));
        break :dir t;
    };

    pub fn channelSlice(self: *const Config) []const Channel {
        return self.channels[0..self.num_channels];
    }

    /// `n` channels, inputs 0 to n - 1, named ADC0 ...: for `--sim ced:N`, and what a
    /// config with no channel table means (n = 1).
    pub fn setPlainChannels(self: *Config, n: usize) void {
        std.debug.assert(n >= 1 and n <= self.channels.len);
        for (self.channels[0..n], 0..) |*c, i| {
            c.* = .{ .input = @intCast(i) };
            c.name.len = (std.fmt.bufPrint(&c.name.buf, "ADC{d}", .{i}) catch unreachable).len;
        }
        self.num_channels = n;
    }

    /// The folder of CED's command files, with a leading `~` replaced by `home`.
    pub fn commandDir(self: *const Config, buf: []u8, home: ?[]const u8) ?[]const u8 {
        const dir = self.command_dir.get();
        if (dir.len > 0 and dir[0] == '~' and (dir.len == 1 or dir[1] == '/')) {
            return std.fmt.bufPrint(buf, "{s}{s}", .{ home orelse return null, dir[1..] }) catch null;
        }
        return std.fmt.bufPrint(buf, "{s}", .{dir}) catch null;
    }
};

/// The 1401's ADC ports this reads: 0 to 31 (a Power1401 has 16 on its front and may have
/// more on an expansion).
const max_input = 31;

/// The `[ced1401]` and `[[ced1401.channel]]` tables of `doc` over the defaults. After
/// `error.BadCedConfig`, `diag` says what was wrong.
pub fn read(doc: toml.Document, diag: *Diagnostics) error{BadCedConfig}!Config {
    var c: Config = .{};
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    for (doc.entries) |e| {
        if (!is(e.table, table)) continue;
        const k = e.key;
        if (is(k, "sample_rate") and e.value == .number) {
            if (!(e.value.number >= 1 and e.value.number <= 1_000_000)) return diag.fail("line {d}: sample_rate {d} is not from 1 to 1000000 Hz", .{ e.line, e.value.number });
            c.sample_rate = e.value.number;
        } else if (is(k, "clock") and e.value == .string) {
            c.clock = std.meta.stringToEnum(ced1401.ClockSource, e.value.string) orelse
                return diag.fail("line {d}: clock \"{s}\" is not \"C\" (1 MHz), \"H\" (4 MHz) or \"T\" (10 MHz)", .{ e.line, e.value.string });
        } else if (is(k, "buffer_s") and e.value == .number) {
            if (!(e.value.number >= 0.5 and e.value.number <= 60)) return diag.fail("line {d}: buffer_s {d} is not from 0.5 to 60 s", .{ e.line, e.value.number });
            c.buffer_s = e.value.number;
        } else if (is(k, "poll_ms") and e.value == .number) {
            if (!(e.value.number >= 1 and e.value.number <= 1000) or e.value.number != @floor(e.value.number)) return diag.fail("line {d}: poll_ms {d} is not a whole number from 1 to 1000 ms", .{ e.line, e.value.number });
            c.poll_ms = @intFromFloat(e.value.number);
        } else if (is(k, "command_dir") and e.value == .string) {
            if (e.value.string.len == 0 or !c.command_dir.set(e.value.string)) return diag.fail("line {d}: command_dir is empty or too long", .{e.line});
        } else return diag.fail("line {d}: unknown [ced1401] key '{s}' or wrong type", .{ e.line, k });
    }
    // The fetches must come several times in the life of the buffer, or one late fetch is
    // an overrun.
    if (@as(f64, @floatFromInt(c.poll_ms)) / 1000 > c.buffer_s / 4) return diag.fail("poll_ms {d} is more than a quarter of buffer_s {d}", .{ c.poll_ms, c.buffer_s });

    const n = doc.count(channel_table);
    if (n > c.channels.len) return diag.fail("{d} [[ced1401.channel]] tables; at most {d}", .{ n, c.channels.len });
    var has_input: [ced1401.max_channels]bool = @splat(false);
    for (doc.entries) |e| {
        if (!is(e.table, channel_table)) continue;
        const ch = &c.channels[e.index];
        const k = e.key;
        if (is(k, "input") and e.value == .number) {
            if (!(e.value.number >= 0 and e.value.number <= max_input) or e.value.number != @floor(e.value.number)) return diag.fail("line {d}: input {d} is not an ADC port from 0 to {d}", .{ e.line, e.value.number, max_input });
            ch.input = @intFromFloat(e.value.number);
            has_input[e.index] = true;
        } else if (is(k, "name") and e.value == .string) {
            if (e.value.string.len == 0 or !ch.name.set(e.value.string)) return diag.fail("line {d}: name is empty or longer than {d} bytes", .{ e.line, max_name });
        } else if (is(k, "signal") and e.value == .string) {
            if (!ch.signal.set(e.value.string)) return diag.fail("line {d}: signal is longer than {d} bytes", .{ e.line, max_signal });
        } else if (is(k, "units") and e.value == .string) {
            if (!ch.units.set(e.value.string)) return diag.fail("line {d}: units is longer than {d} bytes", .{ e.line, max_units });
        } else if (is(k, "per_volt") and e.value == .number) {
            if (!std.math.isFinite(e.value.number) or e.value.number == 0) return diag.fail("line {d}: per_volt {d} is not a number other than 0", .{ e.line, e.value.number });
            ch.per_volt = e.value.number;
        } else if (is(k, "scale") and e.value == .number) {
            if (!std.math.isFinite(e.value.number) or e.value.number <= 0) return diag.fail("line {d}: scale {d} is not above 0", .{ e.line, e.value.number });
            ch.scale = e.value.number;
        } else return diag.fail("line {d}: unknown [[ced1401.channel]] key '{s}' or wrong type", .{ e.line, k });
    }
    c.num_channels = n;
    if (n == 0) c.setPlainChannels(1);
    for (c.channels[0..n], 0..) |*ch, i| {
        if (!has_input[i]) return diag.fail("[[ced1401.channel]] number {d} has no input", .{i + 1});
        if (ch.name.len == 0) ch.name.len = (std.fmt.bufPrint(&ch.name.buf, "ADC{d}", .{ch.input}) catch unreachable).len;
        if ((ch.units.len > 0) != (ch.per_volt != 0)) return diag.fail("channel \"{s}\": units and per_volt go together; it has one of them", .{ch.name.get()});
        for (c.channels[0..i]) |*other| {
            if (other.input == ch.input) return diag.fail("ADC input {d} is in two [[ced1401.channel]] tables", .{ch.input});
            if (std.mem.eql(u8, other.name.get(), ch.name.get())) return diag.fail("two channels are named \"{s}\"", .{ch.name.get()});
        }
    }
    return c;
}

const testing = std.testing;

fn parsed(arena: std.mem.Allocator, text: []const u8, diag: *Diagnostics) !Config {
    return read(try toml.parse(arena, text, null), diag);
}

test "the [ced1401] table and its channels, over the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostics = .{};

    // Nothing said: one channel, ADC 0, at 10 kHz.
    var c = try parsed(arena, "monitor = \"DP-2\"\n[board]\nsample_rate = 30000\n", &diag);
    try testing.expectEqual(10_000.0, c.sample_rate);
    try testing.expectEqual(.C, c.clock);
    try testing.expectEqual(4.0, c.buffer_s);
    try testing.expectEqual(20, c.poll_ms);
    try testing.expectEqual(1, c.num_channels);
    try testing.expectEqual(0, c.channels[0].input);
    try testing.expectEqualStrings("ADC0", c.channels[0].name.get());
    var buf: [600]u8 = undefined;
    try testing.expectEqualStrings("/home/someone/.local/share/ced1401/cmds", c.commandDir(&buf, "/home/someone").?);
    try testing.expect(c.commandDir(&buf, null) == null);

    c = try parsed(arena,
        \\[ced1401]
        \\sample_rate = 20000
        \\clock = "H"
        \\buffer_s = 2
        \\poll_ms = 10
        \\command_dir = "/opt/ced/cmds"
        \\
        \\[[ced1401.channel]]
        \\input = 0
        \\name = "Im1"
        \\signal = "MultiClamp ch1 membrane current"
        \\units = "pA"
        \\per_volt = 2000
        \\scale = 500
        \\
        \\[[ced1401.channel]]
        \\input = 5
        \\
        \\[[ced1401.channel]]
        \\name = "Vcmd1"
        \\input = 1
        \\units = "mV"
        \\per_volt = 20
    , &diag);
    try testing.expectEqual(20_000.0, c.sample_rate);
    try testing.expectEqual(.H, c.clock);
    try testing.expectEqual(2.0, c.buffer_s);
    try testing.expectEqual(10, c.poll_ms);
    try testing.expectEqualStrings("/opt/ced/cmds", c.commandDir(&buf, null).?);
    try testing.expectEqual(3, c.num_channels);
    const ch = c.channelSlice();
    try testing.expectEqual(0, ch[0].input);
    try testing.expectEqualStrings("Im1", ch[0].name.get());
    try testing.expectEqualStrings("MultiClamp ch1 membrane current", ch[0].signal.get());
    try testing.expectEqualStrings("pA", ch[0].units.get());
    try testing.expectEqual(2000.0, ch[0].per_volt);
    // 500 pA a row is a quarter of a volt a row; with nothing said, 0.
    try testing.expectEqual(0.25, ch[0].rowScaleVolts());
    try testing.expectEqual(0.0, ch[1].rowScaleVolts());
    // In the order written; a channel with no name is named for its input.
    try testing.expectEqual(5, ch[1].input);
    try testing.expectEqualStrings("ADC5", ch[1].name.get());
    try testing.expectEqualStrings("", ch[1].units.get());
    try testing.expectEqual(1, ch[2].input);
    try testing.expectEqualStrings("Vcmd1", ch[2].name.get());

    c.setPlainChannels(4);
    try testing.expectEqual(4, c.num_channels);
    try testing.expectEqualStrings("ADC3", c.channels[3].name.get());
    try testing.expectEqual(3, c.channels[3].input);
}

test "what is wrong in a [ced1401] table is said, with its line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { text: []const u8, says: []const u8 }{
        .{ .text = "[ced1401]\nsample_rate = 0\n", .says = "line 2: sample_rate 0 is not" },
        .{ .text = "[ced1401]\nclock = \"E\"\n", .says = "line 2: clock \"E\" is not" },
        .{ .text = "[ced1401]\nclock = 4\n", .says = "line 2: unknown [ced1401] key 'clock' or wrong type" },
        .{ .text = "[ced1401]\nrate = 4\n", .says = "line 2: unknown [ced1401] key 'rate'" },
        .{ .text = "[ced1401]\nbuffer_s = 0.1\n", .says = "line 2: buffer_s 0.1 is not" },
        .{ .text = "[ced1401]\npoll_ms = 0\n", .says = "line 2: poll_ms 0 is not" },
        .{ .text = "[ced1401]\npoll_ms = 500\nbuffer_s = 1\n", .says = "poll_ms 500 is more than a quarter of buffer_s 1" },
        .{ .text = "[[ced1401.channel]]\nname = \"a\"\n", .says = "number 1 has no input" },
        .{ .text = "[[ced1401.channel]]\ninput = 32\n", .says = "line 2: input 32 is not an ADC port" },
        .{ .text = "[[ced1401.channel]]\ninput = 1.5\n", .says = "line 2: input 1.5 is not an ADC port" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nunits = \"pA\"\n", .says = "channel \"ADC1\": units and per_volt go together" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nper_volt = 0\n", .says = "line 3: per_volt 0 is not" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\n[[ced1401.channel]]\ninput = 1\nname = \"b\"\n", .says = "ADC input 1 is in two" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nname = \"x\"\n[[ced1401.channel]]\ninput = 2\nname = \"x\"\n", .says = "two channels are named \"x\"" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nscale = 0\n", .says = "line 3: scale 0 is not above 0" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\ngain = 2\n", .says = "line 3: unknown [[ced1401.channel]] key 'gain'" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nname = \"a name that is much too long for a label\"\n", .says = "line 3: name is empty or longer" },
    };
    for (cases) |case| {
        var diag: Diagnostics = .{};
        try testing.expectError(error.BadCedConfig, parsed(arena, case.text, &diag));
        if (std.mem.indexOf(u8, diag.message(), case.says) == null) {
            std.debug.print("for:\n{s}\nsaid: {s}\nwanted: {s}\n", .{ case.text, diag.message(), case.says });
            return error.TestUnexpectedResult;
        }
    }
}
