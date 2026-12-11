// SPDX-License-Identifier: GPL-2.0-or-later
//
// The protocol here comes from CED's GPL Linux driver for the 1401 (usb1401.c, ced_ioc.c,
// use1401.c; GPL-2 or later, (C) 2010 Cambridge Electronic Design Ltd), by way of a Python
// prototype written from it (ced1401.py, GPL-2.0-or-later, in the Spike2v7_linux
// repository). dimna as a whole is under GPL version 3, which "or later" allows.

//! The CED 1401 (a laboratory interface: ADC inputs sampled into its own memory) over USB:
//! its text commands, the replies, the block transfers it asks for, and on those a single
//! sweep and continuous sampling. A port of the Python prototype `ced1401.py`, which was
//! run against a Power1401; **this file has only been run against `FakeCed`**
//! (`ced1401_fake.zig`), never against a 1401.
//!
//! How the 1401 talks (CED's driver, header comment of usb1401.c; a 1401 with three
//! endpoints, which is what a Power1401 reports):
//!
//!   control endpoint   vendor requests: GET_STATUS (0xC0 0x00) and DB_CHARS (0x40 0x5D,
//!                      characters to the 1401, at most 64 per transfer)
//!   0x81 interrupt IN  characters from the 1401: text replies ended by CR, and packets
//!                      that start with ESC, which ask the host for a block transfer
//!   0x02 bulk OUT      block data to the 1401
//!   0x83 bulk IN       block data to the host
//!
//! Those five things are the `Transport`. Everything above it is the same for the real
//! device (`UsbTransport`, written but never run) and the fake.
//!
//! Hardware safety, enforced and not only intended:
//!
//! - `Ced1401.send` refuses, before a byte is sent, any text that is not made of the
//!   commands `allowed` knows: reading commands, loading a command into the 1401's RAM, and
//!   sampling to memory. Nothing that writes the EEPROM or flash (`CONFIG`, `ROM`,
//!   `WRADR`), and no `RESET`, `CLEAR` or `KILL`. A command is added there only with its
//!   source in the comment.
//! - Outputs (since 2026-12-10): DAC 0 only, at once (`DAC,0,v,2;`) or as a waveform played
//!   from 1401 memory (`MEMDAC`), and the internal events E3 and E4 that start `MEMDAC` and
//!   `ADCMEM` together (`DIGTIM` with mask 24 only). No `DIG,O`, no DAC 1, and no `DIGTIM`
//!   slice that touches a digital output bit the front panel has (bits 8 and 9: masks 1 and
//!   2): on the rig one of those triggers a stimulator.
//! - **The DAC limit** (`Ced1401.dac_limit_mv`, 0 until the caller sets it from the config):
//!   no value beyond it is sent to the DAC at once, and no waveform with a sample beyond
//!   it is written to the 1401. `MEMDAC` is only ever told to play the memory the last
//!   checked waveform was written to, and sampling is refused a buffer that overlaps it.
//! - `UsbTransport.vendorRequest` refuses any control request but the two above. The
//!   driver's debug requests (0x50 to 0x5C: peek, poke, ramp) cannot be sent. Tests here and
//!   in `ft600.zig` check that this file makes no control transfer anywhere else.
//!
//! Words: a *frame* is one sample of every channel (2 bytes per channel, little-endian
//! i16), in the order the channels were given. The 1401 samples one channel per tick of its
//! clock, in turn, so a frame's channels are one tick apart, not simultaneous.

const std = @import("std");
const builtin = @import("builtin");
const usb = @import("usb.zig");
const os = @import("os.zig");
const FakeCed = @import("ced1401_fake.zig").FakeCed;

pub const vendor_id: u16 = 0x0525;
pub const product_id: u16 = 0xa0f0;

const ep_chars_in: u8 = 0x81;
const ep_block_out: u8 = 0x02;
const ep_block_in: u8 = 0x83;

/// The largest number of characters in one transfer, either way.
pub const packet_size = 64;
/// The most channels one `ADCMEM` command samples (the prototype's limit).
pub const max_channels = 32;

const esc: u8 = 0x1b;

pub const Error = usb.Error || error{
    /// The text is not made of commands on the allowed list. Nothing was sent.
    NotAllowed,
    /// A control request other than GET_STATUS and DB_CHARS. Nothing was sent.
    ForbiddenRequest,
    /// The 1401 sent no reply line in the time allowed.
    NoReply,
    /// A reply that is not what the command should give (more lines, or not a number).
    BadReply,
    /// A reply longer than the buffer given for it.
    ReplyTooLong,
    /// A block-transfer request too short to hold its offset and size.
    BadBlockRequest,
    /// A block-transfer request of another kind or area than expected, when none was
    /// expected, or reaching beyond the area.
    UnexpectedBlockRequest,
    /// A block transfer that stopped part-way.
    BlockStalled,
    /// The command is not in the 1401 and no command file was given to load.
    CommandNotLoaded,
    /// A command file shorter than its header says.
    BadCommandFile,
    /// `CLOAD` asked for no block, or `ERR` was not `0,0` after it.
    LoadFailed,
    /// A wrong argument: no channel or too many, an odd count, a buffer of the wrong size.
    BadArgument,
    /// No pair of clock dividers gives the rate asked for.
    NoClockDivider,
    /// A sweep did not finish in its time plus 5 s. `ADCMEM,K;` was sent.
    SamplingTimeout,
    /// `ADCMEM,?;` answered -1: the 1401 missed samples.
    MissedSamples,
    /// `ERR` was not `0,0` after a sweep.
    DeviceError,
    /// The 1401 did not ask for the block `TOHOST` should bring.
    TohostStalled,
    /// Continuous sampling: so long passed between two position queries that the 1401 may
    /// have overwritten data not yet fetched. Sampling was stopped; nothing is patched over.
    Overrun,
    /// `Stream.next` after the stream stopped.
    NotRunning,
    /// A DAC value, or a sample of a waveform, beyond `Ced1401.dac_limit_mv`, or beyond what
    /// the DAC can give. Nothing was sent.
    DacLimit,
    /// No waveform has been written (`uploadWaveform`) for `MEMDAC` to play, or the memory
    /// asked for overlaps it.
    NoWaveform,
    /// The 1401 did not ask for the block `TO1401` should take.
    To1401Stalled,
};

// --- time ------------------------------------------------------------------------------

/// Where the time comes from, so that a test (or the fake) can supply its own. Nanoseconds
/// on a clock that does not go back.
pub const Clock = struct {
    ctx: ?*anyopaque = null,
    nowFn: *const fn (ctx: ?*anyopaque) i128,
    sleepFn: *const fn (ctx: ?*anyopaque, ns: u64) void,

    pub fn now(self: Clock) i128 {
        return self.nowFn(self.ctx);
    }
    pub fn sleep(self: Clock, ns: u64) void {
        self.sleepFn(self.ctx, ns);
    }

    /// The monotonic clock the rest of dimna reads (`os.nowNs`).
    pub const system: Clock = .{ .nowFn = systemNow, .sleepFn = systemSleep };
    fn systemNow(_: ?*anyopaque) i128 {
        return os.nowNs();
    }
    fn systemSleep(_: ?*anyopaque, ns: u64) void {
        os.sleepNs(ns);
    }
};

const ns_per_ms = 1_000_000;
const ns_per_s = 1_000_000_000;

// --- the transport ---------------------------------------------------------------------

/// GET_STATUS. State 0 is idle, 2 sending a block to the host, 3 reading a block from the
/// host, 4 sending an escape sequence; bit 7 means the self-test is running
/// (`ced_get_state()` in the driver).
pub const Status = struct { state: u32, err: u32 };

/// The five things the 1401 does on USB: the real device or the fake. One call at a time,
/// on the caller's thread.
pub const Transport = union(enum) {
    usb: *UsbTransport,
    fake: *FakeCed,

    /// Characters to the 1401, at most `packet_size` of them.
    pub fn sendChars(self: Transport, chars: []const u8) usb.Error!void {
        switch (self) {
            .usb => |t| try t.sendChars(chars),
            .fake => |t| try t.sendChars(chars),
        }
    }
    /// One packet of characters from the 1401, waiting up to `timeout_ms`. Returns how many
    /// arrived; 0 when none did.
    pub fn readChars(self: Transport, buf: *[packet_size]u8, timeout_ms: u32) usb.Error!usize {
        return switch (self) {
            .usb => |t| try t.readChars(buf, timeout_ms),
            .fake => |t| try t.readChars(buf, timeout_ms),
        };
    }
    /// Block data to the 1401: all of `data`.
    pub fn blockOut(self: Transport, data: []const u8) usb.Error!void {
        switch (self) {
            .usb => |t| try t.blockOut(data),
            .fake => |t| try t.blockOut(data),
        }
    }
    /// Block data from the 1401, up to `buf.len` bytes, waiting up to `timeout_ms`. Returns
    /// how many arrived; 0 when none did.
    pub fn blockIn(self: Transport, buf: []u8, timeout_ms: u32) usb.Error!usize {
        return switch (self) {
            .usb => |t| try t.blockIn(buf, timeout_ms),
            .fake => |t| try t.blockIn(buf, timeout_ms),
        };
    }
    pub fn status(self: Transport) Error!Status {
        return switch (self) {
            .usb => |t| try t.status(),
            .fake => |t| try t.status(),
        };
    }
};

/// The only control requests (bmRequestType, bRequest) that may be sent to a 1401. The
/// driver's debug requests (0x40 with 0x50 to 0x5C; 0x52 is poke) and its self-test (0x53)
/// may never be added here.
const allowed_requests = [_][2]u8{
    .{ 0xc0, 0x00 }, // GET_STATUS: read state and error
    .{ 0x40, 0x5d }, // DB_CHARS: characters to the 1401
};

fn allowedRequest(request_type: u8, request: u8) bool {
    for (allowed_requests) |r| {
        if (r[0] == request_type and r[1] == request) return true;
    }
    return false;
}

