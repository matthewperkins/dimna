//! The FTDI FT600 (USB 3 FIFO bridge) wire protocol, as far as the ONI acquisition board
//! needs it, without FTDI's D3XX library.
//!
//! Learned by logging what D3XX 1.0.14 sends for the calls the ONI driver makes, on this
//! board. The chip has two interfaces:
//!
//!   interface 0: EP 0x01 OUT (commands), EP 0x81 IN (notifications, unused here)
//!   interface 1: EP 0x02/0x82 = channel 0 (ONI data), EP 0x03/0x83 = channel 1 (ONI control)
//!
//! Every transfer on a channel is first announced with a 20-byte command on EP 0x01:
//!
//!   index u32 | pipe u8 | command u8 | 0 u16 | length u32 | 0 u32 | 0 u32      (little-endian)
//!
//!   command 1 = "a transfer of `length` bytes on `pipe` follows" (IN and OUT alike)
//!   command 3 = abort the pipe
//!   command 0 = leave stream mode on the pipe
//!   command 2 = stream mode on the pipe with transfers of `length` bytes: reads then need
//!               no announcement (D3XX: FT_SetStreamPipe sends 0 then 2; FT_ClearStreamPipe
//!               sends 0 then 3)
//!
//! Stream mode is not used. It was implemented and measured on the rig (46 channels, 30 kHz):
//! the chip still ends a transfer whenever its FIFO runs empty, so without pacing it doubles
//! the reads (249,000 against 124,000 plus as many announcements in 10 s, same CPU), and with
//! pacing it costs as much CPU as announced reads (0.5 s against 0.6 s per 10 s) while
//! delivering later (4.7 ms against 2.1 ms average), because unannounced data has to be read
//! in whole stream-size transfers through a buffer. What does cut the work is pacing the
//! reads (`oni_usb.zig`, `readStream`).
//!
//! An announced IN transfer ends when `length` bytes have been sent or the chip's FIFO runs
//! empty (a short packet), whichever comes first; the next read needs a new announcement.
//! D3XX leaves stack garbage in the fields the chip ignores; zeros are sent here.
//!
//! GPIO and configuration are vendor control requests:
//!
//!   0x40 0x02 wValue=1  u16 (mask << 2) | level       write GPIO
//!   0x40 0x02 wValue=2  u16 (mask << 2) | direction   enable GPIO (1 = output)
//!   0x40 0x02 wValue=3  u16                           GPIO pulls
//!   0xc0 0xcf wValue=1  152 bytes                     read chip configuration
//!   0xc0 0xf1           u32                           firmware version
//!
//! Hardware safety: nothing here writes the chip configuration (that would be 0x40 0xcf).
//! Everything sent is what D3XX sends on every open. This is enforced, not only intended:
//! every control transfer goes through `Ft600.controlTransfer`, which refuses any request
//! not in `allowed_requests` with `error.ForbiddenRequest` before it reaches the kernel. The
//! tests at the end of this file check the list, that 0x40 0xcf is refused, and that this
//! file makes no control transfer outside that one function. Nor does any other file, but
//! for one call in `ced1401.zig`, which is for another device and has its own list.

const std = @import("std");
const usb = @import("usb.zig");
const os = @import("os.zig");
const log = std.log.scoped(.ft600);

pub const vendor_id: u16 = 0x0403;
/// FT600 (16-bit FIFO) and FT601 (32-bit FIFO).
pub const product_ids = [_]u16{ 0x601e, 0x601f };

/// The chip firmware versions this code has acquired from a board with, as the chip
/// reports them (major in the second byte, minor in the first: 1.09 is 0x0109). The
/// protocol here was learned from such a chip and FTDI publishes none, so another
/// version is opened all the same, with a warning.
pub const tried_firmware = [_]u32{0x0109};

pub fn firmwareTried(version: u32) bool {
    return std.mem.indexOfScalar(u32, &tried_firmware, version & 0xffff) != null and version != 0;
}

test "chip firmware: 1.09 has been run, anything else is warned about" {
    try std.testing.expect(firmwareTried(0x0109));
    try std.testing.expect(!firmwareTried(0x010a));
    try std.testing.expect(!firmwareTried(0x0209));
    try std.testing.expect(!firmwareTried(0));
}

