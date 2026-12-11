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
//! At the top level of the file, `source = "ced1401"` makes the 1401 what dimna acquires
//! from without `--source ced1401` on the command line (which still wins, as does `--sim`).
//!
//! A test pulse (`dimna-headless --test-pulse`; nothing is put out without that option):
//!
//!   [ced1401]
//!   dac_limit_mv = 300         # the most DAC 0 may give, either sign, in mV at the DAC;
//!                              # 0 (the default) refuses every output
//!   wave_s = 4.0               # how long a stretch of its memory the 1401 plays over
//!                              # and over on DAC 0 in the patch display, in seconds: a
//!                              # protocol's step can be nearly as long (0.5 to 30)
//!   [ced1401.test_pulse]
//!   amplitude_mv = 5           # the step, in mV at the cell
//!   period_ms = 20             # one period: the step for its first half
//!   dac = 0                    # the DAC that drives the amplifier's command (only 0)
//!   command_mv_per_v = 20      # mV of command at the cell per volt at the DAC
//!   current = "Im1"            # the channel that carries the current (units and per_volt
//!                              # say how many pA a volt is)
//!   command = "Vcmd1"          # the channel that reads the DAC itself
//!   average = 25               # pulses averaged for each measurement
//!   edge_offset = 0            # where the step is, in samples after the first sample
//!                              # that shows it on the command channel (testpulse.zig)
//!
//! With no channel table: ADC input 0, named "ADC0". A channel is always stored as volts
//! at the 1401's input; `units` and `per_volt` say how to read it as a current or a
//! potential, and are written to a recording's meta.toml. They come from this file, not
//! from the amplifier, so they are right only as long as the amplifier's gain is what it
//! was when they were written. With a `[multiclamp]` table (multiclamp_config.zig) dimna
//! reads the amplifier and says where the two differ; it still uses these.

const std = @import("std");
const toml = @import("toml.zig");
const config_report = @import("config_report.zig");
const ced1401 = @import("ced1401.zig");
const protocol = @import("protocol.zig");

pub const table = "ced1401";
pub const channel_table = "ced1401.channel";

/// The longest name, signal and units kept.
pub const max_name = 24;
pub const max_signal = 96;
pub const max_units = 12;

