//! A CED 1401 as a source of blocks (`source.zig`): its ADC inputs, sampled continuously
//! into the 1401's own memory and fetched from there every few milliseconds
//! (`ced1401.Stream`), dealt out as blocks to the acquisition thread.
//!
//! The device, or `ced1401_fake.FakeCed` in its place (`--sim ced`): everything above the
//! transport is the same code for both.
//!
//! What a block of this source is:
//! - channels: the configured ADC inputs, in the config's order, all of kind ADC, in volts
//!   at the 1401's input (`Layout.adc_v_per_bit`, from the range the 1401 reports);
//! - `first_sample`: frames counted from 0 at each `start`;
//! - `hw_time`: the frame's number again (the 1401 reports no clock of its own, so
//!   `Layout.hw_clock_hz` is the sample rate and a tick is a frame);
//! - `ttl`: 0 (its digital inputs are not read).
//!
//! The rate is the nearest the 1401's clock dividers give, seldom a whole number;
//! `Layout.sample_rate` has it exactly.
//!
//! Data arrives in bursts, one for each fetch (20 ms by default), not steadily. A block
//! holds about 2 ms of frames (`blockSamples`), so that the ring has about as many slots
//! at 250 kHz as at 10 kHz.
//!
//! An overrun (`error.Overrun`: the reader fell so far behind that the 1401 may have
//! written over data not yet fetched) and any error of the 1401 are read errors: the
//! acquisition thread ends, a recording is closed with the reason, and the caller may
//! `reopen` and start again, numbering from 0. Nothing is patched over.
//!
//! A test pulse (`test_pulse_on`, with the config's `[ced1401.test_pulse]`): a small square
//! step on DAC 0, repeated for ever by the 1401 itself and started on the same tick as the
//! sampling (`ced1401.startTogether`), so that every period of the pulse is the same frames
//! of the stream. The frames are also given to a `testpulse.Meter`, whose result for every
//! `average` pulses is handed to `on_window`. Whenever sampling ends, by `stop` or on any
//! read error, the pulse is stopped too and DAC 0 returned to 0 V; a program that is
//! killed outright cannot do that, and the 1401 then goes on playing the pulse until
//! something stops it (a run with a test pulse does, when it opens the 1401).
//!
//! Hardware safety: everything sent goes through `Ced1401.send` and its allowed list
//! (`ced1401.zig`). This file adds no command. Without `test_pulse_on` it drives no output
//! of the 1401; with it, DAC 0 only, within the config's `dac_limit_mv`, which the driver
//! enforces on every value and every sample of the waveform.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const types = @import("types.zig");
const usb = @import("usb.zig");
const ced1401 = @import("ced1401.zig");
const ced_config = @import("ced_config.zig");
const record = @import("record.zig");
const testpulse = @import("testpulse.zig");
const FakeCed = @import("ced1401_fake.zig").FakeCed;
const Block = types.Block;
const Health = types.Health;
const log = std.log.scoped(.ced1401);

pub const Error = ced1401.Error || std.mem.Allocator.Error || error{
    /// No 1401 on USB. It can only be waited for.
    BoardAbsent,
    /// More than one 1401 on USB; which one is meant cannot be said yet.
    SeveralDevices,
    /// The 1401 is not idle (its status says a block transfer is unfinished, or a
    /// self-test runs). Nothing was sent to it.
    DeviceBusy,
    /// The command file to load is not in the command folder, or cannot be read.
    CommandFileNotFound,
    /// The circular buffer asked for is larger than the 1401's memory.
    BufferTooLarge,
    /// Sampling is running and no frame has come for a second or more.
    NoData,
    /// This system has no way to find a 1401 yet (only Linux has).
    Unsupported,
    /// A test pulse was asked for and the config has no `[ced1401.test_pulse]` table, or
    /// its period is not a whole even number of samples the 1401 can hold.
    BadTestPulse,
    /// A run with a test pulse ended on a read error: it is not started again by itself.
    OutputNotRestarted,
};

/// Frames in a block at `rate` Hz: about 2 ms of them, a power of two, at least 32.
pub fn blockSamples(rate: f64) usize {
    const want: usize = @intFromFloat(std.math.clamp(@ceil(rate * 0.002), 1, 4096));
    return @max(32, std.math.ceilPowerOfTwo(usize, want) catch 4096);
}

/// What to tell the user when `open` or `reopen` failed with `e`: what it means and what
/// to do. "" for an error that needs no more than its name. (Said by the caller, which
/// knows whether it is an error or one more attempt.)
pub fn advice(e: anyerror) []const u8 {
    return switch (e) {
        error.BoardAbsent => "no CED 1401 is connected by USB (0525:a0f0)",
        error.SeveralDevices => "more than one CED 1401 is connected; dimna cannot yet be told which to use",
        error.AccessDenied => "the 1401 may not be opened by this user: a udev rule has to give access to USB 0525:a0f0 (docs/ced1401.md)",
        error.Busy => "another program has the 1401; only one can",
        error.DeviceBusy => "the 1401 is not idle. Status 2 or 3 is a block transfer some program left unfinished: switching the 1401 off and on clears it. Nothing was sent to it",
        error.CommandFileNotFound => "the 1401 has no ADCMEM command loaded (it is lost when the 1401 is switched off), and CED's file for it (ADCMEM.ARN for a Power1401) is not in command_dir of [ced1401]; it comes with CED's 1401 software (docs/ced1401.md)",
        error.BufferTooLarge => "buffer_s of [ced1401] is more than the 1401's memory holds at this rate",
        error.NoClockDivider => "the 1401's clock cannot be divided to this rate with these channels; try another rate, or another clock in [ced1401]",
        error.Unsupported => "dimna can find a CED 1401 only on Linux so far",
        error.BadTestPulse => "a test pulse needs the config's [ced1401.test_pulse] table, and a period that is an even number of samples (64 to 16384) at the rate the 1401 gives",
        error.OutputNotRestarted => "a run that drives the DAC is not started again by itself after a read error: the outputs were stopped and DAC 0 is at 0 V; start dimna again",
        error.DacLimit => "the test pulse is more than dac_limit_mv of [ced1401] allows at the DAC",
        else => "",
    };
}

pub const Backend = enum {
    /// The 1401 on USB.
    device,
    /// `FakeCed`, on the same clock: no hardware.
    fake,
};

