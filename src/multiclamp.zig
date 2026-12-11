//! The MultiClamp 700B amplifier, READ ONLY: dimna asks it what it is set to and never
//! sets anything.
//!
//! What is known of its USB protocol was worked out from USB traffic between the vendor's
//! Commander and the owner's amplifier (PROTOCOL.md and the captures of the Spike2v7_linux
//! repository; nothing here comes from the vendor's code or documents). In short: a
//! vendor-defined HID device, 09c0:0136; the host sends a 16-byte report holding a text
//! command, `<M1C?>`; the amplifier answers with one 16-byte report, text ending `:\r`
//! (`<D>`, the meters, answers with a binary record). The amplifier sends nothing unasked.
//!
//! Safety, in the order the checks are met:
//!
//! - `MultiClamp.raw` is the only function that hands a command to the transport, and it
//!   refuses, before a byte is sent, any text `allowed` does not know. `allowed` knows the
//!   identity questions, the meter poll and the questions about settings listed below, each
//!   of which Commander was seen to send (or, for `<E#S?>` on every slot, the prototype's
//!   panel, on the owner's amplifier). It knows no command that sets anything: no form
//!   ending in a number, no Auto function, nothing of calibration, Zap, Buzz, Clear, the
//!   seal test, the pulse or the firmware. There is no flag that widens it.
//! - A reply that came before its command (left over from another program, or late after a
//!   timeout) is thrown away before each command is sent (`drain`), as the prototype does;
//!   after a timeout the line is first waited quiet.
//! - Commands go out no faster than Commander sends them (`pace_ns` after each reply).
//!
//! Every command dimna can send (# is a digit; "slot" 1 = channel 1 voltage clamp,
//! 2 = channel 2 voltage clamp, 3 = channel 1 current clamp, 4 = channel 2 current clamp):
//!
//!   <S> <SN> <SR1> <SD?>      model, serial number, firmware, DSP firmware
//!   <D>                       the meters (binary)
//!   <M#C?>          # 1-2     mode of the channel: 0 VC, 1 IC, 2 I=0
//!   <E#S?>          # 1-4     feedback resistor (which of 50 MOhm ... 50 GOhm)
//!   <I#A?> <I#AK?> <I#AN?>    holding (with the pipette offset in VC), and its scale
//!   <I#G?>          # 1-4     external command sensitivity
//!   <I#O?>          # 3-4     pipette offset in current clamp
//!   <O#M?> <O#P?> <O#G?> <O#F?> <O#T?> <O#C?> <O#S?> <O#A?>     # 1-4   primary output:
//!                             signal, gain (two parts), filter, filter type, AC coupling,
//!                             scope filter, output zero
//!   <O#I?> <O#B?>   # 1-4     secondary output: gain, lowpass
//!   <O#X?> <O#L?>   # 1-4     leak subtraction (VC) or bridge balance (IC): on, value
//!   <R#E?> <R#C?> <R#R?> <R#O?> <R#P?> <R#T?>   # 1-2   whole cell: on, Cm, Rs; Rs
//!                             compensation: correction, prediction, bandwidth
//!   <C#FA?> <C#FAK?>  # 1-4   Cp fast (VC) or pipette capacitance neutralization (IC),
//!                             and its zero
//!   <C#FT?> <C#SA?> <C#ST?> <C#SR?>   # 1-2   Cp fast tau; Cp slow, its tau, tau x 20
//!
//! What cannot be read, because no question for it was seen: which signal the secondary
//! output carries; whether holding is ticked (off is the same as 0); the pipette offset in
//! voltage clamp apart from the holding (they are one DAC); whether Rs compensation, the
//! seal test or output zero is on. Those are not shown, or shown as what they are.
//!
//! Scales are PROTOCOL.md's. Where it marks one as not worked out (Rs correction and
//! prediction, the pipette offset in current clamp, the whole-cell values on the 50 MOhm
//! range, the holding current on other ranges than 500 MOhm) the raw code is shown and
//! called a code.

const std = @import("std");
const builtin = @import("builtin");
const ced1401 = @import("ced1401.zig");

pub const Clock = ced1401.Clock;

pub const vendor: u16 = 0x09c0;
pub const product: u16 = 0x0136;
pub const report_len = 16;
const ns_per_ms = std.time.ns_per_ms;

pub const Error = error{
    /// The command is not on the allowed list. Nothing was sent.
    NotAllowed,
    /// No reply in the time allowed.
    Timeout,
    /// A reply that is not what the question should get.
    BadReply,
    /// No amplifier (no hidraw node for 09c0:0136).
    NotFound,
    /// Its node cannot be opened (the udev rule is missing).
    AccessDenied,
    /// It went away (unplugged, or handed to a virtual machine).
    NoDevice,
    Io,
    /// This build cannot talk to the amplifier (only Linux can, through hidraw).
    Unsupported,
    /// The caller is stopping (`MultiClamp.cancel`). Nothing was sent.
    Cancelled,
};

// --- the allowed list ------------------------------------------------------------------

/// The questions about settings: the letter, what may follow the slot digit, and which
/// digits. Nothing here ends in anything but `?`.
const Form = struct { letter: u8, rest: []const []const u8, digits: []const u8 };
const forms = [_]Form{
    .{ .letter = 'M', .rest = &.{"C"}, .digits = "12" },
    .{ .letter = 'E', .rest = &.{"S"}, .digits = "1234" },
    .{ .letter = 'I', .rest = &.{ "A", "AK", "AN", "G" }, .digits = "1234" },
    .{ .letter = 'I', .rest = &.{"O"}, .digits = "34" },
    .{ .letter = 'O', .rest = &.{ "M", "P", "G", "F", "T", "C", "S", "A", "I", "B", "X", "L" }, .digits = "1234" },
    .{ .letter = 'R', .rest = &.{ "E", "C", "R", "O", "P", "T" }, .digits = "12" },
    .{ .letter = 'C', .rest = &.{ "FA", "FAK" }, .digits = "1234" },
    .{ .letter = 'C', .rest = &.{ "FT", "SA", "ST", "SR" }, .digits = "12" },
};
/// The commands with no slot: who it is, and the meters.
const whole_commands = [_][]const u8{ "<S>", "<SN>", "<SR1>", "<SD?>", "<D>" };

/// Whether `cmd` may be sent to the amplifier: one of the read forms above, exactly.
pub fn allowed(cmd: []const u8) bool {
    for (whole_commands) |w| if (std.mem.eql(u8, cmd, w)) return true;
    // <L#rest?>
    if (cmd.len < 6 or cmd.len > report_len or cmd[0] != '<') return false;
    if (!std.mem.endsWith(u8, cmd, "?>")) return false;
    const rest = cmd[3 .. cmd.len - 2];
    for (forms) |f| {
        if (cmd[1] != f.letter or std.mem.indexOfScalar(u8, f.digits, cmd[2]) == null) continue;
        for (f.rest) |r| if (std.mem.eql(u8, rest, r)) return true;
    }
    return false;
}

// --- the transport ---------------------------------------------------------------------

/// How reports reach the amplifier and come back: the hidraw node, or a fake.
pub const Transport = struct {
    ctx: *anyopaque,
    /// Sends one report (HID SET_REPORT, as Commander does).
    sendFn: *const fn (ctx: *anyopaque, report: *const [report_len]u8) Error!void,
    /// Waits up to `timeout_ms` for one report from the amplifier. False: none came.
    readFn: *const fn (ctx: *anyopaque, out: *[report_len]u8, timeout_ms: u32) Error!bool,
    closeFn: *const fn (ctx: *anyopaque) void,
};

/// Where a transport comes from: the `index`-th amplifier there is (0 the first).
/// error.NotFound when there are no more.
pub const Opener = struct {
    ctx: *anyopaque,
    openFn: *const fn (ctx: *anyopaque, index: usize) Error!Transport,
};

/// The amplifier as this system reaches it: on Linux the kernel's hidraw node
/// (multiclamp_linux.zig). Elsewhere there is no backend yet: `open` is
/// error.Unsupported, and dimna runs as with no amplifier.
pub const Hidraw = if (builtin.os.tag == .linux) @import("multiclamp_linux.zig").Hidraw else struct {
    pub fn opener(self: *@This()) Opener {
        return .{ .ctx = self, .openFn = unsupported };
    }
    fn unsupported(_: *anyopaque, _: usize) Error!Transport {
        return error.Unsupported;
    }
};

// --- replies ---------------------------------------------------------------------------

/// A number as the amplifier writes it: `+00015`, or `03011E+00` (digits and a power of
/// ten; what the digits mean differs from question to question).
pub const Number = struct {
    mantissa: i64,
    exponent: ?i32 = null,
};

/// The text of a reply: up to its first NUL, without the `\r` and the `:` it ends with.
pub fn replyText(report: *const [report_len]u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, report, 0) orelse report.len;
    var t: []const u8 = report[0..end];
    t = std.mem.trimEnd(u8, t, "\r");
    t = std.mem.trimEnd(u8, t, ":");
    return t;
}

pub fn parseNumber(text: []const u8) Error!Number {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0) return error.BadReply;
    if (std.mem.indexOfScalar(u8, t, 'E')) |e| {
        const m = std.fmt.parseInt(i64, t[0..e], 10) catch return error.BadReply;
        const x = std.fmt.parseInt(i32, t[e + 1 ..], 10) catch return error.BadReply;
        return .{ .mantissa = m, .exponent = x };
    }
    return .{ .mantissa = std.fmt.parseInt(i64, t, 10) catch return error.BadReply };
}

/// The meters as `<D>` gives them: five little-endian int16, each followed by one byte.
pub const MetersRaw = struct {
    v: [2]i16 = @splat(0),
    i: [2]i16 = @splat(0),
    status: u16 = 0,

    /// Status bit 12 (channel 1) and 13 (channel 2): the channel is in voltage clamp.
    pub fn inVc(self: MetersRaw, channel: u8) bool {
        return self.status & (@as(u16, 0x1000) << @intCast(channel - 1)) != 0;
    }
};

pub fn parseMeters(report: *const [report_len]u8) MetersRaw {
    const at = struct {
        fn f(r: *const [report_len]u8, o: usize) i16 {
            return @bitCast(std.mem.readInt(u16, r[o..][0..2], .little));
        }
    }.f;
    return .{
        .v = .{ at(report, 0), at(report, 6) },
        .i = .{ at(report, 3), at(report, 9) },
        .status = @bitCast(at(report, 12)),
    };
}

/// mV for one count of a meter's potential.
pub const meter_mv_per_count = 10000.0 / 131072.0;

pub const Meters = struct {
    v_mv: f64 = 0,
    i_pa: f64 = 0,
    /// False right after a change of mode (the reading is scaled wrongly for a moment).
    valid: bool = false,
};

// --- the amplifier ---------------------------------------------------------------------