/// The 1401 itself, on dimna's USB layer. **Written from the prototype and never run**: no
/// test calls a function of it that reaches a device. It takes a `usb.Device` that is open
/// with interface 0 claimed; finding and opening a 1401 is not written yet.
pub const UsbTransport = struct {
    dev: usb.Device,

    /// The only place in this file that makes a control transfer. Refuses a request not in
    /// `allowed_requests` before it reaches the system.
    fn vendorRequest(self: *UsbTransport, request_type: u8, request: u8, data: []u8) Error!usize {
        if (!allowedRequest(request_type, request)) return error.ForbiddenRequest;
        return self.dev.control(request_type, request, 0, 0, data, 1000);
    }

    pub fn sendChars(self: *UsbTransport, chars: []const u8) usb.Error!void {
        // 64 at a time: "a 2270 problem" (ced_send_chars() in usb1401.c).
        if (chars.len > packet_size) return error.Io;
        var copy: [packet_size]u8 = undefined;
        @memcpy(copy[0..chars.len], chars);
        const moved = self.vendorRequest(0x40, 0x5d, copy[0..chars.len]) catch |e| return notForbidden(e);
        if (moved != chars.len) return error.Io;
    }

    pub fn readChars(self: *UsbTransport, buf: *[packet_size]u8, timeout_ms: u32) usb.Error!usize {
        // macOS's backend has no interrupt transfer yet (`usb.zig`): there this compiles
        // and fails, until it has one.
        if (!@hasDecl(usb.Device, "interrupt")) return error.Io;
        return (try self.dev.interrupt(ep_chars_in, buf, @intCast(timeout_ms))).actual;
    }

    pub fn blockOut(self: *UsbTransport, data: []const u8) usb.Error!void {
        // The USB layer takes `[]u8` for both directions and only reads an OUT buffer.
        const t = try self.dev.bulk(ep_block_out, @constCast(data), 5000);
        if (t.actual != data.len) return error.Io;
    }

    pub fn blockIn(self: *UsbTransport, buf: []u8, timeout_ms: u32) usb.Error!usize {
        return (try self.dev.bulk(ep_block_in, buf, @intCast(timeout_ms))).actual;
    }

    pub fn status(self: *UsbTransport) usb.Error!Status {
        var raw: [8]u8 = undefined;
        const moved = self.vendorRequest(0xc0, 0x00, &raw) catch |e| return notForbidden(e);
        if (moved != raw.len) return error.Io;
        return .{ .state = std.mem.readInt(u32, raw[0..4], .little), .err = std.mem.readInt(u32, raw[4..8], .little) };
    }

    /// The two requests made above are on the list, so `ForbiddenRequest` cannot come back.
    fn notForbidden(e: Error) usb.Error {
        return switch (e) {
            error.NotFound, error.AccessDenied, error.Busy, error.NoDevice, error.Stall, error.Io => |u| u,
            else => unreachable,
        };
    }
};

// --- the model -------------------------------------------------------------------------

/// The 1401's type from its USB bcdDevice, as `ced_probe()` in usb1401.c has it: a high
/// byte of 0 is type 2, any other value i is type i + 2.
pub fn modelType(bcd_device: u16) u8 {
    const i: u8 = @intCast(bcd_device >> 8);
    return if (i == 0) 2 else i +| 2;
}

pub fn modelName(model_type: u8) []const u8 {
    return switch (model_type) {
        2 => "Micro1401",
        3 => "Power1401",
        4 => "Micro1401 mk II",
        5 => "Power1401 mk II",
        6 => "Micro1401-3",
        7 => "Power1401-3",
        else => "unknown 1401",
    };
}

/// The extension of this type's command files: `.ARM` for type 2, `.ARN` for a Power1401
/// (`ExtForType` in use1401.c). `ADCMEM.ARN` is the file to give `load` for a Power1401.
pub fn commandFileExt(model_type: u8) [4]u8 {
    return .{ '.', 'A', 'R', 'M' +% (model_type -% 2) };
}

// --- the allowed list ------------------------------------------------------------------

/// Reads one command from its start, piece by piece. Each function moves on and returns
/// true when its piece is there.
const Scan = struct {
    s: []const u8,
    i: usize = 0,

    fn lit(self: *Scan, t: []const u8) bool {
        if (!std.mem.startsWith(u8, self.s[self.i..], t)) return false;
        self.i += t.len;
        return true;
    }
    /// One character of `set`.
    fn oneOf(self: *Scan, set: []const u8) bool {
        if (self.i >= self.s.len or std.mem.indexOfScalar(u8, set, self.s[self.i]) == null) return false;
        self.i += 1;
        return true;
    }
    /// One or more of `set`.
    fn run(self: *Scan, set: []const u8) bool {
        const start = self.i;
        while (self.oneOf(set)) {}
        return self.i > start;
    }
    /// `t` if it is there; true either way.
    fn optional(self: *Scan, t: []const u8) bool {
        _ = self.lit(t);
        return true;
    }
    /// From `min` to `max` digits.
    fn digits(self: *Scan, min: usize, max: usize) bool {
        const start = self.i;
        while (self.i - start < max and self.oneOf("0123456789")) {}
        return self.i - start >= min;
    }
    /// A decimal number: one or more digits.
    fn number(self: *Scan) bool {
        return self.run("0123456789");
    }
    /// 1 to 32 numbers with one space between them: a list of channels.
    fn channels(self: *Scan) bool {
        if (!self.number()) return false;
        var n: usize = 1;
        while (self.lit(" ")) : (n += 1) {
            if (n == max_channels or !self.number()) return false;
        }
        return true;
    }
    /// The text ends here.
    fn end(self: *Scan) bool {
        return self.i == self.s.len;
    }
};

/// Whether `command` (one command, with its `;`) may be sent. Each form says where it is
/// documented; "manual" is CED's "1401 family programming manual" (PROGMANW.pdf, Oct 2019).
fn allowedCommand(command: []const u8) bool {
    const whole = [_][]const u8{
        "ERR;", // use1401.c U14CheckErr: read and clear the error codes
        "MEMTOP,?;", // use1401.c U14GetUserMemorySize
        "INFO,S,28;", // use1401.c U14MonitorRev (Power1401 mk II onwards)
        "CLIST;", // use1401.c U14MonitorRev: the commands and their versions
        // use1401.c U14Ld: the bare name, followed by ERR (255 = not loaded). By name on
        // purpose: any name followed by `;` would also let RESET; and KILL; through.
        "ADCMEM;",
        // The same for the two other command files this driver uses.
        "MEMDAC;",
        "DIGTIM;",
        "DGAIN,M,0;", // manual p.31: DAC 0's full scale in mV (a read)
        // Manual p.52: DIGTIM's outputs are the digital outputs and the internal events
        // (OB). Not OD (digital outputs only) or OI.
        "DIGTIM,OB;",
        // Manual p.56 (example 11): E3 and E4 taken from DIGTIM instead of the rear
        // connector (24 = bits 3 and 4), or from the connector again (0); level mode.
        // Loading any command undoes them.
        "EVENT,D,0;",
        "EVENT,D,24;",
        "EVENT,M,0;",
    };
    for (whole) |w| {
        if (std.mem.eql(u8, command, w)) return true;
    }
    var s: Scan = undefined;

    // Manual p.30: ADC,chan[ chan...];  an immediate reading of ADC inputs.
    s = .{ .s = command };
    if (s.lit("ADC,") and s.channels() and s.lit(";") and s.end()) return true;

    // Manual p.30: ADC gain queries (N count, R index, G gain %, L list, M range in mV).
    s = .{ .s = command };
    if (s.lit("GAIN,") and s.oneOf("NRGLM") and s.lit(",") and s.number() and s.lit(";") and s.end()) return true;

    // Manual p.14, use1401.c U14LdCmd: CLOAD,hoOff,size loads a command into the 1401's RAM
    // (lost at power-off). Offset 0 only; the size in upper-case hexadecimal.
    s = .{ .s = command };
    if (s.lit("CLOAD,0,$") and s.run("0123456789ABCDEF") and s.lit(";") and s.end()) return true;

    // Manual p.33: ADCMEM,I,2,st,sz,chan[ chan...],rpt,clock,pre,cnt  sampling to 1401
    // memory. Internal clocks only (C 1 MHz, H 4 MHz, T 10 MHz), which a T after the letter
    // makes wait for event E4 before they start; the external-convert forms are not allowed.
    s = .{ .s = command };
    if (s.lit("ADCMEM,I,2,") and s.number() and s.lit(",") and s.number() and s.lit(",") and s.channels() and
        s.lit(",") and s.number() and s.lit(",") and s.oneOf("CHT") and s.optional("T") and s.lit(",") and s.number() and
        s.lit(",") and s.number() and s.lit(";") and s.end()) return true;

    // Manual p.33-34: kill, stop, status, position of ADCMEM's sampling.
    s = .{ .s = command };
    if (s.lit("ADCMEM,") and s.oneOf("KS?P") and s.lit(";") and s.end()) return true;

    // Manual p.21: TOHOST,st,sz,area  fetch 1401 memory by block transfer.
    s = .{ .s = command };
    if (s.lit("TOHOST,") and s.number() and s.lit(",") and s.number() and s.lit(",") and s.number() and
        s.lit(";") and s.end()) return true;

    // --- outputs: DAC 0 and the internal events only (see the top of the file) ---

    // Manual p.31: DAC,chan,value,2  DAC 0 to a 16-bit value. Not DAC 1.
    s = .{ .s = command };
    if (s.lit("DAC,0,") and s.optional("-") and s.digits(1, 5) and s.lit(",2;") and s.end()) return true;

    // Manual p.21: TO1401,st,sz,area  host memory to 1401 memory by block transfer.
    s = .{ .s = command };
    if (s.lit("TO1401,") and s.number() and s.lit(",") and s.number() and s.lit(",0;") and s.end()) return true;

    // Manual p.43: MEMDAC,I,2,st,sz,chan,rpts,clock,pre,cnt  plays 1401 memory to a DAC.
    // DAC 0 only. rpts 0 is for ever. A T after the clock letter waits for event E3.
    s = .{ .s = command };
    if (s.lit("MEMDAC,I,2,") and s.number() and s.lit(",") and s.number() and s.lit(",0,") and s.number() and
        s.lit(",") and s.oneOf("CHT") and s.optional("T") and s.lit(",") and s.number() and s.lit(",") and
        s.number() and s.lit(";") and s.end()) return true;
    s = .{ .s = command };
    if (s.lit("MEMDAC,") and s.oneOf("KS?P") and s.lit(";") and s.end()) return true;

    // Manual p.52: DIGTIM,SI,st,sz books and zeroes the table of slices (16 bytes each).
    s = .{ .s = command };
    if (s.lit("DIGTIM,SI,") and s.number() and s.lit(",") and s.number() and s.lit(";") and s.end()) return true;
    // DIGTIM,A,mask,state,count  a slice. Mask 24 only: E3 and E4 (output bits 11 and 12).
    // Never a mask or state with 1 or 2 in it (output bits 8 and 9, the front panel's
    // Digital Outputs 0 and 1).
    s = .{ .s = command };
    if (s.lit("DIGTIM,A,24,") and (s.lit("24,") or s.lit("0,")) and s.number() and s.lit(";") and s.end()) return true;
    // DIGTIM,clock,pre1,pre2[,repeat]  runs the table. Without the T that waits for E2
    // (seen not to start on the Power1401, 2026-12-10).
    s = .{ .s = command };
    if (s.lit("DIGTIM,") and s.oneOf("CHT") and s.lit(",") and s.number() and s.lit(",") and s.number() and
        (s.lit(";") or (s.lit(",") and s.number() and s.lit(";"))) and s.end()) return true;
    s = .{ .s = command };
    if (s.lit("DIGTIM,") and s.oneOf("?SK") and s.lit(";") and s.end()) return true;

    return false;
}

