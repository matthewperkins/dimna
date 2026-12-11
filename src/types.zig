//! Types shared by the board driver, the acquisition loop and consumers.

const std = @import("std");
const Atomic = std.atomic.Value;

/// RHD2000 amplifier channels: µV per LSB.
pub const electrode_uv_per_bit: f64 = 0.195;
/// RHD2000 auxiliary inputs: V per LSB. Stored as raw − 32768, so values are the true voltage
/// minus 1.2255 V (same convention as stock).
pub const aux_v_per_bit: f64 = 0.0000374;
/// Board ADC inputs: V per LSB.
pub const adc_v_per_bit: f64 = 0.00015258789;

pub const max_streams = 16;
pub const max_channels = max_streams * 32 + 3 * max_streams + 8;

/// A contiguous run of the main stream. `data` is sample-major (`data[s * nch + ch]`), int16,
/// the representation that is written to disk.
pub const Block = struct {
    first_sample: i64 = 0,
    num_channels: usize,
    len: usize = 0,
    capacity: usize,
    data: []i16,
    /// Board acquisition-clock ticks, one per sample (see `Layout.hw_clock_hz`).
    hw_time: []u64,
    /// Digital input word, one per sample.
    ttl: []u16,
    /// Monotonic (`.awake`) nanoseconds when the acquisition thread completed the block.
    acquired_ns: i96 = 0,

    pub fn init(gpa: std.mem.Allocator, num_channels: usize, capacity: usize) !Block {
        const data = try gpa.alloc(i16, num_channels * capacity);
        errdefer gpa.free(data);
        const hw_time = try gpa.alloc(u64, capacity);
        errdefer gpa.free(hw_time);
        const ttl = try gpa.alloc(u16, capacity);
        return .{ .num_channels = num_channels, .capacity = capacity, .data = data, .hw_time = hw_time, .ttl = ttl };
    }
    pub fn deinit(self: *Block, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
        gpa.free(self.hw_time);
        gpa.free(self.ttl);
    }
    pub fn clear(self: *Block) void {
        self.len = 0;
    }
    pub fn full(self: *const Block) bool {
        return self.len == self.capacity;
    }
    pub fn sample(self: *const Block, s: usize) []const i16 {
        return self.data[s * self.num_channels ..][0..self.num_channels];
    }
    pub fn samples(self: *const Block) []const i16 {
        return self.data[0 .. self.len * self.num_channels];
    }
};

/// Lock-free health counters, written by the acquisition thread, read by anyone.
pub const Health = struct {
    frames: Atomic(u64) = .init(0),
    samples: Atomic(u64) = .init(0),
    /// Samples missing according to the hardware sample counter.
    dropped_samples: Atomic(u64) = .init(0),
    discontinuities: Atomic(u64) = .init(0),
    bad_frames: Atomic(u64) = .init(0),
    /// Board DRAM buffer usage, in 1/1000 percent.
    hw_buffer_milli_pct: Atomic(u64) = .init(0),
    /// Highest `hw_buffer_milli_pct` seen since start.
    hw_buffer_peak_milli_pct: Atomic(u64) = .init(0),
    read_errors: Atomic(u64) = .init(0),

    pub fn add(_: *Health, a: *Atomic(u64), n: u64) void {
        _ = a.fetchAdd(n, .monotonic);
    }

    pub fn reset(self: *Health) void {
        self.* = .{};
    }
};

pub const Settings = struct {
    sample_rate: u32 = 30000,
    lower_bandwidth: f64 = 1.0,
    upper_bandwidth: f64 = 7500.0,
    dsp_enabled: bool = true,
    dsp_cutoff: f64 = 0.5,
    acquire_aux: bool = false,
    acquire_adc: bool = false,
    /// Per-port cable delay adjustment (0 or +1 step), as in the stock plugin.
    cable_delay_adjust: [4]i32 = @splat(0),
    cable_length_m: [4]f32 = @splat(0.914),
    fast_settle: bool = false,
    ttl_output_mode: bool = false,
    dac_hpf_enabled: bool = false,
    dac_hpf_hz: f64 = 300.0,
    fast_ttl_settle: ?u8 = null,
    noise_slicer: i32 = 0,
    /// Board status LEDs. Off by default: their driver puts a ~1.06 kHz tone on the analog
    /// inputs (floating ADC noise rose ~9× with them on; neural channels are unaffected).
    leds: bool = false,
    /// Per headstage slot (A1, A2, B1, … D2): treat an RHD2132 as a 16-channel headstage,
    /// recording chip channels 8–23 only (stock "half channels" mode). Parsing and layout
    /// only, no register writes.
    rhd2132_16ch: [8]bool = @splat(false),
    clock_divider: u32 = 1,
    /// liboni block read size in bytes. Smaller = lower latency, more USB transactions.
    usb_block_bytes: u32 = 8 * 1024,
    /// Samples per block handed to the pipeline.
    block_samples: usize = 32,
};