pub const Mode = enum(u8) {
    vc = 0,
    ic = 1,
    i0 = 2,

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .vc => "VC",
            .ic => "IC",
            .i0 => "I=0",
        };
    }
    /// As a sentence has it.
    pub fn words(self: Mode) []const u8 {
        return switch (self) {
            .vc => "voltage clamp",
            .ic => "current clamp",
            .i0 => "I=0 (current clamp with no command)",
        };
    }
};

/// What is read of a channel. The names are those of events.tsv and meta.toml.
pub const Field = enum(u8) {
    feedback_resistor,
    holding,
    command_sensitivity,
    primary_signal,
    /// The two parts of the primary gain, as the amplifier keeps them: read, and shown
    /// as one (`primary_gain`).
    primary_gain_pre,
    primary_gain,
    primary_filter,
    primary_filter_type,
    primary_ac_coupling,
    scope_filter,
    output_zero,
    secondary_gain,
    secondary_lowpass,
    leak_subtraction,
    leak_resistance,
    whole_cell,
    whole_cell_cm,
    whole_cell_rs,
    rs_correction,
    rs_prediction,
    rs_bandwidth,
    cp_fast,
    cp_fast_tau,
    cp_slow,
    cp_slow_tau,
    cp_slow_tau_x20,
    bridge_balance,
    bridge_resistance,
    cp_neutralization,
    ic_pipette_offset,
};
pub const field_count = std.enums.values(Field).len;

/// One question: what follows the slot digit, and which field it fills in voltage clamp
/// and in current clamp (null: not asked in that mode).
const Query = struct { letter: u8, rest: []const u8, vc: ?Field, ic: ?Field };
const queries = [_]Query{
    .{ .letter = 'E', .rest = "S", .vc = .feedback_resistor, .ic = .feedback_resistor },
    .{ .letter = 'I', .rest = "A", .vc = .holding, .ic = .holding },
    .{ .letter = 'I', .rest = "G", .vc = .command_sensitivity, .ic = .command_sensitivity },
    .{ .letter = 'O', .rest = "M", .vc = .primary_signal, .ic = .primary_signal },
    .{ .letter = 'O', .rest = "P", .vc = .primary_gain_pre, .ic = .primary_gain_pre },
    .{ .letter = 'O', .rest = "G", .vc = .primary_gain, .ic = .primary_gain },
    .{ .letter = 'O', .rest = "F", .vc = .primary_filter, .ic = .primary_filter },
    .{ .letter = 'O', .rest = "T", .vc = .primary_filter_type, .ic = .primary_filter_type },
    .{ .letter = 'O', .rest = "C", .vc = .primary_ac_coupling, .ic = .primary_ac_coupling },
    .{ .letter = 'O', .rest = "S", .vc = .scope_filter, .ic = .scope_filter },
    .{ .letter = 'O', .rest = "A", .vc = .output_zero, .ic = .output_zero },
    .{ .letter = 'O', .rest = "I", .vc = .secondary_gain, .ic = .secondary_gain },
    .{ .letter = 'O', .rest = "B", .vc = .secondary_lowpass, .ic = .secondary_lowpass },
    .{ .letter = 'O', .rest = "X", .vc = .leak_subtraction, .ic = .bridge_balance },
    .{ .letter = 'O', .rest = "L", .vc = .leak_resistance, .ic = .bridge_resistance },
    .{ .letter = 'R', .rest = "E", .vc = .whole_cell, .ic = null },
    .{ .letter = 'R', .rest = "C", .vc = .whole_cell_cm, .ic = null },
    .{ .letter = 'R', .rest = "R", .vc = .whole_cell_rs, .ic = null },
    .{ .letter = 'R', .rest = "O", .vc = .rs_correction, .ic = null },
    .{ .letter = 'R', .rest = "P", .vc = .rs_prediction, .ic = null },
    .{ .letter = 'R', .rest = "T", .vc = .rs_bandwidth, .ic = null },
    .{ .letter = 'C', .rest = "FA", .vc = .cp_fast, .ic = .cp_neutralization },
    .{ .letter = 'C', .rest = "FT", .vc = .cp_fast_tau, .ic = null },
    .{ .letter = 'C', .rest = "SA", .vc = .cp_slow, .ic = null },
    .{ .letter = 'C', .rest = "ST", .vc = .cp_slow_tau, .ic = null },
    .{ .letter = 'C', .rest = "SR", .vc = .cp_slow_tau_x20, .ic = null },
    .{ .letter = 'I', .rest = "O", .vc = null, .ic = .ic_pipette_offset },
};

/// A slot's own constants, which the amplifier holds (Commander reads them at its start).
pub const Cal = struct {
    /// `<I#AK?>`: digits and power of ten. Voltage clamp: codes per mV = digits / 100 x
    /// 10^power. Current clamp: codes per pA = digits x 10^power / 2000, at 500 MOhm.
    hold_k: i32 = 0,
    hold_k_exp: i32 = 0,
    /// `<I#AN?>`: the code of a holding of 0.
    hold_n: i32 = 0,
    /// `<C#FAK?>`'s digits: the code of 0 pF.
    cp_zero: i32 = 0,
    known: bool = false,
};

/// A channel's settings as last read, as the amplifier's codes.
pub const State = struct {
    channel: u8 = 1,
    mode: Mode = .vc,
    codes: [field_count]i32 = @splat(0),
    has: [field_count]bool = @splat(false),
    cal: Cal = .{},

    pub fn code(self: *const State, f: Field) ?i32 {
        return if (self.has[@backingInt(f)]) self.codes[@backingInt(f)] else null;
    }

    /// The feedback resistor in megohms; null when it is not one of the four.
    pub fn rfMohm(self: *const State) ?f64 {
        const i = self.code(.feedback_resistor) orelse return null;
        return if (i >= 0 and i < rf_mohm.len) rf_mohm[@intCast(i)] else null;
    }

    /// The primary output's gain, both parts together: 1 to 2000.
    pub fn primaryGain(self: *const State) ?f64 {
        const post = self.code(.primary_gain) orelse return null;
        const pre = self.code(.primary_gain_pre) orelse return null;
        if (post < 0 or post >= gain_post.len) return null;
        return gain_post[@intCast(post)] * @as(f64, if (pre != 0) 10 else 1);
    }

    /// The holding in mV (voltage clamp) or pA (current clamp), where its scale is known.
    pub fn holding(self: *const State) ?f64 {
        const c = self.code(.holding) orelse return null;
        if (!self.cal.known or self.cal.hold_k == 0) return null;
        const k = @as(f64, @floatFromInt(self.cal.hold_k)) * std.math.pow(f64, 10, @floatFromInt(self.cal.hold_k_exp));
        const d: f64 = @floatFromInt(c - self.cal.hold_n);
        if (self.mode == .vc) return d / (k / 100);
        // Current codes follow the feedback resistor; the scale was found at 500 MOhm.
        if (self.code(.feedback_resistor) != 1) return null;
        return d / (k / 2000);
    }

    /// What one volt of the primary output is, where that is known.
    pub fn primaryScale(self: *const State) ?Scale {
        const sig = self.code(.primary_signal) orelse return null;
        const gain = self.primaryGain() orelse return null;
        const kind: SignalKind = for (if (self.mode == .vc) &primary_vc else &primary_ic) |s| {
            if (s.code == sig) break s.kind;
        } else return null;
        return switch (kind) {
            // The headstage gives Rf volts per amp: 0.5 V/nA at 500 MOhm.
            .current => .{ .units = .pA, .per_volt = 1e6 / ((self.rfMohm() orelse return null) * gain) },
            .potential_x10 => .{ .units = .mV, .per_volt = 100 / gain },
            .potential_x1 => .{ .units = .mV, .per_volt = 1000 / gain },
            .potential_x100 => .{ .units = .mV, .per_volt = 10 / gain },
            .command_potential => .{ .units = .mV, .per_volt = 20 / gain },
            .command_current => .{ .units = .pA, .per_volt = 400 / gain },
            .unknown => null,
        };
    }

    /// What one volt at the external command input is: mV at the cell in voltage clamp,
    /// pA in current clamp. A per_volt of 0: the input is switched off.
    pub fn commandScale(self: *const State) ?Scale {
        const i = self.code(.command_sensitivity) orelse return null;
        if (i < 0 or i > 2) return null;
        const k: usize = @intCast(i);
        return if (self.mode == .vc)
            .{ .units = .mV, .per_volt = ([_]f64{ 0, 20, 100 })[k] }
        else
            .{ .units = .pA, .per_volt = ([_]f64{ 0, 400, 2000 })[k] };
    }
};

pub const Units = enum { pA, mV };
pub const Scale = struct {
    units: Units,
    per_volt: f64,
};

const rf_mohm = [_]f64{ 50, 500, 5000, 50000 };
const gain_post = [_]f64{ 1, 2, 5, 10, 20, 50, 100, 200 };
const secondary_gains = [_]f64{ 1, 2, 5, 10, 20, 50, 100 };
const ac_hz = [_]f64{ 0, 0.1, 1, 3, 10, 30, 100, 300 };
const scope_hz = [_]f64{ 0, 1000, 3000, 10000 };

const SignalKind = enum { current, potential_x10, potential_x1, potential_x100, command_potential, command_current, unknown };
const Signal = struct { code: i32, name: []const u8, kind: SignalKind };
const primary_vc = [_]Signal{
    .{ .code = 3, .name = "Membrane Current", .kind = .current },
    .{ .code = 11, .name = "Membrane Potential", .kind = .potential_x10 },
    .{ .code = 2, .name = "Pipette Potential", .kind = .potential_x1 },
    .{ .code = 5, .name = "100x AC Membrane Potential", .kind = .potential_x100 },
    .{ .code = 1, .name = "External Command Potential", .kind = .command_potential },
    .{ .code = 7, .name = "Auxiliary 1", .kind = .unknown },
    .{ .code = 8, .name = "Auxiliary 2", .kind = .unknown },
};
const primary_ic = [_]Signal{
    .{ .code = 4, .name = "Membrane Potential", .kind = .potential_x10 },
    .{ .code = 6, .name = "Membrane Current", .kind = .current },
    .{ .code = 11, .name = "Command Current", .kind = .current },
    .{ .code = 5, .name = "100x AC Membrane Potential", .kind = .potential_x100 },
    .{ .code = 1, .name = "External Command Current", .kind = .command_current },
    .{ .code = 7, .name = "Auxiliary 1", .kind = .unknown },
    .{ .code = 8, .name = "Auxiliary 2", .kind = .unknown },
};