/// Whether `text` may be sent: one or more commands, each ended by `;` and each allowed. An
/// empty command (a `;` at the start, as in `;ERR;`) is passed over.
pub fn allowed(text: []const u8) bool {
    if (text.len == 0 or text[text.len - 1] != ';') return false;
    var commands: usize = 0;
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, start, ';')) |semi| : (start = semi + 1) {
        if (semi == start) continue;
        if (!allowedCommand(text[start .. semi + 1])) return false;
        commands += 1;
    }
    return commands > 0;
}

// --- block-transfer requests -----------------------------------------------------------

/// The largest number `readHuff` and `writeHuff` carry (22 bits in 3 bytes).
pub const huff_max = 0x3f_ffff;

/// A number of 1 to 3 bytes at `pkt[i.*]` (`ced_read_huff()` in usb1401.c): bit 7 of the
/// first byte says a second follows, bit 14 of those two that a third does. Moves `i` past it.
pub fn readHuff(pkt: []const u8, i: *usize) error{BadBlockRequest}!u32 {
    if (i.* >= pkt.len) return error.BadBlockRequest;
    var v: u32 = pkt[i.*];
    i.* += 1;
    if (v & 0x80 != 0) {
        if (i.* >= pkt.len) return error.BadBlockRequest;
        v = ((v & 0x7f) << 8) | pkt[i.*];
        i.* += 1;
        if (v & 0x4000 != 0) {
            if (i.* >= pkt.len) return error.BadBlockRequest;
            v = ((v & 0x3fff) << 8) | pkt[i.*];
            i.* += 1;
        }
    }
    return v;
}

/// `v` as `readHuff` reads it, in the fewest bytes. For the fake and the tests: the host
/// never sends one. Returns the bytes used of `buf`.
pub fn writeHuff(buf: *[3]u8, v: u32) []const u8 {
    std.debug.assert(v <= huff_max);
    if (v < 0x80) {
        buf[0] = @intCast(v);
        return buf[0..1];
    }
    if (v < 0x4000) {
        buf[0] = 0x80 | @as(u8, @intCast(v >> 8));
        buf[1] = @truncate(v);
        return buf[0..2];
    }
    buf[0] = 0xc0 | @as(u8, @intCast(v >> 16));
    buf[1] = @truncate(v >> 8);
    buf[2] = @truncate(v);
    return buf[0..3];
}

/// A block transfer the 1401 asked for and got.
pub const Block = struct {
    to_host: bool,
    offset: usize,
    size: usize,
};

/// The host's memory a block transfer may use ("transfer area 0"), and which way. The
/// prototype has one area for both ways; here a block to the host cannot land in memory
/// meant to be sent.
const Area = union(enum) {
    none,
    to_host: []u8,
    to_1401: []const u8,
};

/// The largest piece of a block moved in one bulk transfer, as the prototype has it.
const block_piece = 0x10000;

// --- the clocks ------------------------------------------------------------------------

/// The 1401's internal clocks (manual p.33).
pub const ClockSource = enum {
    C,
    H,
    T,

    pub fn tickHz(self: ClockSource) f64 {
        return switch (self) {
            .C => 1_000_000,
            .H => 4_000_000,
            .T => 10_000_000,
        };
    }
};

pub const Divider = struct {
    pre: u32,
    cnt: u32,
    /// The rate per channel these give, which is seldom exactly the one asked for.
    rate: f64,
};

/// The two dividers (`pre`, `cnt`, each 2 to 65535) for `rate_hz` per channel on
/// `channels` channels: the clock runs at `rate_hz * channels`, one channel per tick. As
/// the prototype chooses them: the whole divider rounded to the nearest integer (a half
/// goes to the even one, as Python rounds), and the smallest `pre` that divides it.
/// Unlike the prototype, a whole divider that is no such product (a prime: 17, for three
/// channels at 20 kHz on the 1 MHz clock) is not refused: the nearest one that is a
/// product is taken (of two as near, the one whose rate is nearer), if its rate is within
/// a tenth of the one asked for.
pub fn clockDivider(rate_hz: f64, channels: usize, clock: ClockSource) Error!Divider {
    if (channels == 0 or !(rate_hz > 0)) return error.BadArgument;
    const nch: f64 = @floatFromInt(channels);
    const exact = clock.tickHz() / (rate_hz * nch);
    if (!(exact < 65535.0 * 65535.0 + 1)) return error.NoClockDivider;
    var rounded = @floor(exact);
    const rest = exact - rounded;
    if (rest > 0.5 or (rest == 0.5 and @mod(rounded, 2) == 1)) rounded += 1;
    const nearest: u64 = @intFromFloat(rounded);
    var off: u64 = 0;
    while (off <= 64) : (off += 1) {
        var best: ?Divider = null;
        for ([_]?u64{ nearest + off, if (off > 0 and nearest > off) nearest - off else null }) |candidate| {
            const div = candidate orelse continue;
            const pair = dividerPair(div) orelse continue;
            const rate = clock.tickHz() / @as(f64, @floatFromInt(div)) / nch;
            if (off > 0 and @abs(rate - rate_hz) > 0.1 * rate_hz) continue;
            if (best == null or @abs(rate - rate_hz) < @abs(best.?.rate - rate_hz)) best = .{ .pre = pair[0], .cnt = pair[1], .rate = rate };
        }
        if (best) |d| return d;
    }
    return error.NoClockDivider;
}

/// `div` as `pre * cnt`, each 2 to 65535, with the smallest `pre`; null if it is no such product.
fn dividerPair(div: u64) ?[2]u32 {
    var pre: u64 = 2;
    while (pre <= 65535 and pre <= div / 2) : (pre += 1) {
        if (div % pre == 0 and div / pre <= 65535) return .{ @intCast(pre), @intCast(div / pre) };
    }
    return null;
}

// --- the 1401 --------------------------------------------------------------------------

/// `ERR;`: `0,0` is no error; a code of 255 is an unknown command.
pub const ErrCode = struct {
    code: i32,
    detail: i32,

    pub fn none(self: ErrCode) bool {
        return self.code == 0 and self.detail == 0;
    }
};

/// What ends `Ced1401.readChars` before its time is up. Null (or 0) is no limit.
pub const Until = struct {
    /// So many lines ended by CR have arrived.
    lines: ?usize = null,
    /// So many block transfers have been served.
    blocks: ?usize = null,
};

pub const SweepResult = struct {
    /// How long the sampling took by the host's clock, from the command to the status that
    /// said it was done.
    took_ns: i128,
    /// The actual rate per channel.
    rate: f64,
};

