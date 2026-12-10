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
//! Hardware safety: everything sent goes through `Ced1401.send` and its allowed list
//! (`ced1401.zig`). This file adds no command. It reads; it drives no output of the 1401.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const types = @import("types.zig");
const usb = @import("usb.zig");
const ced1401 = @import("ced1401.zig");
const ced_config = @import("ced_config.zig");
const record = @import("record.zig");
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
        try self.openBackend();
        errdefer self.closeBackend();
        const frames: usize = @intFromFloat(self.config.buffer_s * self.divider.rate);
        self.staging = try self.gpa.alloc(i16, frames * self.nch);
    }

    pub fn close(self: *CedSource) void {
        self.stop() catch |e| log.warn("stopping the 1401's sampling failed: {t}", .{e});
        self.closeBackend();
        self.gpa.free(self.staging);
        self.staging = &.{};
    }

    fn openBackend(self: *CedSource) Error!void {
        switch (self.backend) {
            .fake => {
                self.fake = .{ .clock = self.clock, .signal = .wave, .loaded = !self.fake_unloaded };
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
        try self.loadAdcmem();

        const model = ced1401.modelName(self.model_type);
        const kind = std.fmt.bufPrint(&self.kind_buf, "{s}ced-{s}", .{ if (self.backend == .fake) "simulated " else "", model }) catch unreachable;
        for (kind) |*c| c.* = if (c.* == ' ' and self.backend != .fake) '-' else std.ascii.toLower(c.*);
        self.kind_len = kind.len;
    }

    /// `ADCMEM` is a command file: lost when the 1401 is switched off, and loaded here from
    /// CED's file when the 1401 does not have it. No other command is ever loaded.
    fn loadAdcmem(self: *CedSource) Error!void {
        if (self.ced.load("ADCMEM", null)) |_| return else |e| if (e != error.CommandNotLoaded) return e;
        const dir = self.command_dir orelse return error.CommandFileNotFound;
        const ext = ced1401.commandFileExt(self.model_type);
        var lower_ext: [4]u8 = undefined;
        _ = std.ascii.lowerString(&lower_ext, &ext);
        const names = [_][2][]const u8{ .{ "ADCMEM", &ext }, .{ "ADCMEM", &lower_ext }, .{ "adcmem", &lower_ext }, .{ "Adcmem", &lower_ext } };
        const file = for (names) |name| {
            var path_buf: [600]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}{s}", .{ dir, name[0], name[1] }) catch continue;
            // CED's command files are a few kilobytes.
            if (Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(1 << 20))) |f| {
                log.info("the 1401 has no ADCMEM command: loading {s} into its memory", .{path});
                break f;
            } else |_| {}
        } else {
            log.warn("ADCMEM{s} is not in {s}", .{ &ext, dir });
            return error.CommandFileNotFound;
        };
        defer self.gpa.free(file);
        _ = try self.ced.load("ADCMEM", file);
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

    /// Starts sampling. Frames are numbered from 0 again.
    pub fn start(self: *CedSource, health: *Health) Error!void {
        health.reset();
        self.health = health;
        self.staged_head = 0;
        self.staged_len = 0;
        self.next_sample = 0;
        self.fetches = 0;
        self.largest_fetch = 0;
        self.stream = try ced1401.Stream.start(&self.ced, self.inputs[0..self.nch], self.config.sample_rate, .{
            .buffer_s = self.config.buffer_s,
            .clock = self.config.clock,
        });
        std.debug.assert(self.stream.?.size / 2 <= self.staging.len);
        self.last_poll_ns = self.clock.now();
    }

    /// Stops sampling (`ADCMEM,K;`). Nothing if it is not running.
    pub fn stop(self: *CedSource) Error!void {
        var s = self.stream orelse return;
        self.stream = null;
        try s.stop();
    }

    /// After a read error: sampling is stopped, and the 1401 is seen to be idle and
    /// answering, or opened again if it is not (`error.BoardAbsent` if it has gone from
    /// USB). Then ready to `start`.
    pub fn reopen(self: *CedSource) Error!void {
        self.stop() catch {};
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
        const poll_ns = @as(i128, self.config.poll_ms) * std.time.ns_per_ms;
        // With nothing for this long, something is wrong with the 1401 or its clock.
        const patience_ns: i128 = @intFromFloat(@max(1.0, 4.0 / self.divider.rate) * std.time.ns_per_s);
        const waiting_since = self.clock.now();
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