/// The Bessel filter's corner in Hz for its index; 0: bypass; null: not an index.
pub fn besselHz(index: i32) ?f64 {
    const i: f64 = @floatFromInt(index);
    return switch (index) {
        0 => 0,
        1...14 => 2 * i,
        15 => 30,
        16...19 => ([_]f64{ 40, 60, 80, 100 })[@intCast(index - 16)],
        20...29 => 120 + 20 * (i - 20),
        30...32 => ([_]f64{ 400, 600, 800 })[@intCast(index - 30)],
        33...42 => 1000 + 200 * (i - 33),
        43...47 => ([_]f64{ 3000, 4000, 6000, 8000, 10000 })[@intCast(index - 43)],
        48...57 => 12000 + 2000 * (i - 48),
        else => null,
    };
}

/// How a value is written: for the window (with the ohm and micro signs), or in plain
/// ASCII for events.tsv, meta.toml and the terminal.
pub const Style = enum { screen, plain };

fn fmtHz(w: *std.Io.Writer, hz: f64) void {
    if (hz >= 1000) w.print("{d} kHz", .{@round(hz / 10) / 100}) catch {} else w.print("{d} Hz", .{hz}) catch {};
}

fn fmtOhms(w: *std.Io.Writer, mohm: f64, style: Style) void {
    const ohm = if (style == .screen) "\u{3A9}" else "Ohm";
    if (@abs(mohm) >= 1000) {
        w.print("{d} G{s}", .{ @round(mohm / 10) / 100, ohm }) catch {};
    } else w.print("{d} M{s}", .{ @round(mohm * 100) / 100, ohm }) catch {};
}

/// `v` to `places` decimals, and never a negative zero.
fn rounded(v: f64, places: f64) f64 {
    const k = std.math.pow(f64, 10, places);
    const r = @round(v * k) / k;
    return if (r == 0) 0 else r;
}

fn onOff(w: *std.Io.Writer, c: i32) void {
    w.writeAll(if (c != 0) "on" else "off") catch {};
}

/// The value of `f` as it is shown. "" when it was not read. Where the scale is not
/// known, "code N".
pub fn valueText(buf: []u8, s: *const State, f: Field, style: Style) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const c = s.code(f) orelse return "";
    const cf: f64 = @floatFromInt(c);
    const rf = s.rfMohm();
    const micro = if (style == .screen) "\u{B5}s" else "us";
    switch (f) {
        .feedback_resistor => if (rf) |r| fmtOhms(&w, r, style) else w.print("code {d}", .{c}) catch {},
        .holding => if (s.holding()) |h| {
            w.print("{d} {s}", .{ rounded(h, 1), if (s.mode == .vc) "mV" else "pA" }) catch {};
        } else w.print("code {d}", .{c}) catch {},
        .command_sensitivity => if (s.commandScale()) |k| {
            if (k.per_volt == 0) w.writeAll("off") catch {} else if (k.units == .pA and k.per_volt >= 1000)
                w.print("{d} nA/V", .{k.per_volt / 1000}) catch {}
            else
                w.print("{d} {t}/V", .{ k.per_volt, k.units }) catch {};
        } else w.print("code {d}", .{c}) catch {},
        .primary_signal => {
            for (if (s.mode == .vc) &primary_vc else &primary_ic) |sig| {
                if (sig.code == c) {
                    w.writeAll(sig.name) catch {};
                    break;
                }
            } else w.print("code {d}", .{c}) catch {};
        },
        .primary_gain_pre => w.print("{d}", .{c}) catch {},
        .primary_gain => if (s.primaryGain()) |g| w.print("{d}", .{g}) catch {} else w.print("code {d}", .{c}) catch {},
        .primary_filter => if (besselHz(c)) |hz| {
            if (hz == 0) w.writeAll("bypass") catch {} else fmtHz(&w, hz);
        } else w.print("code {d}", .{c}) catch {},
        .primary_filter_type => w.writeAll(switch (c) {
            0 => "Bessel",
            1 => "Butterworth",
            else => "not known",
        }) catch {},
        .primary_ac_coupling => if (c == 0) w.writeAll("DC") catch {} else if (c > 0 and c < ac_hz.len) {
            w.print("AC {d} Hz", .{ac_hz[@intCast(c)]}) catch {};
        } else w.print("code {d}", .{c}) catch {},
        .scope_filter => if (c == 0) w.writeAll("bypass") catch {} else if (c > 0 and c < scope_hz.len) fmtHz(&w, scope_hz[@intCast(c)]) else w.print("code {d}", .{c}) catch {},
        // 10.697 codes a mV (`<O1AK?>`; channel 2's is 10.696).
        .output_zero => w.print("{d} mV", .{rounded(cf / 10.697, 1)}) catch {},
        .secondary_gain => if (c >= 0 and c < secondary_gains.len) w.print("{d}", .{secondary_gains[@intCast(c)]}) catch {} else w.print("code {d}", .{c}) catch {},
        .secondary_lowpass => w.writeAll(switch (c) {
            0 => "10 kHz",
            1 => "bypass",
            else => "not known",
        }) catch {},
        .leak_subtraction, .whole_cell, .bridge_balance, .cp_slow_tau_x20 => onOff(&w, c),
        // 40.95 gigohms / code at 500 megohms, and in proportion to the resistor.
        .leak_resistance => if (rf != null and c > 0) fmtOhms(&w, 40950 * (rf.? / 500) / cf, style) else w.print("code {d}", .{c}) catch {},
        // Not worked out on the 50 megohm range.
        .whole_cell_cm => if (rf != null and rf.? > 50 and c > 0)
            w.print("{d} pF", .{@round(7379 / std.math.clamp(cf, 25, 255) * 10) / 10}) catch {}
        else
            w.print("code {d}", .{c}) catch {},
        .whole_cell_rs => if (rf != null and rf.? > 50 and c > 1843) fmtOhms(&w, 3675 / (cf - 1843), style) else w.print("code {d}", .{c}) catch {},
        .rs_correction, .rs_prediction, .ic_pipette_offset => w.print("code {d}", .{c}) catch {},
        .rs_bandwidth => fmtHz(&w, cf * 63.7),
        .cp_fast => if (s.cal.known) w.print("{d} pF", .{rounded((cf - @as(f64, @floatFromInt(s.cal.cp_zero))) / 509.7, 2)}) catch {} else w.print("code {d}", .{c}) catch {},
        .cp_fast_tau => w.print("{d} {s}", .{ @round(87.9 / (cf + 48.85) * 100) / 100, micro }) catch {},
        .cp_slow => w.print("{d} pF", .{@round(cf * 3 / 63 * 100) / 100}) catch {},
        .cp_slow_tau => w.print("{d} {s}", .{ @round(631.6 / (cf + 0.158) * 10) / 10, micro }) catch {},
        // 16.38 codes a megohm at 500 megohms; the code falls as the resistor rises.
        .bridge_resistance => if (rf) |r| fmtOhms(&w, cf / 16.38 * (r / 500), style) else w.print("code {d}", .{c}) catch {},
        .cp_neutralization => if (s.cal.known) w.print("{d} pF", .{rounded((cf - @as(f64, @floatFromInt(s.cal.cp_zero))) / 931.8, 2)}) catch {} else w.print("code {d}", .{c}) catch {},
    }
    return w.buffered();
}

/// The one line that says how the channel is set: "VC · 500 MΩ · gain 1 · 10 kHz · hold
/// 0 mV".
pub fn summary(buf: []u8, s: *const State, style: Style) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var v: [4][48]u8 = undefined;
    const dot = if (style == .screen) " \u{B7} " else ", ";
    w.print("{s}{s}{s}{s}gain {s}{s}{s}{s}hold {s}", .{
        s.mode.name(),                                  dot,
        valueText(&v[0], s, .feedback_resistor, style), dot,
        valueText(&v[1], s, .primary_gain, style),      dot,
        valueText(&v[2], s, .primary_filter, style),    dot,
        valueText(&v[3], s, .holding, style),
    }) catch {};
    return w.buffered();
}

pub const Identity = struct {
    model: [report_len]u8 = @splat(0),
    serial: [report_len]u8 = @splat(0),
    firmware: [report_len]u8 = @splat(0),
    dsp: [report_len]u8 = @splat(0),

    fn get(b: *const [report_len]u8) []const u8 {
        return b[0 .. std.mem.indexOfScalar(u8, b, 0) orelse b.len];
    }
    pub fn modelName(self: *const Identity) []const u8 {
        return get(&self.model);
    }
    pub fn serialNumber(self: *const Identity) []const u8 {
        return get(&self.serial);
    }
    pub fn firmwareVersion(self: *const Identity) []const u8 {
        return get(&self.firmware);
    }
    pub fn dspVersion(self: *const Identity) []const u8 {
        return get(&self.dsp);
    }
};