pub const Ced1401 = struct {
    transport: Transport,
    clock: Clock = .system,
    area: Area = .none,
    /// How many block transfers have been served, and the last of them.
    blocks: usize = 0,
    last_block: Block = .{ .to_host = false, .offset = 0, .size = 0 },
    /// Called with every block request as it was read, before it is checked or served: the
    /// code (8 to the host, 9 to the 1401), the area, the offset and the size. For a tool
    /// that reports what a 1401 does (tools/ced1401_probe.zig).
    on_block_request: ?*const fn (code: u8, area: u8, offset: usize, size: usize) void = null,
    /// The most DAC 0 may be asked to give, either sign, in millivolts at its output. 0:
    /// every output but 0 V is refused. Set by the caller from the config, for what the DAC
    /// is wired to. Checked on every value sent at once and on every sample of a waveform
    /// before it is written to the 1401.
    dac_limit_mv: u32 = 0,
    /// DAC 0's full scale in millivolts (`readDacRange`; a Power1401's is 5000).
    dac_range_mv: u32 = 5000,
    /// The 1401 memory the last checked waveform was written to: the only memory `MEMDAC`
    /// is told to play.
    wave: ?Region = null,

    /// How long a reply may take, and how long one read of the character endpoint waits.
    const reply_ms = 500;
    const read_ms = 20;

    pub fn status(self: *Ced1401) Error!Status {
        return self.transport.status();
    }

    /// Sends text commands. Refused, before anything is sent, unless `allowed(text)`.
    pub fn send(self: *Ced1401, text: []const u8) Error!void {
        if (!allowed(text)) return error.NotAllowed;
        var i: usize = 0;
        while (i < text.len) : (i += packet_size) {
            try self.transport.sendChars(text[i..@min(i + packet_size, text.len)]);
        }
    }

    /// Serves a block transfer the 1401 asked for with `pkt`, a packet that starts with ESC
    /// (`ced_read_dma_info()` and `ced_handle_esc()` in usb1401.c): the second byte's low
    /// nibble is 8 for a block to the host and 9 for one to the 1401, its bits 4 to 6 the
    /// transfer area; then the offset in the area and the size, each as `readHuff` reads it.
    /// Only area 0 exists here, and only while `area` is set, the right way.
    ///
    /// A request that is refused here is not answered, and a Power1401 then stays in state
    /// 2 (`status`), waiting to send its block and executing no command (seen 2026-12-09).
    pub fn serveBlock(self: *Ced1401, pkt: []const u8) Error!void {
        if (pkt.len < 2) return error.BadBlockRequest;
        const code = pkt[1] & 0x0f;
        const ident = (pkt[1] >> 4) & 0x07;
        var i: usize = 2;
        const offset: usize = try readHuff(pkt, &i);
        const size: usize = try readHuff(pkt, &i);
        if (self.on_block_request) |report| report(code, ident, offset, size);
        if (ident != 0) return error.UnexpectedBlockRequest;
        switch (code) {
            9 => {
                const area = switch (self.area) {
                    .to_1401 => |a| a,
                    else => return error.UnexpectedBlockRequest,
                };
                if (offset + size > area.len) return error.UnexpectedBlockRequest;
                var k = offset;
                while (k < offset + size) : (k += block_piece) {
                    try self.transport.blockOut(area[k..@min(k + block_piece, offset + size)]);
                }
            },
            8 => {
                const area = switch (self.area) {
                    .to_host => |a| a,
                    else => return error.UnexpectedBlockRequest,
                };
                if (offset + size > area.len) return error.UnexpectedBlockRequest;
                var k = offset;
                while (k < offset + size) {
                    const got = try self.transport.blockIn(area[k..@min(k + block_piece, offset + size)], 5000);
                    if (got == 0) return error.BlockStalled;
                    k += got;
                }
            },
            else => return error.UnexpectedBlockRequest,
        }
        self.blocks += 1;
        self.last_block = .{ .to_host = code == 8, .offset = offset, .size = size };
    }

    /// Characters from the 1401, with bit 7 cleared, into `out` (null: they are thrown
    /// away). Ends when `until` is met, or when nothing has arrived for `timeout_ms`. A
    /// packet of more than one byte that starts with ESC is a block-transfer request, and is
    /// served here instead. Returns the characters: every packet read is kept whole, so
    /// there may be more after the last line asked for.
    pub fn readChars(self: *Ced1401, out: ?[]u8, timeout_ms: u32, until: Until) Error![]u8 {
        const timeout_ns = @as(i128, timeout_ms) * ns_per_ms;
        var n: usize = 0;
        var lines: usize = 0;
        var served: usize = 0;
        var t_end = self.clock.now() + timeout_ns;
        while (self.clock.now() < t_end) {
            var pkt: [packet_size]u8 = undefined;
            const got = try self.transport.readChars(&pkt, read_ms);
            if (got == 0) continue;
            t_end = self.clock.now() + timeout_ns;
            if (got > 1 and pkt[0] & 0x7f == esc) {
                try self.serveBlock(pkt[0..got]);
                served += 1;
                if (until.blocks) |want| {
                    if (want != 0 and served >= want) break;
                }
                continue;
            }
            for (pkt[0..got]) |b| {
                const c = b & 0x7f;
                if (c == '\r') lines += 1;
                if (out) |o| {
                    if (n == o.len) return error.ReplyTooLong;
                    o[n] = c;
                    n += 1;
                }
            }
            if (until.lines) |want| {
                if (want != 0 and lines >= want) break;
            }
        }
        return if (out) |o| o[0..n] else &.{};
    }

    /// Sends a command and returns its reply as it came, in `out`: lines ended by CR.
    /// `lines` null reads until the 1401 has been quiet for `timeout_ms`, for a reply of
    /// unknown length (`CLIST;`). `replyLines` takes it apart.
    pub fn query(self: *Ced1401, text: []const u8, out: []u8, timeout_ms: u32, lines: ?usize) Error![]u8 {
        try self.send(text);
        return self.readChars(out, timeout_ms, .{ .lines = lines });
    }

    /// The lines of a reply, without their CR and without empty ones.
    pub fn replyLines(reply: []const u8) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, reply, '\r');
    }

    /// Sends a command whose reply is exactly one line, and returns the line (in `out`).
    pub fn queryLine(self: *Ced1401, text: []const u8, out: []u8) Error![]const u8 {
        var lines = replyLines(try self.query(text, out, reply_ms, 1));
        const line = lines.next() orelse return error.NoReply;
        if (lines.next() != null) return error.BadReply;
        return line;
    }

    /// `ERR;`: reads the 1401's error codes, which clears them.
    pub fn err(self: *Ced1401) Error!ErrCode {
        var buf: [packet_size]u8 = undefined;
        var fields = std.mem.splitScalar(u8, try self.queryLine("ERR;", &buf), ',');
        const code = std.fmt.parseInt(i32, fields.next() orelse return error.BadReply, 10) catch return error.BadReply;
        const detail = std.fmt.parseInt(i32, fields.next() orelse return error.BadReply, 10) catch return error.BadReply;
        if (fields.next() != null) return error.BadReply;
        return .{ .code = code, .detail = detail };
    }

    /// Loads the command `name` into the 1401's RAM if it is not there (use1401.c `U14Ld`,
    /// `U14LdCmd`). `file` is the contents of the command file for this model
    /// (`commandFileExt`), from CED's free 1401 installer; it is only looked at when the
    /// command has to be loaded. Returns whether it was loaded now.
    ///
    /// Only `ADCMEM`, `MEMDAC` and `DIGTIM` are on the allowed list, so only they can be
    /// loaded. Loading any command undoes the 1401's `EVENT` settings.
    pub fn load(self: *Ced1401, name: []const u8, file: ?[]const u8) Error!bool {
        var text: [16]u8 = undefined;
        if (name.len + 1 > text.len) return error.NotAllowed;
        const upper = std.ascii.upperString(&text, name);
        text[upper.len] = ';';
        // The bare name: an unknown command sets error 255, a known one does nothing.
        try self.send(text[0 .. upper.len + 1]);
        if ((try self.err()).code != 255) return false;

        // CMDHEAD in use1401.c: 5 bytes, a u16, then wCmdSize, the size of the image that
        // follows the 9-byte header.
        const f = file orelse return error.CommandNotLoaded;
        if (f.len < 9) return error.BadCommandFile;
        const size: usize = std.mem.readInt(u16, f[7..9], .little);
        if (f.len < 9 + size) return error.BadCommandFile;

        self.area = .{ .to_1401 = f[9 .. 9 + size] };
        defer self.area = .none;
        var cload: [24]u8 = undefined;
        try self.send(std.fmt.bufPrint(&cload, "CLOAD,0,${X};", .{size}) catch unreachable);
        const before = self.blocks;
        _ = try self.readChars(null, 2000, .{ .blocks = 1 });
        if (self.blocks == before) return error.LoadFailed;
        if (!(try self.err()).none()) return error.LoadFailed;
        return true;
    }

    /// The most bytes asked for in one `TOHOST`. A block request carries its size in 22
    /// bits (`huff_max`), and a Power1401 asked for 4 400 000 bytes sent one request whose
    /// size was the low 22 bits of that (205 696) and then went on sending past it
    /// (2026-12-09, tools/ced1401_probe.zig): the read overflowed and the 1401 was left in
    /// state 2, answering nothing. So a fetch is made of pieces, and a piece is 40 000
    /// bytes: the largest block that has been seen to arrive whole from that 1401.
    pub const tohost_max = 40_000;

    /// Fetches `dest.len` bytes of the 1401's user memory from `start` (`TOHOST`, manual
    /// p.21), in pieces of at most `tohost_max`.
    pub fn tohost(self: *Ced1401, start: usize, dest: []u8) Error!void {
        var done: usize = 0;
        while (done < dest.len) {
            const n = @min(dest.len - done, tohost_max);
            try self.tohostPiece(start + done, dest[done..][0..n]);
            done += n;
        }
    }

    /// One `TOHOST`. The 1401 may bring the bytes in one block or several.
    fn tohostPiece(self: *Ced1401, start: usize, dest: []u8) Error!void {
        self.area = .{ .to_host = dest };
        defer self.area = .none;
        var text: [64]u8 = undefined;
        try self.send(std.fmt.bufPrint(&text, "TOHOST,{d},{d},0;", .{ start, dest.len }) catch unreachable);
        var got: usize = 0;
        while (got < dest.len) {
            const before = self.blocks;
            _ = try self.readChars(null, 5000, .{ .blocks = 1 });
            if (self.blocks == before) return error.TohostStalled;
            got += self.last_block.size;
        }
    }

    /// `ADCMEM,I,2,start,size,channels,repeats,clock,pre,cnt;`: sampling into `size` bytes
    /// of 1401 memory from `start`. `repeats` 0 is for ever, round and round (manual p.35).
    /// `armed`: it waits for event E4 (a T after the clock letter). Refused if the memory
    /// overlaps the waveform `MEMDAC` plays.
    fn startAdcmem(self: *Ced1401, start: usize, size: usize, channels: []const u8, repeats: u32, clock: ClockSource, armed: bool, div: Divider) Error!void {
        if (self.wave) |w| {
            if (w.overlaps(.{ .start = start, .size = size })) return error.NoWaveform;
        }
        var text: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&text);
        // The buffer holds the longest command there is: 32 channels of three digits.
        w.print("ADCMEM,I,2,{d},{d},", .{ start, size }) catch unreachable;
        for (channels, 0..) |c, i| w.print("{s}{d}", .{ if (i == 0) "" else " ", c }) catch unreachable;
        w.print(",{d},{t}{s},{d},{d};", .{ repeats, clock, if (armed) "T" else "", div.pre, div.cnt }) catch unreachable;
        try self.send(w.buffered());
    }

    // --- outputs: DAC 0 -------------------------------------------------------------

    /// `DGAIN,M,0;`: DAC 0's full scale in millivolts, kept in `dac_range_mv`.
    pub fn readDacRange(self: *Ced1401) Error!u32 {
        var buf: [packet_size]u8 = undefined;
        const mv = std.fmt.parseInt(u32, try self.queryLine("DGAIN,M,0;", &buf), 10) catch return error.BadReply;
        if (mv == 0) return error.BadReply;
        self.dac_range_mv = mv;
        return mv;
    }

    /// The 16-bit value that is `mv` millivolts at DAC 0, or `error.DacLimit` if that is
    /// beyond `dac_limit_mv` or the DAC's range. (0 mV is within any limit.)
    pub fn dacValue(self: *const Ced1401, mv: f64) error{DacLimit}!i16 {
        if (!(@abs(mv) <= @as(f64, @floatFromInt(self.dac_limit_mv)))) return error.DacLimit;
        const v = @round(mv * 32768.0 / @as(f64, @floatFromInt(self.dac_range_mv)));
        if (v < -32768 or v > 32767) return error.DacLimit;
        // Exactly the limit may round to the count just over it (500 mV of 5 V is 3276.8
        // counts): then the count under it, which is within, and never the one over.
        var count: i16 = @intFromFloat(v);
        if (!self.withinLimit(count)) count -= std.math.sign(count);
        if (!self.withinLimit(count)) return error.DacLimit;
        return count;
    }

    /// Whether DAC value `v` is within `dac_limit_mv`.
    pub fn withinLimit(self: *const Ced1401, v: i16) bool {
        // |v| * range / 32768 <= limit, in whole numbers.
        return @as(u64, @abs(@as(i32, v))) * self.dac_range_mv <= @as(u64, self.dac_limit_mv) * 32768;
    }

    /// Sets DAC 0 to `mv` millivolts, at once (`DAC,0,value,2;`, manual p.31). Refused,
    /// with nothing sent, beyond `dac_limit_mv`. Returns the value sent.
    pub fn dac0(self: *Ced1401, mv: f64) Error!i16 {
        const v = try self.dacValue(mv);
        var text: [24]u8 = undefined;
        try self.send(std.fmt.bufPrint(&text, "DAC,0,{d},2;", .{v}) catch unreachable);
        return v;
    }

    /// Writes `data` into the 1401's user memory at `start` (`TO1401`, manual p.21), in
    /// pieces of at most `tohost_max`. Not public: what is written to be played goes
    /// through `uploadWaveform` and its limit.
    fn to1401(self: *Ced1401, start: usize, data: []const u8) Error!void {
        var done: usize = 0;
        while (done < data.len) {
            const n = @min(data.len - done, tohost_max);
            self.area = .{ .to_1401 = data[done..][0..n] };
            defer self.area = .none;
            var text: [64]u8 = undefined;
            try self.send(std.fmt.bufPrint(&text, "TO1401,{d},{d},0;", .{ start + done, n }) catch unreachable);
            const before = self.blocks;
            _ = try self.readChars(null, 5000, .{ .blocks = 1 });
            if (self.blocks == before) return error.To1401Stalled;
            done += n;
        }
    }

    /// Writes a waveform for DAC 0 into 1401 memory at `start`: `samples` are DAC values,
    /// one per point, as many as the caller has seen the 1401's memory to hold. Every one
    /// is checked against `dac_limit_mv` first; one beyond it is `error.DacLimit` and
    /// nothing is written. It goes in pieces of `wave_piece` points, each read back and
    /// compared (`error.DeviceError` if it differs), and the memory is then remembered as
    /// the waveform (`wave`).
    pub fn uploadWaveform(self: *Ced1401, start: usize, samples: []const i16) Error!void {
        if (samples.len == 0) return error.BadArgument;
        for (samples) |v| {
            if (!self.withinLimit(v)) return error.DacLimit;
        }
        self.wave = null;
        var done: usize = 0;
        while (done < samples.len) {
            const n = @min(samples.len - done, wave_piece);
            try self.writePiece(start + 2 * done, samples[done..][0..n]);
            done += n;
        }
        self.wave = .{ .start = start, .size = 2 * samples.len };
    }

    /// Writes `samples` over the points of the waveform (`uploadWaveform`'s) from point
    /// `first`, while `MEMDAC` may be playing it: at most `wave_piece` points, wholly
    /// inside the waveform, every one checked against `dac_limit_mv` first (one beyond
    /// it: `error.DacLimit`, nothing written), then read back and compared
    /// (`error.DeviceError`). Which points may be written while they are not being
    /// played is the caller's to know.
    pub fn rewriteWaveform(self: *Ced1401, first: usize, samples: []const i16) Error!void {
        const w = self.wave orelse return error.NoWaveform;
        if (samples.len == 0 or samples.len > wave_piece or 2 * (first + samples.len) > w.size) return error.BadArgument;
        for (samples) |v| {
            if (!self.withinLimit(v)) return error.DacLimit;
        }
        try self.writePiece(w.start + 2 * first, samples);
    }

    /// One `TO1401` of at most `wave_piece` points (checked by the callers) at byte
    /// `at`, and one `TOHOST` that reads them back.
    fn writePiece(self: *Ced1401, at: usize, samples: []const i16) Error!void {
        std.debug.assert(samples.len <= wave_piece);
        var le: [wave_piece]i16 = undefined;
        @memcpy(le[0..samples.len], samples);
        toNative(le[0..samples.len]); // its own inverse: to the 1401's byte order
        const bytes = std.mem.sliceAsBytes(le[0..samples.len]);
        try self.to1401(at, bytes);
        var back: [wave_piece]i16 = undefined;
        try self.tohost(at, std.mem.sliceAsBytes(back[0..samples.len]));
        if (!std.mem.eql(u8, bytes, std.mem.sliceAsBytes(back[0..samples.len]))) return error.DeviceError;
    }

    /// `MEMDAC,I,2,st,sz,0,repeats,clock,pre,cnt;` (manual p.43): plays the waveform last
    /// written by `uploadWaveform`, and only that, on DAC 0, one point every `pre * cnt`
    /// ticks of `clock`. `repeats` 0: for ever. `armed`: it waits for event E3.
    pub fn startMemdac(self: *Ced1401, repeats: u32, clock: ClockSource, armed: bool, pre: u32, cnt: u32) Error!void {
        const w = self.wave orelse return error.NoWaveform;
        var text: [96]u8 = undefined;
        try self.send(std.fmt.bufPrint(&text, "MEMDAC,I,2,{d},{d},0,{d},{t}{s},{d},{d};", .{ w.start, w.size, repeats, clock, if (armed) "T" else "", pre, cnt }) catch unreachable);
    }

    /// Stops every output and what is started with it, and returns DAC 0 to 0 V:
    /// `MEMDAC,K;` `ADCMEM,K;` `DIGTIM,K;`, the events back to the rear connector
    /// (`EVENT,D,0;EVENT,M,0;`), then `DAC,0,0,2;`. Every step is tried whatever the ones
    /// before did; the first error is returned after the last step. A command that is not
    /// loaded leaves `ERR` at 255: the caller reads `err` afterwards, which clears it.
    pub fn stopOutputs(self: *Ced1401) Error!void {
        var first: ?Error = null;
        for ([_][]const u8{ "MEMDAC,K;", "ADCMEM,K;", "DIGTIM,K;", "EVENT,D,0;", "EVENT,M,0;", "DAC,0,0,2;" }) |text| {
            self.send(text) catch |e| {
                if (first == null) first = e;
            };
        }
        if (first) |e| return e;
    }

    /// Stops the waveform alone (`MEMDAC,K;`) and returns DAC 0 to 0 V; sampling goes on.
    /// Both are tried; the first error is returned.
    pub fn stopWaveform(self: *Ced1401) Error!void {
        var first: ?Error = null;
        for ([_][]const u8{ "MEMDAC,K;", "DAC,0,0,2;" }) |text| {
            self.send(text) catch |e| {
                if (first == null) first = e;
            };
        }
        if (first) |e| return e;
    }

    /// Samples `n` frames into 1401 memory with `ADCMEM`, waits, and fetches them into
    /// `out` (`n * channels.len` values, frame after frame). `n` must be even (the manual:
    /// error 253,1). `command_file` is `ADCMEM`'s command file, as for `load`.
    pub fn sweep(self: *Ced1401, channels: []const u8, rate_hz: f64, n: usize, clock: ClockSource, command_file: ?[]const u8, out: []i16) Error!SweepResult {
        if (channels.len == 0 or channels.len > max_channels) return error.BadArgument;
        if (n == 0 or n % 2 != 0 or out.len != n * channels.len) return error.BadArgument;
        _ = try self.load("ADCMEM", command_file);
        const div = try clockDivider(rate_hz, channels.len, clock);
        const size = 2 * n * channels.len;
        try self.startAdcmem(0, size, channels, 1, clock, false, div);

        const t0 = self.clock.now();
        const limit_ns: i128 = @intFromFloat((@as(f64, @floatFromInt(n)) / rate_hz + 5) * ns_per_s);
        var missed = false;
        while (true) {
            var buf: [packet_size]u8 = undefined;
            const st = try self.queryLine("ADCMEM,?;", &buf);
            // 0: done. -1: done, with samples missed. 1 and 2: a half is filling.
            missed = std.mem.eql(u8, st, "-1");
            if (missed or std.mem.eql(u8, st, "0")) break;
            if (self.clock.now() - t0 > limit_ns) {
                try self.send("ADCMEM,K;");
                return error.SamplingTimeout;
            }
            self.clock.sleep(5 * ns_per_ms);
        }
        const took = self.clock.now() - t0;
        if (missed) return error.MissedSamples;

        try self.tohost(0, std.mem.sliceAsBytes(out));
        toNative(out);
        if (!(try self.err()).none()) return error.DeviceError;
        return .{ .took_ns = took, .rate = div.rate };
    }
};

