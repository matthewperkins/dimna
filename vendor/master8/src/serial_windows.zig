//! Win32 COM port: CreateFileW on `\\.\COMn`, DCB for the line settings, COMMTIMEOUTS for reads
//! that return as soon as a byte arrives or the timeout passes.

const std = @import("std");
const serial = @import("serial.zig");
const windows = std.os.windows;

const DWORD = u32;
const BOOL = c_int;
const HANDLE = windows.HANDLE;
const INVALID_HANDLE_VALUE = windows.INVALID_HANDLE_VALUE;
const MAXDWORD: DWORD = 0xFFFF_FFFF;

const GENERIC_READ: DWORD = 0x8000_0000;
const GENERIC_WRITE: DWORD = 0x4000_0000;
const OPEN_EXISTING: DWORD = 3;

const ERROR_FILE_NOT_FOUND = 2;
const ERROR_PATH_NOT_FOUND = 3;
const ERROR_ACCESS_DENIED = 5;
const ERROR_INVALID_PARAMETER = 87;

const PURGE_TXABORT: DWORD = 0x1;
const PURGE_RXABORT: DWORD = 0x2;
const PURGE_TXCLEAR: DWORD = 0x4;
const PURGE_RXCLEAR: DWORD = 0x8;

const DTR_CONTROL_ENABLE: u2 = 1;
const RTS_CONTROL_ENABLE: u2 = 1;

pub const DCB = extern struct {
    DCBlength: DWORD,
    BaudRate: DWORD,
    flags: Flags,
    wReserved: u16,
    XonLim: u16,
    XoffLim: u16,
    ByteSize: u8,
    Parity: u8,
    StopBits: u8,
    XonChar: u8,
    XoffChar: u8,
    ErrorChar: u8,
    EofChar: u8,
    EvtChar: u8,
    wReserved1: u16,

    pub const Flags = packed struct(u32) {
        fBinary: bool = false,
        fParity: bool = false,
        fOutxCtsFlow: bool = false,
        fOutxDsrFlow: bool = false,
        fDtrControl: u2 = 0,
        fDsrSensitivity: bool = false,
        fTXContinueOnXoff: bool = false,
        fOutX: bool = false,
        fInX: bool = false,
        fErrorChar: bool = false,
        fNull: bool = false,
        fRtsControl: u2 = 0,
        fAbortOnError: bool = false,
        fDummy2: u17 = 0,
    };
};

comptime {
    std.debug.assert(@sizeOf(DCB) == 28);
}

const COMMTIMEOUTS = extern struct {
    ReadIntervalTimeout: DWORD,
    ReadTotalTimeoutMultiplier: DWORD,
    ReadTotalTimeoutConstant: DWORD,
    WriteTotalTimeoutMultiplier: DWORD,
    WriteTotalTimeoutConstant: DWORD,
};

