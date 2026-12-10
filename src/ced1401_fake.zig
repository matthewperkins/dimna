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
//!   that the driver's handling of it can be tested. `ADCMEM,S;` and a start address other
//!   than 0 are not imitated (error 253,1).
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

    const Transfer = union(enum) {
        none,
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
    };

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
            else => return error.Io,
        };
        if (data.len > left or self.image_len + data.len > self.image.len) return error.Io;
        @memcpy(self.image[self.image_len..][0..data.len], data);
        self.image_len += data.len;
        if (data.len < left) {
            self.transfer = .{ .load = left - data.len };
            return;
        }
        self.loaded = true;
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
            .load => 3,
        }, .err = 0 };
    }

    // --- the 1401 behind them -----------------------------------------------------------

    /// The byte at `address` of user memory: the newest sample written to that place, 0
    /// where none has been.
    fn memoryByte(self: *const FakeCed, address: usize) u8 {
        const s = self.sampling orelse return 0;
        const slot: u64 = address / 2;
        const written = self.samplesWritten();
        if (slot >= s.slots or written <= slot) return 0;
        // The last sample number below `written` that fell on this slot.
        const last = written - 1;
        const number = last - (last - slot) % s.slots;
        const channel = s.channels[@intCast(number % s.k)];
        const v: u16 = @bitCast(switch (self.signal) {
            .counter => sampleValue(number / s.k, channel),
            .wave => waveValue(number / s.k, channel),
        });
        return if (address % 2 == 0) @truncate(v) else @truncate(v >> 8);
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
        } else if (std.mem.eql(u8, name, "ADCMEM")) {
            // A command file: unknown to the 1401 until it is loaded.
            if (!self.loaded) return self.fail(255, 0);
            if (f.len == 1) return;
            if (std.mem.eql(u8, f[1], "I")) return self.startSampling(command, f);
            if (f.len != 2) return self.fail(253, 1);
            self.adcmemQuery(f[1]);
        } else {
            self.fail(255, 0);
        }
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
        s.tick_hz = if (std.mem.eql(u8, f[7], "C")) 1_000_000 else if (std.mem.eql(u8, f[7], "H")) 4_000_000 else if (std.mem.eql(u8, f[7], "T")) 10_000_000 else return self.fail(253, 1);
        const pre = std.fmt.parseInt(u64, f[8], 10) catch return self.fail(253, 1);
        const cnt = std.fmt.parseInt(u64, f[9], 10) catch return self.fail(253, 1);
        // Start address 0 only; two halves of whole frames (the manual: error 253,1 for an
        // odd count); one pass or for ever; dividers of 2 to 65535.
        if (start != 0 or size == 0 or size % (4 * s.k) != 0 or size > self.memtop or repeats > 1 or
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