pub const CedSource = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: ced_config.Config,
    backend: Backend,
    /// The time, for the fetches' pacing and the overrun rule. A test gives its own.
    clock: ced1401.Clock = .system,
    /// The folder of CED's command files, with `~` already replaced. Null: none can be loaded.
    command_dir: ?[]const u8 = null,

    usb_transport: ced1401.UsbTransport = undefined,
    device_open: bool = false,
    fake: FakeCed = undefined,
    ced: ced1401.Ced1401 = undefined,
    stream: ?ced1401.Stream = null,

    // What the 1401 said of itself at `open`.
    model_type: u8 = 3,
    serial_buf: [64]u8 = undefined,
    serial_len: usize = 0,
    monitor_buf: [16]u8 = undefined,
    monitor_len: usize = 0,
    adc_range_mv: u32 = 5000,
    kind_buf: [48]u8 = undefined,
    kind_len: usize = 0,

    divider: ced1401.Divider = undefined,
    adc: [ced1401.max_channels]types.AdcChannel = undefined,
    inputs: [ced1401.max_channels]u8 = undefined,
    nch: usize = 0,

    /// What the last fetch brought, frame after frame: frames `staged_head` to `staged_len`
    /// are still to be dealt out.
    staging: []i16 = &.{},
    staged_head: usize = 0,
    staged_len: usize = 0,
    next_sample: i64 = 0,
    last_poll_ns: i128 = 0,
    health: ?*Health = null,
    /// Fetches made and the most frames one brought, since `start`.
    fetches: u64 = 0,
    largest_fetch: usize = 0,

    /// Put the config's test pulse out on DAC 0 while sampling. Set before `open`.
    test_pulse_on: bool = false,
    /// Called (on the thread that reads blocks) with each measurement of the test pulse.
    on_window: ?*const fn (source: *CedSource, result: *const testpulse.Result) void = null,
    meter: ?testpulse.Meter = null,
    /// One period of the pulse, as DAC values, and its length.
    wave: [ced1401.max_wave_samples]i16 = undefined,
    wave_len: usize = 0,
    /// The step in mV at the DAC, as the DAC's nearest value gives it.
    pulse_dac_mv: f64 = 0,
    current_index: usize = 0,
    command_index: usize = 0,
    /// Something may be playing on the DAC: `stopOutputs` is owed.
    outputs_live: bool = false,
    /// Which of ADCMEM, MEMDAC and DIGTIM this program loaded into the 1401.
    loaded_now: [3]bool = @splat(false),
    /// For the display, where the pulse is switched and changed by hand. Sampling starts
    /// with the pulse off, and so it does again after a read error (`reopen`), in place of
    /// refusing (`error.OutputNotRestarted`). And `MEMDAC` plays from the start, in step
    /// with the sampling, a stretch of `region_len` points that is all zeros while the
    /// pulse is off: on, off and every change rewrite that memory while it plays
    /// (`setPulse`), so nothing is ever started again and no sample is lost.
    interactive: bool = false,
    /// The points `MEMDAC` plays over and over: one period, or with `interactive` a
    /// multiple of every period that can be changed to (`testpulse.region`).
    region_len: usize = 0,
    /// `MEMDAC` is playing `region_len` points in step with the sampling (not after a
    /// kill, until the next start).
    memdac_alive: bool = false,
    /// A pulse is going out (set and read on the thread that reads blocks).
    pulse_playing: bool = false,
    /// For the display's thread: how many `setPulse` calls have ended, well or not, and
    /// about which sample was being taken when the last one did.
    pulse_changes: std.atomic.Value(u32) = .init(0),
    pulse_changed_sample: std.atomic.Value(i64) = .init(0),
    /// The sample the waveform's periods count from: the first of the sampling it was
    /// started with.
    phase_origin: std.atomic.Value(i64) = .init(0),
    /// When frames were last fetched: about when the newest of them was sampled.
    last_fetch_ns: i128 = 0,
    /// The fake's model cell (megohms, megohms, pF, pA rms), for `--sim ced --test-pulse`.
    fake_cell: [4]f64 = .{ 10, 505, 34, 10 },
    /// What is on the fake's headstage (any thread may set it; `--sim ced` only).
    fake_stage: std.atomic.Value(Stage) = .init(.cell),
    fake_applied: [4]f64 = @splat(-1),
    /// For testing the load: the fake starts without `ADCMEM`.
    fake_unloaded: bool = false,
    /// For testing the overrun: at this second of signal, wait `stall_s` before the next
    /// fetch, once. Null: never.
    stall_at_s: ?f64 = null,
    stall_s: f64 = 0,

    /// Opens the 1401 (or the fake), reads what it is, loads `ADCMEM` if it is not in the
    /// 1401, and chooses the clock dividers. `self` must stay at this address until `close`:
    /// the layout points into it. `gpa`, `io`, `config`, `backend`, and `clock` and
    /// `command_dir` if not the defaults, are set by the caller before.
    pub fn open(self: *CedSource) Error!void {
        std.debug.assert(self.config.num_channels >= 1);
        self.nch = self.config.num_channels;
        for (self.config.channelSlice(), 0..) |*c, i| {
            self.inputs[i] = c.input;
            self.adc[i] = .{
                .input = c.input,
                .name = c.name.get(),
                .signal = c.signal.get(),
                .signal_units = c.units.get(),
                .signal_per_volt = c.per_volt,
                .row_scale_v = c.rowScaleVolts(),
            };
        }
        self.divider = try ced1401.clockDivider(self.config.sample_rate, self.nch, self.config.clock);
        if (self.test_pulse_on) {
            const p = &(self.config.test_pulse orelse return error.BadTestPulse);
            for (self.config.channelSlice(), 0..) |*c, i| {
                if (std.mem.eql(u8, c.name.get(), p.current.get())) self.current_index = i;
                if (std.mem.eql(u8, c.name.get(), p.command.get())) self.command_index = i;
            }
            const points = @round(p.period_ms / 1000 * self.divider.rate);
            if (!(points >= 64 and points <= ced1401.max_wave_samples)) return error.BadTestPulse;
            self.wave_len = @intFromFloat(points);
            if (self.wave_len % 2 != 0) return error.BadTestPulse;
            self.region_len = if (self.interactive) testpulse.region(self.wave_len, self.divider.rate, ced1401.max_wave_samples) else self.wave_len;
        }
        try self.openBackend();
        errdefer self.closeBackend();
        if (self.test_pulse_on) {
            const p = &self.config.test_pulse.?;
            const v_per_count = @as(f64, @floatFromInt(self.adc_range_mv)) / 1000.0 / 32768.0;
            self.meter = try testpulse.Meter.init(self.gpa, .{
                .settings = .{
                    .sample_rate = self.divider.rate,
                    .pa_per_count = v_per_count * ced_config.paPerVolt(&self.config.channels[self.current_index]).?,
                    .mv_per_count = v_per_count * p.command_mv_per_v,
                    .edge_offset = p.edge_offset,
                    .negative = p.amplitude_mv < 0,
                },
                .period = self.wave_len,
                .average = p.average,
                .channels = self.nch,
                .current_index = self.current_index,
                .command_index = self.command_index,
            });
        }
        errdefer if (self.meter) |*m| m.deinit(self.gpa);
        const frames: usize = @intFromFloat(self.config.buffer_s * self.divider.rate);
        self.staging = try self.gpa.alloc(i16, frames * self.nch);
    }

    pub fn close(self: *CedSource) void {
        self.stop() catch |e| log.warn("stopping the 1401's sampling failed: {t}", .{e});
        self.closeBackend();
        self.gpa.free(self.staging);
        self.staging = &.{};
        if (self.meter) |*m| m.deinit(self.gpa);
        self.meter = null;
    }

    fn openBackend(self: *CedSource) Error!void {
        switch (self.backend) {
            .fake => {
                self.fake = .{ .clock = self.clock, .signal = .wave, .loaded = !self.fake_unloaded, .memdac_loaded = !self.fake_unloaded, .digtim_loaded = !self.fake_unloaded };
                if (self.test_pulse_on) self.fake.loopback = .{
                    .command_adc = self.inputs[self.command_index],
                    .current_adc = self.inputs[self.current_index],
                    .command_mv_per_v = self.config.test_pulse.?.command_mv_per_v,
                    .pa_per_v = ced_config.paPerVolt(&self.config.channels[self.current_index]).?,
                    .rs_mohm = self.fake_cell[0],
                    .rm_mohm = self.fake_cell[1],
                    .cm_pf = self.fake_cell[2],
                    .noise_pa = self.fake_cell[3],
                };
                self.ced = .{ .transport = self.fake.transport(), .clock = self.clock };
                self.serial_len = 0;
            },
            .device => try self.openDevice(),
        }
        try self.identify();
    }

    fn openDevice(self: *CedSource) Error!void {
        if (comptime builtin.os.tag != .linux) return error.Unsupported;
        var found: [2]usb.Described = undefined;
        const n = usb.findAny(ced1401.vendor_id, &.{ced1401.product_id}, &found);
        if (n == 0) return error.BoardAbsent;
        if (n > 1) return error.SeveralDevices;
        const d = &found[0];
        self.model_type = ced1401.modelType(d.bcd_device);
        self.serial_len = @min(d.serial().len, self.serial_buf.len);
        @memcpy(self.serial_buf[0..self.serial_len], d.serial()[0..self.serial_len]);
        var dev = try usb.Device.open(d.location);
        errdefer dev.close();
        try dev.claimInterface(0);
        self.usb_transport = .{ .dev = dev };
        self.device_open = true;
        self.ced = .{ .transport = .{ .usb = &self.usb_transport }, .clock = self.clock };
        log.info("CED {s}, serial {s}, on USB bus {d} device {d}", .{ ced1401.modelName(self.model_type), self.serial(), d.location.bus, d.location.dev });
    }

    fn closeBackend(self: *CedSource) void {
        if (self.device_open) {
            self.usb_transport.dev.releaseInterface(0);
            self.usb_transport.dev.close();
            self.device_open = false;
        }
    }

    /// Sees that the 1401 is idle and answering, reads what it is, and has `ADCMEM` loaded.
    fn identify(self: *CedSource) Error!void {
        const ced = &self.ced;
        // Replies a program before this one did not read.
        var stale: [256]u8 = undefined;
        const waiting = ced.readChars(&stale, 100, .{}) catch |e| switch (e) {
            error.ReplyTooLong => stale[0..],
            else => return e,
        };
        if (waiting.len > 0) log.warn("the 1401 had {d} characters waiting from before; dropped", .{waiting.len});
        const st = try ced.status();
        if (st.state != 0) {
            log.warn("the 1401's status is ({d},{d}), not (0,0)", .{ st.state, st.err });
            return error.DeviceBusy;
        }
        const e = try ced.err();
        if (!e.none()) log.warn("the 1401 had an error from before: ERR {d},{d} (read, which clears it)", .{ e.code, e.detail });

        var buf: [64]u8 = undefined;
        const monitor = try ced.queryLine("INFO,S,28;", &buf);
        self.monitor_len = @min(monitor.len, self.monitor_buf.len);
        @memcpy(self.monitor_buf[0..self.monitor_len], monitor[0..self.monitor_len]);
        const range = try ced.queryLine("GAIN,M,0;", &buf);
        self.adc_range_mv = std.fmt.parseInt(u32, range, 10) catch return error.BadReply;
        if (self.adc_range_mv == 0) return error.BadReply;
        const memtop = std.fmt.parseInt(u64, try ced.queryLine("MEMTOP,?;", &buf), 10) catch return error.BadReply;
        const buffer_bytes = self.config.buffer_s * self.divider.rate * @as(f64, @floatFromInt(2 * self.nch));
        if (buffer_bytes > @as(f64, @floatFromInt(memtop))) {
            log.warn("a buffer of {d} s is {d:.0} MB, and the 1401 has {d} MB", .{ self.config.buffer_s, buffer_bytes / 1e6, memtop / 1_000_000 });
            return error.BufferTooLarge;
        }
        try self.loadCommand("ADCMEM", 0);
        if (self.test_pulse_on) {
            try self.loadCommand("MEMDAC", 1);
            try self.loadCommand("DIGTIM", 2);
            // Whatever a program that was killed left playing: stopped, DAC 0 at 0 V.
            try self.ced.stopOutputs();
            const left = try self.ced.err();
            if (!left.none()) log.warn("stopping what the 1401 was doing left ERR {d},{d}", .{ left.code, left.detail });
            self.ced.dac_limit_mv = self.config.dac_limit_mv;
            _ = try self.ced.readDacRange();
            // One period: the step for its first half. The driver checks every point
            // against the limit again before it is written.
            const v = try self.ced.dacValue(self.config.test_pulse.?.dacMv());
            self.pulse_dac_mv = @as(f64, @floatFromInt(v)) * @as(f64, @floatFromInt(self.ced.dac_range_mv)) / 32768.0;
            for (self.wave[0..self.wave_len], 0..) |*w, i| w.* = if (i < self.wave_len / 2) v else 0;
        }

        const model = ced1401.modelName(self.model_type);
        const kind = std.fmt.bufPrint(&self.kind_buf, "{s}ced-{s}", .{ if (self.backend == .fake) "simulated " else "", model }) catch unreachable;
        for (kind) |*c| c.* = if (c.* == ' ' and self.backend != .fake) '-' else std.ascii.toLower(c.*);
        self.kind_len = kind.len;
    }

    /// `ADCMEM` (and for a test pulse `MEMDAC` and `DIGTIM`) is a command file: lost when
    /// the 1401 is switched off, and loaded here from CED's file when the 1401 does not
    /// have it. No other command is ever loaded. `which` is its place in `loaded_now`.
    fn loadCommand(self: *CedSource, comptime command: []const u8, which: usize) Error!void {
        if (self.ced.load(command, null)) |_| return else |e| if (e != error.CommandNotLoaded) return e;
        const dir = self.command_dir orelse return error.CommandFileNotFound;
        const ext = ced1401.commandFileExt(self.model_type);
        var lower_ext: [4]u8 = undefined;
        _ = std.ascii.lowerString(&lower_ext, &ext);
        var lower_name: [command.len]u8 = undefined;
        _ = std.ascii.lowerString(&lower_name, command);
        const names = [_][2][]const u8{ .{ command, &ext }, .{ command, &lower_ext }, .{ &lower_name, &lower_ext }, .{ &lower_name, &ext } };
        const file = for (names) |name| {
            var path_buf: [600]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}{s}", .{ dir, name[0], name[1] }) catch continue;
            // CED's command files are a few kilobytes.
            if (Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 20))) |f| {
                log.info("the 1401 has no {s} command: loading {s} into its memory", .{ command, path });
                break f;
            } else |_| {}
        } else {
            log.warn("{s}{s} is not in {s}", .{ command, &ext, dir });
            return error.CommandFileNotFound;
        };
        defer self.gpa.free(file);
        if (try self.ced.load(command, file)) self.loaded_now[which] = true;
    }

    pub fn serial(self: *const CedSource) []const u8 {
        return self.serial_buf[0..self.serial_len];
    }
    pub fn modelName(self: *const CedSource) []const u8 {
        return ced1401.modelName(self.model_type);
    }
    /// `[board] kind` of a recording: "ced-power1401", or "simulated ced-power1401".
    pub fn boardKind(self: *const CedSource) []const u8 {
        return self.kind_buf[0..self.kind_len];
    }

    /// What a recording's `[ced1401]` table holds. The strings are this source's.
    pub fn recordInfo(self: *const CedSource) record.Info.Ced1401 {
        return .{
            .model = self.modelName(),
            .serial = self.serial(),
            .monitor = self.monitor_buf[0..self.monitor_len],
            .adc_range_mv = self.adc_range_mv,
            .clock = @tagName(self.config.clock),
            .clock_pre = self.divider.pre,
            .clock_cnt = self.divider.cnt,
            .test_pulse = if (self.test_pulse_on) .{
                .amplitude_mv = self.pulse_dac_mv / 1000 * self.config.test_pulse.?.command_mv_per_v,
                .dac_mv = self.pulse_dac_mv,
                .period_samples = self.wave_len,
                .command_mv_per_v = self.config.test_pulse.?.command_mv_per_v,
                .dac_limit_mv = self.config.dac_limit_mv,
                .current = self.adc[self.current_index].name,
                .command = self.adc[self.command_index].name,
                .playing = self.pulse_playing,
            } else null,
        };
    }

    pub fn sampleRate(self: *const CedSource) f64 {
        return self.divider.rate;
    }

    pub fn layout(self: *const CedSource) types.Layout {
        return .{
            .sample_rate = self.divider.rate,
            .hw_clock_hz = self.divider.rate,
            .source_kind = .ced1401,
            .adc_v_per_bit = @as(f64, @floatFromInt(self.adc_range_mv)) / 1000.0 / 32768.0,
            .num_adc = self.nch,
            .adc_channels = self.adc[0..self.nch],
        };
    }

    /// The board's settings, as far as this source has any: the rate (to the nearest Hz)
    /// and the block size. Nothing of them can be changed while it runs.
    pub fn settings(self: *const CedSource) types.Settings {
        return .{
            .sample_rate = @intFromFloat(@round(self.divider.rate)),
            .acquire_adc = true,
            .block_samples = blockSamples(self.divider.rate),
        };
    }

    /// What the simulated headstage has on it: `fake_cell`; a pipette in the bath (5
    /// megohms); a seal (2 gigohms, nothing to fit); or all three in turn: the bath for
    /// 8 s, a seal forming over 16 s, and the cell from 34 s.
    pub const Stage = enum(u8) { cell, bath, seal, tour };

    fn stageCell(self: *const CedSource, stage: Stage) [4]f64 {
        return switch (stage) {
            .cell => self.fake_cell,
            .bath => .{ 0, 5, 0, 8 },
            .seal => .{ 0, 2000, 0, 0.6 },
            .tour => {
                // In steps of a tenth of a second.
                const t = @floor(@as(f64, @floatFromInt(self.next_sample)) / self.divider.rate * 10) / 10;
                if (t < 8) return self.stageCell(.bath);
                if (t >= 34) return self.fake_cell;
                const f = @min(1.0, (t - 8) / 16);
                return .{ 0, 5 * std.math.pow(f64, 400, f), 0, 8 * std.math.pow(f64, 0.6 / 8.0, f) };
            },
        };
    }

    fn applyFakeCell(self: *CedSource) void {
        if (self.backend != .fake or self.fake.loopback == null) return;
        const c = self.stageCell(self.fake_stage.load(.monotonic));
        if (std.mem.eql(f64, &c, &self.fake_applied)) return;
        self.fake_applied = c;
        self.fake.setCell(c[0], c[1], c[2], c[3]);
    }

    /// Whether a period of `points` samples can be changed to while the waveform plays.
    pub fn periodFits(self: *const CedSource, points: usize) bool {
        return points >= 64 and points % 2 == 0 and points <= self.region_len and self.region_len % points == 0;
    }

    /// About which sample is being taken now: what was fetched, and the time since.
    fn sampleNow(self: *const CedSource) i64 {
        const fetched: i64 = self.next_sample + @as(i64, @intCast(self.staged_len - self.staged_head));
        const since: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(@max(0, self.clock.now() - self.last_fetch_ns))) * 1e-9 * self.divider.rate));
        return fetched + since;
    }

    /// Fills `wave[0..region_len]` with pulses of DAC value `v`, `points` samples a
    /// period (the step for the first half of each); `v` 0: all zeros.
    fn fillRegion(self: *CedSource, v: i16, points: usize) void {
        for (self.wave[0..self.region_len], 0..) |*w, i| w.* = if (i % points < points / 2) v else 0;
    }

    /// The source's own meter for a period of `points`.
    fn meterFor(self: *CedSource, points: usize) Error!void {
        if (points == self.meter.?.period) return self.meter.?.reset();
        var meter = try testpulse.Meter.init(self.gpa, .{
            .settings = self.meter.?.settings,
            .period = points,
            .average = self.meter.?.average,
            .channels = self.nch,
            .current_index = self.current_index,
            .command_index = self.command_index,
        });
        std.mem.swap(testpulse.Meter, &meter, &self.meter.?);
        meter.deinit(self.gpa);
    }

    /// Switches the test pulse off or on, or changes it, while sampling. Called on the
    /// thread that reads blocks.
    ///
    /// With `interactive`, while `MEMDAC` plays: the memory it plays is rewritten (every
    /// point checked against the DAC's limit, and read back), on, off (all zeros) or
    /// changed alike. Sampling goes on, and the pulse stays in step with it: every period
    /// that can be changed to divides the stretch played, so its steps fall on the same
    /// samples as if it had played from the start. `kill` stops `MEMDAC` outright and sets
    /// DAC 0 to 0 V; after it, on has to start the sampling and the pulse together again:
    /// the samples not taken meanwhile are passed over in the numbering (`gap_samples`,
    /// as the host's clock measured the time: to a few ms).
    ///
    /// Without `interactive`: off stops the waveform, on starts both again.
    pub fn setPulse(self: *CedSource, cmd: types.PulseCommand) Error!types.PulseApplied {
        if (!self.test_pulse_on) return error.Unsupported;
        if (self.stream == null) return error.NotRunning;
        defer {
            self.pulse_changed_sample.store(self.sampleNow(), .release);
            _ = self.pulse_changes.fetchAdd(1, .release);
        }
        const p = &self.config.test_pulse.?;
        if (!cmd.on) {
            if (cmd.kill or !self.interactive) {
                self.pulse_playing = false;
                self.memdac_alive = false;
                try self.ced.stopWaveform();
                return .{ .on = false, .killed = true };
            }
            // Killed before: nothing plays, and the DAC was left at 0 V.
            if (!self.memdac_alive) return .{ .on = false };
            if (!self.pulse_playing) return .{ .on = false, .in_place = true };
            self.fillRegion(0, self.wave_len);
            // Whatever the upload did, a pulse may no longer be whole.
            self.pulse_playing = false;
            errdefer self.killAfterFailedWrite();
            try self.ced.uploadWaveform(ced1401.wave_at, self.wave[0..self.region_len]);
            return .{ .on = false, .in_place = true };
        }
        const points = testpulse.periodSamples(cmd.period_ms, self.divider.rate, ced1401.max_wave_samples) orelse return error.BadTestPulse;
        const v = try self.ced.dacValue(cmd.amplitude_mv / p.command_mv_per_v * 1000);
        const dac_mv = @as(f64, @floatFromInt(v)) * @as(f64, @floatFromInt(self.ced.dac_range_mv)) / 32768.0;
        var done: types.PulseApplied = .{ .on = true, .amplitude_mv = dac_mv / 1000 * p.command_mv_per_v, .dac_mv = dac_mv, .period_samples = points };
        if (self.pulse_playing and points == self.wave_len and v == self.wave[0]) return done;

        if (self.interactive and self.memdac_alive) {
            if (!self.periodFits(points)) return error.BadTestPulse;
            try self.meterFor(points);
            self.meter.?.settings.negative = v < 0;
            self.wave_len = points;
            self.pulse_dac_mv = dac_mv;
            self.fillRegion(v, points);
            errdefer self.killAfterFailedWrite();
            try self.ced.uploadWaveform(ced1401.wave_at, self.wave[0..self.region_len]);
            self.pulse_playing = true;
            done.in_place = true;
            return done;
        }
        if (self.interactive and !self.periodFits(points)) return error.BadTestPulse;

        // From here an error leaves nothing sampling: the next `readBlock` says so.
        errdefer self.stop() catch {};
        const fetched: i64 = self.next_sample + @as(i64, @intCast(self.staged_len - self.staged_head));
        const first = @max(fetched + 1, self.sampleNow());
        if (self.stream) |*st| st.running = false;
        self.stream = null;
        self.pulse_playing = false;
        self.memdac_alive = false;
        try self.ced.stopOutputs();
        try self.meterFor(points);
        self.meter.?.settings.negative = v < 0;
        self.wave_len = points;
        self.pulse_dac_mv = dac_mv;
        if (!self.interactive) self.region_len = points;
        self.fillRegion(v, points);
        self.stream = try ced1401.startTogether(&self.ced, self.inputs[0..self.nch], self.config.sample_rate, self.wave[0..self.region_len], .{
            .buffer_s = self.config.buffer_s,
            .clock = self.config.clock,
        });
        const now = self.clock.now();
        // What was fetched and not yet given out is dropped with what was never fetched.
        done.gap_samples = first - self.next_sample;
        done.restarted_at = first;
        self.next_sample = first;
        self.phase_origin.store(first, .release);
        self.staged_head = 0;
        self.staged_len = 0;
        self.pulse_playing = true;
        self.memdac_alive = true;
        self.last_poll_ns = now;
        self.last_fetch_ns = now;
        return done;
    }

    /// The memory that plays may hold part of one waveform and part of another: nothing
    /// is left playing.
    fn killAfterFailedWrite(self: *CedSource) void {
        self.pulse_playing = false;
        self.memdac_alive = false;
        self.ced.stopWaveform() catch |e| log.err("stopping the waveform after a failed write failed: {t}", .{e});
    }

    /// Starts sampling. Frames are numbered from 0 again.
    pub fn start(self: *CedSource, health: *Health) Error!void {
        health.reset();
        self.health = health;
        self.staged_head = 0;
        self.staged_len = 0;
        self.next_sample = 0;
        self.phase_origin.store(0, .release);
        self.fetches = 0;
        self.largest_fetch = 0;
        if (self.test_pulse_on) self.meter.?.reset();
        // With the pulse's commands loaded, whatever is started is stopped as outputs are.
        self.outputs_live = self.test_pulse_on;
        if (self.test_pulse_on) {
            // With `interactive` the pulse is off: zeros play, in step with the sampling.
            if (self.interactive) self.fillRegion(0, self.wave_len);
            self.stream = try ced1401.startTogether(&self.ced, self.inputs[0..self.nch], self.config.sample_rate, self.wave[0..self.region_len], .{
                .buffer_s = self.config.buffer_s,
                .clock = self.config.clock,
            });
        } else self.stream = try ced1401.Stream.start(&self.ced, self.inputs[0..self.nch], self.config.sample_rate, .{
            .buffer_s = self.config.buffer_s,
            .clock = self.config.clock,
        });
        std.debug.assert(self.stream.?.size / 2 <= self.staging.len);
        self.memdac_alive = self.test_pulse_on;
        self.pulse_playing = self.test_pulse_on and !self.interactive;
        self.last_poll_ns = self.clock.now();
        self.last_fetch_ns = self.last_poll_ns;
    }

    /// Stops sampling (`ADCMEM,K;`). Nothing if it is not running.
    /// With a test pulse: the pulse too, the events, and DAC 0 back to 0 V.
    pub fn stop(self: *CedSource) Error!void {
        self.pulse_playing = false;
        self.memdac_alive = false;
        if (self.outputs_live) {
            if (self.stream) |*s| s.running = false;
            self.stream = null;
            try self.ced.stopOutputs();
            self.outputs_live = false;
            return;
        }
        var s = self.stream orelse return;
        self.stream = null;
        try s.stop();
    }

    /// An immediate reading of ADC input `input`, in mV at the input (`ADC,n;`). For
    /// seeing where the DAC was left, through the input that reads it.
    pub fn readInputMv(self: *CedSource, input: u8) Error!f64 {
        var text: [16]u8 = undefined;
        var buf: [32]u8 = undefined;
        const line = try self.ced.queryLine(std.fmt.bufPrint(&text, "ADC,{d};", .{input}) catch unreachable, &buf);
        const counts = std.fmt.parseInt(i32, line, 10) catch return error.BadReply;
        return @as(f64, @floatFromInt(counts)) * @as(f64, @floatFromInt(self.adc_range_mv)) / 32768.0;
    }

    /// After a read error: sampling is stopped, and the 1401 is seen to be idle and
    /// answering, or opened again if it is not (`error.BoardAbsent` if it has gone from
    /// USB). Then ready to `start`.
    pub fn reopen(self: *CedSource) Error!void {
        self.stop() catch {};
        if (self.test_pulse_on) {
            // Nothing puts a signal back on the amplifier's command unasked.
            self.ced.stopOutputs() catch |e| log.err("stopping the 1401's outputs failed: {t}", .{e});
            if (!self.interactive) return error.OutputNotRestarted;
        }
        if (self.backend == .device) {
            if (self.device_open) {
                if (self.identify()) |_| return else |e| log.warn("the 1401 does not answer as it should ({t}); opening it again", .{e});
                self.closeBackend();
            }
            return self.openBackend();
        }
        try self.identify();
    }

    /// Fills `blk` with the next frames, up to its capacity: from what the last fetch
    /// brought, or, when that is used up, from a new fetch, made no sooner than `poll_ms`
    /// after the one before. Returns with at least one frame. Allocates nothing.
    pub fn readBlock(self: *CedSource, blk: *Block) Error!void {
        blk.clear();
        std.debug.assert(blk.num_channels == self.nch);
        const stream = if (self.stream) |*s| s else return error.NotRunning;
        const health = self.health.?;
        errdefer health.add(&health.read_errors, 1);
        // Sampling is over on any error: the pulse must not go on without it.
        errdefer self.stop() catch |e| log.err("stopping the 1401's outputs after a read error failed: {t}", .{e});
        const poll_ns = @as(i128, self.config.poll_ms) * std.time.ns_per_ms;
        // With nothing for this long, something is wrong with the 1401 or its clock.
        const patience_ns: i128 = @intFromFloat(@max(1.0, 4.0 / self.divider.rate) * std.time.ns_per_s);
        const waiting_since = self.clock.now();
        self.applyFakeCell();
        while (self.staged_head == self.staged_len) {
            if (self.stall_at_s) |at| if (@as(f64, @floatFromInt(self.next_sample)) / self.divider.rate >= at) {
                self.stall_at_s = null;
                self.clock.sleep(@intFromFloat(self.stall_s * std.time.ns_per_s));
            };
            const due = self.last_poll_ns + poll_ns;
            const now = self.clock.now();
            if (now < due) self.clock.sleep(@intCast(due - now));
            self.last_poll_ns = self.clock.now();
            const got = try stream.next(self.staging);
            self.staged_head = 0;
            self.staged_len = got;
            if (got > 0) {
                self.last_fetch_ns = self.last_poll_ns;
                self.fetches += 1;
                self.largest_fetch = @max(self.largest_fetch, got);
            } else if (self.clock.now() - waiting_since > patience_ns) {
                // As any error of `next`: sampling is stopped.
                self.stop() catch {};
                return error.NoData;
            }
        }
        const n = @min(blk.capacity, self.staged_len - self.staged_head);
        @memcpy(blk.data[0 .. n * self.nch], self.staging[self.staged_head * self.nch ..][0 .. n * self.nch]);
        blk.first_sample = self.next_sample;
        for (blk.hw_time[0..n], 0..) |*t, i| t.* = @intCast(self.next_sample + @as(i64, @intCast(i)));
        @memset(blk.ttl[0..n], 0);
        blk.len = n;
        self.staged_head += n;
        self.next_sample += @intCast(n);
        health.add(&health.samples, n);
        health.add(&health.frames, n);
        if (self.meter) |*m| m.feed(blk.data[0 .. n * self.nch], self, windowDone);
    }

    fn windowDone(self: *CedSource, meter: *const testpulse.Meter, result: *const testpulse.Result) void {
        _ = meter;
        if (self.on_window) |f| f(self, result);
    }
};

