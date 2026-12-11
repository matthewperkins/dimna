// SPDX-License-Identifier: GPL-2.0-or-later
//
// What is imitated here is the protocol of CED's GPL Linux driver for the 1401 (usb1401.c,
// ced_ioc.c, use1401.c; GPL-2 or later, (C) 2010 Cambridge Electronic Design Ltd), as the
// Python prototype ced1401.py (GPL-2.0-or-later, in the Spike2v7_linux repository) uses it.

//! A stand-in for the CED 1401 behind `ced1401.Transport`, at the level of characters and
//! block transfers: it takes the text commands `ced1401.zig` sends, answers as the
//! Power1401 on the rig was seen to, asks for block transfers with ESC packets, and
//! "samples" into a circular buffer whose write position follows the clock it is given.
//!
//! Its samples are a function of the sample's number and the ADC input (`sampleValue`), so
//! a test can check every value it is handed, and a reader that was lapped gets the newer
//! values the 1401 would have written over the old ones.
//!
//! What is the 1401's own behaviour here and what is guessed:
//!
//! - Seen on the Power1401 (docs/CED1401-PROTOCOL.md in the prototype's repository, and
//!   tools/ced1401_probe.zig on 2026-12-09): `ERR;` -> `0,0`, and 255 after a command that
//!   is not loaded; `MEMTOP,?;`, `INFO,S,28;`, `GAIN,M,0;` and their values; the names in
//!   `CLIST;`; `CLOAD` asking for one block to the 1401; `TOHOST` of 40 000 bytes arriving
//!   as one block; `ADCMEM,P;` as a byte position, never seen to be the buffer's size;
//!   `ADCMEM,?;` -> `0` after `ADCMEM,K;`; a `TOHOST` of more than 22 bits of bytes asking
//!   for one block whose size is the low 22 bits, and then sending past that, so that the
//!   host's read overflows; status 2 while a block to the host is unfinished, and no reply
//!   to `ERR;` meanwhile.
//! - Guessed: the detail after 255; error `253,1` for arguments the fake does not take; the
//!   exact layout of `CLIST;`'s lines; status 3 while a block to the 1401 is unfinished;
//!   that commands sent while a block is unfinished are kept and executed after it (they
//!   were seen not to be executed during it; nothing is known about after). That a 1401
//!   ever asks for one `TOHOST` as several blocks is not known: `tohost_chunk` is there so
//!   that the driver's handling of it can be tested. `ADCMEM,S;` is not imitated (error
//!   253,1).
//!
//! Outputs (2026-12-10), as far as `ced1401.startTogether` needs them:
//!
//! - Seen on the Power1401 (the prototype's tests ced_timed_output_test.py and
//!   ced_testpulse_test.py): `TO1401` asking for one block to the 1401 and `TOHOST` then
//!   reading the same bytes back; `DGAIN,M,0;` -> 5000; `MEMDAC` and `ADCMEM` with a T
//!   after the clock letter waiting, and both starting when a `DIGTIM` slice with mask 24
//!   and state 24 ends, if `EVENT,D,24;` was sent and `DIGTIM,OB;`; a slice taking effect
//!   at its END; `MEMDAC` with a repeat count of 0 playing for ever; `ADCMEM,P;` counting
//!   from the buffer's start wherever the buffer is; loading any command undoing `EVENT`;
//!   `DIGTIM,CT` (start on E2) never starting.
//! - Guessed: that the DAC holds its last value after `MEMDAC,K;`; the replies of
//!   `MEMDAC,?;` (1 while armed or playing, else 0); the error for a table that is full or
//!   not booked (253,1). `DIGTIM,?;` and the `S` and `P` forms are not imitated. The DAC
//!   moves on the tick a frame begins, with no delay (on the Power1401 the step showed two
//!   samples later on a looped-back input).
//! - `loopback` connects DAC 0 to ADC inputs as the rig's patch does: one input reads the
//!   DAC itself, another the current of a model cell clamped to the DAC's command (a
//!   series resistance into a resistance and a capacitance in parallel), with noise that
//!   is a function of the sample's number. The current is exact for the first pass of a
//!   waveform from rest and for the periodic steady state, which every later pass is
//!   taken to be (true when the model's time constant is short beside the waveform).
//!
//! It never sleeps on its own: where the 1401 would keep the host waiting (nothing to
//! read), it calls `clock.sleep` for the time the host said it would wait.

const std = @import("std");
const ced = @import("ced1401.zig");
const usb = @import("usb.zig");

/// The value the fake's ADC gives for frame `sample` (counted from the start of sampling)
/// on ADC input `channel`. Neighbouring frames and inputs differ, and nothing repeats
/// within 65 536 frames.
pub fn sampleValue(sample: u64, channel: u8) i16 {
    const v: u16 = @truncate(sample *% 31 +% @as(u64, channel) *% 4099);
    return @bitCast(v);
}

/// A signal to look at rather than to check, for the simulated 1401 of `--sim ced`: on each
/// input a sine of 3000 counts whose period is 10 000 / (5 + channel) frames, with a small
/// sawtooth on it and an offset of 100 counts per channel (as `ced_record.py --sim` of the
/// prototype). Also a function of the frame and the input only.
pub fn waveValue(sample: u64, channel: u8) i16 {
    const k: f64 = @floatFromInt(channel);
    const phase = @as(f64, @floatFromInt(sample % 10_000)) / 10_000.0;
    const v = 3000.0 * @sin(2.0 * std.math.pi * (5.0 + k) * phase) + @as(f64, @floatFromInt(sample % 7)) - 3.0 + 100.0 * k;
    return @intFromFloat(v);
}

