//! One serial-port interface over the OS layers: Win32 COM on Windows, termios on Linux/macOS.
//!
//! The Master-8 needs nothing exotic: a plain byte stream, no flow control. `Port` has four
//! operations: open, write, read with a timeout, and close. It takes no `std.Io`, so a caller can
//! drive it from any thread.

const std = @import("std");
const builtin = @import("builtin");

const impl = if (builtin.os.tag == .windows)
    @import("serial_windows.zig")
else
    @import("serial_posix.zig");

pub const Parity = enum { none, odd, even };

pub const Config = struct {
    baud: u32 = 19200,
    data_bits: u8 = 8,
    parity: Parity = .none,
    stop_bits: u8 = 1,

    pub fn format(c: Config, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const p: u8 = switch (c.parity) {
            .none => 'N',
            .odd => 'O',
            .even => 'E',
        };
        try w.print("{d} {d}{c}{d}", .{ c.baud, c.data_bits, p, c.stop_bits });
    }
};

pub const OpenError = error{
    /// The OS has no port by that name.
    PortNotFound,
    /// Another program has the port open (Windows: ERROR_ACCESS_DENIED on a COM port).
    PortBusy,
    /// No permission (Linux: add the user to `uucp`/`dialout`).
    AccessDenied,
    InvalidPortName,
    UnsupportedBaud,
    /// The port opened but would not take the settings.
    ConfigFailed,
    OpenFailed,
};

pub const IoError = error{
    ReadFailed,
    WriteFailed,
    /// The OS could not send the bytes within its write timeout.
    WriteTimeout,
};

/// The OS error code behind the most recent failure (GetLastError on Windows, errno
/// elsewhere), for diagnostics. 0 if none.
pub var last_os_error: u32 = 0;

pub const Port = impl.Port;

test "config formats as 19200 8N1" {
    var buf: [32]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{f}", .{Config{}});
    try std.testing.expectEqualStrings("19200 8N1", s);
}