const ep_command: u8 = 0x01;
const cmd_transfer: u8 = 1;
const cmd_abort: u8 = 3;

pub const Channel = enum(u1) {
    data = 0,
    control = 1,

    pub fn in(self: Channel) u8 {
        return 0x82 + @as(u8, @backingInt(self));
    }
    pub fn out(self: Channel) u8 {
        return 0x02 + @as(u8, @backingInt(self));
    }
};

pub const ChipConfig = struct {
    vendor_id: u16,
    product_id: u16,
    fifo_clock: u8,
    /// 0 = "245" mode, 1 = "600" (multi-channel) mode.
    fifo_mode: u8,
    channel_config: u8,
    optional_features: u16,
};

pub const Error = usb.Error || error{ ShortCommand, ForbiddenRequest };

/// The only control requests (bmRequestType, bRequest) the driver may send. Nothing that
/// writes the chip configuration (0x40 0xcf) may ever be added here.
const allowed_requests = [_][2]u8{
    .{ 0xc0, 0xf1 }, // read firmware version
    .{ 0xc0, 0xcf }, // read (device to host) chip configuration
    .{ 0x40, 0x02 }, // GPIO write / enable / pulls
};

/// Whether a control request may be sent to the chip.
fn allowed(request_type: u8, request: u8) bool {
    for (allowed_requests) |r| {
        if (r[0] == request_type and r[1] == request) return true;
    }
    return false;
}

/// `DIMNA_USB_TRACE=1` logs every command and transfer to stderr.
var trace_on: ?bool = null;
fn tracing() bool {
    if (trace_on == null) trace_on = std.c.getenv("DIMNA_USB_TRACE") != null;
    return trace_on.?;
}
fn trace(comptime fmt: []const u8, args: anytype) void {
    if (!tracing()) return;
    const ns: u64 = @intCast(os.nowNs());
    std.debug.print(
        "[usb {d}.{d:0>6}] " ++ fmt ++ "\n",
        .{ ns / 1_000_000_000 % 1000, ns % 1_000_000_000 / 1000 } ++ args,
    );
}