pub const headstage_names = [8][]const u8{ "A1", "A2", "B1", "B2", "C1", "C2", "D1", "D2" };

pub const HeadstageInfo = struct {
    /// Slot 0..8 (A1, A2, B1, … D2).
    slot: usize,
    chip: []const u8,
    num_channels: usize,
    first_channel: usize,
    has_bno: bool,
};

/// What the stream comes from. It decides which tables a recording's meta.toml has, and
/// which controls the Board section of the control window shows.
pub const SourceKind = enum {
    /// The Open Ephys acquisition board, or its simulator.
    open_ephys,
    /// A CED 1401 (`ced_source.zig`), or its fake: ADC channels only, named in the config.
    ced1401,
};

/// One analogue input of a source that names its inputs (the CED 1401). The strings are the
/// source's, and live as long as it does.
pub const AdcChannel = struct {
    /// The input's number as the device has it (CED: the number on the front-panel BNC).
    input: u8,
    name: []const u8,
    /// What the input carries ("" = not said), e.g. "MultiClamp ch1 membrane current".
    signal: []const u8 = "",
    /// The physical units of that signal, and how many of them one volt at the input is
    /// (0 = not known): signal = raw * adc_v_per_bit * signal_per_volt.
    signal_units: []const u8 = "",
    signal_per_volt: f64 = 0,
    /// Volts at the input that a row of the display spans at first (the config's); 0: the
    /// display's default.
    row_scale_v: f64 = 0,

    /// Whether the channel is to be shown and read in `signal_units` rather than volts.
    pub fn scaled(self: *const AdcChannel) bool {
        return self.signal_units.len > 0 and self.signal_per_volt != 0;
    }
};

/// Describes the main continuous stream: electrodes (headstage order), then AUX, then ADC.
pub const Layout = struct {
    sample_rate: f64,
    hw_clock_hz: f64,
    source_kind: SourceKind = .open_ephys,
    /// V per LSB of the ADC channels (the board's by default; a 1401 reports its range).
    adc_v_per_bit: f64 = adc_v_per_bit,
    /// The ADC channels one by one, for a source that names them: none (the board, whose
    /// ADC channels are ADC1 to ADC8 in volts), or `num_adc` of them.
    adc_channels: []const AdcChannel = &.{},
    headstages: [8]HeadstageInfo = undefined,
    num_headstages: usize = 0,
    num_electrodes: usize = 0,
    num_aux: usize = 0,
    num_adc: usize = 0,
    ttl_lines: usize = 8,

    pub fn numChannels(self: *const Layout) usize {
        return self.num_electrodes + self.num_aux + self.num_adc;
    }
    pub fn headstageSlice(self: *const Layout) []const HeadstageInfo {
        return self.headstages[0..self.num_headstages];
    }

    /// The named ADC channel that stream channel `ch` is, or null: not an ADC channel, or
    /// the source does not name them.
    pub fn adcChannel(self: *const Layout, ch: usize) ?*const AdcChannel {
        const first = self.num_electrodes + self.num_aux;
        if (ch < first or ch - first >= self.adc_channels.len) return null;
        return &self.adc_channels[ch - first];
    }

    /// An electrode channel by headstage and its number there ("A1-5"), an ADC channel the
    /// source names by that name, or "ch 37" (the channel's number in the stream, from 1).
    /// "" if `buf` is too short.
    pub fn channelName(self: *const Layout, buf: []u8, ch: usize) []const u8 {
        if (self.adcChannel(ch)) |a| return std.fmt.bufPrint(buf, "{s}", .{a.name}) catch "";
        for (self.headstageSlice()) |h| {
            if (ch >= h.first_channel and ch < h.first_channel + h.num_channels)
                return std.fmt.bufPrint(buf, "{s}-{d}", .{ headstage_names[h.slot], ch - h.first_channel + 1 }) catch "";
        }
        return std.fmt.bufPrint(buf, "ch {d}", .{ch + 1}) catch "";
    }
};

test "channel names: electrodes by headstage, the rest by number" {
    var l: Layout = .{ .sample_rate = 30000, .hw_clock_hz = 50e6, .num_electrodes = 48, .num_aux = 6, .num_adc = 8 };
    l.headstages[0] = .{ .slot = 0, .chip = "RHD2132", .num_channels = 32, .first_channel = 0, .has_bno = false };
    l.headstages[1] = .{ .slot = 2, .chip = "RHD2216", .num_channels = 16, .first_channel = 32, .has_bno = false };
    l.num_headstages = 2;
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("A1-1", l.channelName(&buf, 0));
    try std.testing.expectEqualStrings("A1-32", l.channelName(&buf, 31));
    try std.testing.expectEqualStrings("B1-1", l.channelName(&buf, 32));
    try std.testing.expectEqualStrings("B1-16", l.channelName(&buf, 47));
    // AUX (48..53) and ADC (54..61) channels have no headstage name.
    try std.testing.expectEqualStrings("ch 49", l.channelName(&buf, 48));
    try std.testing.expectEqualStrings("ch 62", l.channelName(&buf, 61));
    var short: [3]u8 = undefined;
    try std.testing.expectEqualStrings("", l.channelName(&short, 31));
}