extern "kernel32" fn CreateFileW(
    lpFileName: [*:0]const u16,
    dwDesiredAccess: DWORD,
    dwShareMode: DWORD,
    lpSecurityAttributes: ?*anyopaque,
    dwCreationDisposition: DWORD,
    dwFlagsAndAttributes: DWORD,
    hTemplateFile: ?HANDLE,
) callconv(.winapi) HANDLE;
extern "kernel32" fn GetCommState(hFile: HANDLE, lpDCB: *DCB) callconv(.winapi) BOOL;
extern "kernel32" fn SetCommState(hFile: HANDLE, lpDCB: *DCB) callconv(.winapi) BOOL;
extern "kernel32" fn SetCommTimeouts(hFile: HANDLE, lpCommTimeouts: *COMMTIMEOUTS) callconv(.winapi) BOOL;
extern "kernel32" fn PurgeComm(hFile: HANDLE, dwFlags: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: ?*DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: ?*DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

pub const Port = struct {
    handle: HANDLE,
    /// The read timeout currently set in the driver, to skip redundant SetCommTimeouts calls.
    read_timeout_ms: ?u32 = null,

    /// `path` is `COM5`, or already `\\.\COM5`. (The `\\.\` form is required for COM10 and up.)
    pub fn open(path: []const u8, cfg: serial.Config) serial.OpenError!Port {
        var wbuf: [80]u16 = undefined;
        const wpath = try devicePath(path, &wbuf);

        const h = CreateFileW(wpath, GENERIC_READ | GENERIC_WRITE, 0, null, OPEN_EXISTING, 0, null);
        if (h == INVALID_HANDLE_VALUE) {
            const e = GetLastError();
            serial.last_os_error = e;
            return switch (e) {
                ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND => error.PortNotFound,
                ERROR_ACCESS_DENIED => error.PortBusy,
                else => error.OpenFailed,
            };
        }
        errdefer _ = CloseHandle(h);

        var dcb = std.mem.zeroes(DCB);
        dcb.DCBlength = @sizeOf(DCB);
        if (GetCommState(h, &dcb) == 0) {
            serial.last_os_error = GetLastError();
            return error.ConfigFailed;
        }
        dcb.BaudRate = cfg.baud;
        // Binary, no parity check, no CTS/DSR/XON flow control. DTR and RTS held asserted, as
        // AMPI's own examples do; the old manual has RTS-CTS jumpered on the box's side anyway.
        dcb.flags = .{
            .fBinary = true,
            .fParity = cfg.parity != .none,
            .fDtrControl = DTR_CONTROL_ENABLE,
            .fRtsControl = RTS_CONTROL_ENABLE,
        };
        dcb.ByteSize = cfg.data_bits;
        dcb.Parity = switch (cfg.parity) {
            .none => 0,
            .odd => 1,
            .even => 2,
        };
        dcb.StopBits = switch (cfg.stop_bits) {
            1 => 0, // ONESTOPBIT
            2 => 2, // TWOSTOPBITS
            else => return error.ConfigFailed,
        };
        if (SetCommState(h, &dcb) == 0) {
            const e = GetLastError();
            serial.last_os_error = e;
            return if (e == ERROR_INVALID_PARAMETER) error.UnsupportedBaud else error.ConfigFailed;
        }
        _ = PurgeComm(h, PURGE_RXABORT | PURGE_TXABORT | PURGE_RXCLEAR | PURGE_TXCLEAR);

        var port: Port = .{ .handle = h };
        port.setReadTimeout(0) catch return error.ConfigFailed;
        return port;
    }

    pub fn close(port: *Port) void {
        _ = CloseHandle(port.handle);
        port.* = undefined;
    }

    /// Writes every byte or fails.
    pub fn write(port: *Port, bytes: []const u8) serial.IoError!void {
        var rest = bytes;
        while (rest.len > 0) {
            var n: DWORD = 0;
            const chunk: DWORD = @intCast(@min(rest.len, 4096));
            if (WriteFile(port.handle, rest.ptr, chunk, &n, null) == 0) {
                serial.last_os_error = GetLastError();
                return error.WriteFailed;
            }
            if (n == 0) return error.WriteTimeout;
            rest = rest[n..];
        }
    }

    /// Waits up to `timeout_ms` for the first byte, then returns what has arrived (possibly
    /// several bytes). Returns 0 on timeout. `timeout_ms = 0` only drains what is buffered.
    pub fn read(port: *Port, buf: []u8, timeout_ms: u32) serial.IoError!usize {
        port.setReadTimeout(timeout_ms) catch return error.ReadFailed;
        var n: DWORD = 0;
        const want: DWORD = @intCast(@min(buf.len, 4096));
        if (ReadFile(port.handle, buf.ptr, want, &n, null) == 0) {
            serial.last_os_error = GetLastError();
            return error.ReadFailed;
        }
        return n;
    }

    fn setReadTimeout(port: *Port, ms: u32) !void {
        if (port.read_timeout_ms == ms) return;
        // MAXDWORD/MAXDWORD/constant: ReadFile returns as soon as any byte is there, or after
        // `constant` ms with nothing. MAXDWORD/0/0: return at once with whatever is buffered.
        var t: COMMTIMEOUTS = if (ms == 0) .{
            .ReadIntervalTimeout = MAXDWORD,
            .ReadTotalTimeoutMultiplier = 0,
            .ReadTotalTimeoutConstant = 0,
            .WriteTotalTimeoutMultiplier = 0,
            .WriteTotalTimeoutConstant = 2000,
        } else .{
            .ReadIntervalTimeout = MAXDWORD,
            .ReadTotalTimeoutMultiplier = MAXDWORD,
            .ReadTotalTimeoutConstant = @min(ms, MAXDWORD - 1),
            .WriteTotalTimeoutMultiplier = 0,
            .WriteTotalTimeoutConstant = 2000,
        };
        if (SetCommTimeouts(port.handle, &t) == 0) {
            serial.last_os_error = GetLastError();
            port.read_timeout_ms = null;
            return error.ConfigFailed;
        }
        port.read_timeout_ms = ms;
    }
};

/// `COM5` -> `\\.\COM5` as UTF-16, null-terminated. Port names are ASCII.
fn devicePath(path: []const u8, buf: []u16) serial.OpenError![:0]const u16 {
    const prefix = "\\\\.\\";
    const has_prefix = std.mem.startsWith(u8, path, prefix);
    const total = path.len + (if (has_prefix) 0 else prefix.len);
    if (path.len == 0 or total + 1 > buf.len) return error.InvalidPortName;
    var i: usize = 0;
    if (!has_prefix) for (prefix) |c| {
        buf[i] = c;
        i += 1;
    };
    for (path) |c| {
        if (c < 0x21 or c > 0x7e) return error.InvalidPortName;
        buf[i] = c;
        i += 1;
    }
    buf[i] = 0;
    return buf[0..i :0];
}

test "device path" {
    var buf: [80]u16 = undefined;
    const p = try devicePath("COM12", &buf);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\COM12"), p);
    const q = try devicePath("\\\\.\\COM3", &buf);
    try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\COM3"), q);
    try std.testing.expectError(error.InvalidPortName, devicePath("", &buf));
}