/// A stretch of the 1401's user memory, in bytes.
pub const Region = struct {
    start: usize,
    size: usize,

    pub fn overlaps(a: Region, b: Region) bool {
        return a.start < b.start + b.size and b.start < a.start + a.size;
    }
};

/// The most points in one period of a test pulse.
pub const max_wave_samples = 16_384;

/// The most points written to a waveform's memory in one transfer, and read back in one:
/// 20 000 bytes each way, half of what a `TOHOST` has been seen to carry whole
/// (`Ced1401.tohost_max`). A longer waveform goes in as many pieces as it needs.
pub const wave_piece = 10_000;

comptime {
    std.debug.assert(2 * wave_piece <= Ced1401.tohost_max);
}

/// The 1401's samples are little-endian.
fn toNative(samples: []i16) void {
    if (builtin.cpu.arch.endian() == .little) return;
    for (samples) |*s| s.* = @byteSwap(s.*);
}

// --- continuous sampling ---------------------------------------------------------------

/// Continuous sampling without gaps, for a caller that asks for the next frames when it
/// wants them.
///
/// `ADCMEM` runs for ever round a circular buffer in 1401 memory (manual p.35,
/// "Multi-tasking mode notes"). Each `next` asks where the 1401 is writing (`ADCMEM,P;`)
/// and fetches what lies between the last fetch and there, in two pieces when that goes
/// round the end.
///
/// The 1401 does not say when it has lapped the reader, so the check is by the host's
/// clock: if what was left unfetched at the previous position query, plus what the 1401
/// wrote in the time since, is more than 90% of the buffer (10% kept for the difference
/// between the clocks), data may have been overwritten and `next` fails with
/// `error.Overrun`. A stalled caller looks the same as real loss; it is never patched over.
pub const Stream = struct {
    ced: *Ced1401,
    /// The actual rate per channel.
    rate: f64,
    channels: usize,
    /// Bytes in a frame, in the 1401's buffer, and written per second.
    frame: usize,
    size: usize,
    bytes_per_s: f64,
    /// The next byte of the buffer to fetch. Always at the start of a frame.
    rd: usize = 0,
    /// When the position was last asked for, and how many bytes were then left unfetched
    /// (0 unless `next` was given less room than there was data).
    t_prev: i128,
    behind: usize = 0,
    /// The largest position the 1401 has reported, before it is brought to a frame's start.
    max_position: usize = 0,
    running: bool = true,
    /// Where the buffer begins in the 1401's memory. `ADCMEM,P;` counts from here, not from
    /// the start of user memory (seen 2026-12-10).
    base: usize = 0,

    pub const Options = struct {
        /// The length of the 1401's circular buffer, in seconds of data.
        buffer_s: f64 = 4.0,
        clock: ClockSource = .C,
        /// `ADCMEM`'s command file, as for `Ced1401.load`.
        command_file: ?[]const u8 = null,
        /// Where the buffer begins in the 1401's memory.
        base: usize = 0,
        /// Sampling waits for event E4 (`startTogether`), instead of starting at once.
        armed: bool = false,
    };

    /// Starts sampling `channels` (ADC input numbers) at about `rate_hz` each.
    pub fn start(ced: *Ced1401, channels: []const u8, rate_hz: f64, options: Options) Error!Stream {
        if (channels.len == 0 or channels.len > max_channels) return error.BadArgument;
        _ = try ced.load("ADCMEM", options.command_file);
        const div = try clockDivider(rate_hz, channels.len, options.clock);
        const frame = 2 * channels.len;
        const frames = options.buffer_s * div.rate;
        if (!(frames >= 2) or frames > 1 << 40) return error.BadArgument;
        var size = @as(usize, @intFromFloat(frames)) * frame;
        size -= size % (2 * frame); // the buffer's halves must hold whole frames
        try ced.startAdcmem(options.base, size, channels, 0, options.clock, options.armed, div);
        return .{
            .base = options.base,
            .ced = ced,
            .rate = div.rate,
            .channels = channels.len,
            .frame = frame,
            .size = size,
            .bytes_per_s = div.rate * @as(f64, @floatFromInt(frame)),
            .t_prev = ced.clock.now(),
        };
    }

    /// Fetches the frames sampled since the last call into `out` (frame after frame; room
    /// for a whole number of frames is used) and returns how many: 0 when there is none
    /// yet. When there are more than `out` holds, the oldest are returned and the rest wait
    /// for the next call, counted against the overrun rule meanwhile. The caller decides how
    /// often to call (the prototype: every 20 ms).
    ///
    /// On any error sampling is stopped (`ADCMEM,K;`) and the stream is over.
    pub fn next(self: *Stream, out: []i16) Error!usize {
        if (!self.running) return error.NotRunning;
        errdefer self.kill();
        const ced = self.ced;
        const t_now = ced.clock.now();
        var buf: [packet_size]u8 = undefined;
        const line = try ced.queryLine("ADCMEM,P;", &buf);
        const at = std.fmt.parseInt(usize, line, 10) catch return error.BadReply;
        if (at > self.size) return error.BadReply;
        self.max_position = @max(self.max_position, at);
        // The 1401 may be part-way through a frame.
        const pos = at - at % self.frame;
        const backlog = (pos + self.size - self.rd) % self.size;

        const elapsed_s = @as(f64, @floatFromInt(t_now - self.t_prev)) / ns_per_s;
        const unfetched = elapsed_s * self.bytes_per_s + @as(f64, @floatFromInt(self.behind));
        if (unfetched > 0.9 * @as(f64, @floatFromInt(self.size))) return error.Overrun;
        self.t_prev = t_now;

        const take = @min(backlog, out.len / self.channels * self.frame);
        self.behind = backlog - take;
        if (take == 0) return 0;
        const samples = out[0 .. take / 2];
        const bytes = std.mem.sliceAsBytes(samples);
        if (self.rd + take <= self.size) {
            try ced.tohost(self.base + self.rd, bytes);
        } else {
            // Round the end of the buffer: two pieces.
            const first = self.size - self.rd;
            try ced.tohost(self.base + self.rd, bytes[0..first]);
            try ced.tohost(self.base, bytes[first..]);
        }
        self.rd = (self.rd + take) % self.size;
        toNative(samples);
        return take / self.frame;
    }

    /// Stops sampling (`ADCMEM,K;`). Nothing if the stream is over already.
    pub fn stop(self: *Stream) Error!void {
        if (!self.running) return;
        self.running = false;
        try self.ced.send("ADCMEM,K;");
    }

    /// `stop` after an error: that error is the one the caller gets, so one from the stop
    /// itself (the 1401 has gone, say) is dropped.
    fn kill(self: *Stream) void {
        self.stop() catch {};
    }
};