pub const MultiClamp = struct {
    t: Transport,
    clock: Clock = .system,
    /// The wait after each reply before the next command (Commander: one every 31 ms).
    pace_ns: u64 = 30 * ns_per_ms,
    timeout_ms: u32 = 500,
    /// The last command got no reply: the line is waited quiet before the next.
    late: bool = false,
    /// Commands sent, and replies thrown away as stale.
    sent: u64 = 0,
    stale: u64 = 0,
    /// The slots' constants, read the first time a slot is asked about.
    cal: [4]Cal = @splat(.{}),
    /// When this turns true no further command is sent (the poller is being stopped).
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Set by another thread that wants the device for a question of its own: the next
    /// command fails with error.Cancelled (multiclamp_poll.zig's `ask`).
    interrupt: ?*const std.atomic.Value(bool) = null,

    pub fn close(self: *MultiClamp) void {
        self.t.closeFn(self.t.ctx);
    }

    /// Throws away replies nobody read. `quiet_ms` > 0: until nothing has come for that
    /// long (a reply to another program's last command, or to a command of ours that
    /// timed out, can still be on its way).
    pub fn drain(self: *MultiClamp, quiet_ms: u32) Error!void {
        var report: [report_len]u8 = undefined;
        var n: usize = 0;
        while (try self.t.readFn(self.t.ctx, &report, quiet_ms)) {
            self.stale += 1;
            n += 1;
            if (n > 64) return error.BadReply; // it sends unasked: not the amplifier we know
        }
    }

    /// Sends one command and returns the report that answers it. The only place a command
    /// reaches the transport, and only if `allowed`.
    pub fn raw(self: *MultiClamp, cmd: []const u8, out: *[report_len]u8) Error!void {
        if (!allowed(cmd)) return error.NotAllowed;
        return self.exchange(cmd, out);
    }

    /// A command that changes a setting: one of `setAllowed`'s forms, or nothing is
    /// sent. The amplifier's reply to a set is an empty one (":").
    fn sendSet(self: *MultiClamp, cmd: []const u8) Error!void {
        if (!setAllowed(cmd)) return error.NotAllowed;
        var out: [report_len]u8 = undefined;
        try self.exchange(cmd, &out);
        if (replyText(&out).len != 0) return error.BadReply;
    }

    /// The one place a report goes out. Private, and called by `raw` and `sendSet` only,
    /// each after its list has allowed the text.
    fn exchange(self: *MultiClamp, cmd: []const u8, out: *[report_len]u8) Error!void {
        if (self.cancel) |c| if (c.load(.acquire)) return error.Cancelled;
        if (self.interrupt) |c| if (c.load(.acquire)) return error.Cancelled;
        var report: [report_len]u8 = @splat(0);
        @memcpy(report[0..cmd.len], cmd);
        try self.drain(if (self.late) 100 else 0);
        self.late = false;
        try self.t.sendFn(self.t.ctx, &report);
        self.sent += 1;
        const got = self.t.readFn(self.t.ctx, out, self.timeout_ms) catch |e| {
            self.late = true;
            return e;
        };
        if (!got) {
            self.late = true;
            return error.Timeout;
        }
        self.clock.sleep(self.pace_ns);
    }

    /// A question whose answer is text; in `buf`.
    pub fn text(self: *MultiClamp, cmd: []const u8, buf: *[report_len]u8) Error![]const u8 {
        try self.raw(cmd, buf);
        // Text ends with a carriage return; a report without one is not a reply to this.
        if (std.mem.indexOfScalar(u8, buf, '\r') == null) return error.BadReply;
        const t = replyText(buf);
        for (t) |ch| if (ch < 0x20 or ch > 0x7e) return error.BadReply;
        return t;
    }

    pub fn number(self: *MultiClamp, cmd: []const u8) Error!Number {
        var buf: [report_len]u8 = undefined;
        return parseNumber(try self.text(cmd, &buf));
    }

    /// A question whose answer is a whole number.
    pub fn int(self: *MultiClamp, cmd: []const u8) Error!i32 {
        const n = try self.number(cmd);
        if (n.exponent != null) return error.BadReply;
        return std.math.cast(i32, n.mantissa) orelse error.BadReply;
    }

    pub fn identify(self: *MultiClamp) Error!Identity {
        var id: Identity = .{};
        var buf: [report_len]u8 = undefined;
        for ([_][]const u8{ "<S>", "<SN>", "<SR1>", "<SD?>" }, [_]*[report_len]u8{ &id.model, &id.serial, &id.firmware, &id.dsp }) |cmd, into| {
            const t = try self.text(cmd, &buf);
            if (t.len == 0) return error.BadReply;
            @memcpy(into[0..t.len], t);
        }
        return id;
    }

    pub fn readMetersRaw(self: *MultiClamp) Error!MetersRaw {
        var report: [report_len]u8 = undefined;
        try self.raw("<D>", &report);
        // The record ends with a carriage return and a NUL.
        if (report[14] != '\r' or report[15] != 0) return error.BadReply;
        return parseMeters(&report);
    }

    pub fn readMode(self: *MultiClamp, channel: u8) Error!Mode {
        var cmd: [8]u8 = undefined;
        const m = try self.int(std.fmt.bufPrint(&cmd, "<M{d}C?>", .{channel}) catch unreachable);
        return switch (m) {
            0 => .vc,
            1 => .ic,
            2 => .i0,
            else => error.BadReply,
        };
    }

    /// The slot whose settings are in force: the channel's own in voltage clamp, the
    /// channel's plus two otherwise.
    pub fn slotOf(channel: u8, mode: Mode) u8 {
        return if (mode == .vc) channel else channel + 2;
    }

    fn calibration(self: *MultiClamp, slot: u8) Error!Cal {
        const have = &self.cal[slot - 1];
        if (have.known) return have.*;
        var cmd: [12]u8 = undefined;
        const k = try self.number(std.fmt.bufPrint(&cmd, "<I{d}AK?>", .{slot}) catch unreachable);
        const n = try self.int(std.fmt.bufPrint(&cmd, "<I{d}AN?>", .{slot}) catch unreachable);
        const z = try self.number(std.fmt.bufPrint(&cmd, "<C{d}FAK?>", .{slot}) catch unreachable);
        have.* = .{
            .hold_k = std.math.cast(i32, k.mantissa) orelse return error.BadReply,
            .hold_k_exp = k.exponent orelse return error.BadReply,
            .hold_n = n,
            .cp_zero = std.math.cast(i32, z.mantissa) orelse return error.BadReply,
            .known = true,
        };
        return have.*;
    }

    /// How many questions `readState` asks in `mode` (the slot's constants aside).
    pub fn queryCount(mode: Mode) usize {
        var n: usize = 1;
        for (queries) |q| n += @intFromBool((if (mode == .vc) q.vc else q.ic) != null);
        return n;
    }

    /// Reads a channel's settings: its mode, then every setting of the slot in force.
    /// `between`, when given, is called every `every` questions (the poller reads the
    /// meters there, so that they keep coming during a long read).
    pub fn readState(self: *MultiClamp, channel: u8, between: ?*const fn (ctx: *anyopaque, amp: *MultiClamp) Error!void, ctx: ?*anyopaque, every: usize) Error!State {
        std.debug.assert(channel == 1 or channel == 2);
        var s: State = .{ .channel = channel };
        s.mode = try self.readMode(channel);
        const slot = slotOf(channel, s.mode);
        s.cal = try self.calibration(slot);
        var asked: usize = 0;
        for (queries) |q| {
            const f = (if (s.mode == .vc) q.vc else q.ic) orelse continue;
            var cmd: [12]u8 = undefined;
            const c = try self.int(std.fmt.bufPrint(&cmd, "<{c}{d}{s}?>", .{ q.letter, slot, q.rest }) catch unreachable);
            s.codes[@backingInt(f)] = c;
            s.has[@backingInt(f)] = true;
            asked += 1;
            if (between) |b| if (asked % every == 0) try b(ctx.?, self);
        }
        return s;
    }

    /// The channel's meters in mV and pA, by the feedback resistor of `s`.
    pub fn meters(raw_m: MetersRaw, s: *const State) Meters {
        const k = s.channel - 1;
        const rf_gohm = (s.rfMohm() orelse 500) / 1000;
        return .{
            .v_mv = @as(f64, @floatFromInt(raw_m.v[k])) * meter_mv_per_count,
            .i_pa = @as(f64, @floatFromInt(raw_m.i[k])) * meter_mv_per_count / rf_gohm,
            .valid = true,
        };
    }
};

// --- what changed ----------------------------------------------------------------------

/// The fields a change of which is told of, in the order they are told (the gain's first
/// part is told with the gain).
pub const told_fields = blk: {
    var out: [field_count - 1]Field = undefined;
    var n: usize = 0;
    for (std.enums.values(Field)) |f| {
        if (f == .primary_gain_pre) continue;
        out[n] = f;
        n += 1;
    }
    break :blk out;
};

fn sameField(a: *const State, b: *const State, f: Field) bool {
    const i = @backingInt(f);
    if (a.has[i] != b.has[i]) return false;
    if (!a.has[i]) return true;
    if (f == .primary_gain and a.code(.primary_gain_pre) != b.code(.primary_gain_pre)) return false;
    return a.codes[i] == b.codes[i];
}

/// Calls `tell(ctx, name, was, is)` for every setting that differs between `old` and
/// `new`, values in plain text. A change of mode is told as the mode alone (every other
/// setting is then another slot's): the caller says the new state whole.
pub fn diff(old: *const State, new: *const State, ctx: anytype, comptime tell: fn (@TypeOf(ctx), []const u8, []const u8, []const u8) void) void {
    if (old.mode != new.mode) {
        tell(ctx, "mode", old.mode.name(), new.mode.name());
        return;
    }
    for (told_fields) |f| {
        if (sameField(old, new, f)) continue;
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        tell(ctx, @tagName(f), valueText(&a, old, f, .plain), valueText(&b, new, f, .plain));
    }
}

// --- the config against the amplifier --------------------------------------------------

/// What is wrong between a channel the config says is `config_per_volt` `units` a volt
/// and the amplifier's primary output, as one line; null when they agree (within 1 %).
pub fn primaryMismatch(buf: []u8, s: *const State, name: []const u8, units: Units, config_per_volt: f64) ?[]const u8 {
    var v: [3][48]u8 = undefined;
    const sig = valueText(&v[0], s, .primary_signal, .screen);
    const scale = s.primaryScale() orelse
        return std.fmt.bufPrint(buf, "config says {s} is {d} {t}/V; the amplifier's primary output is {s}, whose scale is not known", .{ name, config_per_volt, units, sig }) catch null;
    if (scale.units != units)
        return std.fmt.bufPrint(buf, "config says {s} is in {t} ({d} {t}/V); the amplifier's primary output is {s} ({d} {t}/V)", .{ name, units, config_per_volt, units, sig, scale.per_volt, scale.units }) catch null;
    if (@abs(scale.per_volt - @abs(config_per_volt)) <= 0.01 * scale.per_volt) return null;
    return std.fmt.bufPrint(buf, "config says {d} {t}/V for {s}; the amplifier is set to {d} {t}/V ({s}, gain {s})", .{
        config_per_volt, units, name, @round(scale.per_volt * 1000) / 1000, units, valueText(&v[1], s, .feedback_resistor, .screen), valueText(&v[2], s, .primary_gain, .screen),
    }) catch null;
}

/// The same for the command: the config's mV at the cell per volt at the DAC against the
/// amplifier's external command sensitivity.
pub fn commandMismatch(buf: []u8, s: *const State, config_mv_per_v: f64) ?[]const u8 {
    const scale = s.commandScale() orelse return null;
    var v: [48]u8 = undefined;
    if (s.mode != .vc)
        return std.fmt.bufPrint(buf, "config says the command is {d} mV/V; the amplifier is in {s}, where its command is a current ({s})", .{ config_mv_per_v, s.mode.words(), valueText(&v, s, .command_sensitivity, .screen) }) catch null;
    if (scale.per_volt == 0)
        return std.fmt.bufPrint(buf, "config says the command is {d} mV/V; the amplifier's external command is off, so the DAC does not reach the cell", .{config_mv_per_v}) catch null;
    if (@abs(scale.per_volt - config_mv_per_v) <= 0.01 * scale.per_volt) return null;
    return std.fmt.bufPrint(buf, "config says {d} mV/V of command; the amplifier is set to {d} mV/V", .{ config_mv_per_v, scale.per_volt }) catch null;
}

// --- meta.toml -------------------------------------------------------------------------

fn tomlStr(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"', '\\' => try w.print("\\{c}", .{ch}),
        else => try w.writeByte(if (ch < 0x20) ' ' else ch),
    };
    try w.writeByte('"');
}