pub const Ft600 = struct {
    dev: usb.Device,
    firmware: u32 = 0,
    /// Bytes announced on each channel's IN pipe that the chip has not delivered yet.
    outstanding: [2]usize = .{ 0, 0 },
    /// Announcements sent, for statistics.
    announces: u64 = 0,
    /// Bulk packet size at the link's speed (1024 at SuperSpeed).
    packet_size: usize,
    drain: []u8,
    /// True when the last data-channel read emptied the chip's FIFO (its transfer ended
    /// short): the reader has caught up with the board.
    caught_up: bool = false,
    /// Bulk IN transfers done on the data channel, and the bytes they carried.
    data_transfers: u64 = 0,
    data_bytes: u64 = 0,

    /// Opens the `index`-th board (bus/device order) whose product string is `product`;
    /// a negative index means the first. Claims both interfaces.
    pub fn open(gpa: std.mem.Allocator, product: []const u8, index: i32) (Error || error{OutOfMemory})!Ft600 {
        var locs: [8]usb.Location = undefined;
        const found = usb.find(vendor_id, &product_ids, product, &locs);
        const want: usize = if (index < 0) 0 else @intCast(index);
        if (want >= @min(found, locs.len)) return error.NotFound;
        var dev = try usb.Device.open(locs[want]);
        errdefer dev.close();
        try dev.claimInterface(0);
        errdefer dev.releaseInterface(0);
        try dev.claimInterface(1);
        errdefer dev.releaseInterface(1);
        const drain = try gpa.alloc(u8, 65536);
        var ft: Ft600 = .{ .dev = dev, .drain = drain, .packet_size = locs[want].bulkPacketSize() };
        var v: [4]u8 = undefined;
        if (ft.controlTransfer(0xc0, 0xf1, 0, 0, &v, 1000)) |n| {
            if (n == 4) ft.firmware = std.mem.readInt(u32, &v, .little);
        } else |_| {}
        log.info(
            "FT60x at bus {d} device {d} ({d} Mbit/s), firmware {x}.{x:0>2}, opened without D3XX",
            .{ locs[want].bus, locs[want].dev, locs[want].speed, (ft.firmware >> 8) & 0xff, ft.firmware & 0xff },
        );
        if (!firmwareTried(ft.firmware)) {
            if (ft.firmware == 0)
                log.warn("the FT60x did not give its firmware version: this code has run on firmware 1.09 only; if the board misbehaves, try --driver d3xx (FTDI's own library)", .{})
            else
                log.warn("FT60x firmware {x}.{x:0>2}: this code has run on firmware 1.09 only, and its protocol was learned from that chip; if the board misbehaves, try --driver d3xx (FTDI's own library)", .{ (ft.firmware >> 8) & 0xff, ft.firmware & 0xff });
        }
        // As D3XX does on open: both IN pipes start from a known state.
        try ft.command(Channel.data.in(), cmd_abort, 0);
        try ft.command(Channel.control.in(), cmd_abort, 0);
        return ft;
    }

    pub fn close(self: *Ft600, gpa: std.mem.Allocator) void {
        self.dev.releaseInterface(1);
        self.dev.releaseInterface(0);
        self.dev.close();
        gpa.free(self.drain);
    }

    /// Reads (never writes) the chip configuration.
    pub fn chipConfig(self: *Ft600) Error!ChipConfig {
        var b: [152]u8 = undefined;
        const n = try self.controlTransfer(0xc0, 0xcf, 1, 0, &b, 1000);
        if (n != b.len) return error.Io;
        return .{
            .vendor_id = std.mem.readInt(u16, b[0..2], .little),
            .product_id = std.mem.readInt(u16, b[2..4], .little),
            .fifo_clock = b[137],
            .fifo_mode = b[138],
            .channel_config = b[139],
            .optional_features = std.mem.readInt(u16, b[140..142], .little),
        };
    }

    /// The one place this driver makes a control transfer. Requests not in
    /// `allowed_requests` are refused before anything reaches the kernel.
    fn controlTransfer(self: *Ft600, request_type: u8, request: u8, value: u16, index: u16, data: []u8, timeout_ms: u32) Error!usize {
        if (!allowed(request_type, request)) {
            log.info("refused control request {x:0>2} {x:0>2}", .{ request_type, request });
            return error.ForbiddenRequest;
        }
        return self.dev.control(request_type, request, value, index, data, timeout_ms);
    }

    fn gpioRequest(self: *Ft600, what: u16, value: u16) Error!void {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, value, .little);
        _ = try self.controlTransfer(0x40, 0x02, what, 0, &b, 1000);
    }
    /// Drives the GPIOs in `mask` (bits 0..1) to `level`. D3XX: FT_WriteGPIO.
    pub fn gpioWrite(self: *Ft600, mask: u2, level: u2) Error!void {
        try self.gpioRequest(1, (@as(u16, mask) << 2) | level);
    }
    /// Sets the direction of the GPIOs in `mask` (1 = output). D3XX: FT_EnableGPIO.
    pub fn gpioEnable(self: *Ft600, mask: u2, direction: u2) Error!void {
        try self.gpioRequest(2, (@as(u16, mask) << 2) | direction);
    }
    /// The pull setting the ONI driver uses, `FT_SetGPIOPull(0x3, 0x05)`, sent as the value
    /// D3XX puts on the wire for it. (The general encoding was not worked out.)
    pub fn gpioPullOni(self: *Ft600) Error!void {
        try self.gpioRequest(3, 0x002d);
    }

    fn command(self: *Ft600, pipe: u8, cmd: u8, len: u32) Error!void {
        var b: [20]u8 = @splat(0);
        b[4] = pipe;
        b[5] = cmd;
        std.mem.writeInt(u32, b[8..12], len, .little);
        const t = try self.dev.bulk(ep_command, &b, 1000);
        trace("cmd {d} pipe {x:0>2} len {d}{s}", .{ cmd, pipe, len, if (t.timed_out or t.actual != b.len) " FAILED" else "" });
        if (t.timed_out or t.actual != b.len) return error.ShortCommand;
    }

    /// Reads up to `buf.len` bytes from a channel: returns as soon as the chip ends the
    /// transfer (its FIFO ran empty), so often fewer. Zero means nothing arrived within
    /// `timeout_ms`; the announcement then stays pending and the next call continues it.
    pub fn read(self: *Ft600, ch: Channel, buf: []u8, timeout_ms: i32) Error!usize {
        const i = @backingInt(ch);
        if (self.outstanding[i] == 0) {
            try self.command(ch.in(), cmd_transfer, @intCast(buf.len));
            self.outstanding[i] = buf.len;
            self.announces += 1;
        }
        const want = @min(buf.len, self.outstanding[i]);
        const t = try self.dev.bulk(ch.in(), buf[0..want], timeout_ms);
        if (ch == .data) {
            self.data_transfers += 1;
            self.data_bytes += t.actual;
            self.caught_up = t.actual < want;
        }
        if (ch == .control or t.timed_out) trace(
            "read {x:0>2} want {d} (announced {d}) -> {d}{s} {x}",
            .{ ch.in(), want, self.outstanding[i], t.actual, if (t.timed_out) " TIMEOUT" else "", buf[0..@min(t.actual, 24)] },
        );
        if (t.timed_out) {
            // Cancelled. If the last packet received was a short one, the chip has ended the
            // transfer (the data arrived just as the read was given up) and owes nothing.
            // Otherwise it still owes the rest. A cancel that lands exactly on a packet
            // boundary is ambiguous; if the transfer had in fact ended, the next read
            // completes at once with nothing, which clears the announcement below.
            if (t.actual % self.packet_size != 0) self.outstanding[i] = 0 else self.outstanding[i] -= t.actual;
        } else if (t.actual == want and want < self.outstanding[i]) {
            // Our buffer was smaller than what is announced: the chip still owes the rest.
            self.outstanding[i] -= t.actual;
        } else {
            // Complete, or ended early by the chip (short packet): the announcement is used up.
            self.outstanding[i] = 0;
        }
        return t.actual;
    }

    /// Writes all of `data` to a channel. Returns the bytes written (less only on timeout).
    pub fn write(self: *Ft600, ch: Channel, data: []const u8, timeout_ms: i32) Error!usize {
        try self.command(ch.out(), cmd_transfer, @intCast(data.len));
        // The kernel only reads from an OUT buffer.
        const t = try self.dev.bulk(ch.out(), @constCast(data), timeout_ms);
        trace("write {x:0>2} {d} -> {d}{s} {x}", .{
            ch.out(),
            data.len,
            t.actual,
            if (t.timed_out) " TIMEOUT" else "",
            data[0..@min(data.len, 45)],
        });
        return t.actual;
    }

    /// Aborts a pipe. For an IN pipe with an announcement still pending, first collects and
    /// discards what is still arriving for up to 200 ms, then sends the abort command.
    /// DIFF: D3XX's FT_AbortPipe does that 200 ms read on every call, also when nothing is
    /// announced. Then the chip has nothing it may send (232 of 232 such reads returned no
    /// data on the rig), so it is skipped; that takes about 6 s off opening the board.
    pub fn abort(self: *Ft600, pipe: u8) Error!void {
        if (pipe & 0x80 != 0) {
            const i = (pipe & 0x7f) - 2;
            if (self.outstanding[i] != 0) {
                const t = try self.dev.bulk(pipe, self.drain, 200);
                trace("drain {x:0>2} -> {d} bytes (announced {d})", .{ pipe, t.actual, self.outstanding[i] });
                self.outstanding[i] = 0;
            }
        }
        try self.command(pipe, cmd_abort, 0);
    }
};