// --- an output waveform and sampling, started together ---------------------------------

/// Where things live in the 1401's memory when a waveform plays while sampling runs: the
/// waveform from the start, `DIGTIM`'s table of slices (16 bytes each) after it, and
/// `ADCMEM`'s circular buffer after that, apart from one another (`memoryLayout`).
pub const wave_at = 0;
pub const table_size = 64;

pub const Layout = struct {
    wave: Region,
    table: Region,
    /// `ADCMEM`'s buffer begins here.
    buffer_at: usize,

    /// The last byte used, and one more, with a buffer of `buffer_bytes`.
    pub fn end(self: Layout, buffer_bytes: usize) usize {
        return self.buffer_at + buffer_bytes;
    }
};

/// The layout for a waveform of `wave_points`: the table at the next multiple of 65 536
/// bytes after the waveform, and the buffer 65 536 after the table. (A waveform of up to
/// 32 768 points has the table at 65 536 and the buffer at 131 072, as the rig first ran.)
pub fn memoryLayout(wave_points: usize) Layout {
    const unit = 65_536;
    const wave: Region = .{ .start = wave_at, .size = 2 * wave_points };
    const table_at = @max(unit, (wave.start + wave.size + unit - 1) / unit * unit);
    const layout: Layout = .{ .wave = wave, .table = .{ .start = table_at, .size = table_size }, .buffer_at = table_at + unit };
    std.debug.assert(!layout.wave.overlaps(layout.table) and layout.table.start + layout.table.size <= layout.buffer_at and layout.wave.start + layout.wave.size <= layout.table.start);
    return layout;
}

pub const CommandFiles = struct {
    adcmem: ?[]const u8 = null,
    memdac: ?[]const u8 = null,
    digtim: ?[]const u8 = null,
};

pub const TogetherOptions = struct {
    buffer_s: f64 = 4.0,
    clock: ClockSource = .C,
    files: CommandFiles = .{},
    /// Which of the three commands were loaded now (they were not in the 1401), for the
    /// caller to report: ADCMEM, MEMDAC, DIGTIM.
    loaded_now: ?*[3]bool = null,
    /// How long writing the waveform into the 1401 and reading it back took, in ns.
    upload_ns: ?*i128 = null,
};