/// The amplifier's settings as keys of a table of meta.toml: each as it is shown, and
/// the code the amplifier gave for it (`_code`), so that nothing rests on dimna's scales.
pub fn writeState(w: *std.Io.Writer, s: *const State) !void {
    try w.print("channel = {d}\nmode = \"{s}\"\n", .{ s.channel, s.mode.name() });
    if (s.cal.known) try w.print("holding_scale_digits = {d}\nholding_scale_power = {d}\nholding_zero_code = {d}\ncp_zero_code = {d}\n", .{ s.cal.hold_k, s.cal.hold_k_exp, s.cal.hold_n, s.cal.cp_zero });
    if (s.rfMohm()) |r| try w.print("feedback_resistor_ohm = {d}\n", .{r * 1e6});
    if (s.primaryScale()) |k| try w.print("# One volt of the primary output, by the signal, the feedback resistor and the gain.\nprimary_units = \"{t}\"\nprimary_per_volt = {d}\n", .{ k.units, k.per_volt });
    if (s.commandScale()) |k| try w.print("# One volt at the external command input (0: the input is off).\ncommand_units = \"{t}\"\ncommand_per_volt = {d}\n", .{ k.units, k.per_volt });
    for (std.enums.values(Field)) |f| {
        const c = s.code(f) orelse continue;
        var v: [64]u8 = undefined;
        if (f != .primary_gain_pre) {
            try w.print("{t} = ", .{f});
            try tomlStr(w, valueText(&v, s, f, .plain));
            try w.writeByte('\n');
        }
        try w.print("{t}_code = {d}\n", .{ f, c });
    }
}

// --- the settings dimna may change ------------------------------------------------------
//
// Four, and in voltage clamp only: the holding potential, the primary output's gain, the
// corner of its low-pass filter, and the external command sensitivity. Everything else
// stays the amplifier's own software's to set. A set goes out only through `setSetting`,
// which multiclamp_poll.zig calls for a press in the window's Amplifier section and for
// nothing else (docs/multiclamp.md, "What dimna sets").

/// The primary output's gains Commander offers.
pub const gains = [_]f64{ 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000 };
/// The most a holding potential may be set to, either way, in mV.
pub const holding_limit_mv = 200;
/// The filter's corners Commander offers, as their index: 0 (bypass) to 57 (30 kHz).
pub const filter_index_max = 57;
/// 200 mV at 30.11 codes a mV is 6022 codes from the zero code (15): a little over, for
/// another unit's constants. `setSetting` checks the mV themselves against the unit's scale.
const holding_code_limit = 6200;

/// Whether `cmd` is one of the set commands dimna may send, with a value in range:
/// `<IsAn>` (holding), `<OsPn>` and `<OsGn>` (gain), `<OsFn>` (filter corner), `<IsGn>`
/// (command sensitivity), for the voltage clamp slots 1 and 2 only.
pub fn setAllowed(cmd: []const u8) bool {
    if (cmd.len < 6 or cmd.len > report_len or cmd[0] != '<' or cmd[cmd.len - 1] != '>') return false;
    if (cmd[2] != '1' and cmd[2] != '2') return false;
    const digits = cmd[4 .. cmd.len - 1];
    const n = std.fmt.parseInt(i32, digits, 10) catch return false;
    // No sign but a minus, no leading zeros: as Commander writes them.
    var canon: [16]u8 = undefined;
    if (!std.mem.eql(u8, std.fmt.bufPrint(&canon, "{d}", .{n}) catch return false, digits)) return false;
    return switch (cmd[1]) {
        'I' => switch (cmd[3]) {
            'A' => n >= -holding_code_limit and n <= holding_code_limit,
            'G' => n >= 0 and n <= 2,
            else => false,
        },
        'O' => switch (cmd[3]) {
            'P' => n == 0 or n == 1,
            'G' => n >= 0 and n <= 7,
            'F' => n >= 0 and n <= filter_index_max,
            else => false,
        },
        else => false,
    };
}

/// What is asked for.
pub const Setting = union(enum) {
    /// mV: what the holding DAC is to be, which in voltage clamp is the holding
    /// potential and the pipette offset together (they are one DAC in the amplifier).
    holding_mv: f64,
    /// One of `gains`.
    primary_gain: f64,
    /// The corner in Hz, one of Commander's list (`besselHz`); 0 is bypass.
    primary_filter_hz: f64,
    /// 0 off, 1 20 mV/V, 2 100 mV/V.
    command_index: u8,

    pub fn field(self: Setting) Field {
        return switch (self) {
            .holding_mv => .holding,
            .primary_gain => .primary_gain,
            .primary_filter_hz => .primary_filter,
            .command_index => .command_sensitivity,
        };
    }
};

pub const SetError = Error || error{
    /// The amplifier does not report voltage clamp for the channel.
    NotVoltageClamp,
    /// Not a value Commander offers, or beyond the limit.
    OutOfRange,
    /// The scale that turns the value into a code is not known (the slot's constants
    /// were not read or are not as decoded, or the filter is not a Bessel).
    ScaleUnknown,
};

/// What a set did: what was sent, and what the amplifier then said the setting is.
pub const SetOutcome = struct {
    sent: [2][report_len]u8 = undefined,
    sent_len: [2]usize = @splat(0),
    n_sent: usize = 0,
    /// The fields read back, and their codes before, as asked for, and after.
    fields: [2]Field = undefined,
    was: [2]i32 = @splat(0),
    wanted: [2]i32 = @splat(0),
    now: [2]i32 = @splat(0),
    n_fields: usize = 0,

    pub fn sentText(self: *const SetOutcome, k: usize) []const u8 {
        return self.sent[k][0..self.sent_len[k]];
    }
    /// The amplifier reads back as what was asked for.
    pub fn matches(self: *const SetOutcome) bool {
        for (0..self.n_fields) |k| if (self.now[k] != self.wanted[k]) return false;
        return true;
    }
};

/// The index of the corner `hz` in Commander's list; null: not one of them.
pub fn filterIndex(hz: f64) ?i32 {
    var i: i32 = 0;
    while (i <= filter_index_max) : (i += 1) if (besselHz(i).? == hz) return i;
    return null;
}

/// The two codes of a gain: the x10 stage and the 1-2-5 stage, as Commander splits them
/// (1, 2 and 5 without the x10 stage; 10 and more with it).
pub fn gainCodes(gain: f64) ?[2]i32 {
    const post = [_]f64{ 1, 2, 5, 10, 20, 50, 100, 200 };
    const pre: f64 = if (gain >= 10) 10 else 1;
    for (post, 0..) |g, k| if (g * pre == gain) return .{ @intFromBool(pre == 10), @intCast(k) };
    return null;
}

/// Sets one of the four settings on `channel`, which must report voltage clamp now, and
/// reads it back. One command; for a gain that needs both of its stages changed two, the
/// stage that lowers the gain first, as Commander sends them (so the gain is never for
/// a moment higher than both the old and the new). Nothing is retried, whatever comes
/// back: the caller is told what was sent and what the amplifier then says.
pub fn setSetting(amp: *MultiClamp, channel: u8, what: Setting) SetError!SetOutcome {
    if (channel != 1 and channel != 2) return error.OutOfRange;
    if (try amp.readMode(channel) != .vc) return error.NotVoltageClamp;
    const slot = channel;
    var out: SetOutcome = .{};
    var q: [16]u8 = undefined;
    const Plan = struct { letter: u8, rest: u8, field: Field, code: i32 };
    var plan: [2]Plan = undefined;
    var n: usize = 0;
    switch (what) {
        .holding_mv => |mv| {
            if (!(@abs(mv) <= holding_limit_mv)) return error.OutOfRange;
            const cal = try amp.calibration(slot);
            if (!cal.known or cal.hold_k == 0) return error.ScaleUnknown;
            const k = @as(f64, @floatFromInt(cal.hold_k)) * std.math.pow(f64, 10, @floatFromInt(cal.hold_k_exp)) / 100;
            // Between 20 and 40 codes a mV, or the constants are not what was decoded.
            if (!(k > 20 and k < 40)) return error.ScaleUnknown;
            plan[0] = .{ .letter = 'I', .rest = 'A', .field = .holding, .code = @intFromFloat(@round(@as(f64, @floatFromInt(cal.hold_n)) + k * mv)) };
            n = 1;
        },
        .primary_gain => |gain| {
            const codes = gainCodes(gain) orelse return error.OutOfRange;
            plan[0] = .{ .letter = 'O', .rest = 'P', .field = .primary_gain_pre, .code = codes[0] };
            plan[1] = .{ .letter = 'O', .rest = 'G', .field = .primary_gain, .code = codes[1] };
            n = 2;
        },
        .primary_filter_hz => |hz| {
            // The list of corners is the Bessel's; a Butterworth's was never captured.
            const kind = try amp.int(std.fmt.bufPrint(&q, "<O{d}T?>", .{slot}) catch unreachable);
            if (kind != 0) return error.ScaleUnknown;
            plan[0] = .{ .letter = 'O', .rest = 'F', .field = .primary_filter, .code = filterIndex(hz) orelse return error.OutOfRange };
            n = 1;
        },
        .command_index => |idx| {
            if (idx > 2) return error.OutOfRange;
            plan[0] = .{ .letter = 'I', .rest = 'G', .field = .command_sensitivity, .code = idx };
            n = 1;
        },
    }
    // As it is now, asked afresh.
    for (plan[0..n], 0..) |pl, k| {
        out.fields[k] = pl.field;
        out.wanted[k] = pl.code;
        out.was[k] = try amp.int(std.fmt.bufPrint(&q, "<{c}{d}{c}?>", .{ pl.letter, slot, pl.rest }) catch unreachable);
    }
    out.n_fields = n;
    // The gain's two stages: the one that lowers it first.
    var order = [2]usize{ 0, 1 };
    if (n == 2 and plan[1].code < out.was[1]) order = .{ 1, 0 };
    for (order[0..n]) |k| {
        const pl = plan[k];
        // A stage of the gain that is already as wanted is not sent again.
        if (n == 2 and pl.code == out.was[k]) continue;
        const cmd = std.fmt.bufPrint(&out.sent[out.n_sent], "<{c}{d}{c}{d}>", .{ pl.letter, slot, pl.rest, pl.code }) catch unreachable;
        out.sent_len[out.n_sent] = cmd.len;
        out.n_sent += 1;
        try amp.sendSet(cmd);
    }
    for (plan[0..n], 0..) |pl, k| {
        out.now[k] = try amp.int(std.fmt.bufPrint(&q, "<{c}{d}{c}?>", .{ pl.letter, slot, pl.rest }) catch unreachable);
    }
    return out;
}

const testing = std.testing;