const testing = std.testing;
const os = @import("os.zig");
const fake_ced = @import("ced1401_fake.zig");

test "frames in a block: about 2 ms, a power of two, at least 32" {
    try testing.expectEqual(32, blockSamples(1_000));
    try testing.expectEqual(32, blockSamples(10_000));
    try testing.expectEqual(64, blockSamples(20_000));
    try testing.expectEqual(64, blockSamples(30_000));
    try testing.expectEqual(256, blockSamples(100_000));
    try testing.expectEqual(512, blockSamples(250_000));
    try testing.expectEqual(2048, blockSamples(1_000_000));
    // A ring of 30 s has about as many slots at any rate: under 16 000.
    for ([_]f64{ 1_000, 10_000, 20_000, 100_000, 250_000, 1_000_000 }) |rate| {
        try testing.expect(30 * rate / @as(f64, @floatFromInt(blockSamples(rate))) < 16_000);
    }
}

/// A source on the fake 1401 and a clock the test moves: three inputs at about 10.1 kHz,
/// with the fake's checkable signal.
const Rig = struct {
    clock: fake_ced.ManualClock = .{},
    source: CedSource = undefined,
    health: Health = .{},

    const inputs = [_]u8{ 2, 0, 5 };

    fn init(self: *Rig) !void {
        var config: ced_config.Config = .{ .sample_rate = 10_000, .buffer_s = 0.5 };
        config.setPlainChannels(3);
        for (config.channels[0..3], inputs) |*c, input| c.input = input;
        std.debug.assert(config.channels[0].units.set("pA"));
        config.channels[0].per_volt = 2000;
        self.source = .{ .gpa = testing.allocator, .io = testing.io, .config = config, .backend = .fake, .clock = self.clock.clock() };
        try self.source.open();
        self.source.fake.signal = .counter;
    }
};

