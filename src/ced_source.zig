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
const protocol = @import("protocol.zig");
const events = @import("events.zig");
const Published = @import("published.zig").Published;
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
    /// `wave_s` of the config is shorter than one period of the test pulse.
    WaveTooShort,
    /// The stretch DAC 0 plays (`wave_s`) and the buffer after it are more memory than
    /// the 1401 has.
    WaveTooLarge,
    /// Sampling is running and no frame has come for a second or more.
    NoData,
    /// This system has no way to find a 1401 yet (only Linux has).
    Unsupported,
    /// A test pulse was asked for and the config has no `[ced1401.test_pulse]` table, or
    /// its period is not a whole even number of samples the 1401 can hold.
    BadTestPulse,
    /// A run with a test pulse ended on a read error: it is not started again by itself.
    OutputNotRestarted,
    /// The rig cannot play the protocol (`protocol.check`): a level beyond the DAC's limit,
    /// or times the waveform memory cannot play. Nothing was written to the 1401.
    ProtocolRefused,
    /// A protocol is running: it is stopped first, or left to end.
    ProtocolRunning,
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
        error.WaveTooShort => "wave_s of [ced1401] is shorter than one period of the test pulse",
        error.WaveTooLarge => "wave_s and buffer_s of [ced1401] together are more than the 1401's memory holds at this rate",
        error.NoClockDivider => "the 1401's clock cannot be divided to this rate with these channels; try another rate, or another clock in [ced1401]",
        error.Unsupported => "dimna can find a CED 1401 only on Linux so far",
        error.BadTestPulse => "a test pulse needs the config's [ced1401.test_pulse] table, and a period that is an even number of samples (64 to 16384) at the rate the 1401 gives",
        error.OutputNotRestarted => "a run that drives the DAC is not started again by itself after a read error: the outputs were stopped and DAC 0 is at 0 V; start dimna again",
        error.DacLimit => "the output asked for is more than dac_limit_mv of [ced1401] allows at the DAC",
        error.ProtocolRefused => "this rig cannot play the protocol: nothing was written to the 1401",
        error.ProtocolRunning => "a protocol is running: stop it first",
        else => "",
    };
}

/// The points `MEMDAC` plays over and over when the pulse is switched and protocols are
/// played while sampling (`CedSource.interactive`), for a pulse of `period` points and a
/// stretch of `wave_s` seconds (the config's): a multiple of every period that can be
/// changed to (`testpulse.region`), and of those the longest that is no longer than
/// `wave_s`. A protocol's step can be no longer than this stretch less the time the
/// computer is left to take it out again (protocol.zig). Null: `wave_s` is shorter than
/// the pulse's period.
pub fn interactiveRegion(period: usize, rate: f64, wave_s: f64) ?usize {
    const most: usize = @intFromFloat(@floor(wave_s * rate + 0.5));
    if (period == 0 or period > most) return null;
    const every = testpulse.region(period, rate, most);
    return every * (most / every);
}