test "the allowed list: every question dimna asks is on it" {
    for (whole_commands) |c| try testing.expect(allowed(c));
    var buf: [16]u8 = undefined;
    for ([_]u8{ 1, 2 }) |ch| {
        try testing.expect(allowed(try std.fmt.bufPrint(&buf, "<M{d}C?>", .{ch})));
        for ([_]Mode{ .vc, .ic }) |mode| {
            const slot = MultiClamp.slotOf(ch, mode);
            for ([_][]const u8{ "<I{d}AK?>", "<I{d}AN?>", "<C{d}FAK?>" }) |form| {
                const text = try std.fmt.bufPrint(&buf, "<{c}{d}{s}", .{ form[1], slot, form[5..] });
                testing.expect(allowed(text)) catch |e| {
                    std.debug.print("refused: {s}\n", .{text});
                    return e;
                };
            }
            for (queries) |q| {
                if ((if (mode == .vc) q.vc else q.ic) == null) continue;
                const text = try std.fmt.bufPrint(&buf, "<{c}{d}{s}?>", .{ q.letter, slot, q.rest });
                testing.expect(allowed(text)) catch |e| {
                    std.debug.print("refused: {s}\n", .{text});
                    return e;
                };
            }
        }
    }
    try testing.expectEqual(27, MultiClamp.queryCount(.vc));
    try testing.expectEqual(18, MultiClamp.queryCount(.ic));
}

/// Every command of PROTOCOL.md's tables that sets or starts something, as written there
/// (with a value where the table has `n` or `x`), for all four slots.
const set_forms = [_][]const u8{
    // Link, mode and switches.
    "<L>",        "<M#C0>",     "<M#C1>",    "<M#C2>",    "<M#A0>",     "<M#A1>",    "<M#K0>",   "<M#K1>",
    "<M#E0>",     "<M#E1>",     "<M#X0>",    "<M#X1>",    "<M#D10>",    "<M#W5>",    "<M#O1>",   "<M#F0>",
    "<M#F1>",     "<M#R0>",     "<M#R1>",
    // Holding, pipette offset, command sensitivity, slow current injection, thresholds.
       "<I#A15>",   "<I#A-1792>", "<I#A0>",    "<I#A-31>", "<I#A1546>",
    "<I#O-290>",  "<I#O0>",     "<I#G0>",    "<I#G1>",    "<I#G2>",     "<I#H0>",    "<I#H1>",   "<I#T15>",
    // Seal test, tuning, pulse, buzz, clear.
    "<T#E0>",     "<T#E1>",     "<T#A327>",  "<T#A1597>", "<T#P1198>",  "<T#P118>",  "<T#U>",    "<T#BP2>",
    "<T#BP5>",    "<T#BD2>",    "<T#BD20>",  "<T#Z>",     "<T#C0>",     "<T#C1>",    "<T#C2>",
    // Capacitance compensation.
      "<C#FA1529>",
    "<C#FA3229>", "<C#FA7455>", "<C#FT127>", "<C#FT0>",   "<C#SA0>",    "<C#SA63>",  "<C#ST63>", "<C#ST3>",
    "<C#SR0>",    "<C#SR1>",
    // Whole cell and Rs compensation.
       "<R#E0>",    "<R#E1>",    "<R#R2210>",  "<R#R332>",  "<R#C224>", "<R#C25>",
    "<R#C2478>",  "<R#T16>",    "<R#T255>",  "<R#O0>",    "<R#O50>",    "<R#P0>",    "<R#P50>",
    // Outputs, leak subtraction, bridge balance.
     "<O#M3>",
    "<O#M11>",    "<O#M4>",     "<O#R3>",    "<O#R5>",    "<O#G0>",     "<O#G2>",    "<O#P0>",   "<O#P1>",
    "<O#F47>",    "<O#F38>",    "<O#F0>",    "<O#C0>",    "<O#C7>",     "<O#S0>",    "<O#S3>",   "<O#A0>",
    "<O#A2066>",  "<O#X0>",     "<O#X1>",    "<O#L1>",    "<O#L10>",    "<O#L4095>", "<O#L268>", "<O#L2680>",
    "<O#I0>",     "<O#I6>",     "<O#B0>",    "<O#B1>",    "<O#T0>",     "<O#T1>",    "<O#N0>",
    // Feedback resistor.
      "<E#S0>",
    "<E#S1>",     "<E#S2>",     "<E#S3>",
    // The Auto functions, which run in the amplifier.
       "<C#FZ>",    "<C#SZ>",     "<R#Z>",     "<E#Z>",    "<O#Z>",
    "<O#LC>",
};
/// The same with no slot: meter routing, averaging, the sync output and bulk updates.
const set_whole = [_][]const u8{
    "<DM02>", "<DM08>", "<DM11>", "<DM13>", "<DM17>", "<DM00>", "<DM10>", "<DM212>", "<DM311>",  "<DM313>",
    "<DG00>", "<DG01>", "<DG10>", "<DG11>", "<DY0>",  "<DY1>",  "<DY2>",  "<DY3>",   "<AV1024>", "<AV145>",
    "<AT1>",  "<AM0>",  "<AM1>",  "<AM3>",  "<AM4>",  "<L>",
};

test "the allowed list refuses every command that sets or starts something" {
    var buf: [report_len]u8 = undefined;
    for (set_forms) |form| {
        for ("1234") |digit| {
            const text = try std.fmt.bufPrint(&buf, "{s}", .{form});
            if (std.mem.indexOfScalar(u8, text, '#')) |at| buf[at] = digit;
            testing.expect(!allowed(text)) catch |e| {
                std.debug.print("allowed: {s}\n", .{text});
                return e;
            };
        }
    }
    for (set_whole) |text| try testing.expect(!allowed(text));
    // A question turned into a command: its `?` taken away, or a value in its place.
    for (forms) |f| for (f.digits) |digit| for (f.rest) |rest| {
        for ([_][]const u8{ "", "0", "1", "-1", "15", "?1", "1?" }) |tail| {
            const text = try std.fmt.bufPrint(&buf, "<{c}{c}{s}{s}>", .{ f.letter, digit, rest, tail });
            testing.expect(!allowed(text)) catch |e| {
                std.debug.print("allowed: {s}\n", .{text});
                return e;
            };
        }
    };
    // Questions that are not asked (seen from Commander or not), near misses, and noise.
    const others = [_][]const u8{
        "",           "<",            "<>",           "<?>",     "S",       "<S",      "S>",      "<S>;",
        "<S><SN>",    "<D><D>",       "<s>",          "<SN?>",   "<SR2>",   "<SR1?>",  " <S>",    "<S> ",
        "<M3C?>",     "<M4C?>",       "<M0C?>",       "<M5C?>",  "<R3E?>",  "<R4T?>",  "<C3FT?>", "<C4SA?>",
        "<I1O?>",     "<I2O?>",       "<E1R1?>",      "<E1C0?>", "<E1M0?>", "<E1A?>",  "<E1P?>",  "<E1H?>",
        "<T1A?>",     "<T3BD?>",      "<I1T?>",       "<I1TK?>", "<I3OK?>", "<O1AK?>", "<O1R?>",  "<O1N?>",
        "<O1Z?>",     "<R1PK?>",      "<R1CK?>",      "<R1RK?>", "<R1Z?>",  "<C1FZ?>", "<SB1?>",  "<SDAF?>",
        "<SDG?>",     "<AV?>",        "<DM0?>",       "<DG0?>",  "<M1K?>",  "<M3F?>",  "<M1C??>", "<M1C?>>",
        "<<M1C?>",    "<M1C?",        "M1C?>",        "<M1 C?>", "<M1C ?>", "<M1c?>",  "<m1C?>",  "<M1C?>\r",
        "<M1C?>\x00", "<M1C1><M1C?>", "<M1C?><M1C1>", "<O1G?>5", "<O1G5?>", "<O11G?>", "<O1GG?>", "<D?>",
        "<O1LC?>",    "<T1U?>",       "<T3Z?>",       "<E1Z?>",
    };
    for (others) |text| {
        testing.expect(!allowed(text)) catch |e| {
            std.debug.print("allowed: {s}\n", .{text});
            return e;
        };
    }
    // Whatever is allowed is one of the five commands with no slot, or ends in `?>` and
    // has no digit after its slot: tried over every text of the forms' alphabet at the
    // places a value could stand.
    const letters = "MEIORCTSDAL";
    const tails = [_][]const u8{ "A", "AK", "AN", "C", "E", "FA", "FAK", "FT", "G", "L", "M", "O", "P", "R", "S", "SA", "SR", "ST", "T", "X", "Z", "LC", "U", "B", "I", "F", "K", "H", "BD", "BP", "N", "W", "D" };
    const ends = [_][]const u8{ "", "?", "0", "1", "2", "5", "15", "-31", "1529", "?0", "0?" };
    var n_allowed: usize = 0;
    for (letters) |l| for ("01234") |digit| for (tails) |tail| for (ends) |end| {
        const text = try std.fmt.bufPrint(&buf, "<{c}{c}{s}{s}>", .{ l, digit, tail, end });
        if (!allowed(text)) continue;
        n_allowed += 1;
        try testing.expectEqualStrings("?", end);
    };
    // 2 + 4 + 16 + 2 + 48 + 12 + 8 + 8.
    try testing.expectEqual(100, n_allowed);
}

test "the only way to the transport is through one of the two lists" {
    // One function hands the transport a report. It is private, and called twice: by
    // `raw` after the list of questions has allowed the text, and by `sendSet` after the
    // list of sets has. `sendSet` is private too, and `setSetting` is its only caller.
    const all = @embedFile("multiclamp.zig");
    const src = all[0..std.mem.indexOf(u8, all, "const testing = std.testing;").?];
    try testing.expectEqual(1, std.mem.count(u8, src, "sendFn("));
    const ex = std.mem.indexOf(u8, src, "    fn exchange(self: *MultiClamp").?;
    try testing.expect(std.mem.indexOfPos(u8, src, ex, "sendFn(").? > ex);
    try testing.expectEqual(2, std.mem.count(u8, src, "self.exchange("));
    try testing.expect(std.mem.indexOf(u8, src, "if (!allowed(cmd)) return error.NotAllowed;\n        return self.exchange(cmd, out);") != null);
    try testing.expect(std.mem.indexOf(u8, src, "if (!setAllowed(cmd)) return error.NotAllowed;\n        var out: [report_len]u8 = undefined;\n        try self.exchange(cmd, &out);") != null);
    try testing.expect(std.mem.indexOf(u8, src, "pub fn exchange") == null and std.mem.indexOf(u8, src, "pub fn sendSet") == null);
    try testing.expectEqual(1, std.mem.count(u8, src, ".sendSet("));
    try testing.expect(std.mem.indexOf(u8, src, "try amp.sendSet(cmd);").? > std.mem.indexOf(u8, src, "pub fn setSetting(").?);
}