test "the fake 1401 as a source: its layout, and every frame of every block" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.source.close();
    const src = &rig.source;

    const l = src.layout();
    try testing.expectEqual(types.SourceKind.ced1401, l.source_kind);
    try testing.expectEqual(3, l.numChannels());
    try testing.expectEqual(3, l.num_adc);
    try testing.expectApproxEqAbs(10_101.0101, l.sample_rate, 0.0001);
    try testing.expectEqual(l.sample_rate, l.hw_clock_hz);
    try testing.expectEqual(5.0 / 32768.0, l.adc_v_per_bit);
    try testing.expectEqualStrings("ADC0", l.adc_channels[0].name);
    try testing.expectEqual(2, l.adc_channels[0].input);
    try testing.expect(l.adc_channels[0].scaled());
    try testing.expectEqual(5, l.adc_channels[2].input);
    try testing.expectEqualStrings("simulated ced-power1401", src.boardKind());
    const info = src.recordInfo();
    try testing.expectEqualStrings("Power1401", info.model);
    try testing.expectEqualStrings("35", info.monitor);
    try testing.expectEqual(5000, info.adc_range_mv);
    try testing.expectEqualStrings("C", info.clock);
    try testing.expectEqual(33, info.clock_pre * info.clock_cnt);
    try testing.expectEqual(10_101, src.settings().sample_rate);
    try testing.expectEqual(32, src.settings().block_samples);

    var blk = try Block.init(testing.allocator, 3, 32);
    defer blk.deinit(testing.allocator);
    try testing.expectError(error.NotRunning, src.readBlock(&blk));

    try src.start(&rig.health);
    var next: i64 = 0;
    const t0 = rig.clock.now_ns;
    for (0..4000) |_| {
        try src.readBlock(&blk);
        try testing.expect(blk.len >= 1 and blk.len <= 32);
        try testing.expectEqual(next, blk.first_sample);
        for (0..blk.len) |i| {
            const frame: u64 = @intCast(next + @as(i64, @intCast(i)));
            try testing.expectEqual(frame, blk.hw_time[i]);
            try testing.expectEqual(0, blk.ttl[i]);
            for (Rig.inputs, 0..) |input, ch| {
                if (blk.data[i * 3 + ch] != fake_ced.sampleValue(frame, input)) {
                    std.debug.print("frame {d} channel {d} is {d}\n", .{ frame, ch, blk.data[i * 3 + ch] });
                    return error.TestUnexpectedResult;
                }
            }
        }
        next += @intCast(blk.len);
    }
    // Paced by the fetches: one every 20 ms of the clock, each bringing what 20 ms hold,
    // so the frames read are those of the time passed, less at most one fetch's worth.
    const elapsed_s = @as(f64, @floatFromInt(rig.clock.now_ns - t0)) / 1e9;
    const sampled = elapsed_s * l.sample_rate;
    try testing.expect(@as(f64, @floatFromInt(next)) <= sampled and @as(f64, @floatFromInt(next)) > sampled - 0.021 * l.sample_rate);
    try testing.expect(src.largest_fetch <= 203 and src.largest_fetch >= 200);
    // Many times round the 1401's buffer of half a second.
    try testing.expect(elapsed_s > 5);
    try testing.expectEqual(@as(u64, @intCast(next)), rig.health.samples.load(.monotonic));
    try testing.expectEqual(0, rig.health.read_errors.load(.monotonic));

    try src.stop();
    try testing.expectEqual(1, src.fake.kills);
    try src.stop();
    try testing.expectEqual(1, src.fake.kills);
}