pub fn monotonicNs() i128 {
    return os.nowNs();
}

pub fn sleepNs(ns: u64) void {
    os.sleepNs(ns);
}

pub fn sleepMs(ms: u32) void {
    // The same seconds and nanoseconds as `ms / 1000` and `ms % 1000` ms.
    os.sleepNs(@as(u64, ms) * 1_000_000);
}

test "the control requests the driver uses are allowed" {
    try std.testing.expect(allowed(0xc0, 0xf1));
    try std.testing.expect(allowed(0xc0, 0xcf));
    try std.testing.expect(allowed(0x40, 0x02));
}

test "writing the chip configuration is refused" {
    try std.testing.expect(!allowed(0x40, 0xcf));
    // Other requests not on the list.
    try std.testing.expect(!allowed(0x40, 0xf1));
    try std.testing.expect(!allowed(0xc0, 0x02));
    try std.testing.expect(!allowed(0x40, 0x00));
    try std.testing.expect(!allowed(0x00, 0x09)); // standard SET_CONFIGURATION
    try std.testing.expect(!allowed(0x41, 0xcf));
    try std.testing.expect(!allowed(0x42, 0xcf));
    try std.testing.expect(!allowed(0xc0, 0x00));
    for (0..256) |rt| {
        // No host-to-device request is allowed except GPIO.
        for (0..256) |rq| {
            if (rt & 0x80 == 0 and !(rt == 0x40 and rq == 0x02))
                try std.testing.expect(!allowed(@intCast(rt), @intCast(rq)));
        }
    }
}