/// How far ahead of the sample being taken a change of the test pulse begins to be
/// written into the memory that plays: what was there plays until then.
pub const pulse_margin_ms = 10;
/// The points of the first piece written after a change: a small one, so that it is in
/// the 1401 before the 1401 comes to play it.
const first_piece = 2000;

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
    /// What the 1401's waveform memory holds, point for point (`region_len` of them), as
    /// it was last written and read back; and the pulse's period in points, and its step
    /// as a DAC value.
    wave: []i16 = &.{},
    wave_len: usize = 0,
    pulse_v: i16 = 0,
    /// Every sample before this one (numbered as the stream's are) finds in the memory
    /// what is to be played on it (`stimAt`): `syncStep` moves it on, a piece at a time.
    synced_to: i64 = 0,
    /// The next piece written is the first after a change: a small one.
    sync_small: bool = false,
    /// Pieces and points written into the memory while it played, since `start`.
    sync_pieces: u64 = 0,
    sync_points: u64 = 0,
    /// How long loading the whole stretch took at the last start (written, and read back).
    upload_ns: i128 = 0,
    piece: [ced1401.wave_piece]i16 = undefined,
    fake_open: bool = false,
    /// The step in mV at the DAC, as the DAC's nearest value gives it.
    pulse_dac_mv: f64 = 0,
    current_index: usize = 0,
    command_index: usize = 0,
    /// The command channel's scale follows the amplifier's command sensitivity (its units
    /// are mV and its per_volt was the config's command_mv_per_v); null: not yet asked.
    command_channel_follows: ?bool = null,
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
    /// A protocol being played (`runProtocol`), on the thread that reads blocks.
    proto: ?ProtocolRun = null,
    /// Runs asked for so far, begun or refused.
    proto_runs: u32 = 0,
    /// The last run as it stands: kept here, and published for the display's thread.
    proto_status: protocol.Status = .{},
    protocol_status: Published(protocol.Status) = .{},
    /// A run's lines for events.tsv, until the acquisition thread takes them (`takeEvent`).
    proto_events: events.Spsc(events.Event, 96) = .{},
    /// For `dimna-headless`: the sweeps of a run are kept and measured here too
    /// (`family`), and `on_sweep` is called (on the thread that reads blocks) with each
    /// as it is measured.
    keep_family: bool = false,
    family: ?protocol.Family = null,
    family_told: usize = 0,
    on_sweep: ?*const fn (source: *CedSource, k: usize, sweep: *const protocol.Sweep) void = null,
    /// The fake's model cell (megohms, megohms, pF, pA rms), for `--sim ced --test-pulse`.
    fake_cell: [4]f64 = .{ 10, 505, 34, 10 },
    /// What is on the fake's headstage (any thread may set it; `--sim ced` only).
    fake_stage: std.atomic.Value(Stage) = .init(.cell),
    fake_applied: [4]f64 = @splat(-1),
    /// For testing the load: the fake starts without `ADCMEM`.
    fake_unloaded: bool = false,
    /// For tests: the user memory the fake reports, when not what the rig's 1401 has.
    fake_memtop: ?usize = null,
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
            self.region_len = self.wave_len;
            if (self.interactive) self.region_len = interactiveRegion(self.wave_len, self.divider.rate, self.config.wave_s) orelse {
                log.warn("wave_s = {d} of [ced1401] is shorter than one period of the test pulse ({d} ms): the stretch the 1401 plays must hold a whole period", .{ self.config.wave_s, p.period_ms });
                return error.WaveTooShort;
            };
            if (self.interactive) {
                // The durations on offer that this stretch cannot be changed to.
                var buf: [160]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                for (testpulse.durations_ms) |d| {
                    const q = testpulse.periodSamples(2 * d, self.divider.rate, ced1401.max_wave_samples) orelse continue;
                    if (self.region_len % q != 0) w.print(" {d}", .{d}) catch {};
                }
                if (w.buffered().len > 0) log.warn("the stretch DAC 0 plays is {d} points (wave_s = {d} at {d:.0} Hz), which is not a whole number of test pulses of these durations (ms):{s}. They cannot be changed to while sampling; another wave_s or sample_rate of [ced1401] may fit them all", .{ self.region_len, self.config.wave_s, self.divider.rate, w.buffered() });
            }
            // Without `interactive` the stretch is one period, of whichever length.
            self.wave = try self.gpa.alloc(i16, @max(self.region_len, ced1401.max_wave_samples));
            @memset(self.wave, 0);
        }
        errdefer {
            self.gpa.free(self.wave);
            self.wave = &.{};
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
        self.gpa.free(self.wave);
        self.wave = &.{};
        if (self.meter) |*m| m.deinit(self.gpa);
        self.meter = null;
        if (self.family) |*f| f.deinit();
        self.family = null;
        self.dropRun();
    }

    fn openBackend(self: *CedSource) Error!void {
        switch (self.backend) {
            .fake => {
                if (self.fake_open) self.fake.deinit();
                self.fake_open = true;
                self.fake = .{ .clock = self.clock, .signal = .wave, .loaded = !self.fake_unloaded, .memdac_loaded = !self.fake_unloaded, .digtim_loaded = !self.fake_unloaded };
                if (self.fake_memtop) |m| self.fake.memtop = m;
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
        if (self.fake_open) {
            self.fake.deinit();
            self.fake_open = false;
        }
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
        if (self.test_pulse_on) {
            // The waveform, DIGTIM's table and the buffer, one after another: all of it
            // must be memory the 1401 has.
            const memory = ced1401.memoryLayout(self.region_len);
            const end = @as(f64, @floatFromInt(memory.buffer_at)) + buffer_bytes;
            if (end > @as(f64, @floatFromInt(memtop))) {
                log.warn("the 1401 has {d} bytes of memory, and a stretch of {d} points for DAC 0 (wave_s = {d}: {d} bytes) with a buffer of {d} s ({d:.0} bytes) after it needs {d:.0}: make wave_s or buffer_s of [ced1401] smaller", .{
                    memtop, self.region_len, self.config.wave_s, memory.wave.size, self.config.buffer_s, buffer_bytes, end,
                });
                return error.WaveTooLarge;
            }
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
            self.pulse_v = v;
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
    /// period (the step for the first half of each); `v` 0: all zeros. For a start: the
    /// whole of it is then loaded into the 1401.
    fn fillRegion(self: *CedSource, v: i16, points: usize) void {
        for (self.wave[0..self.region_len], 0..) |*w, i| w.* = if (i % points < points / 2) v else 0;
    }

    // --- the memory that plays, kept as it should be ------------------------------------
    //
    // With `interactive` the 1401 plays `region_len` points over and over, in step with
    // the sampling, and what DAC 0 is to give on any sample is a function of that sample
    // (`stimAt`): a protocol's step, the test pulse, or 0 V. `wave` is what the memory
    // holds. `syncStep` makes the memory what it should be for the samples to come, a
    // piece at a time, always ahead of the point being played and behind the last pass
    // over the same points: a point is written only between the fetching of the sample
    // it was last played on and a margin before the sample it is next played on. So a
    // write never lands on a point that is being played, however long the stretch is,
    // and only what differs is written: zeros that stay zeros cost nothing, and a
    // change takes effect a margin from now, not a stretch later.

    /// What DAC 0 is to give on sample `s` (numbered as the stream's samples are), as
    /// things stand: a protocol's step, else the test pulse, else 0.
    fn stimAt(self: *const CedSource, s: i64) i16 {
        if (self.proto) |*run| {
            const d = s - run.start;
            if (d < 0) return 0;
            const interval: i64 = @intCast(run.t.interval);
            const k: usize = @intCast(@divFloor(d, interval));
            if (k >= run.n) return 0;
            const off: usize = @intCast(@mod(d, interval));
            const i = run.plan.segmentAt(k, off) orelse return 0;
            return run.dac[k * run.plan.segs + i];
        }
        if (!self.pulse_playing) return 0;
        const phase: usize = @intCast(@mod(s - self.phase_origin.load(.monotonic), @as(i64, @intCast(self.wave_len))));
        return if (phase < self.wave_len / 2) self.pulse_v else 0;
    }

    /// The point of the memory that plays on sample `s`.
    fn pointOf(self: *const CedSource, s: i64) usize {
        return @intCast(@mod(s - self.phase_origin.load(.monotonic), @as(i64, @intCast(self.region_len))));
    }

    /// What is to be played has changed, from sample `from` on: the memory is looked
    /// through again from there.
    fn resync(self: *CedSource, from: i64) void {
        self.synced_to = @min(self.synced_to, from);
        self.sync_small = true;
    }

    /// Whether the memory differs from what is to be played on any sample of [from, to).
    fn differs(self: *const CedSource, from: i64, to: i64) bool {
        var s = from;
        while (s < to) : (s += 1) {
            if (self.stimAt(s) != self.wave[self.pointOf(s)]) return true;
        }
        return false;
    }

    /// One piece of keeping the memory right: the first stretch of points, of those the
    /// 1401 will play next and whose last playing has been fetched, that differ from
    /// what is to be played on them, written (at most `ced1401.wave_piece` points, each
    /// within the limit, read back). Nothing is sent when nothing differs. Points too
    /// near being played to be written first are left as they are: for the test pulse
    /// they are looked at again a pass later (what plays meanwhile is the old pulse,
    /// for a margin's length); a protocol is not played wrong: its run is stopped
    /// (`late`). An error: the write failed, and the caller stops the waveform.
    fn syncStep(self: *CedSource) Error!void {
        if (!self.interactive or !self.memdac_alive or self.stream == null) return;
        const rate = self.divider.rate;
        const len: i64 = @intCast(self.region_len);
        // Every sample before this one has been taken, and fetched.
        const fetched: i64 = self.next_sample + @as(i64, @intCast(self.staged_len - self.staged_head));
        const target = fetched + len - @as(i64, @intCast(protocol.samples(protocol.settle_ms, rate)));
        if (self.synced_to >= target) return;
        const margin_ms: f64 = if (self.proto != null) protocol.guard_ms else pulse_margin_ms;
        const front = self.sampleNow() + @as(i64, @intCast(protocol.samples(margin_ms, rate)));
        if (self.synced_to < front) {
            if (self.proto != null and self.differs(self.synced_to, @min(front, target))) {
                // A step's edge that can no longer be written before it is played. What
                // the 1401 played meanwhile that was not the protocol's (it goes round
                // its stretch whatever the computer does) is counted, and told of.
                var wrong: i64 = 0;
                var s = self.synced_to;
                const played = @min(front - @as(i64, @intCast(protocol.samples(margin_ms, rate))), target);
                while (s < played) : (s += 1) wrong += @intFromBool(self.stimAt(s) != self.wave[self.pointOf(s)]);
                if (wrong > 0) {
                    log.err("the computer stood still for so long that the 1401 came round its stretch: {d} samples from about sample {d} on were played as the stretch held them, not as the protocol has them", .{ wrong, self.synced_to });
                    self.protocolEvent(self.next_sample, "protocol_failed", "run={d} played_out_of_place samples={d} from_about_sample={d}", .{ self.proto.?.id, wrong, self.synced_to });
                }
                self.endProtocol(.late, true);
                return;
            }
            self.synced_to = front;
            if (front >= target) return;
        }
        var s = self.synced_to;
        while (s < target and self.stimAt(s) == self.wave[self.pointOf(s)]) s += 1;
        self.synced_to = s;
        if (s == target) {
            self.sync_small = false;
            return;
        }
        const at = self.pointOf(s);
        const most: usize = if (self.sync_small) first_piece else ced1401.wave_piece;
        var n: usize = @intCast(@min(@as(i64, @intCast(@min(most, self.region_len - at))), target - s));
        for (self.piece[0..n], 0..) |*v, i| v.* = self.stimAt(s + @as(i64, @intCast(i)));
        // No further than the last point that differs.
        while (n > 1 and self.piece[n - 1] == self.wave[at + n - 1]) n -= 1;
        try self.ced.rewriteWaveform(at, self.piece[0..n]);
        @memcpy(self.wave[at..][0..n], self.piece[0..n]);
        self.synced_to = s + @as(i64, @intCast(n));
        self.sync_small = false;
        self.sync_pieces += 1;
        self.sync_points += n;
    }

    /// `syncStep`, and on an error the waveform stopped (and a protocol with it).
    fn syncOrKill(self: *CedSource) Error!void {
        self.syncStep() catch |e| {
            log.err("writing to the 1401's waveform memory failed ({t}): the waveform is stopped, DAC 0 at 0 V", .{e});
            self.killAfterFailedWrite();
            self.endProtocol(.write_failed, false);
            return e;
        };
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
        // The amplifier's command input is off: a step at the DAC would be no step at
        // the cell, and how large it is at the DAC cannot be said.
        if (cmd.on and !(self.config.test_pulse.?.command_mv_per_v > 0)) return error.BadTestPulse;
        defer {
            self.pulse_changed_sample.store(self.sampleNow(), .release);
            _ = self.pulse_changes.fetchAdd(1, .release);
        }
        const p = &self.config.test_pulse.?;
        // DAC 0 has one user at a time: whatever is asked of the pulse ends a protocol.
        // The kill stops the waveform below; anything else takes the step out of the
        // memory that plays first.
        if (self.proto != null) self.endProtocol(if (!cmd.on) (if (cmd.kill) .kill else .stop) else .test_pulse, !(cmd.kill and !cmd.on));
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
            // Zeros from a margin ahead of the sample being taken; the rest of the
            // stretch follows in `readBlock`, always ahead of where the 1401 plays.
            self.pulse_playing = false;
            self.resync(self.sampleNow());
            try self.syncOrKill();
            return .{ .on = false, .in_place = true };
        }
        const points = testpulse.periodSamples(cmd.period_ms, self.divider.rate, ced1401.max_wave_samples) orelse return error.BadTestPulse;
        const v = try self.ced.dacValue(cmd.amplitude_mv / p.command_mv_per_v * 1000);
        const dac_mv = @as(f64, @floatFromInt(v)) * @as(f64, @floatFromInt(self.ced.dac_range_mv)) / 32768.0;
        var done: types.PulseApplied = .{ .on = true, .amplitude_mv = dac_mv / 1000 * p.command_mv_per_v, .dac_mv = dac_mv, .period_samples = points };
        if (self.pulse_playing and points == self.wave_len and v == self.pulse_v) return done;

        if (self.interactive and self.memdac_alive) {
            if (!self.periodFits(points)) return error.BadTestPulse;
            try self.meterFor(points);
            self.meter.?.settings.negative = v < 0;
            self.wave_len = points;
            self.pulse_dac_mv = dac_mv;
            self.pulse_v = v;
            self.pulse_playing = true;
            // The new pulse from a margin ahead of the sample being taken, on the
            // samples it would have been on had it played from the start; the rest of
            // the stretch follows in `readBlock`, always ahead of where the 1401 plays.
            self.resync(self.sampleNow());
            try self.syncOrKill();
            done.in_place = true;
            return done;
        }
        if (self.interactive and !self.periodFits(points)) return error.BadTestPulse;

        try self.meterFor(points);
        self.meter.?.settings.negative = v < 0;
        self.wave_len = points;
        self.pulse_dac_mv = dac_mv;
        self.pulse_v = v;
        if (!self.interactive) self.region_len = points;
        self.fillRegion(v, points);
        const again = try self.restartTogether();
        done.gap_samples = again.gap;
        done.restarted_at = again.first;
        self.pulse_playing = true;
        return done;
    }

    const Restarted = struct { first: i64, gap: i64 };

    /// Starts the sampling and the waveform (`wave[0..region_len]`, as it stands) together
    /// again, after a kill: the samples not taken meanwhile are passed over in the
    /// numbering. An error leaves nothing sampling: the next `readBlock` says so.
    fn restartTogether(self: *CedSource) Error!Restarted {
        errdefer self.stop() catch {};
        const fetched: i64 = self.next_sample + @as(i64, @intCast(self.staged_len - self.staged_head));
        const first = @max(fetched + 1, self.sampleNow());
        if (self.stream) |*st| st.running = false;
        self.stream = null;
        self.pulse_playing = false;
        self.memdac_alive = false;
        try self.ced.stopOutputs();
        self.stream = try ced1401.startTogether(&self.ced, self.inputs[0..self.nch], self.config.sample_rate, self.wave[0..self.region_len], .{
            .buffer_s = self.config.buffer_s,
            .clock = self.config.clock,
            .upload_ns = &self.upload_ns,
        });
        const now = self.clock.now();
        self.synced_to = first;
        self.sync_small = false;
        // What was fetched and not yet given out is dropped with what was never fetched.
        const gap = first - self.next_sample;
        self.next_sample = first;
        self.phase_origin.store(first, .release);
        self.staged_head = 0;
        self.staged_len = 0;
        self.memdac_alive = true;
        self.last_poll_ns = now;
        self.last_fetch_ns = now;
        return .{ .first = first, .gap = gap };
    }

    /// The memory that plays may hold part of one waveform and part of another: nothing
    /// is left playing.
    fn killAfterFailedWrite(self: *CedSource) void {
        self.pulse_playing = false;
        self.memdac_alive = false;
        self.ced.stopWaveform() catch |e| log.err("stopping the waveform after a failed write failed: {t}", .{e});
    }

    // --- protocols ---------------------------------------------------------------------

    /// A protocol as it is being played.
    const ProtocolRun = struct {
        req: protocol.Request,
        t: protocol.Timing,
        id: u32,
        /// The first sample of the first sweep.
        start: i64,
        /// Each sweep as it is played (`protocol.Plan`), and the DAC's value for each of
        /// its segments, at `k * plan.segs + i`. Both freed when the run ends (`dropRun`).
        plan: protocol.Plan,
        dac: []i16,
        /// Its sweeps.
        n: usize = 0,
        /// Sweeps whose first sample has been fetched.
        begun: usize = 0,

        fn sweeps(self: *const ProtocolRun) usize {
            return self.req.p.sweeps();
        }
        /// The first sample of sweep `k`'s step (a `steps` protocol's).
        fn stepStart(self: *const ProtocolRun, k: usize) i64 {
            return self.start + @as(i64, @intCast(k * self.t.interval + self.t.pre));
        }
        /// The first sample of sweep `k`.
        fn sweepStart(self: *const ProtocolRun, k: usize) i64 {
            return self.start + @as(i64, @intCast(k * self.t.interval));
        }
    };

    /// The run is over: what was made for it is let go.
    fn dropRun(self: *CedSource) void {
        if (self.proto) |*run| {
            run.plan.deinit();
            self.gpa.free(run.dac);
        }
        self.proto = null;
    }

    /// The scales as the amplifier has them now (multiclamp_poll.zig's `Scales`), on the
    /// thread that reads blocks. From here on the current channel's samples are read at
    /// the new scale and a step asked for in mV at the cell is made with the new command
    /// scale; `dac_limit_mv` stays what it is, a limit at the DAC.
    ///
    /// A change of the command scale while the DAC plays would make every step at the
    /// cell another size than was asked for: the output is stopped outright (DAC 0 at
    /// 0 V), and has to be switched on again. A change of the current's scale ends a
    /// protocol that is running (its sweeps would not be one family) and leaves the test
    /// pulse on; its measurement begins again. Each change is a `scale` line for
    /// events.tsv at the sample being taken: a reader scales the samples before it with
    /// the old value and those from it on with the new.
    pub fn setScales(self: *CedSource, cmd: types.ScaleCommand) Error!void {
        const sample = self.sampleNow();
        const v_per_count = @as(f64, @floatFromInt(self.adc_range_mv)) / 1000.0 / 32768.0;
        if (self.test_pulse_on) {
            const p = &self.config.test_pulse.?;
            if (cmd.command_mv_per_v != p.command_mv_per_v) {
                const was = p.command_mv_per_v;
                const playing = self.proto != null or self.pulse_playing;
                if (playing) _ = self.setPulse(.{ .on = false, .kill = true }) catch |e| {
                    // Not stopped: the scale is not taken either, and the caller is told.
                    return e;
                };
                p.command_mv_per_v = cmd.command_mv_per_v;
                if (self.meter) |*m| {
                    if (cmd.command_mv_per_v > 0) m.settings.mv_per_count = v_per_count * cmd.command_mv_per_v;
                    m.reset();
                }
                if (self.backend == .fake and self.fake_open) if (self.fake.loopback) |*l| {
                    if (cmd.command_mv_per_v > 0) l.command_mv_per_v = cmd.command_mv_per_v;
                };
                self.protocolEvent(sample, "scale", "command_mv_per_v={d} was={d} from=amplifier{s}", .{ cmd.command_mv_per_v, was, if (playing) " output_stopped" else "" });
                // The pulse's command channel, where it is the DAC read back in mV at the
                // cell at the config's command scale, follows it too: its own line.
                const cc = &self.config.channels[self.command_index];
                if (self.command_channel_follows == null) self.command_channel_follows = std.mem.eql(u8, cc.units.get(), "mV") and cc.per_volt == was;
                if (self.command_channel_follows.? and cmd.command_mv_per_v > 0 and cc.per_volt != cmd.command_mv_per_v) {
                    const was_cc = cc.per_volt;
                    cc.per_volt = cmd.command_mv_per_v;
                    self.adc[self.command_index].signal_per_volt = cc.per_volt;
                    self.protocolEvent(sample, "scale", "channel={s} per_volt={d} was={d} units=mV from=amplifier", .{ self.adc[self.command_index].name, cc.per_volt, was_cc });
                }
                log.warn("the amplifier's external command sensitivity is {d} mV/V (it was {d}){s}{s}", .{ cmd.command_mv_per_v, was, if (cmd.command_mv_per_v > 0) "" else ": off, and no output is accepted until it is on again", if (playing) ". The output was stopped (DAC 0 at 0 V): a step would have been another size at the cell than was asked for" else "" });
            }
        }
        const index = cmd.channel orelse (if (self.test_pulse_on) self.current_index else return);
        if (index >= self.nch) return;
        const ch = &self.config.channels[index];
        const was_pa = ced_config.paPerVolt(ch) orelse return;
        if (cmd.pa_per_v == was_pa or !(cmd.pa_per_v > 0)) return;
        const ended = self.proto != null;
        if (ended) self.endProtocol(.stop, true);
        ch.per_volt = if (std.mem.eql(u8, ch.units.get(), "nA")) cmd.pa_per_v / 1000 else cmd.pa_per_v;
        self.adc[index].signal_per_volt = ch.per_volt;
        if (self.test_pulse_on and index == self.current_index) {
            if (self.meter) |*m| {
                m.settings.pa_per_count = v_per_count * cmd.pa_per_v;
                m.reset();
            }
            if (self.backend == .fake and self.fake_open) if (self.fake.loopback) |*l| {
                l.pa_per_v = cmd.pa_per_v;
            };
        }
        self.protocolEvent(sample, "scale", "channel={s} per_volt={d} was={d} units={s} from=amplifier{s}", .{ self.adc[index].name, ch.per_volt, if (std.mem.eql(u8, ch.units.get(), "nA")) was_pa / 1000 else was_pa, ch.units.get(), if (ended) " protocol_stopped" else "" });
        log.info("channel \"{s}\": one volt is {d} pA from here on (it was {d}): the amplifier's primary output{s}", .{ self.adc[index].name, cmd.pa_per_v, was_pa, if (ended) ". The protocol that was running was stopped: its sweeps would not have been one family" else "" });
    }

    /// What a protocol is played on here.
    pub fn rig(self: *const CedSource) protocol.Rig {
        return .{
            .sample_rate = self.divider.rate,
            .region_samples = self.region_len,
            .dac_limit_mv = self.config.dac_limit_mv,
            .command_mv_per_v = if (self.config.test_pulse) |p| p.command_mv_per_v else 1,
        };
    }

    fn publishProtocol(self: *CedSource) void {
        self.protocol_status.publish(&self.proto_status);
    }

    fn protocolEvent(self: *CedSource, sample: i64, comptime kind: []const u8, comptime fmt: []const u8, args: anytype) void {
        _ = self.proto_events.push(.init(sample, kind, fmt, args));
    }

    /// The next line for events.tsv a protocol's run has made, if there is one. For the
    /// thread that reads blocks.
    pub fn takeEvent(self: *CedSource) ?events.Event {
        return self.proto_events.pop();
    }

    fn refuseProtocol(self: *CedSource, req: *const protocol.Request, msg: *const protocol.Message) void {
        self.proto_status = .{ .run = self.proto_runs, .state = .refused, .message = msg.* };
        self.publishProtocol();
        self.protocolEvent(self.next_sample, "protocol_failed", "name=\"{s}\" {s}", .{ req.p.name(), msg.get() });
        log.warn("protocol \"{s}\": {s}", .{ req.p.name(), msg.get() });
    }

    /// Plays a protocol: a family of steps on DAC 0, sweep after sweep, while sampling goes
    /// on without a gap. Called on the thread that reads blocks; the run then goes on in
    /// `readBlock`, and is told of in `protocol_status` and in `takeEvent`'s lines.
    ///
    /// Before anything is written: the rig must be able to play it (`protocol.check`),
    /// and every level must pass the driver's own limit (`Ced1401.dacValue`). One level
    /// beyond it refuses the whole protocol, and nothing is written to the 1401.
    ///
    /// How it is played. `MEMDAC` goes on playing the stretch of `region_len` points it
    /// has played since sampling started, in step with the sampling, all zeros between
    /// steps. Sweep k begins at sample `start + k * interval`, and its step is the samples
    /// from `pre` after that: written into the stretch, at the points the 1401 will play
    /// on exactly those samples, once the 1401 has passed those points for the last time
    /// before the step, and no later than `protocol.guard_ms` before it comes to them.
    /// After the step has been played (and `settle_ms` more) it is taken out again, in
    /// the same write as the next sweep's step when that can go in already, well before
    /// the 1401 comes round to it. So no write lands on points that are being played, and
    /// every step is whole and on its samples. A write that could not be begun in time
    /// is not made: the run is stopped (`late`).
    ///
    /// The test pulse and a protocol do not play together: a pulse that is on is switched
    /// off first, and stays off when the run ends. After a kill (F12) nothing plays in
    /// step: sampling and the waveform are started together again first, which costs a
    /// gap (numbered, as for the pulse).
    pub fn runProtocol(self: *CedSource, req: *const protocol.Request) Error!void {
        if (!self.test_pulse_on or !self.interactive) return error.Unsupported;
        if (self.stream == null) return error.NotRunning;
        if (self.proto != null) return error.ProtocolRunning;
        self.proto_runs += 1;
        var msg: protocol.Message = .{};
        const r = self.rig();
        const segments = req.p.kind == .segments;
        const t = protocol.checkAt(&req.p, r, req.holding_mv, &msg) orelse {
            self.refuseProtocol(req, &msg);
            return error.ProtocolRefused;
        };
        var plan = try protocol.Plan.init(self.gpa, &req.p, self.divider.rate, req.holding_mv orelse 0, req.seed);
        // Until the run has them (`self.proto`): then `dropRun` frees them.
        var owned = true;
        errdefer if (owned) plan.deinit();
        const dac = try self.gpa.alloc(i16, plan.n * plan.segs);
        errdefer if (owned) self.gpa.free(dac);
        for (0..plan.n) |k| for (0..plan.segs) |i| {
            const command = plan.command_mv[k * plan.segs + i];
            dac[k * plan.segs + i] = self.ced.dacValue(protocol.commandDacMv(command, r)) catch {
                if (segments) {
                    var lb: [48]u8 = undefined;
                    msg.set("refused: the 1401's driver does not allow sweep {d}, {s} ({d} mV at the cell, {d} mV from the holding, {d:.1} mV at the DAC; dac_limit_mv is {d}). Nothing of this protocol is played", .{ plan.family[k] + 1, protocol.segmentLabel(&lb, &req.p, i), plan.level_mv[k * plan.segs + i], command, protocol.commandDacMv(command, r), self.ced.dac_limit_mv });
                } else msg.set("refused: the 1401's driver does not allow sweep {d} ({d} mV at the cell, {d:.1} mV at the DAC; dac_limit_mv is {d}). Nothing of this protocol is played", .{ k + 1, req.p.levelMv(k), protocol.dacMv(&req.p, r, k), self.ced.dac_limit_mv });
                self.refuseProtocol(req, &msg);
                return error.DacLimit;
            };
        };
        var run: ProtocolRun = .{ .req = req.*, .t = t, .id = self.proto_runs, .start = 0, .n = plan.n, .plan = plan, .dac = dac };
        // Zeros in the stretch, whatever was there: the pulse off; or everything started
        // again, when nothing plays in step any more.
        var gap: i64 = 0;
        const pulse_was_on = self.pulse_playing;
        if (!self.memdac_alive) {
            self.fillRegion(0, self.wave_len);
            gap = (try self.restartTogether()).gap;
        } else if (self.pulse_playing) {
            // The pulse off, from a margin ahead of the sample being taken.
            self.pulse_playing = false;
            self.resync(self.sampleNow());
            try self.syncOrKill();
        }
        // The first sweep begins two guards from now: its step can be written in time
        // however long the time before the step is.
        run.start = self.sampleNow() + @as(i64, @intCast(protocol.samples(2 * protocol.guard_ms, self.divider.rate)));
        if (self.family) |*f| f.deinit();
        self.family = null;
        self.family_told = 0;
        if (self.keep_family) {
            const v_per_count = @as(f64, @floatFromInt(self.adc_range_mv)) / 1000.0 / 32768.0;
            self.family = try protocol.Family.init(self.gpa, &run.plan, t, run.start, .{
                .channels = self.nch,
                .current_index = self.current_index,
                .command_index = self.command_index,
                .pa_per_count = v_per_count * ced_config.paPerVolt(&self.config.channels[self.current_index]).?,
                .mv_per_count = v_per_count * r.command_mv_per_v,
            });
        }
        self.proto = run;
        owned = false;
        // From the first sweep on the memory is to hold the steps. What is nearest is
        // written now (the rest of a pulse that was on taken out, the first step put
        // in); the rest in `readBlock`, as the 1401 passes.
        self.synced_to = @min(self.synced_to, run.start);
        for (0..2) |_| try self.syncOrKill();
        const p = &req.p;
        var gap_buf: [64]u8 = undefined;
        const gap_text = if (gap > 0) std.fmt.bufPrint(&gap_buf, " sampling_restarted gap_samples={d}", .{gap}) catch "" else "";
        if (segments) {
            self.segmentsStartEvents(run.id, run.start, p, &self.proto.?.plan, t, r, pulse_was_on, gap_text);
        } else {
            self.protocolEvent(run.start, "protocol", "start run={d} name=\"{s}\" kind={t} first_mv={d} step_mv={d} count={d} repeats={d} pre_ms={d} step_ms={d} post_ms={d} interval_ms={d}", .{
                run.id, p.name(), p.kind, p.first_mv, p.step_mv, p.count, p.repeats, p.pre_ms, p.step_ms, p.post_ms, p.interval_ms,
            });
            self.protocolEvent(run.start, "protocol", "as_played run={d} sweeps={d} pre_samples={d} step_samples={d} post_samples={d} interval_samples={d} command_mv_per_v={d} dac_limit_mv={d} test_pulse_was={s}{s}", .{
                run.id, p.sweeps(), t.pre, t.step, t.post, t.interval, r.command_mv_per_v, r.dac_limit_mv, if (pulse_was_on) "on" else "off", gap_text,
            });
        }
        // The file as it was read, and whether what is played is what it says: values
        // changed in the window are in the lines above, the file's own in one more.
        self.protocolEvent(run.start, "protocol", "file run={d} sha256={s} edited={s} path={s}", .{ run.id, &std.fmt.bytesToHex(req.sha256, .lower), if (req.edited) "yes" else "no", req.path() });
        if (req.edited and !segments) {
            const f = &req.file_p;
            self.protocolEvent(run.start, "protocol", "file_values run={d} first_mv={d} step_mv={d} count={d} repeats={d} pre_ms={d} step_ms={d} post_ms={d} interval_ms={d}", .{
                run.id, f.first_mv, f.step_mv, f.count, f.repeats, f.pre_ms, f.step_ms, f.post_ms, f.interval_ms,
            });
        }
        self.proto_status = .{ .run = run.id, .state = .running, .start = run.start, .timing = t, .sweeps = @intCast(p.sweeps()) };
        self.publishProtocol();
        log.info("protocol \"{s}\": {d} sweeps from sample {d}, one every {d} samples", .{ p.name(), p.sweeps(), run.start, t.interval });
    }

    /// A `segments` run's first lines: what the file says (`start`, and a `segment` line
    /// for each, as it is written there), and how it is played (`as_played`: from which
    /// holding, in which order, in samples).
    fn segmentsStartEvents(self: *CedSource, id: u32, at: i64, p: *const protocol.Protocol, plan: *const protocol.Plan, t: protocol.Timing, r: protocol.Rig, pulse_was_on: bool, gap_text: []const u8) void {
        self.protocolEvent(at, "protocol", "start run={d} name=\"{s}\" kind=segments holding_mv={d} sweeps={d} repeats={d} interval_ms={d} order={s} segments={d}", .{
            id, p.name(), p.holding_mv, p.count, p.repeats, p.interval_ms, if (p.order == .shuffled) "shuffled" else "in_order", p.n_segments,
        });
        for (p.segs(), 0..) |*sg, i| {
            var e: events.Event = .{ .sample = at };
            @memcpy(e.kind_buf[0.."protocol".len], "protocol");
            e.kind_len = "protocol".len;
            var w: Io.Writer = .fixed(&e.text_buf);
            w.print("segment run={d} segment={d} name=\"{s}\" level_mv=", .{ id, i + 1, sg.name() }) catch {};
            if (sg.hold) w.writeAll("hold") catch {} else protocol.writeValues(&w, p, sg.level);
            w.writeAll(" duration_ms=") catch {};
            protocol.writeValues(&w, p, sg.duration);
            e.text_len = @intCast(w.buffered().len);
            _ = self.proto_events.push(e);
        }
        self.protocolEvent(at, "protocol", "as_played run={d} sweeps={d} family_sweeps={d} amplifier_holding_mv={d} holding_as_file={s} seed={d} sweep_samples={d} interval_samples={d} command_mv_per_v={d} dac_limit_mv={d} test_pulse_was={s}{s}", .{
            id,                                plan.n,   p.count, protocol.roundTo(plan.holding_mv, 3), if (protocol.holdingIsFiles(p, plan.holding_mv)) "yes" else "no", plan.seed, t.sweep(), t.interval, r.command_mv_per_v, r.dac_limit_mv,
            if (pulse_was_on) "on" else "off", gap_text,
        });
    }

    /// A `segments` sweep's line, at its first sample: which of the family's sweeps it is
    /// (from 1), and each segment's level at the cell and duration as played (ms from
    /// the samples), in the order of the segments.
    fn segmentsSweepEvent(self: *CedSource, run: *const ProtocolRun, k: usize) void {
        const plan = &run.plan;
        var e: events.Event = .{ .sample = run.sweepStart(k) };
        @memcpy(e.kind_buf[0.."protocol".len], "protocol");
        e.kind_len = "protocol".len;
        var w: Io.Writer = .fixed(&e.text_buf);
        w.print("sweep run={d} sweep={d} of={d} family_sweep={d} levels_mv=", .{ run.id, k + 1, run.n, plan.family[k] + 1 }) catch {};
        const at = k * plan.segs;
        for (0..plan.segs) |i| w.print("{s}{d}", .{ if (i > 0) "," else "", protocol.roundTo(plan.level_mv[at + i], 3) }) catch {};
        w.writeAll(" durations_ms=") catch {};
        const ms_per_sample = 1000 / self.divider.rate;
        for (0..plan.segs) |i| w.print("{s}{d}", .{ if (i > 0) "," else "", protocol.roundTo(@as(f64, @floatFromInt(plan.len[at + i])) * ms_per_sample, 3) }) catch {};
        w.print(" sweep_sample={d}", .{run.sweepStart(k)}) catch {};
        e.text_len = @intCast(w.buffered().len);
        _ = self.proto_events.push(e);
    }

    /// The Protocol section's Stop: the step is taken out of the memory that plays (the
    /// 1401 goes on playing zeros, in step), and the run is over. Nothing if none runs.
    pub fn stopProtocol(self: *CedSource) void {
        self.endProtocol(.stop, true);
    }

    /// Ends a run before its last sweep. `write`: what is left of its steps is taken out
    /// of the memory that plays, from a margin ahead of the sample being taken (not when
    /// the waveform is being stopped outright, or sampling has ended).
    fn endProtocol(self: *CedSource, reason: protocol.StopReason, write: bool) void {
        const run = &(self.proto orelse return);
        // Where the stop takes effect: nothing before this sample is changed.
        const in_place = write and self.interactive and self.memdac_alive and self.stream != null;
        const now = self.sampleNow() + (if (in_place) @as(i64, @intCast(protocol.samples(pulse_margin_ms, self.divider.rate))) else 0);
        const n = run.n;
        var completed: usize = 0;
        while (completed < run.begun and now >= run.start + @as(i64, @intCast(completed * run.t.interval + run.t.sweep()))) completed += 1;
        // The line is at the sample the reader has come to, as the lines of the pulse's
        // changes are; where the stop took effect, by the host's clock, is in its text.
        if (run.begun == 0) {
            self.protocolEvent(self.next_sample, "protocol", "stopped before sweep 1 of {d} run={d} reason={t} sweeps_completed=0 about_sample={d}", .{ n, run.id, reason, now });
        } else self.protocolEvent(self.next_sample, "protocol", "stopped at sweep {d} of {d} run={d} reason={t} sweeps_completed={d} about_sample={d}", .{ run.begun, n, run.id, reason, completed, now });
        log.info("protocol \"{s}\" stopped at sweep {d} of {d}: {s}", .{ run.req.p.name(), run.begun, n, reason.words() });
        self.proto_status.state = .stopped;
        self.proto_status.reason = reason;
        self.proto_status.begun = @intCast(run.begun);
        self.proto_status.ended = now;
        self.publishProtocol();
        if (self.family) |*f| f.stopAt(now);
        self.dropRun();
        if (in_place) {
            // With no run there is nothing to play but 0 V (the pulse is off).
            self.resync(self.sampleNow());
            self.syncStep() catch |e| {
                log.err("taking the protocol's step out of the 1401's memory failed ({t}): the waveform is stopped", .{e});
                self.killAfterFailedWrite();
            };
        }
    }

    /// A run's part after a fetch: the sweeps that have begun are told of, and the run
    /// ends after its last sweep. (Its steps are written by `syncStep`.)
    fn protocolTick(self: *CedSource) void {
        const run = &(self.proto orelse return);
        const n = run.n;
        // Every sample before this one has been taken, and fetched.
        const fetched: i64 = self.next_sample + @as(i64, @intCast(self.staged_len - self.staged_head));

        while (run.begun < n and fetched > run.start + @as(i64, @intCast(run.begun * run.t.interval))) {
            const k = run.begun;
            if (run.req.p.kind == .segments) {
                self.segmentsSweepEvent(run, k);
            } else {
                const v = run.dac[k * run.plan.segs + 1];
                const dac_mv = @as(f64, @floatFromInt(v)) * @as(f64, @floatFromInt(self.ced.dac_range_mv)) / 32768.0;
                self.protocolEvent(run.sweepStart(k), "protocol", "sweep run={d} sweep={d} of={d} level_mv={d} dac_mv={d:.3} step_sample={d}", .{ run.id, k + 1, n, run.req.p.levelMv(k), dac_mv, run.stepStart(k) });
            }
            run.begun += 1;
            self.proto_status.begun = @intCast(run.begun);
            self.publishProtocol();
        }

        const end = run.start + @as(i64, @intCast((n - 1) * run.t.interval + run.t.sweep()));
        if (fetched >= end) {
            self.protocolEvent(end, "protocol", "completed run={d} sweeps={d}", .{ run.id, n });
            log.info("protocol \"{s}\" completed: {d} sweeps", .{ run.req.p.name(), n });
            self.proto_status.state = .completed;
            self.proto_status.ended = end;
            self.publishProtocol();
            // What is to be played after it is 0 V, as it was after its last step.
            self.dropRun();
        }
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
            self.fillRegion(if (self.interactive) 0 else self.pulse_v, self.wave_len);
            self.synced_to = 0;
            self.sync_small = false;
            self.sync_pieces = 0;
            self.sync_points = 0;
            self.stream = try ced1401.startTogether(&self.ced, self.inputs[0..self.nch], self.config.sample_rate, self.wave[0..self.region_len], .{
                .buffer_s = self.config.buffer_s,
                .clock = self.config.clock,
                .upload_ns = &self.upload_ns,
            });
            log.info("the stretch DAC 0 plays: {d} points ({d:.2} s), written and read back in {d:.1} ms", .{ self.region_len, @as(f64, @floatFromInt(self.region_len)) / self.divider.rate, @as(f64, @floatFromInt(self.upload_ns)) / 1e6 });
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
        self.endProtocol(.sampling_ended, false);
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
        // The memory that plays, kept as it should be: a piece each call, between the
        // fetches. A failed write stopped the waveform; sampling goes on.
        self.syncOrKill() catch {};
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
                self.protocolTick();
                // A failed write stopped the waveform; sampling goes on.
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
        if (self.family) |*f| {
            if (f.feed(blk.first_sample, blk.data[0 .. n * self.nch]) > 0) {
                while (self.family_told < f.sweeps.len and (f.sweeps[self.family_told].measured or f.sweeps[self.family_told].broken)) : (self.family_told += 1) {
                    if (self.on_sweep) |tell| tell(self, self.family_told, &f.sweeps[self.family_told]);
                }
            }
        }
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
    memtop: ?usize = null,
    period_ms: ?f64 = null,
    wave_s: f64 = 4.0,
    buffer_s: f64 = 1,
    sample_rate: f64 = 20_000,

    var current: ?*PulseRig = null;

    fn init(self: *PulseRig, limit_mv: u32) !void {
        var config: ced_config.Config = .{ .sample_rate = self.sample_rate, .buffer_s = self.buffer_s, .wave_s = self.wave_s, .dac_limit_mv = limit_mv };
        config.setPlainChannels(2);
        std.debug.assert(config.channels[0].name.set("Im1") and config.channels[0].units.set("pA"));
        config.channels[0].per_volt = 2000;
        std.debug.assert(config.channels[1].name.set("Vcmd1"));
        var pulse: ced_config.TestPulse = .{ .command_mv_per_v = 20 };
        std.debug.assert(pulse.current.set("Im1") and pulse.command.set("Vcmd1"));
        if (self.period_ms) |ms| pulse.period_ms = ms;
        config.test_pulse = pulse;
        self.source = .{ .gpa = testing.allocator, .io = testing.io, .config = config, .backend = .fake, .clock = self.clock.clock(), .test_pulse_on = true, .on_window = got, .interactive = self.interactive, .fake_memtop = self.memtop };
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
    try testing.expectEqual(1638, src.pulse_v);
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
    // 4 s, the config's wave_s as it is without a word: every period offered at 20 kHz
    // divides it.
    try testing.expectEqual(80_000, src.region_len);
    try src.start(&rig.health);
    try testing.expectEqualStrings("MEMDAC,I,2,0,160000,0,0,CT,2,25", src.fake.lastMemdac());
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

    // On: 5 mV, 20 ms. What was there plays for the margin (10 ms) after the sample
    // being taken, which is up to a fetch (some 20 ms) ahead of what has been read:
    // from 700 samples after the last one read, at the latest, every sample is the new
    // pulse's. The first piece is written at once, the rest as the blocks are read.
    var done = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expect(done.on and done.in_place and done.restarted_at == null and done.gap_samples == 0);
    try testing.expectEqual(uploads + 1, src.fake.to1401s);
    try testing.expect(src.recordInfo().test_pulse.?.playing);
    try run.read(6000, 700, 1638, 400);
    try testing.expect(src.fake.to1401s > uploads + 4);
    // The same again: nothing written by it.
    const same = src.fake.to1401s;
    done = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expectEqual(same, src.fake.to1401s);
    // 2 mV; then 10 ms; then 100 ms and 6 mV: each in step with the start of sampling.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 20 })).in_place);
    try run.read(3000, 700, 655, 400);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 10 })).in_place);
    try run.read(3000, 700, 655, 200);
    done = try src.setPulse(.{ .on = true, .amplitude_mv = 6, .period_ms = 100 });
    try testing.expectEqual(2000, done.period_samples);
    try run.read(9000, 700, 1966, 2000);
    // Beyond the limit, or a period that does not divide the stretch played (21 ms), or
    // cannot be played at all: refused, nothing written, the pulse as it was.
    const before = src.fake.to1401s;
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = 7, .period_ms = 20 }));
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 21 }));
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 2 }));
    try run.read(4000, 0, 1966, 2000);
    // (What is written meanwhile is the rest of the stretch for the pulse as it is.)
    _ = before;
    // Off: zeros written; on again: still in step.
    done = try src.setPulse(.{ .on = false });
    try testing.expect(!done.on and done.in_place and !done.killed);
    try run.read(6000, 700, 0, 400);
    try testing.expect((try src.setPulse(.{ .on = false })).in_place);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    try run.read(3000, 700, 1638, 400);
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