test "a stalled reader is a read error (Overrun), sampling is killed, and the source starts again from 0" {
    var rig: Rig = .{};
    try rig.init();
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 3, 32);
    defer blk.deinit(testing.allocator);

    // Half a second of buffer; at 0.2 s of signal the reader waits 0.6 s.
    src.stall_at_s = 0.2;
    src.stall_s = 0.6;
    try src.start(&rig.health);
    var next: i64 = 0;
    const failed = while (true) {
        src.readBlock(&blk) catch |e| break e;
        try testing.expectEqual(next, blk.first_sample);
        for (0..blk.len) |i| {
            const frame: u64 = @intCast(next + @as(i64, @intCast(i)));
            try testing.expectEqual(fake_ced.sampleValue(frame, 2), blk.data[i * 3]);
        }
        next += @intCast(blk.len);
        try testing.expect(next < 4000);
    };
    try testing.expectEqual(error.Overrun, failed);
    // Everything before the stall was delivered and is right; nothing after it.
    try testing.expect(next >= 2020 and next < 2300);
    try testing.expectEqual(1, src.fake.kills);
    try testing.expectEqual(1, rig.health.read_errors.load(.monotonic));
    try testing.expectError(error.NotRunning, src.readBlock(&blk));

    // Opened again and started: frames from 0, right from the first.
    try src.reopen();
    try src.start(&rig.health);
    try testing.expectEqual(0, rig.health.read_errors.load(.monotonic));
    try src.readBlock(&blk);
    try testing.expectEqual(0, blk.first_sample);
    for (0..blk.len) |i| try testing.expectEqual(fake_ced.sampleValue(i, 0), blk.data[i * 3 + 1]);
    try testing.expectEqual(2, src.fake.starts);
}