/// DAC 0 looped back to ADC inputs through a model cell in voltage clamp.
pub const Loopback = struct {
    /// The ADC input that reads DAC 0 itself (the same counts: both span the same range).
    command_adc: u8 = 1,
    /// The ADC input that reads the amplifier's current output.
    current_adc: u8 = 0,
    /// Millivolts of command at the cell per volt at the DAC, and pA per volt at the ADC.
    command_mv_per_v: f64 = 20,
    pa_per_v: f64 = 2000,
    /// The cell: `rs` megohms in series with `rm` megohms and `cm` picofarads in parallel.
    /// `rs` or `cm` 0: a resistor of `rm`.
    rs_mohm: f64 = 10,
    rm_mohm: f64 = 500,
    cm_pf: f64 = 33,
    /// A current that flows whatever the command, in pA.
    offset_pa: f64 = 0,
    /// Gaussian noise on the current, rms in pA.
    noise_pa: f64 = 0,

    fn resistor(self: *const Loopback) bool {
        return self.rs_mohm <= 0 or self.cm_pf <= 0;
    }
    /// The time constant in seconds: Cm * (Rs || Rm).
    pub fn tau(self: *const Loopback) f64 {
        return self.cm_pf * 1e-12 * (self.rs_mohm * self.rm_mohm / (self.rs_mohm + self.rm_mohm)) * 1e6;
    }
};

/// A number from a normal distribution (mean 0, sd 1) that is a function of `n`.
pub fn gaussian(n: u64) f64 {
    var x = n +% 0x9e3779b97f4a7c15;
    var u: [2]f64 = undefined;
    for (&u) |*v| {
        x +%= 0x9e3779b97f4a7c15;
        var z = x;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z ^= z >> 31;
        v.* = (@as(f64, @floatFromInt(z >> 11)) + 0.5) / 9007199254740992.0;
    }
    return @sqrt(-2.0 * @log(u[0])) * @cos(2.0 * std.math.pi * u[1]);
}

/// A clock a test moves by hand. `sleep` moves it too, so code that waits makes time pass.
pub const ManualClock = struct {
    now_ns: i128 = 0,

    pub fn clock(self: *ManualClock) ced.Clock {
        return .{ .ctx = self, .nowFn = now, .sleepFn = sleep };
    }
    pub fn advanceMs(self: *ManualClock, ms: f64) void {
        self.now_ns += @intFromFloat(ms * 1e6);
    }
    fn now(ctx: ?*anyopaque) i128 {
        const self: *ManualClock = @ptrCast(@alignCast(ctx.?));
        return self.now_ns;
    }
    fn sleep(ctx: ?*anyopaque, ns: u64) void {
        const self: *ManualClock = @ptrCast(@alignCast(ctx.?));
        self.now_ns += ns;
    }
};