test "scales that follow the amplifier: a gain of 5 is a line at its sample, the window being measured is let go, the counts are five times and the resistance the same; 100 mV/V stops the pulse and makes 5 mV 50 mV at the DAC; off refuses any output" {
    var rig: PulseRig = .{ .interactive = true };
    try rig.init(500);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try src.start(&rig.health);
    _ = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    const Read = struct {
        /// Reads `frames` more, and gives the current channel's least and greatest count.
        fn read(s: *CedSource, b: *Block, frames: i64) ![2]i16 {
            var n: i64 = 0;
            var lo: i16 = std.math.maxInt(i16);
            var hi: i16 = std.math.minInt(i16);
            while (n < frames) {
                try s.readBlock(b);
                for (0..b.len) |i| {
                    lo = @min(lo, b.data[2 * i]);
                    hi = @max(hi, b.data[2 * i]);
                }
                n += @intCast(b.len);
            }
            return .{ lo, hi };
        }
    };
    _ = try Read.read(src, &blk, 4000);
    const before = try Read.read(src, &blk, 30_000);
    const windows_before = rig.n;
    try testing.expect(windows_before >= 2);
    while (src.takeEvent()) |_| {}
    // The gain turned 1 -> 5: 400 pA a volt from here on.
    const at = src.sampleNow();
    try src.setScales(.{ .pa_per_v = 400, .command_mv_per_v = 20, .channel = 0 });
    const ev = src.takeEvent().?;
    try testing.expectEqualStrings("scale", ev.kind());
    try testing.expectEqualStrings("channel=Im1 per_volt=400 was=2000 units=pA from=amplifier", ev.text());
    try testing.expectEqual(at, ev.sample);
    try testing.expectEqual(null, src.takeEvent());
    try testing.expectEqual(400.0, src.layout().adc_channels[0].signal_per_volt);
    // The pulses being averaged were let go: the next window is 25 whole pulses at the new scale.
    try testing.expectEqual(0, src.meter.?.windows);
    const after = try Read.read(src, &blk, 30_000);
    try testing.expect(rig.n > windows_before);
    // The same cell, the current five times the counts.
    const ratio = @as(f64, @floatFromInt(@as(i32, after[1]) - after[0])) / @as(f64, @floatFromInt(@as(i32, before[1]) - before[0]));
    try testing.expectApproxEqRel(5.0, ratio, 0.1);
    for (rig.windows[windows_before..rig.n]) |r| {
        try testing.expect(r.ok);
        try testing.expectApproxEqRel(515.0, r.resistance_mohm, 0.15);
    }
    // The same scale again: nothing.
    try src.setScales(.{ .pa_per_v = 400, .command_mv_per_v = 20, .channel = 0 });
    try testing.expectEqual(null, src.takeEvent());

    // 100 mV/V at the command input while the pulse plays: the output is stopped (DAC 0
    // at 0 V); dac_limit_mv stays 500, which is now 50 mV at the cell. The command
    // channel, in mV at the cell, follows.
    std.debug.assert(src.config.channels[1].units.set("mV"));
    src.config.channels[1].per_volt = 20;
    src.adc[1].signal_per_volt = 20;
    try src.setScales(.{ .pa_per_v = 400, .command_mv_per_v = 100, .channel = 0 });
    try testing.expect(!src.pulse_playing and !src.memdac_alive);
    try testing.expectEqual(0, src.fake.dacAt(rig.clock.now_ns));
    var e = src.takeEvent().?;
    while (!std.mem.eql(u8, e.kind(), "scale")) e = src.takeEvent().?;
    try testing.expectEqualStrings("command_mv_per_v=100 was=20 from=amplifier output_stopped", e.text());
    e = src.takeEvent().?;
    try testing.expectEqualStrings("channel=Vcmd1 per_volt=100 was=20 units=mV from=amplifier", e.text());
    try testing.expectEqual(100.0, src.layout().adc_channels[1].signal_per_volt);
    try testing.expectEqual(500, src.rig().dac_limit_mv);
    try testing.expectEqual(100.0, src.rig().command_mv_per_v);
    rig.clock.now_ns += 3 * std.time.ns_per_ms;
    const done = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expectApproxEqAbs(50.0, done.dac_mv, 0.2);
    try testing.expectApproxEqAbs(5.0, done.amplitude_mv, 0.01);
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = 51, .period_ms = 20 }));
    // Off: no output is accepted, of the pulse or of a protocol. The command channel
    // keeps its scale until the input is on again.
    try src.setScales(.{ .pa_per_v = 400, .command_mv_per_v = 0, .channel = 0 });
    try testing.expectEqual(100.0, src.layout().adc_channels[1].signal_per_volt);
    try testing.expect(!src.pulse_playing);
    try testing.expectError(error.BadTestPulse, src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 }));
    var p: protocol.Protocol = .{};
    var msg: protocol.Message = .{};
    try testing.expectEqual(null, protocol.check(&p, src.rig(), &msg));
    try testing.expect(std.mem.indexOf(u8, msg.get(), "external command input is off") != null);
    // On again at 20 mV/V: the command channel with it.
    while (src.takeEvent()) |_| {}
    try src.setScales(.{ .pa_per_v = 400, .command_mv_per_v = 20, .channel = 0 });
    try testing.expectEqualStrings("command_mv_per_v=20 was=0 from=amplifier", src.takeEvent().?.text());
    try testing.expectEqualStrings("channel=Vcmd1 per_volt=20 was=100 units=mV from=amplifier", src.takeEvent().?.text());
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
        try testing.expect((src.pulse_v < 0) == (mv < 0) and src.pulse_v != 0);
        try testing.expect(src.ced.withinLimit(src.pulse_v));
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
    const was = src.pulse_v;
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = 11, .period_ms = 20 }));
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = -11, .period_ms = 20 }));
    try testing.expectError(error.DacLimit, src.setPulse(.{ .on = true, .amplitude_mv = -10.02, .period_ms = 20 }));
    try testing.expectEqual(before, src.fake.to1401s);
    try testing.expectEqual(was, src.pulse_v);
    try testing.expectApproxEqAbs(10.0, src.recordInfo().test_pulse.?.amplitude_mv, 0.003);
    // -10 again, a duration change at it, off: all in place; nothing ever beyond 500 mV
    // (3276 counts of a 5 V DAC), and nothing started again.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = -10, .period_ms = 20 })).in_place);
    try testing.expectEqual(-3276, src.pulse_v);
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