/// What `read` found wrong, for the caller's message.
pub const Diagnostics = struct {
    buf: [480]u8 = undefined,
    len: usize = 0,
    /// Which part of the config the mistake is in (`readLenient` falls back by it).
    part: enum { source, protocol_dir, acquisition, pulse } = .acquisition,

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

pub const TestPulse = struct {
    amplitude_mv: f64 = 5,
    period_ms: f64 = 20,
    command_mv_per_v: f64 = 0,
    current: Text(max_name) = .{},
    command: Text(max_name) = .{},
    average: u32 = 25,
    edge_offset: f64 = 0,

    /// Millivolts at the DAC for the step.
    pub fn dacMv(self: *const TestPulse) f64 {
        return self.amplitude_mv / self.command_mv_per_v * 1000;
    }
};

pub const pulse_table = "ced1401.test_pulse";

pub const Config = struct {
    /// The config's top-level `source = "ced1401"` (true) or `"board"` (false): what is
    /// acquired from when the command line does not say. Null: the key is absent.
    source_is_1401: ?bool = null,
    /// The config's top-level `protocol_dir`: the folder protocol files are looked for in
    /// (`protocol.zig`; `protocolDir`). Read only: dimna never makes it or writes in it.
    protocol_dir: Text(512) = default_protocol_dir,
    /// The most DAC 0 may give, either sign, mV at the DAC. 0: no output at all.
    dac_limit_mv: u32 = 0,
    /// Null: the config has no `[ced1401.test_pulse]` table.
    test_pulse: ?TestPulse = null,
    /// Hz for each channel, as asked for.
    sample_rate: f64 = 10_000,
    clock: ced1401.ClockSource = .C,
    buffer_s: f64 = 4.0,
    /// How long a stretch of the 1401's memory `MEMDAC` plays over and over where the
    /// pulse is switched and protocols are played while sampling (`CedSource.interactive`),
    /// in seconds: the longest step of a protocol is this less the time the computer is
    /// left to change it (protocol.zig).
    wave_s: f64 = 4.0,
    poll_ms: u32 = 20,
    command_dir: Text(512) = default_dir,
    channels: [ced1401.max_channels]Channel = @splat(.{}),
    num_channels: usize = 0,

    const default_dir: Text(512) = dir: {
        var t: Text(512) = .{};
        std.debug.assert(t.set("~/.local/share/ced1401/cmds"));
        break :dir t;
    };

    const default_protocol_dir: Text(512) = dir: {
        var t: Text(512) = .{};
        std.debug.assert(t.set(protocol.default_dir));
        break :dir t;
    };

    /// The protocols folder, with a leading `~` replaced by `home`.
    pub fn protocolDir(self: *const Config, buf: []u8, home: ?[]const u8) ?[]const u8 {
        return protocol.expandDir(buf, self.protocol_dir.get(), home);
    }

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
    return readParts(doc, diag, .{});
}

/// What `readParts` reads: the top-level `source`, and what enables an output (the test
/// pulse's table and `dac_limit_mv`). Without `output` the limit stays 0 and there is no
/// pulse, whatever the tables say.
pub const Parts = struct { source: bool = true, output: bool = true, protocol_dir: bool = true };

pub const source_names = [_][]const u8{ "board", "ced1401" };

/// The keys of the three tables and what each takes, for the message about one that is
/// not read.
pub const table_keys = [_]config_report.Key{
    .{ .name = "sample_rate", .kind = .number },
    .{ .name = "clock", .kind = .string },
    .{ .name = "buffer_s", .kind = .number },
    .{ .name = "poll_ms", .kind = .number },
    .{ .name = "command_dir", .kind = .string },
    .{ .name = "dac_limit_mv", .kind = .number },
    .{ .name = "wave_s", .kind = .number },
};
pub const channel_keys = [_]config_report.Key{
    .{ .name = "input", .kind = .number },
    .{ .name = "name", .kind = .string },
    .{ .name = "signal", .kind = .string },
    .{ .name = "units", .kind = .string },
    .{ .name = "per_volt", .kind = .number },
    .{ .name = "scale", .kind = .number },
};
pub const pulse_keys = [_]config_report.Key{
    .{ .name = "amplitude_mv", .kind = .number },
    .{ .name = "period_ms", .kind = .number },
    .{ .name = "dac", .kind = .number },
    .{ .name = "command_mv_per_v", .kind = .number },
    .{ .name = "current", .kind = .string },
    .{ .name = "command", .kind = .string },
    .{ .name = "average", .kind = .number },
    .{ .name = "edge_offset", .kind = .number },
};

/// What dimna does about a mistake in the 1401's part of the config, said after the
/// mistake itself. Nothing that sets an output's limit or chooses the hardware is ever
/// read as what it resembles.
pub const no_output = "NO OUTPUT IS ENABLED: no test pulse, and DAC 0 is not driven (its limit is 0)";

/// `read`, but a mistake does not stop dimna: it is a warning in `report`, and
/// - in `source`: the key is not in force, as if it were not there (the board, unless
///   the command line says otherwise);
/// - in `[ced1401.test_pulse]`, or the pulse does not fit the channels or the limit: the
///   channels and rates are as written, and no output is enabled;
/// - in `[ced1401]` or a `[[ced1401.channel]]`: none of the three tables is used (one
///   channel, ADC0, in volts, at the default rate), and no output is enabled.
/// A suggestion in the warning is words: it is never acted on.
pub fn readLenient(doc: toml.Document, report: *config_report.Report) Config {
    var parts: Parts = .{};
    var diag: Diagnostics = .{};
    if (readParts(doc, &diag, parts)) |c| return c else |_| {}
    if (diag.part == .source) {
        report.warn("{s}" ++ config_report.then ++ "Not acted on: which hardware is used is never guessed. The key is not in force: dimna acquires from the board, as if the line were not there, unless --source says otherwise", .{diag.message()});
        parts.source = false;
        diag = .{};
        if (readParts(doc, &diag, parts)) |c| return c else |_| {}
    }
    if (diag.part == .protocol_dir) {
        report.warn("{s}" ++ config_report.then ++ "The line is ignored: protocols are looked for in {s}", .{ diag.message(), protocol.default_dir });
        parts.protocol_dir = false;
        diag = .{};
        if (readParts(doc, &diag, parts)) |c| return c else |_| {}
    }
    if (diag.part == .pulse) {
        report.warn("{s}" ++ config_report.then ++ "With a 1401: {s}; nothing in this table is guessed. The channels and the rate are as the config has them", .{ diag.message(), no_output });
        parts.output = false;
        diag = .{};
        if (readParts(doc, &diag, parts)) |c| return c else |_| {}
    }
    report.warn("{s}" ++ config_report.then ++ "With a 1401: none of the [ced1401] tables is used (one channel, ADC0, in volts, at {d} Hz), and {s}", .{ diag.message(), (Config{}).sample_rate, no_output });
    var c: Config = .{};
    c.setPlainChannels(1);
    // The source is as the config has it, if that much could be read.
    for (doc.entries) |e| {
        if (parts.source and e.table.len == 0 and std.mem.eql(u8, e.key, "source") and e.value == .string) {
            if (std.mem.eql(u8, e.value.string, "ced1401")) c.source_is_1401 = true;
            if (std.mem.eql(u8, e.value.string, "board")) c.source_is_1401 = false;
        }
    }
    return c;
}

pub fn readParts(doc: toml.Document, diag: *Diagnostics, parts: Parts) error{BadCedConfig}!Config {
    var c: Config = .{};
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    for (doc.entries) |e| {
        if (e.table.len == 0 and is(e.key, "source") and parts.source) {
            const name = if (e.value == .string) e.value.string else "";
            c.source_is_1401 = if (is(name, "ced1401")) true else if (is(name, "board")) false else {
                diag.part = .source;
                var value_buf: [80]u8 = undefined;
                var hint_buf: [120]u8 = undefined;
                var w: std.Io.Writer = .fixed(&hint_buf);
                config_report.suggest(&w, name, &source_names, '"');
                return diag.fail("line {d}: source = {s} is not a source{s}", .{ e.line, config_report.valueText(&value_buf, e.value), w.buffered() });
            };
        }
        if (e.table.len == 0 and is(e.key, "protocol_dir") and parts.protocol_dir) {
            if (e.value != .string or e.value.string.len == 0 or !c.protocol_dir.set(e.value.string)) {
                diag.part = .protocol_dir;
                var value_buf: [80]u8 = undefined;
                return diag.fail("line {d}: protocol_dir = {s} is not a folder's path in quotes (of at most 512 bytes)", .{ e.line, config_report.valueText(&value_buf, e.value) });
            }
        }
        if (!is(e.table, table)) continue;
        const k = e.key;
        if (is(k, "sample_rate") and e.value == .number) {
            if (!(e.value.number >= 1 and e.value.number <= 1_000_000)) return diag.fail("line {d}: [ced1401]: sample_rate = {d} is not from 1 to 1000000 Hz", .{ e.line, e.value.number });
            c.sample_rate = e.value.number;
        } else if (is(k, "clock") and e.value == .string) {
            c.clock = std.meta.stringToEnum(ced1401.ClockSource, e.value.string) orelse
                return diag.fail("line {d}: [ced1401]: clock = \"{s}\" is not \"C\" (1 MHz), \"H\" (4 MHz) or \"T\" (10 MHz)", .{ e.line, e.value.string });
        } else if (is(k, "buffer_s") and e.value == .number) {
            if (!(e.value.number >= 0.5 and e.value.number <= 60)) return diag.fail("line {d}: [ced1401]: buffer_s = {d} is not from 0.5 to 60 s", .{ e.line, e.value.number });
            c.buffer_s = e.value.number;
        } else if (is(k, "wave_s") and e.value == .number) {
            if (!(e.value.number >= 0.5 and e.value.number <= 30)) return diag.fail("line {d}: [ced1401]: wave_s = {d} is not from 0.5 to 30 s", .{ e.line, e.value.number });
            c.wave_s = e.value.number;
        } else if (is(k, "poll_ms") and e.value == .number) {
            if (!(e.value.number >= 1 and e.value.number <= 1000) or e.value.number != @floor(e.value.number)) return diag.fail("line {d}: [ced1401]: poll_ms = {d} is not a whole number from 1 to 1000 ms", .{ e.line, e.value.number });
            c.poll_ms = @intFromFloat(e.value.number);
        } else if (is(k, "command_dir") and e.value == .string) {
            if (e.value.string.len == 0 or !c.command_dir.set(e.value.string)) return diag.fail("line {d}: [ced1401]: command_dir is empty or too long", .{e.line});
        } else if (is(k, "dac_limit_mv") and e.value == .number) {
            if (!(e.value.number >= 0 and e.value.number <= 10_000) or e.value.number != @floor(e.value.number)) return diag.fail("line {d}: [ced1401]: dac_limit_mv = {d} is not a whole number from 0 to 10000 mV", .{ e.line, e.value.number });
            if (parts.output) c.dac_limit_mv = @intFromFloat(e.value.number);
        } else {
            var buf: [400]u8 = undefined;
            return diag.fail("{s}", .{config_report.keyMistake(&buf, "[ced1401]", e, &table_keys)});
        }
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
            if (!(e.value.number >= 0 and e.value.number <= max_input) or e.value.number != @floor(e.value.number)) return diag.fail("line {d}: [[ced1401.channel]]: input = {d} is not an ADC port from 0 to {d}", .{ e.line, e.value.number, max_input });
            ch.input = @intFromFloat(e.value.number);
            has_input[e.index] = true;
        } else if (is(k, "name") and e.value == .string) {
            if (e.value.string.len == 0 or !ch.name.set(e.value.string)) return diag.fail("line {d}: [[ced1401.channel]]: name is empty or longer than {d} bytes", .{ e.line, max_name });
        } else if (is(k, "signal") and e.value == .string) {
            if (!ch.signal.set(e.value.string)) return diag.fail("line {d}: [[ced1401.channel]]: signal is longer than {d} bytes", .{ e.line, max_signal });
        } else if (is(k, "units") and e.value == .string) {
            if (!ch.units.set(e.value.string)) return diag.fail("line {d}: [[ced1401.channel]]: units is longer than {d} bytes", .{ e.line, max_units });
        } else if (is(k, "per_volt") and e.value == .number) {
            if (!std.math.isFinite(e.value.number) or e.value.number == 0) return diag.fail("line {d}: [[ced1401.channel]]: per_volt = {d} is not a number other than 0", .{ e.line, e.value.number });
            ch.per_volt = e.value.number;
        } else if (is(k, "scale") and e.value == .number) {
            if (!std.math.isFinite(e.value.number) or e.value.number <= 0) return diag.fail("line {d}: [[ced1401.channel]]: scale = {d} is not above 0", .{ e.line, e.value.number });
            ch.scale = e.value.number;
        } else {
            var buf: [400]u8 = undefined;
            return diag.fail("{s}", .{config_report.keyMistake(&buf, "[[ced1401.channel]]", e, &channel_keys)});
        }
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
    if (parts.output) {
        diag.part = .pulse;
        try readPulse(doc, &c, diag);
        diag.part = .acquisition;
    }
    return c;
}

fn readPulse(doc: toml.Document, c: *Config, diag: *Diagnostics) error{BadCedConfig}!void {
    var p: TestPulse = .{};
    var present = false;
    const is = struct {
        fn f(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.f;
    for (doc.entries) |e| {
        if (!is(e.table, pulse_table)) continue;
        present = true;
        const k = e.key;
        const num: f64 = if (e.value == .number) e.value.number else std.math.nan(f64);
        if (is(k, "amplitude_mv") and e.value == .number) {
            if (!(@abs(num) > 0 and @abs(num) <= 200)) return diag.fail("line {d}: [ced1401.test_pulse]: amplitude_mv = {d} is not a step of up to 200 mV, either sign", .{ e.line, num });
            p.amplitude_mv = num;
        } else if (is(k, "period_ms") and e.value == .number) {
            if (!(num >= 1 and num <= 1000)) return diag.fail("line {d}: [ced1401.test_pulse]: period_ms = {d} is not from 1 to 1000 ms", .{ e.line, num });
            p.period_ms = num;
        } else if (is(k, "dac") and e.value == .number) {
            if (num != 0) return diag.fail("line {d}: [ced1401.test_pulse]: dac = {d}: only DAC 0 can be driven", .{ e.line, num });
        } else if (is(k, "command_mv_per_v") and e.value == .number) {
            if (!(num > 0 and num <= 10_000)) return diag.fail("line {d}: [ced1401.test_pulse]: command_mv_per_v = {d} is not above 0", .{ e.line, num });
            p.command_mv_per_v = num;
        } else if (is(k, "current") and e.value == .string) {
            if (!p.current.set(e.value.string)) return diag.fail("line {d}: [ced1401.test_pulse]: current is too long for a channel's name", .{e.line});
        } else if (is(k, "command") and e.value == .string) {
            if (!p.command.set(e.value.string)) return diag.fail("line {d}: [ced1401.test_pulse]: command is too long for a channel's name", .{e.line});
        } else if (is(k, "average") and e.value == .number) {
            if (!(num >= 1 and num <= 1000) or num != @floor(num)) return diag.fail("line {d}: [ced1401.test_pulse]: average = {d} is not a whole number of pulses from 1 to 1000", .{ e.line, num });
            p.average = @intFromFloat(num);
        } else if (is(k, "edge_offset") and e.value == .number) {
            if (!(@abs(num) <= 8)) return diag.fail("line {d}: [ced1401.test_pulse]: edge_offset = {d} is not within 8 samples", .{ e.line, num });
            p.edge_offset = num;
        } else {
            var buf: [400]u8 = undefined;
            return diag.fail("{s}", .{config_report.keyMistake(&buf, "[ced1401.test_pulse]", e, &pulse_keys)});
        }
    }
    if (!present) return;
    if (p.command_mv_per_v == 0) return diag.fail("[ced1401.test_pulse] has no command_mv_per_v (mV at the cell per volt at the DAC)", .{});
    // The channels by name: the current must say what a volt of it is, in pA or nA.
    var cur: ?*const Channel = null;
    var cmd: ?*const Channel = null;
    for (c.channelSlice()) |*ch| {
        if (std.mem.eql(u8, ch.name.get(), p.current.get())) cur = ch;
        if (std.mem.eql(u8, ch.name.get(), p.command.get())) cmd = ch;
    }
    // The channels' names, for what may have been meant (said, not used).
    var names_buf: [ced1401.max_channels][]const u8 = undefined;
    for (c.channelSlice(), 0..) |*ch, i| names_buf[i] = ch.name.get();
    const names = names_buf[0..c.num_channels];
    var hint_buf: [300]u8 = undefined;
    var hint: std.Io.Writer = .fixed(&hint_buf);
    var line_buf: [24]u8 = undefined;
    const current = cur orelse {
        config_report.suggest(&hint, p.current.get(), names, '"');
        return diag.fail("{s}[ced1401.test_pulse]: current = \"{s}\" is not the name of a channel{s}", .{ lineOf(&line_buf, doc, "current"), p.current.get(), hint.buffered() });
    };
    if (cmd == null) {
        config_report.suggest(&hint, p.command.get(), names, '"');
        return diag.fail("{s}[ced1401.test_pulse]: command = \"{s}\" is not the name of a channel{s}", .{ lineOf(&line_buf, doc, "command"), p.command.get(), hint.buffered() });
    }
    if (cmd.? == current) return diag.fail("[ced1401.test_pulse] current and command are one channel", .{});
    if (paPerVolt(current) == null) return diag.fail("channel \"{s}\" carries the test pulse's current: it needs units \"pA\" or \"nA\" and per_volt", .{current.name.get()});
    if (@abs(p.dacMv()) > @as(f64, @floatFromInt(c.dac_limit_mv))) return diag.fail("the test pulse needs {d:.1} mV at the DAC, and dac_limit_mv in [ced1401] is {d}", .{ @abs(p.dacMv()), c.dac_limit_mv });
    c.test_pulse = p;
}

/// "line N: " for a key of the test pulse's table, or "" if the key is not written.
fn lineOf(buf: []u8, doc: toml.Document, key: []const u8) []const u8 {
    const e = doc.entry(pulse_table, 0, key) orelse return "";
    return std.fmt.bufPrint(buf, "line {d}: ", .{e.line}) catch "";
}

/// pA for one volt of channel `ch`, if its units are a current's.
pub fn paPerVolt(ch: *const Channel) ?f64 {
    if (ch.per_volt == 0) return null;
    if (std.mem.eql(u8, ch.units.get(), "pA")) return ch.per_volt;
    if (std.mem.eql(u8, ch.units.get(), "nA")) return ch.per_volt * 1000;
    return null;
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
        .{ .text = "[ced1401]\nsample_rate = 0\n", .says = "line 2: [ced1401]: sample_rate = 0 is not from 1 to 1000000 Hz" },
        .{ .text = "[ced1401]\nclock = \"E\"\n", .says = "line 2: [ced1401]: clock = \"E\" is not \"C\" (1 MHz)" },
        .{ .text = "[ced1401]\nclock = 4\n", .says = "line 2: [ced1401]: clock = 4: clock takes a text in quotes, and this is a number" },
        .{ .text = "[ced1401]\nrate = 4\n", .says = "line 2: [ced1401] has no key 'rate' (it is given 4); it can be: 'sample_rate', 'clock', 'buffer_s', 'poll_ms', 'command_dir', 'dac_limit_mv', 'wave_s'" },
        .{ .text = "[ced1401]\nbuffer_s = 0.1\n", .says = "line 2: [ced1401]: buffer_s = 0.1 is not" },
        .{ .text = "[ced1401]\nwave_s = 45\n", .says = "line 2: [ced1401]: wave_s = 45 is not from 0.5 to 30 s" },
        .{ .text = "[ced1401]\npoll_ms = 0\n", .says = "line 2: [ced1401]: poll_ms = 0 is not" },
        .{ .text = "[ced1401]\npoll_ms = 500\nbuffer_s = 1\n", .says = "poll_ms 500 is more than a quarter of buffer_s 1" },
        .{ .text = "[[ced1401.channel]]\nname = \"a\"\n", .says = "number 1 has no input" },
        .{ .text = "[[ced1401.channel]]\ninput = 32\n", .says = "line 2: [[ced1401.channel]]: input = 32 is not an ADC port from 0 to 31" },
        .{ .text = "[[ced1401.channel]]\ninput = 1.5\n", .says = "line 2: [[ced1401.channel]]: input = 1.5 is not an ADC port" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nunits = \"pA\"\n", .says = "channel \"ADC1\": units and per_volt go together" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nper_volt = 0\n", .says = "line 3: [[ced1401.channel]]: per_volt = 0 is not" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\n[[ced1401.channel]]\ninput = 1\nname = \"b\"\n", .says = "ADC input 1 is in two" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nname = \"x\"\n[[ced1401.channel]]\ninput = 2\nname = \"x\"\n", .says = "two channels are named \"x\"" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nscale = 0\n", .says = "line 3: [[ced1401.channel]]: scale = 0 is not above 0" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\ngain = 2\n", .says = "line 3: [[ced1401.channel]] has no key 'gain' (it is given 2); it can be: 'input', 'name', 'signal', 'units', 'per_volt', 'scale'" },
        .{ .text = "[[ced1401.channel]]\ninput = 1\nname = \"a name that is much too long for a label\"\n", .says = "line 3: [[ced1401.channel]]: name is empty or longer" },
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

test "the test pulse's table: read, and refused when it cannot be right" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const channels =
        \\[[ced1401.channel]]
        \\input = 0
        \\name = "Im1"
        \\units = "pA"
        \\per_volt = 2000
        \\[[ced1401.channel]]
        \\input = 1
        \\name = "Vcmd1"
        \\
    ;
    var diag: Diagnostics = .{};
    // No table: no pulse, and no output allowed.
    var c = try parsed(arena, channels, &diag);
    try testing.expect(c.test_pulse == null);
    try testing.expectEqual(0, c.dac_limit_mv);

    c = try parsed(arena, "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++
        \\[ced1401.test_pulse]
        \\amplitude_mv = 5
        \\period_ms = 20
        \\dac = 0
        \\command_mv_per_v = 20
        \\current = "Im1"
        \\command = "Vcmd1"
        \\average = 10
        \\edge_offset = -0.5
    , &diag);
    try testing.expectEqual(300, c.dac_limit_mv);
    const p = c.test_pulse.?;
    try testing.expectEqual(250.0, p.dacMv());
    try testing.expectEqual(20.0, p.period_ms);
    try testing.expectEqual(10, p.average);
    try testing.expectEqual(-0.5, p.edge_offset);
    try testing.expectEqualStrings("Im1", p.current.get());

    const pulse = "[ced1401.test_pulse]\ncommand_mv_per_v = 20\ncurrent = \"Im1\"\ncommand = \"Vcmd1\"\n";
    const cases = [_]struct { text: []const u8, says: []const u8 }{
        // The limit is 0 unless the config raises it, and the pulse must be within it.
        .{ .text = channels ++ pulse, .says = "needs 250.0 mV at the DAC, and dac_limit_mv in [ced1401] is 0" },
        .{ .text = "[ced1401]\ndac_limit_mv = 249\n" ++ channels ++ pulse, .says = "needs 250.0 mV at the DAC" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ pulse ++ "amplitude_mv = -7\n", .says = "needs 350.0 mV at the DAC" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ pulse ++ "dac = 1\n", .says = "only DAC 0 can be driven" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ "[ced1401.test_pulse]\ncurrent = \"Im1\"\ncommand = \"Vcmd1\"\n", .says = "has no command_mv_per_v" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ "[ced1401.test_pulse]\ncommand_mv_per_v = 20\ncurrent = \"Im2\"\ncommand = \"Vcmd1\"\n", .says = "[ced1401.test_pulse]: current = \"Im2\" is not the name of a channel (did you mean \"Im1\"?); it can be: \"Im1\", \"Vcmd1\"" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ "[ced1401.test_pulse]\ncommand_mv_per_v = 20\ncurrent = \"Vcmd1\"\ncommand = \"Im1\"\n", .says = "needs units \"pA\" or \"nA\"" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ "[ced1401.test_pulse]\ncommand_mv_per_v = 20\ncurrent = \"Im1\"\ncommand = \"Im1\"\n", .says = "are one channel" },
        .{ .text = "[ced1401]\ndac_limit_mv = -1\n", .says = "[ced1401]: dac_limit_mv = -1 is not a whole number from 0 to 10000 mV" },
        .{ .text = "[ced1401]\ndac_limit_mv = 300\n" ++ channels ++ pulse ++ "volts = 3\n", .says = "[ced1401.test_pulse] has no key 'volts' (it is given 3); it can be: 'amplitude_mv', 'period_ms', 'dac', 'command_mv_per_v', 'current', 'command', 'average', 'edge_offset'" },
    };
    for (cases) |case| {
        var d: Diagnostics = .{};
        try testing.expectError(error.BadCedConfig, parsed(arena, case.text, &d));
        if (std.mem.indexOf(u8, d.message(), case.says) == null) {
            std.debug.print("for:\n{s}\nsaid: {s}\nwanted: {s}\n", .{ case.text, d.message(), case.says });
            return error.TestUnexpectedResult;
        }
    }
}

test "protocol_dir at the top level: the folder of the protocol files; ~/dimna-protocols without it; a mistake in it is said and the default kept" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostics = .{};
    var buf: [600]u8 = undefined;
    var c = try parsed(arena, "source = \"ced1401\"\n", &diag);
    try testing.expectEqualStrings("/home/someone/dimna-protocols", c.protocolDir(&buf, "/home/someone").?);
    c = try parsed(arena, "protocol_dir = \"~/lab/protocols\"\n[ced1401]\nsample_rate = 1000\n", &diag);
    try testing.expectEqualStrings("/home/someone/lab/protocols", c.protocolDir(&buf, "/home/someone").?);
    try testing.expectEqual(1000.0, c.sample_rate);
    try testing.expectError(error.BadCedConfig, parsed(arena, "protocol_dir = 3\n", &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "line 1: protocol_dir = 3 is not a folder's path in quotes") != null);
    // Lenient: said, the default kept, and nothing else of the config lost by it.
    var report: config_report.Report = .{};
    c = readLenient(try toml.parse(arena, "protocol_dir = 3\n[ced1401]\nsample_rate = 1000\ndac_limit_mv = 300\n", null), &report);
    try testing.expectEqual(1, report.count);
    try testing.expectEqualStrings(protocol.default_dir, c.protocol_dir.get());
    try testing.expect(c.sample_rate == 1000 and c.dac_limit_mv == 300);
}

test "source at the top level: the 1401, the board, or absent; anything else is refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diag: Diagnostics = .{};
    try testing.expectEqual(true, (try parsed(arena, "source = \"ced1401\"\n", &diag)).source_is_1401.?);
    try testing.expectEqual(false, (try parsed(arena, "source = \"board\"\n", &diag)).source_is_1401.?);
    try testing.expect((try parsed(arena, "[ced1401]\nsample_rate = 1000\n", &diag)).source_is_1401 == null);
    try testing.expectError(error.BadCedConfig, parsed(arena, "source = \"ced1402\"\n", &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "line 1: source = \"ced1402\" is not a source (did you mean \"ced1401\"?); it can be: \"board\", \"ced1401\"") != null);
    try testing.expectError(error.BadCedConfig, parsed(arena, "source = 3\n", &diag));
}

test "readLenient: a mistake never enables an output, and the tables with one are not half used" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const channels = "[[ced1401.channel]]\ninput = 0\nname = \"Im1\"\nunits = \"pA\"\nper_volt = 2000\n[[ced1401.channel]]\ninput = 1\nname = \"Vcmd1\"\n";
    const pulse = "[ced1401.test_pulse]\ncommand_mv_per_v = 20\ncurrent = \"Im1\"\ncommand = \"Vcmd1\"\n";
    // Nothing wrong: nothing said, and the same as `read`.
    var report: config_report.Report = .{};
    var diag: Diagnostics = .{};
    const good = try toml.parse(arena, "[ced1401]\ndac_limit_mv = 300\nsample_rate = 5000\n" ++ channels ++ pulse, null);
    const c = readLenient(good, &report);
    try testing.expectEqual(0, report.count);
    try testing.expect(c.test_pulse != null and c.dac_limit_mv == 300 and c.sample_rate == 5000);
    try testing.expectEqual((try read(good, &diag)).num_channels, c.num_channels);
    // The limit misspelt: not 300, and not the rate of the same table either.
    const limit = readLenient(try toml.parse(arena, "[ced1401]\ndac_limit = 300\nsample_rate = 5000\n" ++ channels ++ pulse, null), &report);
    try testing.expectEqual(1, report.count);
    try testing.expect(std.mem.indexOf(u8, report.first(), "line 2: [ced1401] has no key 'dac_limit' (it is given 300) (did you mean 'dac_limit_mv'?)") != null);
    try testing.expect(std.mem.endsWith(u8, report.first(), no_output));
    try testing.expect(limit.test_pulse == null and limit.dac_limit_mv == 0 and limit.sample_rate == 10_000 and limit.num_channels == 1);
    try testing.expectEqualStrings("ADC0", limit.channels[0].name.get());
    // The pulse's table: the channels and the limit's table are right, and still no
    // output: the limit goes to 0 with the pulse.
    report = .{};
    const p = readLenient(try toml.parse(arena, "[ced1401]\ndac_limit_mv = 300\nsample_rate = 5000\n" ++ channels ++ pulse ++ "averag = 10\n", null), &report);
    try testing.expectEqual(1, report.count);
    try testing.expect(std.mem.indexOf(u8, report.first(), "[ced1401.test_pulse] has no key 'averag' (it is given 10) (did you mean 'average'?)") != null);
    try testing.expect(std.mem.indexOf(u8, report.first(), no_output) != null);
    try testing.expect(p.test_pulse == null and p.dac_limit_mv == 0 and p.sample_rate == 5000 and p.num_channels == 2);
    // The source that is nearly "ced1401" is not the 1401.
    report = .{};
    const s = readLenient(try toml.parse(arena, "source = \"CED1401\"\n", null), &report);
    try testing.expectEqual(1, report.count);
    try testing.expect(s.source_is_1401 == null);
    try testing.expect(std.mem.indexOf(u8, report.first(), "source = \"CED1401\" is not a source (did you mean \"ced1401\"?)") != null);
    // A right source with a wrong table keeps the source: the 1401, with no output.
    report = .{};
    const kept = readLenient(try toml.parse(arena, "source = \"ced1401\"\n[ced1401]\nclock = \"X\"\ndac_limit_mv = 300\n", null), &report);
    try testing.expect(kept.source_is_1401.? and kept.dac_limit_mv == 0 and kept.test_pulse == null);
}