test "a 1401 that is not idle is not started, and one without ADCMEM and without its file says so" {
    var clock: fake_ced.ManualClock = .{};
    var config: ced_config.Config = .{};
    config.setPlainChannels(1);
    var src: CedSource = .{ .gpa = testing.allocator, .io = testing.io, .config = config, .backend = .fake, .clock = clock.clock() };
    try src.open();
    defer src.close();

    // Left in the middle of a block to the host by some program: state 2.
    var area: [8]u8 = undefined;
    src.fake.request_area = 1;
    try testing.expectError(error.UnexpectedBlockRequest, src.ced.tohost(0, &area));
    const sent = src.fake.chars_received;
    try testing.expectError(error.DeviceBusy, src.reopen());
    try testing.expectEqual(sent, src.fake.chars_received);
    try testing.expect(advice(error.DeviceBusy).len > 0);

    // ADCMEM not in the 1401: with no folder, or a folder without the file, it is said and
    // nothing is loaded; with the file there, it is loaded, once.
    var tmp_buf: [200]u8 = undefined;
    var dir_buf: [300]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "{s}/dimna-ced-source-test-{d}", .{ os.tempDir(&tmp_buf), os.getpid() });
    Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    try Io.Dir.cwd().createDirPath(testing.io, dir);
    defer Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    var bare: CedSource = .{ .gpa = testing.allocator, .io = testing.io, .config = config, .backend = .fake, .clock = clock.clock(), .fake_unloaded = true };
    try testing.expectError(error.CommandFileNotFound, bare.open());
    bare.command_dir = dir;
    try testing.expectError(error.CommandFileNotFound, bare.open());
    try testing.expectEqual(0, bare.fake.cloads);

    // A command file as CED's are laid out: 9 bytes of header ending in the image's size.
    var file: [9 + 40]u8 = @splat(0x5a);
    std.mem.writeInt(u16, file[7..9], 40, .little);
    var path_buf: [320]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/ADCMEM.ARN", .{dir});
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = &file });
    try bare.open();
    defer bare.close();
    try testing.expectEqual(1, bare.fake.cloads);
    try testing.expectEqualSlices(u8, file[9..], bare.fake.image[0..bare.fake.image_len]);
    try bare.reopen();
    try testing.expectEqual(1, bare.fake.cloads);
}

/// A source with the rig's test pulse on the fake: Im1 on input 0 (2000 pA/V), Vcmd1 on
/// input 1, 5 mV at 20 mV/V every 20 ms, 20 kHz.
const PulseRig = struct {
    clock: fake_ced.ManualClock = .{},
    source: CedSource = undefined,
    health: Health = .{},
    windows: [16]testpulse.Result = undefined,
    n: usize = 0,
    interactive: bool = false,

    var current: ?*PulseRig = null;

    fn init(self: *PulseRig, limit_mv: u32) !void {
        var config: ced_config.Config = .{ .sample_rate = 20_000, .buffer_s = 1, .dac_limit_mv = limit_mv };
        config.setPlainChannels(2);
        std.debug.assert(config.channels[0].name.set("Im1") and config.channels[0].units.set("pA"));
        config.channels[0].per_volt = 2000;
        std.debug.assert(config.channels[1].name.set("Vcmd1"));
        var pulse: ced_config.TestPulse = .{ .command_mv_per_v = 20 };
        std.debug.assert(pulse.current.set("Im1") and pulse.command.set("Vcmd1"));
        config.test_pulse = pulse;
        self.source = .{ .gpa = testing.allocator, .io = testing.io, .config = config, .backend = .fake, .clock = self.clock.clock(), .test_pulse_on = true, .on_window = got, .interactive = self.interactive };
        current = self;
        try self.source.open();
    }

    fn got(source: *CedSource, r: *const testpulse.Result) void {
        _ = source;
        const self = current.?;
        self.windows[self.n] = r.*;
        self.n += 1;
    }
};