test "a forbidden request is refused before it reaches the kernel" {
    // fd -1: had the request got as far as the ioctl, the error would be error.Io.
    var ft: Ft600 = .{ .dev = .{ .fd = -1 }, .packet_size = 1024, .drain = &.{} };
    var b: [152]u8 = @splat(0);
    try std.testing.expectError(error.ForbiddenRequest, ft.controlTransfer(0x40, 0xcf, 1, 0, &b, 1000));
}

test "this file makes control transfers only in controlTransfer" {
    const src = @embedFile("ft600.zig");
    // Any call of a function named control, also as usb.Device.control with &self.dev.
    const needle = "." ++ "control(";
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, src, pos, needle)) |i| : (pos = i + needle.len) count += 1;
    try std.testing.expectEqual(@as(usize, 1), count);
    // ... and that one is inside the wrapper, after its check.
    const wrapper = std.mem.indexOf(u8, src, "fn controlTransfer(").?;
    const check = std.mem.indexOfPos(u8, src, wrapper, "if (!allowed(request_type, request))").?;
    const call = std.mem.indexOf(u8, src, needle).?;
    const end = std.mem.indexOfPos(u8, src, wrapper, "\n    }\n").?;
    try std.testing.expect(wrapper < check and check < call and call < end);
}

test "no other file under src/ calls a control transfer, and only USB backends define one" {
    // The rule above, for the whole tree: a USB backend (`usb_*.zig` in src/) may define a
    // function named `control`, no other file may; and no file but this one may call one,
    // where the test above confines the call to `Ft600.controlTransfer`. One exception:
    // `ced1401.zig` (another device, the CED 1401, whose commands go by control transfer)
    // has exactly one call, which a test of its own confines to `UsbTransport.vendorRequest`
    // and its list of two requests. Text is searched
    // line by line, comments included. The spellings are split so that this file does not
    // contain them.
    //
    // Not seen: a call through a function pointer, an alias or `@field`; a function of
    // another name that makes a control transfer (in a backend, or a raw ioctl elsewhere,
    // which is `os.zig`'s test's business); a spelling `zig fmt` does not leave (a space
    // before the parenthesis); and anything outside src/ (liboni's C, tools/).
    const call = "." ++ "control(";
    const def = "fn " ++ "control(";
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // Found as `os.zig`'s test finds it: the `src` in the folder `zig build` was started in,
    // or in the nearest folder above it that has one holding this file.
    var up_buf: [3 * 16 + 3]u8 = undefined;
    var src = for (0..16) |depth| {
        const p = up_buf[0 .. 3 * depth + 3];
        for (0..depth) |k| @memcpy(p[3 * k ..][0..3], "../");
        @memcpy(p[3 * depth ..], "src");
        var d = std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch continue;
        if (d.access(io, "ft600.zig", .{})) |_| break d else |_| d.close(io);
    } else {
        std.debug.print("no src/ holding ft600.zig in the current folder or above it\n", .{});
        return error.TestUnexpectedResult;
    };
    defer src.close(io);
    var walker = try src.walk(gpa);
    defer walker.deinit();
    var files: usize = 0;
    var seen_gui = false;
    var backend_defs: usize = 0;
    var bad: usize = 0;
    var ced_calls: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        files += 1;
        // The folders' separator as on Linux, whatever this system's is.
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        const name = name_buf[0..entry.path.len];
        @memcpy(name, entry.path);
        std.mem.replaceScalar(u8, name, '\\', '/');
        if (std.mem.eql(u8, name, "gui/notes.zig")) seen_gui = true;
        const backend = std.mem.startsWith(u8, name, "usb_");
        const this_file = std.mem.eql(u8, name, "ft600.zig");
        const ced_file = std.mem.eql(u8, name, "ced1401.zig");
        const text = try src.readFileAlloc(io, entry.path, gpa, .limited(16 << 20));
        defer gpa.free(text);
        var line_no: usize = 1;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| : (line_no += 1) {
            if (std.mem.indexOf(u8, line, def) != null) {
                if (backend) {
                    backend_defs += 1;
                } else {
                    std.debug.print("src/{s}:{d}: defines a control transfer outside a USB backend: {s}\n", .{ name, line_no, std.mem.trim(u8, line, " ") });
                    bad += 1;
                }
            }
            if (ced_file and std.mem.indexOf(u8, line, call) != null) {
                ced_calls += 1;
            } else if (!this_file and std.mem.indexOf(u8, line, call) != null) {
                std.debug.print("src/{s}:{d}: calls a control transfer (only ft600.zig and ced1401.zig may): {s}\n", .{ name, line_no, std.mem.trim(u8, line, " ") });
                bad += 1;
            }
        }
    }
    // The walk saw the whole tree, not an empty or wrong folder, and found the backend's
    // definition, so the spelling looked for is the one in use.
    try std.testing.expect(seen_gui and files > 40 and backend_defs >= 1);
    try std.testing.expectEqual(0, bad);
    try std.testing.expectEqual(1, ced_calls);
}