test "a source that names its ADC channels: the names, and none beyond them" {
    const named = [_]AdcChannel{
        .{ .input = 0, .name = "Im1", .signal_units = "pA", .signal_per_volt = 2000 },
        .{ .input = 5, .name = "Vcmd1" },
    };
    const l: Layout = .{ .sample_rate = 20000, .hw_clock_hz = 20000, .source_kind = .ced1401, .num_adc = 2, .adc_channels = &named };
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("Im1", l.channelName(&buf, 0));
    try std.testing.expectEqualStrings("Vcmd1", l.channelName(&buf, 1));
    try std.testing.expectEqualStrings("ch 3", l.channelName(&buf, 2));
    try std.testing.expect(l.adcChannel(0).?.scaled());
    try std.testing.expect(!l.adcChannel(1).?.scaled());
    try std.testing.expect(l.adcChannel(2) == null);
    // The board's layout names none.
    const board: Layout = .{ .sample_rate = 30000, .hw_clock_hz = 50e6, .num_electrodes = 32, .num_adc = 8 };
    try std.testing.expect(board.adcChannel(32) == null);
    try std.testing.expectEqualStrings("ch 33", board.channelName(&buf, 32));
}

/// A 1401's test pulse, changed while acquiring (`ced_source.CedSource.setPulse`).
pub const PulseCommand = struct {
    /// Off: DAC 0 at 0 V; sampling goes on.
    on: bool,
    /// With off: the waveform is stopped outright (`MEMDAC,K;`) and DAC 0 set to 0 V,
    /// whatever plays or not. Switching on after it starts the sampling again.
    kill: bool = false,
    /// The step in mV at the cell, and one period (the step for its first half) in ms.
    amplitude_mv: f64 = 0,
    period_ms: f64 = 0,
};

/// What a `PulseCommand` did.
pub const PulseApplied = struct {
    on: bool,
    /// The step as the DAC's nearest value gives it, at the cell and at the DAC.
    amplitude_mv: f64 = 0,
    dac_mv: f64 = 0,
    period_samples: usize = 0,
    /// Sampling was started again with the pulse: the first sample of the new start, and
    /// how many sample numbers were passed over for the time nothing was sampled.
    restarted_at: ?i64 = null,
    gap_samples: i64 = 0,
    /// The waveform that plays was rewritten where it is, while it played: sampling and
    /// the pulse stay in step, nothing is lost.
    in_place: bool = false,
    /// The waveform was stopped outright (`kill`).
    killed: bool = false,
};

/// The two scales that turn a 1401's volts into what happens at the cell, when they are
/// taken from the amplifier and it says they have changed (`CedSource.setScales`,
/// multiclamp_poll.zig's `Scales`). `dac_limit_mv` is not among them: it is a limit at the
/// DAC, and does not move.
pub const ScaleCommand = struct {
    /// pA for one volt of the channel that carries the amplifier's primary output.
    pa_per_v: f64,
    /// mV at the cell for one volt at the DAC. 0: the amplifier's external command input
    /// is off, and no output is accepted until it is on again.
    command_mv_per_v: f64,
    /// The `[[ced1401.channel]]` (from 0) that carries the primary output; null: the
    /// test pulse's current channel.
    channel: ?usize = null,
};

/// A 1401's protocol, started or stopped while acquiring (`CedSource.runProtocol`).
pub const ProtocolCommand = union(enum) {
    run: @import("protocol.zig").Request,
    /// The step is taken out of the memory that plays; the 1401 goes on playing zeros.
    stop,
};

/// Commands that may be applied while acquiring (executed by the acquisition thread).
pub const LiveCommand = union(enum) {
    set_ttl_out: u16,
    /// Route an electrode (global electrode index) to a board DAC, or disable it with null.
    dac_route: struct { dac: usize, electrode: ?usize, threshold_uv: f32 },
    set_leds: bool,
    set_dac_hpf: struct { enabled: bool, hz: f64 },
    set_noise_slicer: i32,
    /// TTL outputs 1–8 driven by the DAC threshold comparators instead of software.
    set_ttl_mode: bool,
    /// Amplifier fast settle while this TTL input is high (null = off).
    set_fast_ttl_settle: ?u8,
    /// Sync clock-out divider.
    set_clock_divider: u32,
};