test "a test pulse on the fake's model cell: measured, in the recording's meta, and stopped with the sampling" {
    var rig: PulseRig = .{};
    try rig.init(300);
    defer rig.source.close();
    const src = &rig.source;
    // Opening stops whatever was left playing, and sends the DAC to 0.
    try testing.expectEqual(1, src.fake.memdac_kills);
    try testing.expectEqual(400, src.wave_len);
    try testing.expectEqual(1638, src.wave[0]);
    try testing.expectEqual(0, src.wave[200]);
    const info = src.recordInfo().test_pulse.?;
    try testing.expectApproxEqAbs(249.939, info.dac_mv, 0.001);
    try testing.expectApproxEqAbs(4.99878, info.amplitude_mv, 0.00001);
    try testing.expectEqual(400, info.period_samples);
    try testing.expectEqualStrings("Im1", info.current);
    try testing.expectEqualStrings("Vcmd1", info.command);

    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try src.start(&rig.health);
    try testing.expectEqualStrings("MEMDAC,I,2,0,800,0,0,CT,2,25", src.fake.lastMemdac());
    var frames: i64 = 0;
    while (frames < 3 * 20_000) {
        try src.readBlock(&blk);
        // The command channel is the pulse, from frame 0.
        for (0..blk.len) |i| {
            const f: usize = @intCast(blk.first_sample + @as(i64, @intCast(i)));
            try testing.expectEqual(src.wave[f % 400], blk.data[2 * i + 1]);
        }
        frames += @intCast(blk.len);
    }
    // 150 pulses in 3 s: five windows of 25, each of the fake's cell (10 megohms into 505
    // megohms and 34 pF, with 10 pA rms of noise).
    try testing.expect(rig.n >= 5);
    for (rig.windows[0..rig.n]) |r| {
        try testing.expect(r.ok and r.fit_ok);
        try testing.expectApproxEqRel(515.0, r.resistance_mohm, 0.15);
        try testing.expectApproxEqRel(10.0, r.access_mohm, 0.05);
        try testing.expectApproxEqRel(34.0, r.capacitance_pf, 0.06);
        try testing.expectApproxEqRel(10.0, r.noise_pa, 0.15);
    }
    try testing.expectEqual(0, src.meter.?.misplaced);

    try src.stop();
    try testing.expectEqual(2, src.fake.memdac_kills);
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    try testing.expectEqual(0, src.fake.event_d);
    try testing.expectApproxEqAbs(0.0, try src.readInputMv(1), 0.01);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expectEqual(24, src.fake.digtim_bits);
    // Nothing was ever sent to the DAC at once but 0.
    try testing.expectEqual(0, src.fake.dac_peak);

    // A read error (the reader stalls: Overrun) stops the pulse too.
    try src.start(&rig.health);
    src.stall_at_s = 0.1;
    src.stall_s = 1.5;
    const failed = while (true) src.readBlock(&blk) catch |e| break e;
    try testing.expectEqual(error.Overrun, failed);
    try testing.expectEqual(3, src.fake.memdac_kills);
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    try testing.expect(!src.outputs_live);
}

test "a test pulse beyond the limit, or with none set, never reaches the 1401" {
    // The source is given a config the parser would have refused: the driver refuses it.
    for ([_]u32{ 0, 249 }) |limit| {
        var rig: PulseRig = .{};
        try testing.expectError(error.DacLimit, rig.init(limit));
        try testing.expectEqual(0, rig.source.fake.to1401s);
        try testing.expectEqual(0, rig.source.fake.memdac_starts);
        try testing.expectEqual(0, rig.source.fake.dac_peak);
    }
}

test "the test pulse off and on while sampling: off without a gap, on with sampling started again and the gap numbered" {
    var rig: PulseRig = .{};
    try rig.init(300);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try src.start(&rig.health);
    var next: i64 = 0;
    while (next < 4000) {
        try src.readBlock(&blk);
        try testing.expectEqual(next, blk.first_sample);
        next += @intCast(blk.len);
    }
    // Off: the DAC at 0 from now, and the samples go on, numbered without a break.
    try testing.expect(!(try src.setPulse(.{ .on = false })).on);
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    try testing.expect(src.fake.playing == null or src.fake.playing.?.killed_ns != null);
    const off_from = next;
    while (next < off_from + 4000) {
        try src.readBlock(&blk);
        try testing.expectEqual(next, blk.first_sample);
        // Whatever was sampled before the stop was fetched within 400 frames; then 0.
        if (blk.first_sample > off_from + 400) for (0..blk.len) |i| try testing.expectEqual(0, blk.data[2 * i + 1]);
        next += @intCast(blk.len);
    }
    // Off again changes nothing and is not an error.
    _ = try src.setPulse(.{ .on = false });

    // Beyond the limit (7 mV is 350 mV at the DAC), or a period the 1401 cannot play:
    // refused, and sampling goes on as it was.
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = 7, .period_ms = 20 }));
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 2 }));
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 900 }));
    try src.readBlock(&blk);
    try testing.expectEqual(next, blk.first_sample);
    next += @intCast(blk.len);
    const starts = src.fake.memdac_starts;

    // On, with 2 mV and 10 ms: everything started again, together.
    rig.clock.now_ns += 3 * std.time.ns_per_ms;
    const on = try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 10 });
    try testing.expect(on.on);
    try testing.expectEqual(200, on.period_samples);
    try testing.expectApproxEqAbs(2.0, on.amplitude_mv, 0.002);
    try testing.expectEqual(starts + 1, src.fake.memdac_starts);
    try testing.expectEqualStrings("MEMDAC,I,2,0,400,0,0,CT,2,25", src.fake.lastMemdac());
    // The numbers go on past the samples not taken: more than those fetched, by about
    // the time since the last fetch.
    const first = on.restarted_at.?;
    try testing.expect(first > next and first < next + 2000);
    try testing.expectEqual(first - next, on.gap_samples);
    try src.readBlock(&blk);
    try testing.expectEqual(first, blk.first_sample);
    // The new pulse is in step with the new start: its first point is the first frame.
    const v = src.wave[0];
    try testing.expectEqual(655, v);
    var n: usize = 0;
    var at: i64 = first;
    while (n < 2000) {
        for (0..blk.len) |i| {
            const k: usize = @intCast(blk.first_sample - first + @as(i64, @intCast(i)));
            try testing.expectEqual(src.wave[k % 200], blk.data[2 * i + 1]);
        }
        n += blk.len;
        at += @intCast(blk.len);
        try src.readBlock(&blk);
        try testing.expectEqual(at, blk.first_sample);
    }
    // The same values again: left alone.
    const same = try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 10 });
    try testing.expect(same.restarted_at == null);
    try testing.expectEqual(starts + 1, src.fake.memdac_starts);
    try testing.expectEqual(0, src.fake.forbidden);
    try src.stop();
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
}

test "the simulated headstage: bath, seal and cell, each measured as it is" {
    var rig: PulseRig = .{};
    try rig.init(300);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try src.start(&rig.health);
    const Want = struct { stage: CedSource.Stage, r: f64, fit: bool };
    for ([_]Want{ .{ .stage = .bath, .r = 5, .fit = false }, .{ .stage = .seal, .r = 2000, .fit = false }, .{ .stage = .cell, .r = 515, .fit = true } }) |want| {
        src.fake_stage.store(want.stage, .monotonic);
        const from = rig.n;
        // Two windows: the first may straddle the change.
        while (rig.n < from + 2) try src.readBlock(&blk);
        const r = rig.windows[rig.n - 1];
        try testing.expect(r.ok);
        try testing.expectEqual(want.fit, r.fit_ok);
        try testing.expectApproxEqRel(want.r, r.resistance_mohm, 0.15);
        rig.n = 0;
    }
    // The tour starts in the bath.
    try testing.expectEqual([4]f64{ 0, 5, 0, 8 }, src.stageCell(.tour));
    try src.stop();
}

test "after a read error the display's source samples again with the pulse off, until it is asked for" {
    var rig: PulseRig = .{ .interactive = true };
    try rig.init(300);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try src.start(&rig.health);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    src.stall_at_s = 0.1;
    src.stall_s = 1.5;
    const failed = while (true) src.readBlock(&blk) catch |e| break e;
    try testing.expectEqual(error.Overrun, failed);
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    try src.reopen();
    try src.start(&rig.health);
    try testing.expect(!src.pulse_playing and src.memdac_alive);
    var n: usize = 0;
    while (n < 4000) : (n += blk.len) {
        try src.readBlock(&blk);
        for (0..blk.len) |i| try testing.expectEqual(0, blk.data[2 * i + 1]);
    }
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    // Asked for: written under the zeros that play, nothing started again.
    const starts = src.fake.memdac_starts;
    const on = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expect(on.in_place and on.restarted_at == null);
    try testing.expectEqual(starts, src.fake.memdac_starts);
    try src.stop();
}