test "nothing in src/ or liboni names the call that writes the chip configuration" {
    // Where the FT600 belongs to FTDI's driver (Windows, and `--driver d3xx` anywhere),
    // requests do not pass through this file: FTDI's library makes them, and it has a
    // function that writes the chip configuration. The rule there is that nothing dimna
    // builds calls it, which this test holds to by its name: no file under src/ or
    // vendor/liboni (liboni and its FT600 driver, whatever the file's kind) contains it.
    // The spelling is split so that this file does not.
    //
    // Not seen: a call by a name made at run time, FTDI's library itself (closed), and a
    // driver library built from other source (Open Ephys's own `libonidriver_ft600.dll`).
    const write_call = "FT_Set" ++ "ChipConfiguration";
    const read_call = "FT_Get" ++ "ChipConfiguration";
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var up_buf: [3 * 16 + 3]u8 = undefined;
    var src = for (0..16) |depth| {
        const p = up_buf[0 .. 3 * depth + 3];
        for (0..depth) |k| @memcpy(p[3 * k ..][0..3], "../");
        @memcpy(p[3 * depth ..], "src");
        var d = std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch continue;
        if (d.access(io, "ft600.zig", .{})) |_| break d else |_| d.close(io);
    } else {
        std.debug.print("no src/ holding ft600.zig in the current folder or above it\n", .{});
        return error.TestUnexpectedResult;
    };
    defer src.close(io);
    var liboni = try src.openDir(io, "../vendor/liboni", .{ .iterate = true });
    defer liboni.close(io);
    var bad: usize = 0;
    var files: usize = 0;
    // The driver that talks to FTDI's library was among the files read: it has the call
    // that reads the chip configuration.
    var seen_driver = false;
    for ([_]std.Io.Dir{ src, liboni }, [_][]const u8{ "src", "vendor/liboni" }) |dir, name| {
        var walker = try dir.walk(gpa);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            files += 1;
            const text = try dir.readFileAlloc(io, entry.path, gpa, .limited(64 << 20));
            defer gpa.free(text);
            if (std.mem.endsWith(u8, entry.path, "onidriver_ft600.c") and std.mem.indexOf(u8, text, read_call) != null) seen_driver = true;
            var line_no: usize = 1;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| : (line_no += 1) {
                if (std.mem.indexOf(u8, line, write_call) == null) continue;
                std.debug.print("{s}/{s}:{d}: names the call that writes the FT600's chip configuration\n", .{ name, entry.path, line_no });
                bad += 1;
            }
        }
    }
    try std.testing.expect(seen_driver and files > 40);
    try std.testing.expectEqual(0, bad);
}