/// Plays `wave` (DAC values, one per frame of the sampling) on DAC 0, over and over for
/// ever, while `channels` are sampled continuously at `rate_hz` each; both start on the
/// same tick, so point k of the waveform's first pass is frame k of the stream, and they
/// stay locked (one clock). Returns the stream; `stopTogether` ends both.
///
/// How, as it was found to work on a Power1401 (2026-12-10): the three commands are loaded
/// first (loading undoes `EVENT`); `MEMDAC` and `ADCMEM` are armed with a T after the
/// clock letter, so they wait for the internal events E3 and E4; `EVENT,D,24;EVENT,M,0;`
/// takes those events from `DIGTIM`; and `DIGTIM`, run untriggered with outputs `OB`,
/// raises both in its second slice. (Starting `DIGTIM` itself from E2 did not work.) With
/// `OB` the slices also move digital output bits 11 and 12 on the rear connector; no
/// slice here touches any other bit.
///
/// Every point of `wave` is checked against `Ced1401.dac_limit_mv` before anything is
/// sent. On any error everything is stopped and DAC 0 returned to 0 V (`stopOutputs`).
pub fn startTogether(ced: *Ced1401, channels: []const u8, rate_hz: f64, wave: []const i16, options: TogetherOptions) Error!Stream {
    if (channels.len == 0 or channels.len > max_channels) return error.BadArgument;
    if (wave.len == 0) return error.BadArgument;
    for (wave) |v| {
        if (!ced.withinLimit(v)) return error.DacLimit;
    }
    const layout = memoryLayout(wave.len);
    const div = try clockDivider(rate_hz, channels.len, options.clock);
    // The DAC moves once a frame: the ADC's divider times the channels.
    const dac = dividerPair(@as(u64, div.pre) * div.cnt * channels.len) orelse return error.NoClockDivider;

    const names = [_][]const u8{ "ADCMEM", "MEMDAC", "DIGTIM" };
    const files = [_]?[]const u8{ options.files.adcmem, options.files.memdac, options.files.digtim };
    for (names, files, 0..) |name, file, i| {
        const now = try ced.load(name, file);
        if (options.loaded_now) |l| l[i] = now;
    }
    errdefer ced.stopOutputs() catch {};
    _ = try ced.readDacRange();
    _ = try ced.dac0(0);
    const upload_from = ced.clock.now();
    try ced.uploadWaveform(layout.wave.start, wave);
    if (options.upload_ns) |ns| ns.* = ced.clock.now() - upload_from;
    try ced.send("EVENT,D,24;EVENT,M,0;");
    try ced.startMemdac(0, options.clock, true, dac[0], dac[1]);
    var stream = try Stream.start(ced, channels, rate_hz, .{
        .buffer_s = options.buffer_s,
        .clock = options.clock,
        .base = layout.buffer_at,
        .armed = true,
    });
    errdefer stream.running = false;
    var text: [48]u8 = undefined;
    try ced.send(std.fmt.bufPrint(&text, "DIGTIM,SI,{d},{d};", .{ layout.table.start, layout.table.size }) catch unreachable);
    // E3 and E4 low, then high (both commands start), then low again.
    try ced.send("DIGTIM,A,24,0,2;DIGTIM,A,24,24,2;DIGTIM,A,24,0,2;DIGTIM,OB;");
    const e = try ced.err();
    if (!e.none()) return error.DeviceError;
    // 50 microsecond units on the 1 MHz clock: the start is 4 units from now.
    try ced.send("DIGTIM,C,5,10;");
    stream.t_prev = ced.clock.now();
    return stream;
}

/// Ends what `startTogether` began: the waveform, the sampling and the events, and DAC 0
/// back at 0 V. `stream` may be over already.
pub fn stopTogether(ced: *Ced1401, stream: *Stream) Error!void {
    stream.running = false;
    try ced.stopOutputs();
}

// --- tests -----------------------------------------------------------------------------
// The driver against the fake is tested in ced1401_test.zig.

const testing = std.testing;

test "allowed list: every form the prototype sends is accepted" {
    const sent = [_][]const u8{
        "ERR;",
        ";ERR;",
        "MEMTOP,?;",
        "INFO,S,28;",
        "CLIST;",
        ";CLIST;",
        "ADC,0;",
        "ADC,0 1 2 15;",
        "GAIN,M,0;",
        "GAIN,N,0;",
        "GAIN,R,3;",
        "GAIN,G,15;",
        "GAIN,L,0;",
        "ADCMEM;",
        "CLOAD,0,$ED0;",
        "ADCMEM,I,2,0,40000,0,1,C,2,50;", // the sweep run on the Power1401
        "ADCMEM,I,2,0,80000,0 1,0,C,2,25;",
        "ADCMEM,I,2,0,8000,0 1 2 3,0,H,2,20;",
        "ADCMEM,I,2,0,8000,7,0,T,10,4;",
        "ADCMEM,I,2,131072,160000,0 1,0,CT,5,5;", // armed: waits for E4
        "ADCMEM,I,2,0,8000,7,0,TT,10,4;",
        // Outputs: DAC 0 and the internal events.
        "DGAIN,M,0;",
        "DAC,0,0,2;",
        "DAC,0,1638,2;",
        "DAC,0,-32768,2;",
        "TO1401,0,800,0;",
        "TO1401,40000,40000,0;",
        "MEMDAC;",
        "DIGTIM;",
        "MEMDAC,I,2,0,800,0,0,CT,2,25;", // the test pulse: for ever, waits for E3
        "MEMDAC,I,2,0,4000,0,1,C,2,25;",
        "MEMDAC,I,2,0,4000,0,3,HT,2,25;",
        "MEMDAC,K;",
        "MEMDAC,S;",
        "MEMDAC,?;",
        "MEMDAC,P;",
        "DIGTIM,OB;",
        "DIGTIM,SI,65536,64;",
        "DIGTIM,A,24,0,2;",
        "DIGTIM,A,24,24,2;",
        "DIGTIM,C,5,10;",
        "DIGTIM,H,5,10,1;",
        "DIGTIM,?;",
        "DIGTIM,S;",
        "DIGTIM,K;",
        "EVENT,D,24;",
        "EVENT,D,0;",
        "EVENT,M,0;",
        "EVENT,D,24;EVENT,M,0;",
        "ADCMEM,K;",
        "ADCMEM,S;",
        "ADCMEM,?;",
        "ADCMEM,P;",
        "TOHOST,0,40000,0;",
        "TOHOST,1234,56,0;",
        "ERR;MEMTOP,?;", // several commands in one text
    };
    for (sent) |text| {
        testing.expect(allowed(text)) catch |e| {
            std.debug.print("refused: {s}\n", .{text});
            return e;
        };
    }
    // 32 channels are the most.
    const list = "0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31";
    try testing.expect(allowed("ADC," ++ list ++ ";"));
    try testing.expect(allowed("ADCMEM,I,2,0,6400," ++ list ++ ",0,C,2,50;"));
    try testing.expect(!allowed("ADC," ++ list ++ " 32;"));
    try testing.expect(!allowed("ADCMEM,I,2,0,6400," ++ list ++ " 32,0,C,2,50;"));
}

test "allowed list: everything else is refused" {
    const refused = [_][]const u8{
        // What must never be sent without a decision: EEPROM and flash, outputs, resets.
        "RESET;",
        "KILL;",
        "CLEAR;",
        "CONFIG;",
        "CONFIG,W,1,2;",
        "CONFIG,?;",
        "ROM;",
        "ROM,1;",
        "DAC,0,100;",
        "DAC,0 1,100 200;",
        "DIG,O,255;",
        "DIG,O,1,0;",
        "DIG,I;",
        "WRADR,0,1;",
        "WRADR,$100,2 3;",
        "RDADR,0,2;",
        // Other commands that are files to load, and loading at another offset.
        "ADCBST;",
        "CLOAD,1,$ED0;",
        "CLOAD,0,3792;",
        "CLOAD,0,$ed0;",
        "CLOAD,0,$;",
        // Forms of ADCMEM other than the internal clocks, and its other letters.
        "ADCMEM,I,2,0,40000,0,1,CTT,2,50;",
        "ADCMEM,I,2,0,40000,0,1,TC,2,50;",
        "ADCMEM,I,2,0,40000,0,1,E,2,50;",
        "ADCMEM,I,1,0,40000,0,1,C,2,50;",
        "ADCMEM,F,2,0,40000,0,1,C,2,50;",
        "ADCMEM,I,2,0,40000,0,1,C,2;",
        "ADCMEM,I,2,0,40000,,1,C,2,50;",
        "ADCMEM,I,2,0,40000,0  1,1,C,2,50;",
        "ADCMEM,I,2,0,-4,0,1,C,2,50;",
        "ADCMEM,X;",
        "ADCMEM,KS;",
        "ADCMEM,;",
        // Near misses, arbitrary text, and an allowed command with something attached.
        "",
        ";",
        ";;",
        "ERR",
        "ERR;RESET",
        "err;",
        " ERR;",
        "ERR ;",
        "ERR;\r",
        "ERR,1;",
        "XERR;",
        "MEMTOP;",
        "MEMTOP,1;",
        "INFO,S,29;",
        "INFO,S,28,1;",
        "GAIN,M;",
        "GAIN,S,0;",
        "GAIN,M,0,1;",
        "ADC;",
        "ADC,;",
        "ADC,0,1;",
        "ADC,0 ;",
        "ADC, 0;",
        "TOHOST,0,100;",
        "TOHOST,0,100,0,0;",
        "TOHOST,0,-1,0;",
        "hello world",
        "hello;",
        "ERR;RESET;",
        "RESET;ERR;",
        "ERR;;KILL;",
        "ADCMEM,K;CLEAR;",
        "\x1bERR;",
        "ERR\x00;",
    };
    // Outputs: what is next to each allowed form. DAC 1; a digital output written at once;
    // a DIGTIM slice whose mask or state has output bit 8 or 9 in it (1 and 2: on the rig
    // bit 8 triggers a stimulator), or any mask but 24; DIGTIM's other output modes and
    // its triggered start; events other than E3 and E4, or pulsed, or set by hand.
    const outputs = [_][]const u8{
        "DAC,1,0,2;",
        "DAC,1,100,2;",
        "DAC,2,0,2;",
        "DAC,0,100;",
        "DAC,0,100,1;",
        "DAC,0,100000,2;",
        "DAC,0,--5,2;",
        "DAC,0,,2;",
        "DAC,0 1,100 100,2;",
        "DGAIN,M,1;",
        "DGAIN,G,0;",
        "DIG,O,1,8;",
        "DIG,O,0,8;",
        "DIG,O,1,9;",
        "DIG,O,255;",
        "TO1401,0,800,1;",
        "TO1401,0,800;",
        "TO1401,0,-800,0;",
        "MEMDAC,I,2,0,800,1,0,CT,2,25;",
        "MEMDAC,I,2,0,800,0 1,0,CT,2,25;",
        "MEMDAC,I,2,0,800,2,1,C,2,25;",
        "MEMDAC,I,1,0,800,0,1,C,2,25;",
        "MEMDAC,I,2,0,800,0,1,E,2,25;",
        "MEMDAC,I,2,0,800,0,1,CTT,2,25;",
        "MEMDAC,X;",
        "DIGTIM,A,1,1,2;",
        "DIGTIM,A,1,0,2;",
        "DIGTIM,A,2,2,2;",
        "DIGTIM,A,3,3,2;",
        "DIGTIM,A,3,0,2;",
        "DIGTIM,A,25,24,2;",
        "DIGTIM,A,25,25,2;",
        "DIGTIM,A,24,25,2;",
        "DIGTIM,A,24,1,2;",
        "DIGTIM,A,24,8,2;",
        "DIGTIM,A,26,24,2;",
        "DIGTIM,A,27,24,2;",
        "DIGTIM,A,28,24,2;",
        "DIGTIM,A,8,8,2;",
        "DIGTIM,A,255,24,2;",
        "DIGTIM,A,24,24;",
        "DIGTIM,A,024,24,2;",
        "DIGTIM,OD;",
        "DIGTIM,OI;",
        "DIGTIM,O;",
        "DIGTIM,CT,5,10;",
        "DIGTIM,E,5,10;",
        "DIGTIM,C,5;",
        "DIGTIM,SI,65536;",
        "DIGTIM,SD,65536,64;",
        "DIGTIM,X;",
        "EVENT,I,28;",
        "EVENT,I,24;",
        "EVENT,D,28;",
        "EVENT,D,4;",
        "EVENT,D,1;",
        "EVENT,D,255;",
        "EVENT,M,128;",
        "EVENT,M,24;",
        "EVENT,T,24;",
        "EVENT;",
    };
    for (refused ++ outputs) |text| {
        testing.expect(!allowed(text)) catch |e| {
            std.debug.print("allowed: {s}\n", .{text});
            return e;
        };
    }
}