pub const FakeCed = struct {
    clock: ced.Clock,

    // How it behaves; a test changes these before or between calls.
    /// The most characters of text in one packet (the 1401: 64). Smaller splits replies.
    packet_max: usize = ced.packet_size,
    /// Sets bit 7 on every second character of text and on the ESC of a block request. The
    /// driver must clear it.
    set_bit7: bool = false,
    /// The largest block one request asks for; a larger `TOHOST` comes as several. Not
    /// something a 1401 has been seen to do.
    tohost_chunk: usize = std.math.maxInt(usize),
    /// The most bytes one read of the block endpoint gives.
    block_in_max: usize = std.math.maxInt(usize),
    /// Asks for blocks and then delivers nothing.
    withhold_blocks: bool = false,
    /// Added to the size in a block request, so that it reaches beyond what was asked for.
    request_extra: u32 = 0,
    /// The transfer area named in a block request (the 1401: 0).
    request_area: u3 = 0,
    /// What the ADC gives: `sampleValue` (every value can be checked) or `waveValue`.
    signal: enum { counter, wave } = .counter,
    /// DAC 0 patched to ADC inputs (null: nothing is; every input gives `signal`).
    loopback: ?Loopback = null,
    /// `MEMDAC` and `DIGTIM` are in the 1401 (`loaded` is `ADCMEM`).
    memdac_loaded: bool = false,
    digtim_loaded: bool = false,
    /// The command a bare name last asked for and did not find: what the next `CLOAD` loads.
    wanted: enum { adcmem, memdac, digtim } = .adcmem,
    /// The start of user memory, as written by `TO1401`: as much of it as has been
    /// written to (`ramFor`), from the page allocator; `deinit` gives it back.
    ram: []u8 = &.{},
    /// DAC 0: its value while no waveform plays (before one, and after it was killed).
    dac0: i16 = 0,
    /// Every value `DAC,0,...` set, counted, and the largest size of any.
    dac_writes: usize = 0,
    dac_peak: u16 = 0,
    /// Commands for DAC 1 or the digital outputs that reached the fake (the driver must
    /// never send one), and every digital output bit a `DIGTIM` slice named.
    forbidden: usize = 0,
    digtim_bits: u16 = 0,
    to1401s: usize = 0,
    /// The most bytes one `TO1401` was asked to take.
    biggest_transfer: usize = 0,
    /// Where `DIGTIM,SI` put its table.
    digtim_table_at: usize = 0,
    memdac_starts: usize = 0,
    memdac_kills: usize = 0,
    digtim_runs: usize = 0,
    last_memdac: [96]u8 = undefined,
    last_memdac_len: usize = 0,
    playing: ?Playing = null,
    /// `EVENT,D`: the events not taken from the connector (24: E3 and E4 come from DIGTIM).
    event_d: u8 = 0,
    digtim: Digtim = .{},
    /// The cell's potential (mV) at the start of point `abs` of the waveform, counted
    /// from its start through every pass: the last one worked out, from which the next
    /// follows. Forgotten whenever the waveform's memory, the cell or the playing changes.
    vm_known: ?struct { abs: u64, vm: f64 } = null,
    /// User memory in bytes, as `MEMTOP,?;` reports it (the Power1401 on the rig).
    memtop: usize = 268_043_876,

    // What it has seen; a test reads these.
    chars_received: usize = 0,
    commands: usize = 0,
    /// Commands of each kind executed.
    cloads: usize = 0,
    starts: usize = 0,
    kills: usize = 0,
    tohosts: usize = 0,
    /// Block transfers completed, and reads of the block endpoint.
    blocks_done: usize = 0,
    block_in_calls: usize = 0,
    /// The last sampling command, without its `;`.
    last_start: [256]u8 = undefined,
    last_start_len: usize = 0,
    /// The command image `CLOAD` delivered.
    image: [16384]u8 = undefined,
    image_len: usize = 0,
    /// Whether `ADCMEM` is loaded.
    loaded: bool = false,

    // Its state.
    command: [256]u8 = undefined,
    command_len: usize = 0,
    /// Characters that came while a block transfer was unfinished.
    held: [512]u8 = undefined,
    held_len: usize = 0,
    /// Text waiting to be read: `text[text_head..text_len]`.
    text: [2048]u8 = undefined,
    text_head: usize = 0,
    text_len: usize = 0,
    text_count: usize = 0,
    /// A block request waiting to be read.
    request: [8]u8 = undefined,
    request_len: usize = 0,
    err: [2]u8 = .{ 0, 0 },
    transfer: Transfer = .none,
    sampling: ?Sampling = null,

    /// The most user memory the fake keeps (a waveform of 30 s at 50 kHz); more is an error
    /// 253, which a real 1401 with more memory would not give.
    pub const ram_max = 3 * 1024 * 1024;

    /// Room in `ram` up to byte `end`. False: more than the fake keeps.
    fn ramFor(self: *FakeCed, end: usize) bool {
        if (end <= self.ram.len) return true;
        if (end > ram_max) return false;
        const unit = 65_536;
        const len = (end + unit - 1) / unit * unit;
        const new = std.heap.page_allocator.alloc(u8, len) catch return false;
        @memcpy(new[0..self.ram.len], self.ram);
        @memset(new[self.ram.len..], 0);
        if (self.ram.len > 0) std.heap.page_allocator.free(self.ram);
        self.ram = new;
        return true;
    }

    /// Gives back the memory the fake took. It can be used again after (its memory is
    /// then all zeros).
    pub fn deinit(self: *FakeCed) void {
        if (self.ram.len > 0) std.heap.page_allocator.free(self.ram);
        self.ram = &.{};
    }

    /// A waveform `MEMDAC` plays (or waits to play).
    const Playing = struct {
        /// Where it is in `ram`, and its points.
        start: usize,
        n: u64,
        /// 0: for ever.
        repeats: u64,
        tick_hz: u64,
        div: u64,
        /// Waiting for E3.
        armed: bool,
        t_start: i128,
        killed_ns: ?i128 = null,
        /// The DAC before it began.
        before: i16,
    };

    const Digtim = struct {
        booked: usize = 0,
        slices: [8]Slice = undefined,
        n: usize = 0,
        /// `OB`: its outputs are the digital outputs and the internal events.
        events: bool = false,
        const Slice = struct { mask: u16, state: u16, count: u64 };
    };

    const Transfer = union(enum) {
        none,
        /// `TO1401`: the next address, and the bytes still to come.
        to1401: struct { address: usize, left: usize },
        /// `CLOAD`: so many bytes of image still to come.
        load: usize,
        tohost: struct {
            /// The next address in 1401 memory and the next offset in the host's area.
            address: usize,
            offset: usize,
            /// Bytes left of the block asked for, and after it.
            chunk_left: usize,
            later: usize,
        },
    };

    const Sampling = struct {
        channels: [ced.max_channels]u8,
        k: usize,
        /// The buffer in samples (one channel's value each).
        slots: u64,
        repeat: bool,
        /// Clock ticks per second, and the divider: one sample every `div` ticks.
        tick_hz: u64,
        div: u64,
        t_start: i128,
        /// Samples written when `ADCMEM,K;` came.
        killed_at: ?u64 = null,
        /// Where the buffer begins in user memory.
        base: usize = 0,
        /// Waiting for E4.
        armed: bool = false,
    };

    pub fn lastMemdac(self: *const FakeCed) []const u8 {
        return self.last_memdac[0..self.last_memdac_len];
    }

    /// DAC 0's value at `t_ns` of the clock.
    pub fn dacAt(self: *const FakeCed, t_ns: i128) i16 {
        const p = self.playing orelse return self.dac0;
        if (p.armed or t_ns < p.t_start) return p.before;
        if (p.killed_ns) |k| {
            if (t_ns >= k) return self.dac0;
        }
        return self.wavePoint(&p, self.pointAt(&p, t_ns).index);
    }

    const Point = struct { index: u64, pass: u64, into_ns: i128 };

    /// Which point of the waveform is out at `t_ns` (at or after its start), in which pass,
    /// and for how long it has been.
    fn pointAt(self: *const FakeCed, p: *const Playing, t_ns: i128) Point {
        _ = self;
        const elapsed: u128 = @intCast(t_ns - p.t_start);
        const point_ns: u128 = @as(u128, p.div) * std.time.ns_per_s / p.tick_hz;
        var k: u64 = @intCast(elapsed / point_ns);
        var into: i128 = @intCast(elapsed % point_ns);
        if (p.repeats != 0 and k >= p.n * p.repeats) {
            // Played out: the last point stays.
            into += @intCast((k - (p.n * p.repeats - 1)) * point_ns);
            k = p.n * p.repeats - 1;
        }
        return .{ .index = k % p.n, .pass = k / p.n, .into_ns = into };
    }

    fn wavePoint(self: *const FakeCed, p: *const Playing, index: u64) i16 {
        const at = p.start + 2 * @as(usize, @intCast(index));
        if (at + 2 > self.ram.len) return 0;
        return std.mem.readInt(i16, self.ram[at..][0..2], .little);
    }

    fn commandMv(l: *const Loopback, v: i16) f64 {
        return @as(f64, @floatFromInt(v)) * 5.0 / 32768.0 * l.command_mv_per_v;
    }

    /// The model cell's potential at the start of point `abs` of the waveform (counted
    /// through every pass): from the state the DAC's value before the waveform had
    /// settled to, through every point played since; or, far from the start, through as
    /// many points back as 25 time constants (what came before those has decayed away).
    /// The points are read from the memory as it is now: one that is rewritten is taken
    /// to have been what it now is, so the memory must not be changed within those 25
    /// time constants behind a point whose sample has not been fetched yet.
    fn vmAt(self: *const FakeCed, p: *const Playing, abs: u64) f64 {
        const l = &self.loopback.?;
        const share = l.rm_mohm / (l.rs_mohm + l.rm_mohm);
        const dt = @as(f64, @floatFromInt(p.div)) / @as(f64, @floatFromInt(p.tick_hz));
        const decay = @exp(-dt / l.tau());
        const back: u64 = @intFromFloat(@min(1e7, @ceil(25 * l.tau() / dt) + 1));
        var from: u64 = 0;
        var vm = commandMv(l, p.before) * share;
        const known = self.vm_known;
        if (known != null and known.?.abs <= abs and abs - known.?.abs <= back) {
            from = known.?.abs;
            vm = known.?.vm;
        } else if (abs > back) {
            from = abs - back;
            vm = commandMv(l, self.wavePoint(p, from % p.n)) * share;
        }
        while (from < abs) : (from += 1) {
            const settled = commandMv(l, self.wavePoint(p, from % p.n)) * share;
            vm = settled + (vm - settled) * decay;
        }
        // Only what was worked out is kept: the fake is otherwise unchanged by a reading.
        @constCast(self).vm_known = .{ .abs = abs, .vm = vm };
        return vm;
    }

    /// The model cell's current at `t_ns`, as the ADC input reads it, in counts.
    fn currentAt(self: *const FakeCed, t_ns: i128, number: u64) i16 {
        const l = &self.loopback.?;
        const total = l.rs_mohm + l.rm_mohm;
        var pa: f64 = undefined;
        const p_opt = self.playing;
        const moving = if (p_opt) |p| !p.armed and t_ns >= p.t_start and (p.killed_ns == null or t_ns < p.killed_ns.?) else false;
        if (!moving or l.resistor()) {
            // Settled (or a resistor): Ohm's law on the DAC's value now.
            pa = commandMv(l, self.dacAt(t_ns)) / (if (l.resistor()) l.rm_mohm else total) * 1000.0;
        } else {
            const p = p_opt.?;
            const at = self.pointAt(&p, t_ns);
            const vc = commandMv(l, self.wavePoint(&p, at.index));
            const vm0 = self.vmAt(&p, at.pass * p.n + at.index);
            const settled = vc * l.rm_mohm / total;
            const vm = settled + (vm0 - settled) * @exp(-(@as(f64, @floatFromInt(at.into_ns)) / 1e9) / l.tau());
            pa = (vc - vm) / l.rs_mohm * 1000.0;
        }
        pa += l.offset_pa;
        if (l.noise_pa > 0) pa += l.noise_pa * gaussian(number);
        const counts = @round(pa / l.pa_per_v / 5.0 * 32768.0);
        return @intFromFloat(std.math.clamp(counts, -32768, 32767));
    }

    /// Another cell on the headstage, from now: `rs` megohms into `rm` megohms and `cm` pF
    /// (`rs` or `cm` 0: a resistor of `rm`), with `noise` pA rms. Nothing without `loopback`.
    pub fn setCell(self: *FakeCed, rs: f64, rm: f64, cm: f64, noise: f64) void {
        const l = &(self.loopback orelse return);
        l.rs_mohm = rs;
        l.rm_mohm = rm;
        l.cm_pf = cm;
        l.noise_pa = noise;
        self.vm_known = null;
    }

    pub fn transport(self: *FakeCed) ced.Transport {
        return .{ .fake = self };
    }

    /// The last sampling command, as text.
    pub fn lastStart(self: *const FakeCed) []const u8 {
        return self.last_start[0..self.last_start_len];
    }

    /// How many samples (one channel's value each) the ADC has written by now.
    pub fn samplesWritten(self: *const FakeCed) u64 {
        const s = self.sampling orelse return 0;
        if (s.killed_at) |n| return n;
        if (s.armed) return 0;
        const elapsed: u128 = @intCast(@max(self.clock.now() - s.t_start, 0));
        const n: u64 = @intCast(elapsed * s.tick_hz / (@as(u128, s.div) * std.time.ns_per_s));
        return if (s.repeat) n else @min(n, s.slots);
    }

    // --- the transport's five calls -----------------------------------------------------

    pub fn sendChars(self: *FakeCed, chars: []const u8) usb.Error!void {
        // More than 64 in a transfer is what the driver calls "a 2270 problem".
        if (chars.len == 0 or chars.len > ced.packet_size) return error.Io;
        self.chars_received += chars.len;
        self.take(chars);
    }

    /// Executes the commands in `chars`, up to one that starts a block transfer: what
    /// follows it, and anything while a transfer is unfinished, is held until it is over.
    fn take(self: *FakeCed, chars: []const u8) void {
        for (chars, 0..) |c, i| {
            if (self.transfer != .none) {
                const rest = chars[i..];
                if (self.held_len + rest.len > self.held.len) @panic("FakeCed: more characters held than its buffer holds");
                @memcpy(self.held[self.held_len..][0..rest.len], rest);
                self.held_len += rest.len;
                return;
            }
            if (c != ';') {
                if (self.command_len == self.command.len) {
                    self.command_len = 0;
                    self.fail(255, 0);
                    continue;
                }
                self.command[self.command_len] = c;
                self.command_len += 1;
                continue;
            }
            const command = self.command[0..self.command_len];
            self.command_len = 0;
            if (command.len == 0) continue;
            self.commands += 1;
            self.execute(command);
        }
    }

    /// A block transfer is over: what was held meanwhile is executed.
    fn transferDone(self: *FakeCed) void {
        self.transfer = .none;
        self.blocks_done += 1;
        var held: [512]u8 = undefined;
        const n = self.held_len;
        @memcpy(held[0..n], self.held[0..n]);
        self.held_len = 0;
        self.take(held[0..n]);
    }

    pub fn readChars(self: *FakeCed, buf: *[ced.packet_size]u8, timeout_ms: u32) usb.Error!usize {
        if (self.text_head < self.text_len) {
            const n = @min(self.text_len - self.text_head, @min(self.packet_max, buf.len));
            for (buf[0..n], self.text[self.text_head..][0..n]) |*out, c| {
                out.* = if (self.set_bit7 and self.text_count % 2 == 1) c | 0x80 else c;
                self.text_count += 1;
            }
            self.text_head += n;
            if (self.text_head == self.text_len) {
                self.text_head = 0;
                self.text_len = 0;
            }
            return n;
        }
        if (self.request_len > 0) {
            const n = self.request_len;
            @memcpy(buf[0..n], self.request[0..n]);
            self.request_len = 0;
            return n;
        }
        self.clock.sleep(@as(u64, timeout_ms) * std.time.ns_per_ms);
        return 0;
    }

    pub fn blockOut(self: *FakeCed, data: []const u8) usb.Error!void {
        const left = switch (self.transfer) {
            .load => |n| n,
            .to1401 => |*t| {
                if (data.len > t.left or !self.ramFor(t.address + data.len)) return error.Io;
                @memcpy(self.ram[t.address..][0..data.len], data);
                t.address += data.len;
                t.left -= data.len;
                // Written under a waveform that plays: the cell follows the new one (as
                // if it always had: the model keeps no state between passes).
                self.vm_known = null;
                if (t.left == 0) self.transferDone();
                return;
            },
            else => return error.Io,
        };
        if (data.len > left or self.image_len + data.len > self.image.len) return error.Io;
        @memcpy(self.image[self.image_len..][0..data.len], data);
        self.image_len += data.len;
        if (data.len < left) {
            self.transfer = .{ .load = left - data.len };
            return;
        }
        switch (self.wanted) {
            .adcmem => self.loaded = true,
            .memdac => self.memdac_loaded = true,
            .digtim => self.digtim_loaded = true,
        }
        // Loading a command undoes the EVENT settings (seen 2026-12-10).
        self.event_d = 0;
        self.transferDone();
    }

    pub fn blockIn(self: *FakeCed, buf: []u8, timeout_ms: u32) usb.Error!usize {
        self.block_in_calls += 1;
        const t = switch (self.transfer) {
            .tohost => |*t| t,
            else => null,
        };
        if (t == null or self.withhold_blocks or buf.len == 0) {
            self.clock.sleep(@as(u64, timeout_ms) * std.time.ns_per_ms);
            return 0;
        }
        const tr = t.?;
        // More is coming than the host's read has room for, and the room is not whole
        // packets: the last packet overflows it, and the system fails the read (Linux:
        // EOVERFLOW). The 1401 goes on waiting to send.
        if (buf.len < tr.chunk_left and buf.len % 512 != 0) return error.Io;
        const n = @min(buf.len, @min(tr.chunk_left, self.block_in_max));
        for (buf[0..n], tr.address..) |*b, address| b.* = self.memoryByte(address);
        tr.address += n;
        tr.offset += n;
        tr.chunk_left -= n;
        if (tr.chunk_left == 0) {
            if (tr.later > 0) {
                self.blocks_done += 1;
                self.requestNextChunk();
            } else self.transferDone();
        }
        return n;
    }

    pub fn status(self: *FakeCed) usb.Error!ced.Status {
        return .{ .state = switch (self.transfer) {
            .none => 0,
            .tohost => 2,
            .load, .to1401 => 3,
        }, .err = 0 };
    }

    // --- the 1401 behind them -----------------------------------------------------------

    /// The byte at `address` of user memory: the newest sample written to that place, 0
    /// where none has been.
    fn memoryByte(self: *const FakeCed, address: usize) u8 {
        const stored: u8 = if (address < self.ram.len) self.ram[address] else 0;
        const s = self.sampling orelse return stored;
        if (address < s.base) return stored;
        const slot: u64 = (address - s.base) / 2;
        const written = self.samplesWritten();
        if (slot >= s.slots or written <= slot) return stored;
        // The last sample number below `written` that fell on this slot.
        const last = written - 1;
        const number = last - (last - slot) % s.slots;
        const channel = s.channels[@intCast(number % s.k)];
        const v: u16 = @bitCast(self.adcValue(&s, number, channel));
        return if ((address - s.base) % 2 == 0) @truncate(v) else @truncate(v >> 8);
    }

    /// What the ADC gave for sample `number` (counted over all channels) on input `channel`.
    fn adcValue(self: *const FakeCed, s: *const Sampling, number: u64, channel: u8) i16 {
        if (self.loopback) |l| {
            if (channel == l.command_adc or channel == l.current_adc) {
                const t_ns = s.t_start + @as(i128, @intCast(@as(u128, number) * s.div * std.time.ns_per_s / s.tick_hz));
                return if (channel == l.command_adc) self.dacAt(t_ns) else self.currentAt(t_ns, number);
            }
        }
        return switch (self.signal) {
            .counter => sampleValue(number / s.k, channel),
            .wave => waveValue(number / s.k, channel),
        };
    }

    fn reply(self: *FakeCed, comptime fmt: []const u8, args: anytype) void {
        const line = std.fmt.bufPrint(self.text[self.text_len..], fmt ++ "\r", args) catch
            @panic("FakeCed: more text waiting than its buffer holds");
        self.text_len += line.len;
    }

    fn fail(self: *FakeCed, code: u8, detail: u8) void {
        self.err = .{ code, detail };
    }

    /// Queues an ESC packet asking the host for a block: `code` 8 to the host, 9 to the 1401.
    fn requestBlock(self: *FakeCed, code: u8, offset: usize, size: usize) void {
        var n: usize = 0;
        self.request[n] = if (self.set_bit7) 0x1b | 0x80 else 0x1b;
        n += 1;
        self.request[n] = code | (@as(u8, self.request_area) << 4);
        n += 1;
        for ([_]usize{ offset, size + self.request_extra }) |v| {
            var b: [3]u8 = undefined;
            // 22 bits are all a request carries; the 1401 sends the low ones.
            const bytes = ced.writeHuff(&b, @intCast(v & ced.huff_max));
            @memcpy(self.request[n..][0..bytes.len], bytes);
            n += bytes.len;
        }
        self.request_len = n;
    }

    fn requestNextChunk(self: *FakeCed) void {
        const t = &self.transfer.tohost;
        t.chunk_left = @min(t.later, self.tohost_chunk);
        t.later -= t.chunk_left;
        self.requestBlock(8, t.offset, t.chunk_left);
    }

    fn execute(self: *FakeCed, command: []const u8) void {
        var fields_buf: [12][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, command, ',');
        while (it.next()) |f| : (n += 1) {
            // No command here has so many fields.
            if (n == fields_buf.len) return self.fail(255, 0);
            fields_buf[n] = f;
        }
        const f = fields_buf[0..n];
        const name = f[0];

        if (std.mem.eql(u8, command, "ERR")) {
            self.reply("{d},{d}", .{ self.err[0], self.err[1] });
            self.err = .{ 0, 0 };
        } else if (std.mem.eql(u8, command, "CLIST")) {
            // The Power1401's own commands (all 30.0 but RESET), then what was loaded.
            const built_in = [_][]const u8{ "DAC", "ADC", "ERR", "DIG", "TOHOST", "TO1401", "WRADR", "RDADR", "CLKEVT", "TIMER2", "MEMTOP", "EVENT", "CLOAD", "CLIST", "CLEAR", "KILL", "CONFIG", "INFO", "DGAIN", "GAIN", "ROM" };
            for (built_in) |b| self.reply("{s},30.0", .{b});
            self.reply("RESET,30.35", .{});
            if (self.loaded) self.reply("ADCMEM,30.8", .{});
            if (self.memdac_loaded) self.reply("MEMDAC,30.8", .{});
            if (self.digtim_loaded) self.reply("DIGTIM,30.8", .{});
            self.reply(",", .{});
        } else if (std.mem.eql(u8, command, "MEMTOP,?")) {
            self.reply("{d}", .{self.memtop});
        } else if (std.mem.eql(u8, command, "INFO,S,28")) {
            self.reply("35", .{});
        } else if (std.mem.eql(u8, name, "GAIN") and f.len == 3 and std.mem.eql(u8, f[1], "M")) {
            self.reply("5000", .{});
        } else if (std.mem.eql(u8, name, "CLOAD") and f.len == 3) {
            self.cload(f);
        } else if (std.mem.eql(u8, name, "TOHOST") and f.len == 4) {
            self.tohost(f);
        } else if (std.mem.eql(u8, name, "ADC") and f.len == 2) {
            // An immediate reading: the inputs' values on one line, with commas between.
            var line: [256]u8 = undefined;
            var w: std.Io.Writer = .fixed(&line);
            var inputs = std.mem.splitScalar(u8, f[1], ' ');
            var k: usize = 0;
            while (inputs.next()) |text| : (k += 1) {
                const input = std.fmt.parseInt(u8, text, 10) catch return self.fail(253, 1);
                var v: i16 = 0;
                if (self.loopback) |l| {
                    if (input == l.command_adc) v = self.dacAt(self.clock.now());
                }
                w.print("{s}{d}", .{ if (k > 0) "," else "", v }) catch return self.fail(253, 1);
            }
            self.reply("{s}", .{w.buffered()});
        } else if (std.mem.eql(u8, command, "DGAIN,M,0")) {
            self.reply("5000", .{});
        } else if (std.mem.eql(u8, name, "DAC") and f.len == 4 and std.mem.eql(u8, f[1], "0") and std.mem.eql(u8, f[3], "2")) {
            const v = std.fmt.parseInt(i16, f[2], 10) catch return self.fail(253, 1);
            // While a waveform plays it has the DAC; the value is what is left after it.
            self.dac0 = v;
            self.dac_writes += 1;
            self.dac_peak = @max(self.dac_peak, @abs(v));
        } else if (std.mem.eql(u8, name, "DAC") or std.mem.eql(u8, name, "DIG")) {
            self.forbidden += 1;
        } else if (std.mem.eql(u8, name, "TO1401") and f.len == 4) {
            const start = std.fmt.parseInt(usize, f[1], 10) catch return self.fail(253, 1);
            const size = std.fmt.parseInt(usize, f[2], 10) catch return self.fail(253, 1);
            if (!std.mem.eql(u8, f[3], "0") or size == 0 or start + size > self.memtop or !self.ramFor(start + size)) return self.fail(253, 1);
            self.to1401s += 1;
            self.biggest_transfer = @max(self.biggest_transfer, size);
            self.transfer = .{ .to1401 = .{ .address = start, .left = size } };
            self.requestBlock(9, 0, size);
        } else if (std.mem.eql(u8, name, "EVENT") and f.len == 3) {
            const v = std.fmt.parseInt(u8, f[2], 10) catch return self.fail(253, 1);
            if (std.mem.eql(u8, f[1], "D")) self.event_d = v;
        } else if (std.mem.eql(u8, name, "MEMDAC")) {
            if (!self.memdac_loaded) {
                self.wanted = .memdac;
                return self.fail(255, 0);
            }
            if (f.len == 1) return;
            if (std.mem.eql(u8, f[1], "I")) return self.startMemdac(command, f);
            if (f.len != 2) return self.fail(253, 1);
            if (std.mem.eql(u8, f[1], "K")) {
                self.memdac_kills += 1;
                if (self.playing) |*p| {
                    if (p.killed_ns == null) {
                        // The DAC stays where the waveform left it.
                        self.dac0 = self.dacAt(self.clock.now());
                        p.killed_ns = self.clock.now();
                        p.armed = false;
                    }
                }
            } else if (std.mem.eql(u8, f[1], "?")) {
                const on = if (self.playing) |p| p.killed_ns == null else false;
                self.reply("{d}", .{@intFromBool(on)});
            } else self.fail(253, 1);
        } else if (std.mem.eql(u8, name, "DIGTIM")) {
            if (!self.digtim_loaded) {
                self.wanted = .digtim;
                return self.fail(255, 0);
            }
            if (f.len == 1) return;
            self.digtimCommand(f);
        } else if (std.mem.eql(u8, name, "ADCMEM")) {
            // A command file: unknown to the 1401 until it is loaded.
            if (!self.loaded) {
                self.wanted = .adcmem;
                return self.fail(255, 0);
            }
            if (f.len == 1) return;
            if (std.mem.eql(u8, f[1], "I")) return self.startSampling(command, f);
            if (f.len != 2) return self.fail(253, 1);
            self.adcmemQuery(f[1]);
        } else {
            self.fail(255, 0);
        }
    }

    /// `MEMDAC,I,2,st,sz,chan,rpts,clock,pre,cnt`
    fn startMemdac(self: *FakeCed, command: []const u8, f: []const []const u8) void {
        if (f.len != 10 or !std.mem.eql(u8, f[2], "2")) return self.fail(253, 1);
        const start = std.fmt.parseInt(usize, f[3], 10) catch return self.fail(253, 1);
        const size = std.fmt.parseInt(usize, f[4], 10) catch return self.fail(253, 1);
        if (!std.mem.eql(u8, f[5], "0")) {
            self.forbidden += 1;
            return;
        }
        const repeats = std.fmt.parseInt(u64, f[6], 10) catch return self.fail(253, 1);
        const clock = parseClock(f[7]) orelse return self.fail(253, 1);
        const pre = std.fmt.parseInt(u64, f[8], 10) catch return self.fail(253, 1);
        const cnt = std.fmt.parseInt(u64, f[9], 10) catch return self.fail(253, 1);
        if (size == 0 or size % 2 != 0 or start + size > self.memtop or !self.ramFor(start + size) or
            pre < 2 or pre > 65535 or cnt < 2 or cnt > 65535) return self.fail(253, 1);
        const p: Playing = .{ .start = start, .n = size / 2, .repeats = repeats, .tick_hz = clock.tick_hz, .div = pre * cnt, .armed = clock.armed, .t_start = self.clock.now(), .before = self.dacAt(self.clock.now()) };
        self.playing = p;
        self.vm_known = null;
        self.memdac_starts += 1;
        @memcpy(self.last_memdac[0..command.len], command);
        self.last_memdac_len = command.len;
    }

    const ClockField = struct { tick_hz: u64, armed: bool };

    /// "C", "H" or "T", and a T after it for a start that waits for an event.
    fn parseClock(text: []const u8) ?ClockField {
        if (text.len < 1 or text.len > 2 or (text.len == 2 and text[1] != 'T')) return null;
        const tick: u64 = switch (text[0]) {
            'C' => 1_000_000,
            'H' => 4_000_000,
            'T' => 10_000_000,
            else => return null,
        };
        return .{ .tick_hz = tick, .armed = text.len == 2 };
    }

    fn digtimCommand(self: *FakeCed, f: []const []const u8) void {
        const d = &self.digtim;
        const what = f[1];
        if (std.mem.eql(u8, what, "SI") and f.len == 4) {
            const size = std.fmt.parseInt(usize, f[3], 10) catch return self.fail(253, 1);
            self.digtim_table_at = std.fmt.parseInt(usize, f[2], 10) catch return self.fail(253, 1);
            d.* = .{ .booked = size / 16, .events = d.events };
        } else if (std.mem.eql(u8, what, "A") and f.len == 5) {
            const mask = std.fmt.parseInt(u16, f[2], 10) catch return self.fail(253, 1);
            const state = std.fmt.parseInt(u16, f[3], 10) catch return self.fail(253, 1);
            const count = std.fmt.parseInt(u64, f[4], 10) catch return self.fail(253, 1);
            if (d.n >= d.booked or d.n >= d.slices.len or count < 2) return self.fail(253, 1);
            d.slices[d.n] = .{ .mask = mask, .state = state, .count = count };
            d.n += 1;
            self.digtim_bits |= mask | state;
        } else if (std.mem.eql(u8, what, "OB")) {
            d.events = true;
        } else if (std.mem.eql(u8, what, "OD")) {
            d.events = false;
        } else if (std.mem.eql(u8, what, "K")) {
            d.n = 0;
        } else if (parseClock(what)) |clock| {
            if (f.len < 4) return self.fail(253, 1);
            const pre1 = std.fmt.parseInt(u64, f[2], 10) catch return self.fail(253, 1);
            const pre2 = std.fmt.parseInt(u64, f[3], 10) catch return self.fail(253, 1);
            self.digtim_runs += 1;
            // Waiting for E2: seen never to start (2026-12-10).
            if (clock.armed) return;
            const unit_ns: i128 = @intCast(@as(u128, pre1) * pre2 * std.time.ns_per_s / clock.tick_hz);
            var t = self.clock.now();
            var e3 = false;
            var e4 = false;
            for (d.slices[0..d.n]) |slice| {
                // A slice's state is out when the slice ends.
                t += unit_ns * @as(i128, @intCast(slice.count));
                if (!d.events) continue;
                const high = slice.mask & slice.state & self.event_d;
                if (high & 8 != 0 and !e3) {
                    e3 = true;
                    if (self.playing) |*p| {
                        if (p.armed) {
                            p.armed = false;
                            p.t_start = t;
                        }
                    }
                }
                if (high & 16 != 0 and !e4) {
                    e4 = true;
                    if (self.sampling) |*s| {
                        if (s.armed) {
                            s.armed = false;
                            s.t_start = t;
                        }
                    }
                }
            }
        } else self.fail(253, 1);
    }

    fn cload(self: *FakeCed, f: []const []const u8) void {
        const offset = std.fmt.parseInt(usize, f[1], 10) catch return self.fail(253, 1);
        if (offset != 0 or f[2].len < 2 or f[2][0] != '$') return self.fail(253, 1);
        const size = std.fmt.parseInt(usize, f[2][1..], 16) catch return self.fail(253, 1);
        if (size == 0 or size > self.image.len) return self.fail(253, 1);
        self.cloads += 1;
        self.image_len = 0;
        self.transfer = .{ .load = size };
        self.requestBlock(9, 0, size);
    }

    fn tohost(self: *FakeCed, f: []const []const u8) void {
        const start = std.fmt.parseInt(usize, f[1], 10) catch return self.fail(253, 1);
        const size = std.fmt.parseInt(usize, f[2], 10) catch return self.fail(253, 1);
        const area = std.fmt.parseInt(usize, f[3], 10) catch return self.fail(253, 1);
        if (area != 0 or size == 0 or start + size > self.memtop) return self.fail(253, 1);
        self.tohosts += 1;
        self.transfer = .{ .tohost = .{ .address = start, .offset = 0, .chunk_left = 0, .later = size } };
        self.requestNextChunk();
    }

    /// `ADCMEM,I,2,st,sz,chan[ chan...],rpt,clock,pre,cnt`
    fn startSampling(self: *FakeCed, command: []const u8, f: []const []const u8) void {
        if (f.len != 10 or !std.mem.eql(u8, f[2], "2")) return self.fail(253, 1);
        var s: Sampling = .{ .channels = undefined, .k = 0, .slots = 0, .repeat = false, .tick_hz = 0, .div = 0, .t_start = self.clock.now() };
        const start = std.fmt.parseInt(usize, f[3], 10) catch return self.fail(253, 1);
        const size = std.fmt.parseInt(usize, f[4], 10) catch return self.fail(253, 1);
        var channels = std.mem.splitScalar(u8, f[5], ' ');
        while (channels.next()) |c| : (s.k += 1) {
            if (s.k == s.channels.len) return self.fail(253, 1);
            s.channels[s.k] = std.fmt.parseInt(u8, c, 10) catch return self.fail(253, 1);
        }
        const repeats = std.fmt.parseInt(u32, f[6], 10) catch return self.fail(253, 1);
        const clock = parseClock(f[7]) orelse return self.fail(253, 1);
        s.tick_hz = clock.tick_hz;
        s.armed = clock.armed;
        s.base = start;
        const pre = std.fmt.parseInt(u64, f[8], 10) catch return self.fail(253, 1);
        const cnt = std.fmt.parseInt(u64, f[9], 10) catch return self.fail(253, 1);
        // Two halves of whole frames (the manual: error 253,1 for an odd count); one pass or
        // for ever; dividers of 2 to 65535.
        if (size == 0 or start + size > self.memtop or size % (4 * s.k) != 0 or size > self.memtop or repeats > 1 or
            pre < 2 or pre > 65535 or cnt < 2 or cnt > 65535) return self.fail(253, 1);
        s.slots = size / 2;
        s.repeat = repeats == 0;
        s.div = pre * cnt;
        self.sampling = s;
        self.starts += 1;
        @memcpy(self.last_start[0..command.len], command);
        self.last_start_len = command.len;
    }

    fn adcmemQuery(self: *FakeCed, what: []const u8) void {
        const written = self.samplesWritten();
        if (std.mem.eql(u8, what, "K")) {
            self.kills += 1;
            if (self.sampling) |*s| {
                if (s.killed_at == null) s.killed_at = written;
            }
        } else if (std.mem.eql(u8, what, "?")) {
            const s = self.sampling orelse return self.reply("-128", .{});
            if (s.killed_at != null or (!s.repeat and written >= s.slots)) return self.reply("0", .{});
            self.reply("{d}", .{@as(u8, if (written % s.slots < s.slots / 2) 1 else 2)});
        } else if (std.mem.eql(u8, what, "P")) {
            const s = self.sampling orelse return self.reply("0", .{});
            self.reply("{d}", .{written % s.slots * 2});
        } else {
            self.fail(253, 1);
        }
    }
};