/// A display's source on the fake 1401 and its model cell, playing protocols: the command
/// channel of every sample read, and the lines for events.tsv.
const ProtocolRig = struct {
    rig: PulseRig = .{ .interactive = true },
    blk: Block = undefined,
    /// The command channel, sample `base + i` at `cmd[i]`; `have[i]`: it was read.
    cmd: []i16 = &.{},
    have: []bool = &.{},
    next: i64 = 0,
    events: [64]events.Event = undefined,
    n_events: usize = 0,

    const seconds = 40;

    fn init(self: *ProtocolRig) !void {
        try self.rig.init(500);
        self.rig.source.keep_family = true;
        self.rig.source.on_window = null;
        self.blk = try Block.init(testing.allocator, 2, 64);
        self.cmd = try testing.allocator.alloc(i16, seconds * 20_000);
        self.have = try testing.allocator.alloc(bool, seconds * 20_000);
        @memset(self.have, false);
        try self.rig.source.start(&self.rig.health);
    }

    fn deinit(self: *ProtocolRig) void {
        self.rig.source.close();
        self.blk.deinit(testing.allocator);
        testing.allocator.free(self.cmd);
        testing.allocator.free(self.have);
    }

    fn request(text: []const u8) !protocol.Request {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var msg: protocol.Message = .{};
        var req: protocol.Request = .{ .p = try protocol.parse(arena_state.allocator(), text, "test", &msg) };
        const path = "/somewhere/protocols/test.toml";
        @memcpy(req.path_buf[0..path.len], path);
        req.path_len = path.len;
        std.crypto.hash.sha2.Sha256.hash(text, &req.sha256, .{});
        return req;
    }

    /// One block more, as the acquisition thread reads it.
    fn readOne(self: *ProtocolRig) !void {
        const src = &self.rig.source;
        try src.readBlock(&self.blk);
        if (self.blk.first_sample != self.next) try testing.expect(self.blk.first_sample > self.next);
        for (0..self.blk.len) |i| {
            const at: usize = @intCast(self.blk.first_sample + @as(i64, @intCast(i)));
            self.cmd[at] = self.blk.data[2 * i + 1];
            self.have[at] = true;
        }
        self.next = self.blk.first_sample + @as(i64, @intCast(self.blk.len));
        while (src.takeEvent()) |e| {
            self.events[self.n_events] = e;
            self.n_events += 1;
        }
    }

    fn readTo(self: *ProtocolRig, sample: i64) !void {
        while (self.next < sample) try self.readOne();
    }

    /// Reads until the run is no longer running.
    fn readOut(self: *ProtocolRig) !void {
        while (self.rig.source.proto != null) try self.readOne();
    }

    /// The events whose text begins with `word`.
    fn count(self: *const ProtocolRig, word: []const u8) usize {
        var n: usize = 0;
        for (self.events[0..self.n_events]) |*e| n += @intFromBool(std.mem.startsWith(u8, e.text(), word));
        return n;
    }

    fn event(self: *const ProtocolRig, word: []const u8, which: usize) ?*const events.Event {
        var n: usize = 0;
        for (self.events[0..self.n_events]) |*e| {
            if (!std.mem.startsWith(u8, e.text(), word)) continue;
            if (n == which) return e;
            n += 1;
        }
        return null;
    }

    /// Every sample read from `from` to `to` is what the protocol `p`, begun at `start`,
    /// plays there for its first `sweeps` sweeps, and 0 everywhere else.
    fn expectPlayed(self: *const ProtocolRig, p: *const protocol.Protocol, t: protocol.Timing, start: i64, sweeps: usize, from: i64, to: i64) !void {
        var s = from;
        while (s < to) : (s += 1) {
            if (!self.have[@intCast(s)]) continue;
            var want: i16 = 0;
            const d = s - start;
            if (d >= 0) {
                const k: usize = @intCast(@divFloor(d, @as(i64, @intCast(t.interval))));
                const off: usize = @intCast(@mod(d, @as(i64, @intCast(t.interval))));
                if (k < sweeps and off >= t.pre and off < t.pre + t.step) want = try self.rig.source.ced.dacValue(p.levelMv(k) * 50);
            }
            if (want != self.cmd[@intCast(s)]) {
                std.debug.print("sample {d} ({d} after the run's start): {d}, and {d} was to be played\n", .{ s, d, self.cmd[@intCast(s)], want });
                return error.TestUnexpectedResult;
            }
        }
    }
};