test "the display's pulse: zeros play from the start; on, off and every change are written under them, in step, with no sample lost; a kill costs a restart" {
    var rig: PulseRig = .{ .interactive = true };
    try rig.init(300);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    // 400 ms: every period offered at 20 kHz divides it.
    try testing.expectEqual(8000, src.region_len);
    try src.start(&rig.health);
    try testing.expectEqualStrings("MEMDAC,I,2,0,16000,0,0,CT,2,25", src.fake.lastMemdac());
    try testing.expect(src.memdac_alive and !src.pulse_playing);
    try testing.expect(!src.recordInfo().test_pulse.?.playing);

    const Run = struct {
        src: *CedSource,
        blk: *Block,
        next: i64 = 0,
        origin: i64 = 0,
        /// Reads `frames` more; all but the first `skip` must show DAC value `v` for the
        /// first half of every `period` counted from the start of sampling, else 0.
        fn read(self: *@This(), frames: i64, skip: i64, v: i16, period: i64) !void {
            const from = self.next;
            while (self.next < from + frames) {
                try self.src.readBlock(self.blk);
                try testing.expectEqual(self.next, self.blk.first_sample);
                for (0..self.blk.len) |i| {
                    const f = self.next + @as(i64, @intCast(i));
                    if (f < from + skip) continue;
                    const want: i16 = if (@mod(f - self.origin, period) < @divExact(period, 2)) v else 0;
                    try testing.expectEqual(want, self.blk.data[2 * i + 1]);
                }
                self.next += @intCast(self.blk.len);
            }
        }
    };
    var run: Run = .{ .src = src, .blk = &blk };
    try run.read(4000, 0, 0, 400);
    const starts = src.fake.memdac_starts;
    const uploads = src.fake.to1401s;

    // On: 5 mV, 20 ms. A stretch around the write may be of either waveform.
    var done = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expect(done.on and done.in_place and done.restarted_at == null and done.gap_samples == 0);
    try testing.expectEqual(uploads + 1, src.fake.to1401s);
    try testing.expect(src.recordInfo().test_pulse.?.playing);
    try run.read(6000, 800, 1638, 400);
    // The same again: nothing written.
    done = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expectEqual(uploads + 1, src.fake.to1401s);
    // 2 mV; then 10 ms; then 100 ms and 6 mV: each in step with the start of sampling.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 20 })).in_place);
    try run.read(3000, 800, 655, 400);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 10 })).in_place);
    try run.read(3000, 800, 655, 200);
    done = try src.setPulse(.{ .on = true, .amplitude_mv = 6, .period_ms = 100 });
    try testing.expectEqual(2000, done.period_samples);
    try run.read(9000, 4000, 1966, 2000);
    // Beyond the limit, or a period that does not divide the stretch played (21 ms), or
    // cannot be played at all: refused, nothing written, the pulse as it was.
    const before = src.fake.to1401s;
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = 7, .period_ms = 20 }));
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 21 }));
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 2 }));
    try testing.expectEqual(before, src.fake.to1401s);
    try run.read(4000, 0, 1966, 2000);
    // Off: zeros written; on again: still in step.
    done = try src.setPulse(.{ .on = false });
    try testing.expect(!done.on and done.in_place and !done.killed);
    try run.read(6000, 4000, 0, 400);
    try testing.expect((try src.setPulse(.{ .on = false })).in_place);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    try run.read(3000, 800, 1638, 400);
    // Nothing was ever started again, and every point written was within the limit.
    try testing.expectEqual(starts, src.fake.memdac_starts);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expect(src.fake.dac_peak <= 1966);
    try testing.expectEqual(11, src.pulse_changes.load(.monotonic));

    // The kill: MEMDAC stopped, the DAC at 0 V, sampling on.
    const kills = src.fake.memdac_kills;
    done = try src.setPulse(.{ .on = false, .kill = true });
    try testing.expect(done.killed and !src.memdac_alive);
    try testing.expectEqual(kills + 1, src.fake.memdac_kills);
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    try run.read(3000, 800, 0, 400);
    // Off after it: nothing to do. On: both started again, the numbering past the gap.
    try testing.expect(!(try src.setPulse(.{ .on = false })).in_place);
    rig.clock.now_ns += 3 * std.time.ns_per_ms;
    done = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expect(done.restarted_at.? > run.next and done.gap_samples == done.restarted_at.? - run.next);
    try testing.expectEqual(starts + 1, src.fake.memdac_starts);
    run.next = done.restarted_at.?;
    run.origin = run.next;
    try run.read(3000, 0, 1638, 400);
    // And from there in place again.
    try testing.expect((try src.setPulse(.{ .on = false })).in_place);
    try src.stop();
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
}

test "steps of either sign: from +1 down through -1 to the limit on each side, one beyond refused, and the model cell reads the same" {
    var rig: PulseRig = .{ .interactive = true };
    // 500 mV at the DAC, at 20 mV/V: 10 mV at the cell.
    try rig.init(500);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try src.start(&rig.health);
    const starts = src.fake.memdac_starts;

    const Read = struct {
        fn window(r: *PulseRig, s: *CedSource, b: *Block) !testpulse.Result {
            // Three windows after a change: the first two may straddle it (pulses of
            // two sizes in one window are not all found). In the third every edge that
            // begins a step is one period after the last.
            r.n = 0;
            while (r.n < 2) try s.readBlock(b);
            const misplaced = s.meter.?.misplaced;
            while (r.n < 3) try s.readBlock(b);
            try testing.expectEqual(misplaced, s.meter.?.misplaced);
            return r.windows[2];
        }
    };
    // +5: what the others are compared with.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    const ref = try Read.window(&rig, src, &blk);
    try testing.expect(ref.ok and ref.fit_ok);
    try testing.expectApproxEqRel(515.0, ref.resistance_mohm, 0.03);

    // Down from +2 through +1 and -1 (0 is not a step: off is) to -10, and up to +10.
    const steps = [_]f64{ 2, 1, -1, -2, -5, -10, 10 };
    for (steps) |mv| {
        const done = try src.setPulse(.{ .on = true, .amplitude_mv = mv, .period_ms = 20 });
        try testing.expect(done.on and done.in_place and done.restarted_at == null and done.gap_samples == 0);
        // What is played and what is said of it have the step's sign; the count is the
        // nearest within the limit (at 10 mV: 3276, not the 3277 that is 0.03 mV over).
        try testing.expectApproxEqAbs(mv, done.amplitude_mv, 0.003);
        try testing.expectApproxEqAbs(mv * 50, done.dac_mv, 0.15);
        try testing.expect((src.wave[0] < 0) == (mv < 0) and src.wave[200] == 0);
        try testing.expect(src.ced.withinLimit(src.wave[0]));
        const info = src.recordInfo().test_pulse.?;
        try testing.expectApproxEqAbs(mv, info.amplitude_mv, 0.003);
        try testing.expectApproxEqAbs(mv * 50, info.dac_mv, 0.15);
        try testing.expect(info.playing);

        const r = try Read.window(&rig, src, &blk);
        errdefer std.debug.print("at {d} mV: {any}\n", .{ mv, r });
        try testing.expect(r.ok and r.fit_ok);
        try testing.expectApproxEqAbs(mv, r.step_mv, 0.01);
        try testing.expect((r.step_pa < 0) == (mv < 0));
        // The same cell at every step: positive resistances, and the holding current
        // the same (a step taken half a period late would move it by the step's current,
        // 19 pA at 10 mV). The fake's current has 10 pA rms of noise on it, and a 1 mV
        // step is 2 pA: wider for the small ones.
        const tol: f64 = if (@abs(mv) < 5) 0.25 else 0.05;
        try testing.expectApproxEqRel(ref.resistance_mohm, r.resistance_mohm, tol);
        try testing.expectApproxEqRel(ref.access_mohm, r.access_mohm, tol);
        try testing.expectApproxEqRel(ref.capacitance_pf, r.capacitance_pf, tol);
        try testing.expectApproxEqAbs(ref.holding_pa, r.holding_pa, 0.5);
    }

    // One step beyond on each side: refused, nothing written, the pulse as it was.
    const before = src.fake.to1401s;
    const was = src.wave[0];
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = 11, .period_ms = 20 }));
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = -11, .period_ms = 20 }));
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = -10.02, .period_ms = 20 }));
    try testing.expectEqual(before, src.fake.to1401s);
    try testing.expectEqual(was, src.wave[0]);
    try testing.expectApproxEqAbs(10.0, src.recordInfo().test_pulse.?.amplitude_mv, 0.003);
    // -10 again, a duration change at it, off: all in place; nothing ever beyond 500 mV
    // (3276 counts of a 5 V DAC), and nothing started again.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = -10, .period_ms = 20 })).in_place);
    try testing.expectEqual(-3276, src.wave[0]);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = -10, .period_ms = 40 })).in_place);
    const long = try Read.window(&rig, src, &blk);
    try testing.expect(long.ok and long.fit_ok and long.step_samples == 400);
    try testing.expectApproxEqRel(ref.resistance_mohm, long.resistance_mohm, 0.05);
    try testing.expect((try src.setPulse(.{ .on = false })).in_place);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expect(src.fake.dac_peak <= 3276);
    try testing.expectEqual(starts, src.fake.memdac_starts);
    try src.stop();
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
}