test "huff numbers: 1, 2 and 3 bytes, there and back" {
    // The edges of each length, as the driver reads them.
    const cases = [_]struct { v: u32, len: usize }{
        .{ .v = 0, .len = 1 },        .{ .v = 1, .len = 1 },        .{ .v = 0x7f, .len = 1 },
        .{ .v = 0x80, .len = 2 },     .{ .v = 0x1234, .len = 2 },   .{ .v = 0x3fff, .len = 2 },
        .{ .v = 0x4000, .len = 3 },   .{ .v = 40000, .len = 3 },    .{ .v = 0x10000, .len = 3 },
        .{ .v = 0x123456, .len = 3 }, .{ .v = huff_max, .len = 3 },
    };
    for (cases) |c| {
        var buf: [3]u8 = undefined;
        const bytes = writeHuff(&buf, c.v);
        try testing.expectEqual(c.len, bytes.len);
        // Followed by another number, to see that the index stops where it should.
        var pkt: [4]u8 = undefined;
        @memcpy(pkt[0..bytes.len], bytes);
        pkt[bytes.len] = 0x55;
        var i: usize = 0;
        try testing.expectEqual(c.v, try readHuff(pkt[0 .. bytes.len + 1], &i));
        try testing.expectEqual(c.len, i);
        // Cut short, it is an error and not a read past the end.
        if (c.len > 1) {
            i = 0;
            try testing.expectError(error.BadBlockRequest, readHuff(bytes[0 .. c.len - 1], &i));
        }
    }
    // Bytes written out by hand from ced_read_huff(): 0x81 0x00 is 256, 0xC1 0x00 0x00 is 65536.
    var i: usize = 0;
    try testing.expectEqual(256, try readHuff(&.{ 0x81, 0x00 }, &i));
    i = 0;
    try testing.expectEqual(65536, try readHuff(&.{ 0xc1, 0x00, 0x00 }, &i));
    i = 0;
    try testing.expectEqual(40000, try readHuff(&.{ 0xc0, 0x9c, 0x40 }, &i));
    i = 0;
    try testing.expectError(error.BadBlockRequest, readHuff(&.{}, &i));
}

test "clock dividers as the prototype chooses them" {
    // 10 kHz on one channel: the command seen on the Power1401 was ...,C,2,50;
    var d = try clockDivider(10_000, 1, .C);
    try testing.expectEqual(2, d.pre);
    try testing.expectEqual(50, d.cnt);
    try testing.expectEqual(10_000.0, d.rate);
    // Three channels at 10 kHz: 1 MHz / 30 kHz rounds to 33 = 3 * 11, and the rate is not
    // a whole number.
    d = try clockDivider(10_000, 3, .C);
    try testing.expectEqual(3, d.pre);
    try testing.expectEqual(11, d.cnt);
    try testing.expectApproxEqAbs(10_101.0101, d.rate, 0.0001);
    // 250 kHz on the 4 MHz clock: 16 = 2 * 8.
    d = try clockDivider(250_000, 1, .H);
    try testing.expectEqual(2, d.pre);
    try testing.expectEqual(8, d.cnt);
    // A half rounds to the even divider, as Python's round() does: 1e6 / 80000 = 12.5 -> 12.
    d = try clockDivider(80_000, 1, .C);
    try testing.expectEqual(12, d.pre * d.cnt);
    // 1 Hz: 1 000 000 = 16 * 62500, the smallest `pre` whose `cnt` fits.
    d = try clockDivider(1, 1, .C);
    try testing.expectEqual(16, d.pre);
    try testing.expectEqual(62_500, d.cnt);
    // A divider that is prime (1e6 / 90909 rounds to 11) has no pair: the next that has
    // one is taken (12), being within a tenth. One below 4 has none near enough.
    d = try clockDivider(90_909, 1, .C);
    try testing.expectEqual(12, d.pre * d.cnt);
    try testing.expectApproxEqAbs(83_333.333, d.rate, 0.001);
    // 17 for three channels at 20 kHz: 16 (20.8 kHz) is nearer in rate than 18 (18.5 kHz).
    d = try clockDivider(20_000, 3, .C);
    try testing.expectEqual(16, d.pre * d.cnt);
    try testing.expectError(error.NoClockDivider, clockDivider(400_000, 1, .C));
    try testing.expectError(error.NoClockDivider, clockDivider(1e-9, 1, .C));
    try testing.expectError(error.BadArgument, clockDivider(10_000, 0, .C));
    try testing.expectError(error.BadArgument, clockDivider(0, 1, .C));
}

test "the model and its command files' extension from bcdDevice" {
    // The Power1401 on the rig reports bcdDevice 1.00.
    try testing.expectEqual(3, modelType(0x0100));
    try testing.expectEqualStrings("Power1401", modelName(3));
    try testing.expectEqualStrings(".ARN", &commandFileExt(3));
    try testing.expectEqual(2, modelType(0x0000));
    try testing.expectEqualStrings(".ARM", &commandFileExt(2));
    try testing.expectEqualStrings("Power1401 mk II", modelName(modelType(0x0300)));
}

test "the control requests the 1401 needs are allowed, and no other" {
    try testing.expect(allowedRequest(0xc0, 0x00));
    try testing.expect(allowedRequest(0x40, 0x5d));
    for (0..256) |rt| {
        for (0..256) |rq| {
            const ok = (rt == 0xc0 and rq == 0x00) or (rt == 0x40 and rq == 0x5d);
            try testing.expectEqual(ok, allowedRequest(@intCast(rt), @intCast(rq)));
        }
    }
    // The driver's debug requests by name: set address, peek, poke, ramp, self-test.
    for ([_]u8{ 0x50, 0x51, 0x52, 0x53, 0x54, 0x5c }) |rq| try testing.expect(!allowedRequest(0x40, rq));
}

test "a forbidden request is refused before it reaches the system" {
    // fd -1: had the request got as far as the system, the error would be error.Io.
    var t: UsbTransport = .{ .dev = .{ .fd = -1 } };
    var b: [4]u8 = @splat(0);
    try testing.expectError(error.ForbiddenRequest, t.vendorRequest(0x40, 0x52, &b));
    try testing.expectError(error.ForbiddenRequest, t.vendorRequest(0x40, 0x53, &b));
    try testing.expectError(error.ForbiddenRequest, t.vendorRequest(0xc0, 0x5d, &b));
}

test "this file makes control transfers only in vendorRequest" {
    // As `ft600.zig` checks itself; its test for the whole tree counts on this one.
    const src = @embedFile("ced1401.zig");
    const needle = "." ++ "control(";
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, needle)) |i| : (pos = i + needle.len) count += 1;
    try testing.expectEqual(1, count);
    // ... and that one is inside the wrapper, after its check.
    const wrapper = std.mem.indexOf(u8, src, "fn vendorRequest(").?;
    const check = std.mem.indexOfPos(u8, src, wrapper, "if (!allowedRequest(request_type, request))").?;
    const call = std.mem.indexOf(u8, src, needle).?;
    const end = std.mem.indexOfPos(u8, src, wrapper, "\n    }\n").?;
    try testing.expect(wrapper < check and check < call and call < end);
}