test "a protocol on the fake 1401: every sweep begins exactly one interval after the last, every step is whole and on its samples, and each is a line for events.tsv" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try r.readTo(3000);
    // The test pulse is on when the protocol is asked for.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    try r.readTo(9000);
    const starts = src.fake.memdac_starts;
    const kills = src.fake.memdac_kills;

    const req = try ProtocolRig.request(protocol.example);
    try src.runProtocol(&req);
    try testing.expect(!src.pulse_playing);
    var st: protocol.Status = .{};
    var seen: u32 = 0;
    try testing.expect(src.protocol_status.read(&st, &seen));
    try testing.expectEqual(protocol.State.running, st.state);
    try testing.expectEqual(1, st.run);
    try testing.expectEqual(11, st.sweeps);
    const t = st.timing;
    try testing.expectEqual(protocol.Timing{ .pre = 400, .step = 2000, .post = 1600, .interval = 10_000 }, t);
    // The first sweep is a tenth of a second ahead, about.
    try testing.expect(st.start > r.next and st.start < r.next + 4000);
    // A second while one runs is refused, and changes nothing.
    try testing.expectError(error.ProtocolRunning, src.runProtocol(&req));

    try r.readOut();
    try r.readTo(r.next + 6000);
    try testing.expect(src.protocol_status.read(&st, &seen));
    try testing.expectEqual(protocol.State.completed, st.state);
    try testing.expectEqual(11, st.begun);
    try testing.expectEqual(st.start + 10 * 10_000 + 4000, st.ended);

    // The command channel: from the run's start to the end of what was read, the eleven
    // steps on exactly their samples, each of its level, and 0 V everywhere else. The
    // pulse that was on is off, and stays off.
    try r.expectPlayed(&req.p, t, st.start, 11, st.start, r.next);
    try testing.expectEqual(0, src.fake.dacAt(r.rig.clock.now_ns));
    try testing.expect(!src.pulse_playing and src.memdac_alive);
    // Nothing was started again or stopped, and nothing beyond the limit was written.
    try testing.expectEqual(starts, src.fake.memdac_starts);
    try testing.expectEqual(kills, src.fake.memdac_kills);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expect(src.fake.dac_peak == 0);

    // The lines: the start (the protocol as its file has it), as it was played, the file,
    // a line a sweep at its first sample, and the end.
    const start = r.event("start", 0).?;
    try testing.expectEqual(st.start, start.sample);
    try testing.expectEqualStrings("protocol", start.kind());
    try testing.expectEqualStrings("start run=1 name=\"IV steps\" kind=steps first_mv=-10 step_mv=2 count=11 repeats=1 pre_ms=20 step_ms=100 post_ms=80 interval_ms=500", start.text());
    try testing.expectEqualStrings("as_played run=1 sweeps=11 pre_samples=400 step_samples=2000 post_samples=1600 interval_samples=10000 command_mv_per_v=20 dac_limit_mv=500 test_pulse_was=on", r.event("as_played", 0).?.text());
    const file = r.event("file", 0).?;
    try testing.expectEqualStrings("/somewhere/protocols/test.toml", protocol.value(file.text(), "path").?);
    try testing.expectEqualStrings(&std.fmt.bytesToHex(req.sha256, .lower), protocol.value(file.text(), "sha256").?);
    // Played as the file has it: said so, and no second set of values.
    try testing.expectEqualStrings("no", protocol.value(file.text(), "edited").?);
    try testing.expect(r.event("file_values", 0) == null);
    try testing.expectEqual(11, r.count("sweep "));
    for (0..11) |k| {
        const e = r.event("sweep ", k).?;
        try testing.expectEqual(st.start + @as(i64, @intCast(k * 10_000)), e.sample);
        var want_buf: [64]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{d}", .{k + 1}), protocol.value(e.text(), "sweep").?);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{d}", .{req.p.levelMv(k)}), protocol.value(e.text(), "level_mv").?);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "{d}", .{e.sample + 400}), protocol.value(e.text(), "step_sample").?);
    }
    const done = r.event("completed", 0).?;
    try testing.expectEqualStrings("completed run=1 sweeps=11", done.text());
    try testing.expectEqual(st.ended, done.sample);
    try testing.expectEqual(0, r.count("stopped"));

    // The source's own family (for dimna-headless): every sweep measured on the fake's
    // model cell (10 megohms into 505), and the slope of the line through them.
    const fam = &src.family.?;
    try testing.expectEqual(11, fam.measuredCount());
    try testing.expectEqual(11, src.family_told);
    for (fam.sweeps, 0..) |sw, k| try testing.expectApproxEqAbs(req.p.levelMv(k), sw.step_mv, 0.01);
    try testing.expectApproxEqRel(515.0, fam.fit().?.mohm.?, 0.03);
}