test "the list of sets: the four settings in range for the voltage clamp slots, and every other set form of the protocol notes still refused" {
    for ([_][]const u8{ "<I1A15>", "<I1A-1792>", "<I2A0>", "<I1A6037>", "<I1A-6007>", "<I1G0>", "<I1G1>", "<I2G2>", "<O1P0>", "<O2P1>", "<O1G0>", "<O1G7>", "<O1F0>", "<O1F47>", "<O2F57>" }) |cmd| {
        testing.expect(setAllowed(cmd)) catch |e| {
            std.debug.print("refused: {s}\n", .{cmd});
            return e;
        };
        // None of them is a question.
        try testing.expect(!allowed(cmd));
    }
    // Out of range, the current clamp slots, and anything not written as Commander does.
    for ([_][]const u8{ "<I1A6201>", "<I1A-6201>", "<I1A99999>", "<I3A-31>", "<I4A0>", "<I1G3>", "<I3G1>", "<O1P2>", "<O1G8>", "<O1F58>", "<O3F47>", "<O1G-1>", "<I1A+15>", "<I1A015>", "<I1A>", "<I1A1.5>", "<I1A15", "I1A15>", "<I1A15>>", "<I1A?>", "<O1G0><E1Z>" }) |cmd| {
        testing.expect(!setAllowed(cmd)) catch |e| {
            std.debug.print("allowed: {s}\n", .{cmd});
            return e;
        };
    }
    // Every set form of PROTOCOL.md's tables, for every slot: only the four are let
    // through, and those only for slots 1 and 2.
    var buf: [report_len]u8 = undefined;
    var let: usize = 0;
    for (set_forms) |form| {
        for ("1234") |slot| {
            const cmd = buf[0..form.len];
            @memcpy(cmd, form);
            if (std.mem.indexOfScalar(u8, cmd, '#')) |i| cmd[i] = slot;
            if (!setAllowed(cmd)) continue;
            let += 1;
            const mine = (cmd[1] == 'I' and (cmd[3] == 'A' or cmd[3] == 'G')) or (cmd[1] == 'O' and (cmd[3] == 'P' or cmd[3] == 'G' or cmd[3] == 'F'));
            testing.expect(mine and (slot == '1' or slot == '2') and cmd.len >= 6) catch |e| {
                std.debug.print("let through: {s}\n", .{cmd});
                return e;
            };
        }
    }
    try testing.expect(let > 0);
    for (set_whole) |cmd| try testing.expect(!setAllowed(cmd));
    // The codes of the gains, and the corners.
    try testing.expectEqual([2]i32{ 0, 2 }, gainCodes(5).?);
    try testing.expectEqual([2]i32{ 1, 0 }, gainCodes(10).?);
    try testing.expectEqual([2]i32{ 1, 7 }, gainCodes(2000).?);
    try testing.expectEqual(null, gainCodes(3));
    for (gains) |g| try testing.expect(gainCodes(g) != null);
    try testing.expectEqual(47, filterIndex(10_000).?);
    try testing.expectEqual(38, filterIndex(2000).?);
    try testing.expectEqual(0, filterIndex(0).?);
    try testing.expectEqual(null, filterIndex(2100));
}

test "numbers as the amplifier writes them" {
    try testing.expectEqual(Number{ .mantissa = 15 }, try parseNumber("+00015"));
    try testing.expectEqual(Number{ .mantissa = -1792 }, try parseNumber("-01792"));
    try testing.expectEqual(Number{ .mantissa = 47 }, try parseNumber("47"));
    try testing.expectEqual(Number{ .mantissa = 3011, .exponent = 0 }, try parseNumber("03011E+00"));
    try testing.expectEqual(Number{ .mantissa = 50, .exponent = 7 }, try parseNumber("00050E+07"));
    try testing.expectEqual(Number{ .mantissa = 30, .exponent = -13 }, try parseNumber("00030E-13"));
    try testing.expectEqual(Number{ .mantissa = 1529, .exponent = 1 }, try parseNumber("01529E+01"));
    for ([_][]const u8{ "", "abc", "1.5", "12E", "E+01", "0x10", "2.0.00.25" }) |bad| try testing.expectError(error.BadReply, parseNumber(bad));
    // A reply's text: to the NUL, without the carriage return and the colon.
    try testing.expectEqualStrings("+00015", replyText("+00015:\r\x00\x00\x00\x00\x00\x00\x00\x00"));
    try testing.expectEqualStrings("MultiClamp 700B", replyText("MultiClamp 700B\r"));
    try testing.expectEqualStrings("2.0.00.25", replyText("2.0.00.25\r\x00\x00\x00\x00\x00\x00"));
    try testing.expectEqualStrings("", replyText(":\r\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"));
}

test "the meter record: five numbers, and which channel is in voltage clamp" {
    // -60 mV holding on the model cell: V -777, I -742; both channels in voltage clamp.
    var r: [report_len]u8 = .{ 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x33, 0x0d, 0x00 };
    std.mem.writeInt(i16, r[0..2], -777, .little);
    std.mem.writeInt(i16, r[3..5], -742, .little);
    std.mem.writeInt(i16, r[6..8], 3, .little);
    std.mem.writeInt(i16, r[9..11], -4, .little);
    const m = parseMeters(&r);
    try testing.expectEqual([2]i16{ -777, 3 }, m.v);
    try testing.expectEqual([2]i16{ -742, -4 }, m.i);
    try testing.expectEqual(0x3300, m.status);
    try testing.expect(m.inVc(1) and m.inVc(2));
    var s: State = .{};
    s.codes[@backingInt(Field.feedback_resistor)] = 1;
    s.has[@backingInt(Field.feedback_resistor)] = true;
    const got = MultiClamp.meters(m, &s);
    try testing.expectApproxEqAbs(-59.28, got.v_mv, 0.01);
    try testing.expectApproxEqAbs(-113.2, got.i_pa, 0.1);
    // Channel 1 in current clamp: 0x2300.
    std.mem.writeInt(u16, r[12..14], 0x2300, .little);
    try testing.expect(!parseMeters(&r).inVc(1) and parseMeters(&r).inVc(2));
    // 5 gigohms: a tenth of the current for the same count.
    s.codes[@backingInt(Field.feedback_resistor)] = 2;
    try testing.expectApproxEqAbs(-11.32, MultiClamp.meters(m, &s).i_pa, 0.01);
}

fn stateOf(mode: Mode, values: []const struct { Field, i32 }) State {
    var s: State = .{ .mode = mode, .cal = if (mode == .vc)
        .{ .hold_k = 3011, .hold_k_exp = 0, .hold_n = 15, .cp_zero = 1529, .known = true }
    else
        .{ .hold_k = 3154, .hold_k_exp = 1, .hold_n = -31, .cp_zero = 7455, .known = true } };
    for (values) |v| {
        s.codes[@backingInt(v[0])] = v[1];
        s.has[@backingInt(v[0])] = true;
    }
    return s;
}

test "each setting as it is shown, by PROTOCOL.md's examples" {
    var buf: [64]u8 = undefined;
    const Case = struct { Field, i32, []const u8 };
    var s = stateOf(.vc, &.{.{ .feedback_resistor, 1 }});
    const vc = [_]Case{
        .{ .feedback_resistor, 1, "500 M\u{3A9}" }, .{ .feedback_resistor, 0, "50 M\u{3A9}" },
        .{ .feedback_resistor, 2, "5 G\u{3A9}" },   .{ .feedback_resistor, 3, "50 G\u{3A9}" },
        .{ .feedback_resistor, 7, "code 7" },
    };
    for (vc) |c| {
        s.codes[@backingInt(c[0])] = c[1];
        try testing.expectEqualStrings(c[2], valueText(&buf, &s, c[0], .screen));
    }
    s = stateOf(.vc, &.{.{ .feedback_resistor, 1 }});
    const at500 = [_]Case{
        // Holding: code = round(15 + 30.11 mV).
        .{ .holding, 15, "0 mV" },                   .{ .holding, -1792, "-60 mV" },
        .{ .holding, -2695, "-90 mV" },              .{ .holding, 1822, "60 mV" },
        .{ .holding, -191, "-6.8 mV" },              .{ .command_sensitivity, 0, "off" },
        .{ .command_sensitivity, 1, "20 mV/V" },     .{ .command_sensitivity, 2, "100 mV/V" },
        .{ .primary_signal, 3, "Membrane Current" }, .{ .primary_signal, 11, "Membrane Potential" },
        .{ .primary_signal, 4, "code 4" },           .{ .primary_filter, 47, "10 kHz" },
        .{ .primary_filter, 38, "2 kHz" },           .{ .primary_filter, 0, "bypass" },
        .{ .primary_filter, 14, "28 Hz" },           .{ .primary_filter, 57, "30 kHz" },
        .{ .primary_filter, 58, "code 58" },         .{ .primary_filter_type, 1, "Butterworth" },
        .{ .primary_ac_coupling, 0, "DC" },          .{ .primary_ac_coupling, 1, "AC 0.1 Hz" },
        .{ .scope_filter, 3, "10 kHz" },             .{ .output_zero, 2066, "193.1 mV" },
        .{ .secondary_gain, 6, "100" },              .{ .secondary_lowpass, 1, "bypass" },
        .{ .secondary_lowpass, 0, "10 kHz" },        .{ .leak_subtraction, 1, "on" },
        .{ .leak_resistance, 1, "40.95 G\u{3A9}" },  .{ .leak_resistance, 77, "531.82 M\u{3A9}" },
        .{ .leak_resistance, 4095, "10 M\u{3A9}" },  .{ .whole_cell, 0, "off" },
        .{ .whole_cell_cm, 224, "32.9 pF" },         .{ .whole_cell_cm, 25, "295.2 pF" },
        .{ .whole_cell_cm, 256, "28.9 pF" },         .{ .whole_cell_rs, 2210, "10.01 M\u{3A9}" },
        .{ .whole_cell_rs, 2199, "10.32 M\u{3A9}" }, .{ .whole_cell_rs, 1843, "code 1843" },
        .{ .rs_correction, 0, "code 0" },            .{ .rs_bandwidth, 16, "1.02 kHz" },
        .{ .rs_bandwidth, 255, "16.24 kHz" },        .{ .cp_fast, 1529, "0 pF" },
        .{ .cp_fast, 3229, "3.34 pF" },              .{ .cp_fast, 6626, "10 pF" },
        .{ .cp_fast_tau, 127, "0.5 \u{B5}s" },       .{ .cp_fast_tau, 0, "1.8 \u{B5}s" },
        .{ .cp_slow, 63, "3 pF" },                   .{ .cp_slow_tau, 63, "10 \u{B5}s" },
        .{ .cp_slow_tau, 3, "200 \u{B5}s" },
    };
    for (at500) |c| {
        s.codes[@backingInt(c[0])] = c[1];
        s.has[@backingInt(c[0])] = true;
        testing.expectEqualStrings(c[2], valueText(&buf, &s, c[0], .screen)) catch |e| {
            std.debug.print("{t} {d}\n", .{ c[0], c[1] });
            return e;
        };
    }
    // Plain: no ohm or micro sign.
    s.codes[@backingInt(Field.whole_cell_rs)] = 2210;
    try testing.expectEqualStrings("10.01 MOhm", valueText(&buf, &s, .whole_cell_rs, .plain));
    try testing.expectEqualStrings("200 us", valueText(&buf, &s, .cp_slow_tau, .plain));
    // A setting that was not read is nothing.
    try testing.expectEqualStrings("", valueText(&buf, &s, .bridge_balance, .screen));
    // The gain: the two parts together.
    for ([_]struct { i32, i32, []const u8 }{ .{ 0, 0, "1" }, .{ 0, 2, "5" }, .{ 1, 0, "10" }, .{ 1, 7, "2000" }, .{ 0, 9, "code 9" } }) |g| {
        s = stateOf(.vc, &.{ .{ .primary_gain_pre, g[0] }, .{ .primary_gain, g[1] } });
        try testing.expectEqualStrings(g[2], valueText(&buf, &s, .primary_gain, .screen));
    }
    // The 50 megohm range: the whole-cell codes are another scale, not worked out; the
    // leak subtraction and the 5 gigohm range follow the resistor.
    s = stateOf(.vc, &.{ .{ .feedback_resistor, 0 }, .{ .whole_cell_cm, 2478 }, .{ .whole_cell_rs, 332 } });
    try testing.expectEqualStrings("code 2478", valueText(&buf, &s, .whole_cell_cm, .screen));
    try testing.expectEqualStrings("code 332", valueText(&buf, &s, .whole_cell_rs, .screen));
    s = stateOf(.vc, &.{ .{ .feedback_resistor, 2 }, .{ .leak_resistance, 100 }, .{ .whole_cell_cm, 224 } });
    try testing.expectEqualStrings("4.1 G\u{3A9}", valueText(&buf, &s, .leak_resistance, .screen));
    try testing.expectEqualStrings("32.9 pF", valueText(&buf, &s, .whole_cell_cm, .screen));

    // Current clamp, slot 3: code = -31 + 15.77 pA; bridge balance 16.38 codes a megohm.
    s = stateOf(.ic, &.{ .{ .feedback_resistor, 1 }, .{ .holding, 1546 }, .{ .bridge_resistance, 268 }, .{ .cp_neutralization, 8387 }, .{ .primary_signal, 4 }, .{ .command_sensitivity, 2 }, .{ .ic_pipette_offset, -291 } });
    try testing.expectEqualStrings("100 pA", valueText(&buf, &s, .holding, .screen));
    try testing.expectEqualStrings("16.36 M\u{3A9}", valueText(&buf, &s, .bridge_resistance, .screen));
    try testing.expectEqualStrings("1 pF", valueText(&buf, &s, .cp_neutralization, .screen));
    try testing.expectEqualStrings("Membrane Potential", valueText(&buf, &s, .primary_signal, .screen));
    try testing.expectEqualStrings("2 nA/V", valueText(&buf, &s, .command_sensitivity, .screen));
    try testing.expectEqualStrings("code -291", valueText(&buf, &s, .ic_pipette_offset, .screen));
    s.codes[@backingInt(Field.holding)] = -1608;
    try testing.expectEqualStrings("-100 pA", valueText(&buf, &s, .holding, .screen));
    // The bridge balance's code falls as the resistor rises: 27 at 5 gigohms is 16.48.
    s.codes[@backingInt(Field.feedback_resistor)] = 2;
    s.codes[@backingInt(Field.bridge_resistance)] = 27;
    try testing.expectEqualStrings("16.48 M\u{3A9}", valueText(&buf, &s, .bridge_resistance, .screen));
    // The holding current's scale is known at 500 megohms only.
    try testing.expectEqualStrings("code -1608", valueText(&buf, &s, .holding, .screen));
}

