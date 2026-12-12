//! termios serial port for Linux and macOS: raw mode, no flow control, CLOCAL|CREAD,
//! VMIN=0/VTIME=0, with poll() for read timeouts.
//!
//! NOT YET RUN on Linux or macOS: it compiles for both, but has only been exercised on Windows
//! through the other implementation. Try it on the CachyOS side first.

const std = @import("std");
const builtin = @import("builtin");
const serial = @import("serial.zig");
const posix = std.posix;
const native_os = builtin.os.tag;

pub const Port = struct {
    fd: posix.fd_t,

    /// `path` is the device node: `/dev/ttyUSB0`, `/dev/ttyS4`, `/dev/cu.usbserial-1410`.
    /// On macOS use the `cu.*` node, not `tty.*` (opening `tty.*` waits for carrier detect).
    pub fn open(path: []const u8, cfg: serial.Config) serial.OpenError!Port {
        const speed = speedFor(cfg.baud) orelse return error.UnsupportedBaud;

        const fd = posix.openat(posix.AT.FDCWD, path, .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .NONBLOCK = true,
            .CLOEXEC = true,
        }, 0) catch |e| return switch (e) {
            error.FileNotFound => error.PortNotFound,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.NameTooLong, error.BadPathName => error.InvalidPortName,
            else => error.OpenFailed,
        };
        errdefer closeFd(fd);

        var t = posix.tcgetattr(fd) catch return error.ConfigFailed;
        // Raw: every input/output/local processing flag off.
        t.iflag = .{};
        t.oflag = .{};
        t.lflag = .{};
        t.cflag = .{
            .CSIZE = switch (cfg.data_bits) {
                5 => .CS5,
                6 => .CS6,
                7 => .CS7,
                8 => .CS8,
                else => return error.ConfigFailed,
            },
            .CSTOPB = switch (cfg.stop_bits) {
                1 => false,
                2 => true,
                else => return error.ConfigFailed,
            },
            .PARENB = cfg.parity != .none,
            .PARODD = cfg.parity == .odd,
            .CREAD = true,
            .CLOCAL = true, // ignore modem lines; no hardware flow control
        };
        t.cc[@intFromEnum(posix.V.MIN)] = 0;
        t.cc[@intFromEnum(posix.V.TIME)] = 0;
        setSpeed(&t, speed);
        posix.tcsetattr(fd, .NOW, t) catch return error.ConfigFailed;

        var port: Port = .{ .fd = fd };
        // Discard anything stale in the input buffer.
        var junk: [256]u8 = undefined;
        while ((port.read(&junk, 0) catch 0) > 0) {}
        return port;
    }

    pub fn close(port: *Port) void {
        closeFd(port.fd);
        port.* = undefined;
    }

    pub fn write(port: *Port, bytes: []const u8) serial.IoError!void {
        var rest = bytes;
        var stalls: u32 = 0;
        while (rest.len > 0) {
            const rc = posix.system.write(port.fd, rest.ptr, rest.len);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    rest = rest[n..];
                    stalls = 0;
                },
                .INTR => {},
                .AGAIN => {
                    // Output buffer full: wait for room, up to ~2 s in all.
                    stalls += 1;
                    if (stalls > 20) return error.WriteTimeout;
                    var fds = [1]posix.pollfd{.{ .fd = port.fd, .events = posix.POLL.OUT, .revents = 0 }};
                    _ = posix.poll(&fds, 100) catch return error.WriteFailed;
                },
                else => |err| {
                    serial.last_os_error = @intFromEnum(err);
                    return error.WriteFailed;
                },
            }
        }
    }

    /// Waits up to `timeout_ms` for the first byte, then returns what has arrived. 0 on timeout.
    pub fn read(port: *Port, buf: []u8, timeout_ms: u32) serial.IoError!usize {
        if (timeout_ms > 0) {
            var fds = [1]posix.pollfd{.{ .fd = port.fd, .events = posix.POLL.IN, .revents = 0 }};
            const ms: i32 = @intCast(@min(timeout_ms, std.math.maxInt(i32)));
            const ready = posix.poll(&fds, ms) catch return error.ReadFailed;
            if (ready == 0) return 0;
        }
        return posix.read(port.fd, buf) catch |e| switch (e) {
            error.WouldBlock => 0,
            else => error.ReadFailed,
        };
    }
};

fn closeFd(fd: posix.fd_t) void {
    _ = posix.system.close(fd);
}

fn speedFor(baud: u32) ?posix.speed_t {
    const rates = [_]u32{ 300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200 };
    inline for (rates) |r| {
        if (baud == r) return @field(posix.speed_t, std.fmt.comptimePrint("B{d}", .{r}));
    }
    return null;
}

fn setSpeed(t: *posix.termios, speed: posix.speed_t) void {
    t.ispeed = speed;
    t.ospeed = speed;
    if (native_os == .linux) {
        // Linux keeps the rate in the CBAUD bits of c_cflag (CBAUD = 0o10017, incl. CBAUDEX).
        const CBAUD: u32 = 0o010017;
        const Cflag = @TypeOf(t.cflag);
        var raw: u32 = @bitCast(t.cflag);
        raw = (raw & ~CBAUD) | (@as(u32, @intCast(@intFromEnum(speed))) & CBAUD);
        t.cflag = @as(Cflag, @bitCast(raw));
    }
}