test "a protocol whose values were changed in the window: the lines hold what was played, say it was edited, and give the file's own values; the hash is the file's" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try r.readTo(3000);
    var req = try ProtocolRig.request(protocol.example);
    const sha = req.sha256;
    req.file_p = req.p;
    req.edited = true;
    req.p.first_mv = -6;
    req.p.count = 5;
    req.p.step_ms = 200;
    req.p.interval_ms = 1000;
    try src.runProtocol(&req);
    var st: protocol.Status = .{};
    var seen: u32 = 0;
    try testing.expect(src.protocol_status.read(&st, &seen));
    try testing.expectEqual(5, st.sweeps);
    try testing.expectEqual(protocol.Timing{ .pre = 400, .step = 4000, .post = 1600, .interval = 20_000 }, st.timing);
    try r.readTo(st.start + 5 * 20_000 + 4000);
    try r.expectPlayed(&req.p, st.timing, st.start, 5, st.start, r.next);
    try testing.expectEqualStrings("start run=1 name=\"IV steps\" kind=steps first_mv=-6 step_mv=2 count=5 repeats=1 pre_ms=20 step_ms=200 post_ms=80 interval_ms=1000", r.event("start", 0).?.text());
    const file = r.event("file ", 0).?;
    try testing.expectEqualStrings("yes", protocol.value(file.text(), "edited").?);
    try testing.expectEqualStrings(&std.fmt.bytesToHex(sha, .lower), protocol.value(file.text(), "sha256").?);
    try testing.expectEqualStrings("/somewhere/protocols/test.toml", protocol.value(file.text(), "path").?);
    try testing.expectEqualStrings("file_values run=1 first_mv=-10 step_mv=2 count=11 repeats=1 pre_ms=20 step_ms=100 post_ms=80 interval_ms=500", r.event("file_values", 0).?.text());
    // A value beyond the limit is refused whoever changed it: nothing is played.
    try r.readTo(r.next + 20_000);
    req.p.first_mv = -12;
    try testing.expectError(error.ProtocolRefused, src.runProtocol(&req));
    try testing.expectEqual(0, src.fake.forbidden);
}

test "a protocol whose sweeps are further apart than the stretch that plays, and one as quick as may be: the steps are on their samples all the same" {
    for ([_][]const u8{
        // A second apart: longer than the 800 ms that play, so a step is taken out in one
        // write and the next put in by another. Its times make the steps fall across
        // the stretch's end in some sweeps.
        "kind = \"steps\"\nfirst_mv = 8\nstep_mv = -4\ncount = 5\npre_ms = 330\nstep_ms = 150\npost_ms = 100\ninterval_ms = 1000\n",
        // The longest step, and the shortest interval for it.
        "kind = \"steps\"\nfirst_mv = -3\nstep_mv = 3\ncount = 3\npre_ms = 100\nstep_ms = 650\npost_ms = 50\ninterval_ms = 800\n",
        // The shortest interval for a short step, twice over.
        "kind = \"steps\"\nfirst_mv = -10\nstep_mv = 5\ncount = 5\npre_ms = 10\nstep_ms = 50\ninterval_ms = 200\nrepeats = 2\n",
    }) |text| {
        var r: ProtocolRig = .{};
        try r.init();
        defer r.deinit();
        const src = &r.rig.source;
        try r.readTo(5000);
        const req = try ProtocolRig.request(text);
        try src.runProtocol(&req);
        const st = src.proto_status;
        try r.readOut();
        try r.readTo(r.next + 20_000);
        try testing.expectEqual(protocol.State.completed, src.proto_status.state);
        try r.expectPlayed(&req.p, st.timing, st.start, req.p.sweeps(), 0, r.next);
        try testing.expectEqual(req.p.sweeps(), r.count("sweep "));
        try testing.expectEqual(1, r.count("completed"));
        try testing.expectEqual(req.p.sweeps(), src.family.?.measuredCount());
    }
}

test "a protocol with a level beyond the limit is refused whole, and nothing is written to the 1401" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try r.readTo(4000);
    const uploads = src.fake.to1401s;
    const commands = src.fake.commands;

    // -9 to +11 mV: ten levels are within the 10 mV the limit allows at the cell.
    const text = try std.mem.replaceOwned(u8, testing.allocator, protocol.example, "first_mv = -10", "first_mv = -9");
    defer testing.allocator.free(text);
    const req = try ProtocolRig.request(text);
    try testing.expectError(error.ProtocolRefused, src.runProtocol(&req));
    try testing.expectEqual(uploads, src.fake.to1401s);
    try testing.expectEqual(commands, src.fake.commands);
    try testing.expect(src.proto == null);
    var st: protocol.Status = .{};
    var seen: u32 = 0;
    try testing.expect(src.protocol_status.read(&st, &seen));
    try testing.expectEqual(protocol.State.refused, st.state);
    try testing.expect(std.mem.indexOf(u8, st.message.get(), "refused: sweep 11 is +11 mV at the cell (550.0 mV at the DAC). dac_limit_mv = 500 at 20 mV/V allows -10 to +10 mV at the cell") != null);
    try r.readOne();
    const failed = r.event("name=", 0).?;
    try testing.expectEqualStrings("protocol_failed", failed.kind());
    try testing.expect(std.mem.indexOf(u8, failed.text(), "sweep 11 is +11 mV") != null);

    // Were the check before the driver ever wrong (here: told of a limit that is not the
    // driver's), the driver's own limit refuses the level, again before any write.
    src.config.dac_limit_mv = 600;
    try testing.expectError(error.DacLimit, src.runProtocol(&req));
    try testing.expectEqual(uploads, src.fake.to1401s);
    try testing.expectEqual(commands, src.fake.commands);
    try testing.expect(std.mem.indexOf(u8, src.proto_status.message.get(), "the 1401's driver does not allow sweep 11") != null);
    src.config.dac_limit_mv = 500;

    // Sampling went on, and the command stayed at 0 V throughout.
    try r.readTo(r.next + 20_000);
    try r.expectPlayed(&req.p, .{ .pre = 400, .step = 2000, .post = 1600, .interval = 10_000 }, 0, 0, 0, r.next);
    try testing.expectEqual(0, src.fake.dac_peak);
    // A protocol the rig's memory cannot play is refused the same way.
    const long = try ProtocolRig.request("kind = \"steps\"\nfirst_mv = 1\nstep_mv = 1\ncount = 2\npre_ms = 10\nstep_ms = 3900\ninterval_ms = 5000\n");
    try testing.expectError(error.ProtocolRefused, src.runProtocol(&long));
    try testing.expectEqual(uploads, src.fake.to1401s);
}