test "what a volt of the primary output and of the command is" {
    var s = stateOf(.vc, &.{ .{ .feedback_resistor, 1 }, .{ .primary_signal, 3 }, .{ .primary_gain_pre, 0 }, .{ .primary_gain, 0 }, .{ .command_sensitivity, 1 }, .{ .primary_filter, 47 }, .{ .holding, 15 } });
    try testing.expectEqual(2000, s.primaryScale().?.per_volt);
    try testing.expectEqual(.pA, s.primaryScale().?.units);
    try testing.expectEqual(20, s.commandScale().?.per_volt);
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings("VC \u{B7} 500 M\u{3A9} \u{B7} gain 1 \u{B7} 10 kHz \u{B7} hold 0 mV", summary(&buf, &s, .screen));
    try testing.expectEqualStrings("VC, 500 MOhm, gain 1, 10 kHz, hold 0 mV", summary(&buf, &s, .plain));
    try testing.expectEqual(null, primaryMismatch(&buf, &s, "Im1", .pA, 2000));
    try testing.expectEqual(null, commandMismatch(&buf, &s, 20));
    // Gain 10: 200 pA/V.
    s.codes[@backingInt(Field.primary_gain_pre)] = 1;
    try testing.expectEqual(200, s.primaryScale().?.per_volt);
    try testing.expectEqualStrings("config says 2000 pA/V for Im1; the amplifier is set to 200 pA/V (500 M\u{3A9}, gain 10)", primaryMismatch(&buf, &s, "Im1", .pA, 2000).?);
    // 5 gigohms at gain 1: 200 pA/V too.
    s.codes[@backingInt(Field.primary_gain_pre)] = 0;
    s.codes[@backingInt(Field.feedback_resistor)] = 2;
    try testing.expectEqual(200, s.primaryScale().?.per_volt);
    s.codes[@backingInt(Field.feedback_resistor)] = 1;
    // Another signal on the primary output.
    s.codes[@backingInt(Field.primary_signal)] = 11;
    try testing.expectEqual(100, s.primaryScale().?.per_volt);
    try testing.expectEqualStrings("config says Im1 is in pA (2000 pA/V); the amplifier's primary output is Membrane Potential (100 mV/V)", primaryMismatch(&buf, &s, "Im1", .pA, 2000).?);
    s.codes[@backingInt(Field.primary_signal)] = 7;
    try testing.expectEqualStrings("config says Im1 is 2000 pA/V; the amplifier's primary output is Auxiliary 1, whose scale is not known", primaryMismatch(&buf, &s, "Im1", .pA, 2000).?);
    // The command.
    s.codes[@backingInt(Field.command_sensitivity)] = 2;
    try testing.expectEqualStrings("config says 20 mV/V of command; the amplifier is set to 100 mV/V", commandMismatch(&buf, &s, 20).?);
    s.codes[@backingInt(Field.command_sensitivity)] = 0;
    try testing.expectEqualStrings("config says the command is 20 mV/V; the amplifier's external command is off, so the DAC does not reach the cell", commandMismatch(&buf, &s, 20).?);
    s = stateOf(.ic, &.{ .{ .feedback_resistor, 1 }, .{ .primary_signal, 4 }, .{ .primary_gain_pre, 0 }, .{ .primary_gain, 0 }, .{ .command_sensitivity, 1 } });
    try testing.expectEqual(.mV, s.primaryScale().?.units);
    try testing.expectEqual(100, s.primaryScale().?.per_volt);
    try testing.expectEqualStrings("config says the command is 20 mV/V; the amplifier is in current clamp, where its command is a current (400 pA/V)", commandMismatch(&buf, &s, 20).?);
}

test "what changed between two reads, one line a setting; a change of mode alone" {
    const Told = struct {
        buf: [400]u8 = undefined,
        len: usize = 0,
        fn tell(self: *@This(), name: []const u8, was: []const u8, is: []const u8) void {
            self.len += (std.fmt.bufPrint(self.buf[self.len..], "{s} {s} -> {s}\n", .{ name, was, is }) catch unreachable).len;
        }
    };
    const a = stateOf(.vc, &.{ .{ .feedback_resistor, 1 }, .{ .primary_gain_pre, 0 }, .{ .primary_gain, 0 }, .{ .primary_filter, 47 }, .{ .holding, 15 }, .{ .whole_cell, 0 } });
    var b = a;
    var told: Told = .{};
    diff(&a, &b, &told, Told.tell);
    try testing.expectEqualStrings("", told.buf[0..told.len]);
    b.codes[@backingInt(Field.primary_gain)] = 2;
    diff(&a, &b, &told, Told.tell);
    try testing.expectEqualStrings("primary_gain 1 -> 5\n", told.buf[0..told.len]);
    // The gain's first part alone: still one line, of the gain.
    told = .{};
    b = a;
    b.codes[@backingInt(Field.primary_gain_pre)] = 1;
    diff(&a, &b, &told, Told.tell);
    try testing.expectEqualStrings("primary_gain 1 -> 10\n", told.buf[0..told.len]);
    told = .{};
    b = a;
    b.codes[@backingInt(Field.holding)] = -1792;
    b.codes[@backingInt(Field.primary_filter)] = 38;
    b.codes[@backingInt(Field.whole_cell)] = 1;
    b.codes[@backingInt(Field.feedback_resistor)] = 2;
    diff(&a, &b, &told, Told.tell);
    try testing.expectEqualStrings("feedback_resistor 500 MOhm -> 5 GOhm\nholding 0 mV -> -60 mV\nprimary_filter 10 kHz -> 2 kHz\nwhole_cell off -> on\n", told.buf[0..told.len]);
    told = .{};
    b = stateOf(.ic, &.{ .{ .feedback_resistor, 1 }, .{ .holding, -31 } });
    diff(&a, &b, &told, Told.tell);
    try testing.expectEqualStrings("mode VC -> IC\n", told.buf[0..told.len]);
}

test "the settings as a table of meta.toml" {
    const s = stateOf(.vc, &.{ .{ .feedback_resistor, 1 }, .{ .primary_signal, 3 }, .{ .primary_gain_pre, 0 }, .{ .primary_gain, 2 }, .{ .holding, -1792 }, .{ .command_sensitivity, 1 } });
    var buf: [2000]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeState(&w, &s);
    try testing.expectEqualStrings(
        \\channel = 1
        \\mode = "VC"
        \\holding_scale_digits = 3011
        \\holding_scale_power = 0
        \\holding_zero_code = 15
        \\cp_zero_code = 1529
        \\feedback_resistor_ohm = 500000000
        \\# One volt of the primary output, by the signal, the feedback resistor and the gain.
        \\primary_units = "pA"
        \\primary_per_volt = 400
        \\# One volt at the external command input (0: the input is off).
        \\command_units = "mV"
        \\command_per_volt = 20
        \\feedback_resistor = "500 MOhm"
        \\feedback_resistor_code = 1
        \\holding = "-60 mV"
        \\holding_code = -1792
        \\command_sensitivity = "20 mV/V"
        \\command_sensitivity_code = 1
        \\primary_signal = "Membrane Current"
        \\primary_signal_code = 3
        \\primary_gain_pre_code = 0
        \\primary_gain = "5"
        \\primary_gain_code = 2
        \\
    , w.buffered());
}