test "a protocol stopped in mid-family: Stop takes the step out and the 1401 plays on; F12 stops the waveform and zeroes the DAC; each is logged as stopped at its sweep; a run after F12 starts sampling again" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try r.readTo(4000);
    const req = try ProtocolRig.request(protocol.example);
    const starts = src.fake.memdac_starts;
    const kills = src.fake.memdac_kills;

    // Stop, in the middle of the fourth sweep's step.
    try src.runProtocol(&req);
    var st = src.proto_status;
    try r.readTo(st.start + 3 * 10_000 + 400 + 1000);
    src.stopProtocol();
    try testing.expect(src.proto == null and src.memdac_alive);
    try testing.expectEqual(protocol.State.stopped, src.proto_status.state);
    try testing.expectEqual(protocol.StopReason.stop, src.proto_status.reason);
    try testing.expectEqual(4, src.proto_status.begun);
    try testing.expectEqual(kills, src.fake.memdac_kills);
    const stopped_at = src.proto_status.ended;
    try r.readTo(r.next + 20_000);
    const stop = r.event("stopped", 0).?;
    try testing.expect(std.mem.startsWith(u8, stop.text(), "stopped at sweep 4 of 11 run=1 reason=stop sweeps_completed=3 about_sample="));
    var at_buf: [24]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&at_buf, "{d}", .{stopped_at}), protocol.value(stop.text(), "about_sample").?);
    try testing.expect(stop.sample <= stopped_at and stop.sample > stopped_at - 1000);
    try testing.expectEqual(4, r.count("sweep "));
    try testing.expectEqual(0, r.count("completed"));
    // Three sweeps whole; of the fourth what was played before the stop; then 0 V.
    try r.expectPlayed(&req.p, st.timing, st.start, 3, 0, st.start + 30_000);
    for (@intCast(stopped_at + 400)..@intCast(r.next)) |i| try testing.expectEqual(0, r.cmd[i]);
    try testing.expectEqual(0, src.fake.dacAt(r.rig.clock.now_ns));
    // Stop with nothing running is nothing.
    src.stopProtocol();
    try testing.expectEqual(1, r.count("stopped"));

    // F12 (the pulse's kill), in the second sweep's step of a second run.
    try src.runProtocol(&req);
    st = src.proto_status;
    try testing.expectEqual(2, st.run);
    try testing.expectEqual(starts, src.fake.memdac_starts);
    try r.readTo(st.start + 10_000 + 400 + 600);
    const killed = try src.setPulse(.{ .on = false, .kill = true });
    try testing.expect(killed.killed and !src.memdac_alive and src.proto == null);
    try testing.expectEqual(kills + 1, src.fake.memdac_kills);
    try testing.expectEqual(0, src.fake.dacAt(r.rig.clock.now_ns));
    try testing.expectEqual(protocol.StopReason.kill, src.proto_status.reason);
    const before = r.next;
    try r.readTo(r.next + 20_000);
    try testing.expect(std.mem.startsWith(u8, r.event("stopped", 1).?.text(), "stopped at sweep 2 of 11 run=2 reason=kill sweeps_completed=1 about_sample="));
    // Whatever was sampled before the kill was fetched within 800 frames; then 0 V.
    for (@intCast(before + 800)..@intCast(r.next)) |i| try testing.expectEqual(0, r.cmd[i]);

    // A run after it: sampling and the waveform started together again (a gap, told of
    // in the line), and then the whole family on its samples, counted from the new start.
    r.rig.clock.now_ns += 3 * std.time.ns_per_ms;
    const at = r.next;
    try src.runProtocol(&req);
    try testing.expectEqual(starts + 1, src.fake.memdac_starts);
    st = src.proto_status;
    try testing.expect(src.phase_origin.load(.monotonic) > at);
    try r.readOut();
    try r.readTo(r.next + 4000);
    try testing.expectEqual(protocol.State.completed, src.proto_status.state);
    try r.expectPlayed(&req.p, st.timing, st.start, 11, src.phase_origin.load(.monotonic), r.next);
    try testing.expect(std.mem.indexOf(u8, r.event("as_played", 2).?.text(), " sampling_restarted gap_samples=") != null);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expectEqual(0, src.fake.dac_peak);
}

test "the test pulse and a protocol do not play together: a protocol switches the pulse off, and the pulse switched on ends the protocol" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try r.readTo(4000);
    const req = try ProtocolRig.request(protocol.example);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    try r.readTo(8000);
    try src.runProtocol(&req);
    const st = src.proto_status;
    try testing.expect(!src.pulse_playing);
    // From the run's start nothing but the protocol's steps is on the command.
    try r.readTo(st.start + 2 * 10_000 + 400 + 500);
    try r.expectPlayed(&req.p, st.timing, st.start, 11, st.start, r.next);

    // The pulse switched on in the third sweep's step: the protocol is over, the pulse
    // plays, in step with the sampling as ever.
    const on = try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 });
    try testing.expect(on.in_place and src.pulse_playing and src.proto == null);
    try testing.expectEqual(protocol.StopReason.test_pulse, src.proto_status.reason);
    const from = r.next + 1000;
    try r.readTo(from + 20_000);
    try testing.expect(std.mem.startsWith(u8, r.event("stopped", 0).?.text(), "stopped at sweep 3 of 11 run=1 reason=test_pulse sweeps_completed=2 about_sample="));
    for (@intCast(from)..@intCast(r.next)) |i| try testing.expectEqual(@as(i16, if (i % 400 < 200) 1638 else 0), r.cmd[i]);
    try testing.expectEqual(3, r.count("sweep "));
    // Off: no protocol comes back with it.
    _ = try src.setPulse(.{ .on = false });
    const quiet = r.next + 1000;
    try r.readTo(quiet + 20_000);
    for (@intCast(quiet)..@intCast(r.next)) |i| try testing.expectEqual(0, r.cmd[i]);
}

test "a computer too late to write a step in time writes none: the run is stopped, and nothing is played out of its place" {
    // A stretch of 0.8 s, and a buffer that outlasts the stall.
    var r: ProtocolRig = .{ .rig = .{ .interactive = true, .wave_s = 0.8, .buffer_s = 4 } };
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try testing.expectEqual(16_000, src.region_len);
    try r.readTo(4000);
    const req = try ProtocolRig.request(protocol.example);
    try src.runProtocol(&req);
    const st = src.proto_status;
    // The fourth sweep's step can be written only once the samples one stretch before
    // it have been fetched (14,500 after the start). The reader stands still from before
    // then (the second sweep's step, played, is out of the memory by now; the third's is
    // in) until 20 ms before the fourth's step: too near it for the write.
    try r.readTo(st.start + 13_500);
    const target = st.start + 3 * 10_000 + 400 - 400;
    r.rig.clock.now_ns += @intCast(@divFloor((target - r.next) * std.time.ns_per_s, 20_000));
    try r.readOut();
    try testing.expectEqual(protocol.State.stopped, src.proto_status.state);
    try testing.expectEqual(protocol.StopReason.late, src.proto_status.reason);
    try r.readTo(r.next + 30_000);
    try testing.expect(std.mem.startsWith(u8, r.event("stopped", 0).?.text(), "stopped at sweep "));
    try testing.expect(std.mem.indexOf(u8, r.event("stopped", 0).?.text(), " of 11 run=1 reason=late sweeps_completed=3 about_sample=") != null);
    // Three steps, whole and in place, and no fourth: not a sample of one.
    try r.expectPlayed(&req.p, st.timing, st.start, 3, 0, r.next);
    try testing.expect(src.memdac_alive);
}

test "the stretch that plays: as long as wave_s, a whole number of every pulse on offer, at every rate; too short for the pulse is refused" {
    // 20 kHz: 4 s is 80,000 points, and every duration on offer divides it.
    try testing.expectEqual(80_000, interactiveRegion(400, 20_000, 4.0).?);
    try testing.expectEqual(16_000, interactiveRegion(400, 20_000, 0.8).?);
    try testing.expectEqual(600_000, interactiveRegion(400, 20_000, 30).?);
    for ([_]f64{ 10_000, 20_000, 25_000, 40_000, 50_000 }) |rate| {
        const period = testpulse.periodSamples(20, rate, ced1401.max_wave_samples).?;
        for ([_]f64{ 0.5, 1, 4, 30 }) |wave_s| {
            const len = interactiveRegion(period, rate, wave_s).?;
            try testing.expect(@as(f64, @floatFromInt(len)) <= wave_s * rate and @as(f64, @floatFromInt(len)) > wave_s * rate / 2);
            try testing.expectEqual(0, len % period);
            if (wave_s < 4) continue;
            for (testpulse.durations_ms) |d| {
                const q = testpulse.periodSamples(2 * d, rate, ced1401.max_wave_samples) orelse continue;
                try testing.expectEqual(0, len % q);
            }
        }
    }
    // A stretch shorter than the pulse's period: none.
    try testing.expectEqual(null, interactiveRegion(16_000, 20_000, 0.5));
    var rig: PulseRig = .{ .interactive = true, .wave_s = 0.5 };
    rig.period_ms = 600;
    try testing.expectError(error.WaveTooShort, rig.init(300));
}

test "a stretch and a buffer that are more than the 1401's memory are refused before anything is written; within it they lie apart" {
    // 4 s at 20 kHz: 160,000 bytes of waveform, the table at 196,608, the buffer of
    // 1 s (80,000 bytes) from 262,144: 342,144 bytes in all.
    var small: PulseRig = .{ .interactive = true, .memtop = 342_143 };
    try testing.expectError(error.WaveTooLarge, small.init(300));
    try testing.expectEqual(0, small.source.fake.to1401s);
    try testing.expectEqual(0, small.source.fake.memdac_starts);
    small.source.close();

    var rig: PulseRig = .{ .interactive = true, .memtop = 342_144 };
    try rig.init(300);
    defer rig.source.close();
    const src = &rig.source;
    try src.start(&rig.health);
    // As the fake 1401 was told: what MEMDAC plays, DIGTIM's table, and ADCMEM's buffer.
    const played = src.fake.playing.?;
    const sampled = src.fake.sampling.?;
    try testing.expectEqual(0, played.start);
    try testing.expectEqual(80_000, played.n);
    try testing.expectEqual(262_144, sampled.base);
    try testing.expectEqual(80_000, sampled.slots * 2);
    try testing.expect(played.start + 2 * played.n <= 196_608 and 196_608 + ced1401.table_size <= sampled.base);
    try testing.expect(sampled.base + sampled.slots * 2 <= src.fake.memtop);
    try testing.expectEqual(196_608, src.fake.digtim_table_at);
}

test "the pulse with a stretch of 4 s: each change is in every sample from 35 ms after it, for more than a whole pass, and nothing of the old pulse is played later" {
    var rig: PulseRig = .{ .interactive = true };
    try rig.init(500);
    defer rig.source.close();
    const src = &rig.source;
    var blk = try Block.init(testing.allocator, 2, 64);
    defer blk.deinit(testing.allocator);
    try testing.expectEqual(80_000, src.region_len);
    src.on_window = null;
    try src.start(&rig.health);
    const starts = src.fake.memdac_starts;

    const Run = struct {
        src: *CedSource,
        blk: *Block,
        next: i64 = 0,
        /// The latest a change was seen whole, in samples after the last sample read
        /// before it was asked for.
        worst: i64 = 0,
        /// Reads `frames` more. From `skip` after the first of them on, every sample must
        /// show DAC value `v` for the first half of every `period` counted from the
        /// start of sampling, else 0; before that, either that or the pulse before
        /// (`was`, `was_period`).
        fn read(self: *@This(), frames: i64, skip: i64, v: i16, period: i64, was: i16, was_period: i64) !void {
            const from = self.next;
            var last_old: i64 = from - 1;
            while (self.next < from + frames) {
                try self.src.readBlock(self.blk);
                try testing.expectEqual(self.next, self.blk.first_sample);
                for (0..self.blk.len) |i| {
                    const f = self.next + @as(i64, @intCast(i));
                    const want: i16 = if (@mod(f, period) < @divExact(period, 2)) v else 0;
                    const got = self.blk.data[2 * i + 1];
                    if (got == want) continue;
                    const old: i16 = if (@mod(f, was_period) < @divExact(was_period, 2)) was else 0;
                    if (f >= from + skip or got != old) {
                        std.debug.print("sample {d} ({d} after the change): {d}, and {d} was to be played\n", .{ f, f - from, got, want });
                        return error.TestUnexpectedResult;
                    }
                    last_old = f;
                }
                self.next += @intCast(self.blk.len);
            }
            self.worst = @max(self.worst, last_old + 1 - from);
        }
    };
    var run: Run = .{ .src = src, .blk = &blk };
    try run.read(30_000, 0, 0, 400, 0, 400);
    // More than a pass (80,000 samples) is read after every change: a point of the old
    // pulse left anywhere in the stretch would be played in it.
    const lap = 100_000;
    // On, +5 mV, 10 ms steps.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    try run.read(lap, 700, 1638, 400, 0, 400);
    // +10 mV; then -5 mV.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 10, .period_ms = 20 })).in_place);
    try run.read(lap, 700, 3276, 400, 1638, 400);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = -5, .period_ms = 20 })).in_place);
    try run.read(lap, 700, -1638, 400, 3276, 400);
    // 50 ms steps; and 10 ms again.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = -5, .period_ms = 100 })).in_place);
    try run.read(lap, 700, -1638, 2000, -1638, 400);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = -5, .period_ms = 20 })).in_place);
    try run.read(lap, 700, -1638, 400, -1638, 2000);
    // A change while the last is still being written round the stretch (a quarter of a
    // second after it): what is played is the newest from then on.
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 2, .period_ms = 20 })).in_place);
    try run.read(5000, 700, 655, 400, -1638, 400);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 3, .period_ms = 40 })).in_place);
    try run.read(lap, 700, 983, 800, 655, 400);
    // Off; and on.
    try testing.expect((try src.setPulse(.{ .on = false })).in_place);
    try run.read(lap, 700, 0, 400, 983, 800);
    try testing.expect((try src.setPulse(.{ .on = true, .amplitude_mv = 5, .period_ms = 20 })).in_place);
    try run.read(lap, 700, 1638, 400, 0, 400);
    // Nothing was started again; no piece was more than the 1401 is ever asked for at
    // once; and the memory is what the source holds it to be.
    try testing.expectEqual(starts, src.fake.memdac_starts);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expect(src.fake.biggest_transfer <= 2 * ced1401.wave_piece);
    for (src.wave[0..src.region_len], 0..) |v, i| try testing.expectEqual(v, std.mem.readInt(i16, src.fake.ram[2 * i ..][0..2], .little));
    // The change is whole at most 35 ms after the last sample the reader had: up to a
    // fetch (20 ms) of samples already taken, and the margin (10 ms).
    try testing.expect(run.worst <= 700 and run.worst >= 200);
    try src.stop();
}

test "steps of 2 s in a stretch of 4 s: five sweeps exactly 60,000 samples apart, every step whole; and one of 3 s that crosses the stretch's end" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try testing.expectEqual(80_000, src.region_len);
    try r.readTo(4000);
    const slow = try ProtocolRig.request("kind = \"steps\"\nfirst_mv = -10\nstep_mv = 5\ncount = 5\npre_ms = 200\nstep_ms = 2000\npost_ms = 300\ninterval_ms = 3000\n");
    try src.runProtocol(&slow);
    var st = src.proto_status;
    try testing.expectEqual(protocol.State.running, st.state);
    try testing.expectEqual(40_000, st.timing.step);
    try testing.expectEqual(60_000, st.timing.interval);
    try r.readOut();
    try testing.expectEqual(protocol.State.completed, src.proto_status.state);
    try r.readTo(r.next + 90_000);
    // Every sample read, from before the run to more than a pass after it.
    try r.expectPlayed(&slow.p, st.timing, st.start, 5, 0, r.next);
    try testing.expectEqual(5, r.count("sweep "));
    for (0..5) |k| {
        const e = r.event("sweep ", k).?;
        try testing.expectEqual(st.start + @as(i64, @intCast(k * 60_000)), e.sample);
    }
    try testing.expectEqual(5, src.family.?.begun);
    // No piece was more than the 1401 is ever asked for at once.
    try testing.expect(src.fake.biggest_transfer <= 2 * ced1401.wave_piece);

    // One step of 3 s, begun where it must cross the end of the stretch (the stretch
    // began with the sampling: its end comes every 80,000 samples).
    const long = try ProtocolRig.request("kind = \"steps\"\nfirst_mv = 10\nstep_mv = 0\ncount = 1\npre_ms = 100\nstep_ms = 3000\npost_ms = 100\ninterval_ms = 3500\n");
    try src.runProtocol(&long);
    st = src.proto_status;
    const from = st.start + 2000;
    try testing.expect(@divFloor(from, 80_000) != @divFloor(from + 60_000 - 1, 80_000));
    try r.readOut();
    try testing.expectEqual(protocol.State.completed, src.proto_status.state);
    try r.readTo(r.next + 90_000);
    try r.expectPlayed(&long.p, st.timing, st.start, 1, st.start - 1000, r.next);
    try testing.expectEqual(0, src.fake.forbidden);
    try testing.expectEqual(1, src.fake.memdac_starts);

    // The longest step is the stretch less 150 ms; one longer is refused, and says how
    // long the stretch is.
    const too_long = try ProtocolRig.request("kind = \"steps\"\nfirst_mv = 1\nstep_mv = 0\ncount = 1\npre_ms = 10\nstep_ms = 3851\ninterval_ms = 5000\n");
    try testing.expectError(error.ProtocolRefused, src.runProtocol(&too_long));
    const longest = try ProtocolRig.request("kind = \"steps\"\nfirst_mv = 1\nstep_mv = 0\ncount = 1\npre_ms = 10\nstep_ms = 3850\ninterval_ms = 4000\n");
    try src.runProtocol(&longest);
    src.stopProtocol();
}

test "a segments protocol on the fake 1401, shuffled, from a holding other than the file's: every segment of every sweep on its samples at the level less the holding, and a line a sweep with which of the family it is" {
    var r: ProtocolRig = .{};
    try r.init();
    defer r.deinit();
    const src = &r.rig.source;
    try r.readTo(5000);
    const text =
        \\name = "shuffled, log-spaced"
        \\kind = "segments"
        \\holding_mv = -70
        \\interval_ms = 400
        \\order = "shuffled"
        \\seed = 11
        \\repeats = 2
        \\[[segment]]
        \\name = "baseline"
        \\level_mv = "hold"
        \\duration_ms = 20
        \\[[segment]]
        \\name = "pre"
        \\level_mv = -80
        \\duration_ms = { log_from = 5, log_to = 80, n = 3 }
        \\[[segment]]
        \\name = "test"
        \\level_mv = [-75, -65, -62.5]
        \\duration_ms = 100
        \\[[segment]]
        \\level_mv = "hold"
        \\duration_ms = 30
    ;
    var req = try ProtocolRig.request(text);
    // The amplifier's holding not known: refused, and nothing is written.
    const before = src.fake.to1401s;
    try testing.expectError(error.ProtocolRefused, src.runProtocol(&req));
    try testing.expectEqual(before, src.fake.to1401s);
    try testing.expect(std.mem.indexOf(u8, src.proto_status.message.get(), "the amplifier's holding is not known") != null);
    // At -72 mV (the file says -70): played from it, the levels as written.
    req.holding_mv = -72;
    req.chooseSeed(999);
    try testing.expectEqual(11, req.seed);
    try src.runProtocol(&req);
    const st = src.proto_status;
    try testing.expectEqual(6, st.sweeps);
    var plan = try protocol.Plan.init(testing.allocator, &req.p, 20_000, -72, 11);
    defer plan.deinit();
    try testing.expectEqual(plan.longest, st.timing.sweep());
    try testing.expectEqual(8000, st.timing.interval);
    // Time 0 at "test", the segment whose level changes.
    try testing.expectEqual(400 + 1600, st.timing.pre);
    try r.readOut();
    try r.readTo(r.next + 10_000);
    try testing.expectEqual(protocol.State.completed, src.proto_status.state);
    var s = st.start - 2000;
    while (s < r.next) : (s += 1) {
        if (!r.have[@intCast(s)]) continue;
        var want: i16 = 0;
        const d = s - st.start;
        if (d >= 0 and @divFloor(d, 8000) < 6) {
            const k: usize = @intCast(@divFloor(d, 8000));
            if (plan.segmentAt(k, @intCast(@mod(d, 8000)))) |i| want = try src.ced.dacValue(plan.command_mv[k * plan.segs + i] * 50);
        }
        if (want != r.cmd[@intCast(s)]) {
            std.debug.print("sample {d} ({d} after the start): {d}, and {d} was to be played\n", .{ s, d, r.cmd[@intCast(s)], want });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(0, src.fake.forbidden);
    // The lines: the file's values, each segment as written, how it was played, and a
    // sweep line each with the family's sweep and its levels and durations as played.
    try testing.expectEqualStrings("start run=2 name=\"shuffled, log-spaced\" kind=segments holding_mv=-70 sweeps=3 repeats=2 interval_ms=400 order=shuffled segments=4", r.event("start", 0).?.text());
    try testing.expectEqualStrings("segment run=2 segment=1 name=\"baseline\" level_mv=hold duration_ms=20", r.event("segment", 0).?.text());
    try testing.expectEqualStrings("segment run=2 segment=2 name=\"pre\" level_mv=-80 duration_ms=log(5,80)", r.event("segment", 1).?.text());
    try testing.expectEqualStrings("segment run=2 segment=3 name=\"test\" level_mv=[-75,-65,-62.5] duration_ms=100", r.event("segment", 2).?.text());
    try testing.expectEqualStrings("segment run=2 segment=4 name=\"\" level_mv=hold duration_ms=30", r.event("segment", 3).?.text());
    var want_buf: [300]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "as_played run=2 sweeps=6 family_sweeps=3 amplifier_holding_mv=-72 holding_as_file=no seed=11 sweep_samples={d} interval_samples=8000 command_mv_per_v=20 dac_limit_mv=500 test_pulse_was=off", .{plan.longest}), r.event("as_played", 0).?.text());
    try testing.expectEqual(6, r.count("sweep "));
    const levels = [3][]const u8{ "-72,-80,-75,-72", "-72,-80,-65,-72", "-72,-80,-62.5,-72" };
    const durations = [3][]const u8{ "20,5,100,30", "20,20,100,30", "20,80,100,30" };
    var shuffled = false;
    for (0..6) |k| {
        const e = r.event("sweep ", k).?;
        const j = plan.family[k];
        shuffled = shuffled or j != k % 3;
        try testing.expectEqual(st.start + @as(i64, @intCast(k * 8000)), e.sample);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want_buf, "sweep run=2 sweep={d} of=6 family_sweep={d} levels_mv={s} durations_ms={s} sweep_sample={d}", .{ k + 1, j + 1, levels[j], durations[j], e.sample }), e.text());
    }
    try testing.expect(shuffled);
    // The family kept for the window: each sweep knows which of the family it is.
    const fam = &src.family.?;
    for (fam.sweeps, 0..) |sw, k| try testing.expectEqual(plan.family[k], sw.family);
    try testing.expectEqual(6, fam.measuredCount());
}
