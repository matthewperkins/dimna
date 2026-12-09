//! The Windows backend of `usb.zig`: WinUSB (`winusb.dll`, Microsoft's), for a board whose
//! FT600 is bound to `winusb.sys`. That is how FTDI's own D3XX package binds it from
//! version 1.4 (`ftd3xxwu.inf`), which the Open Ephys GUI's installer brings from GUI
//! 1.1.0; nothing of FTDI's is in the process this way. A board still bound to FTDI's
//! older kernel driver (`FTDIBUS3`, up to 1.3.0.10) is not found here: only FTDI's
//! library reaches that one (`--driver d3xx`).
//!
//! The board is looked for by the device interface that FTDI's INF registers
//! (`ftdi_interface`). A board bound to WinUSB by another INF (Zadig makes a new
//! identifier at each install) is not found; `DIMNA_WINUSB_GUID` is not read yet.
//!
//! The FT600 is a composite device and Windows gives WinUSB its first function, which
//! holds both of its interfaces: the handle from `WinUsb_Initialize` is interface 0, and
//! `WinUsb_GetAssociatedInterface` gives interface 1. Each endpoint is reached through the
//! handle of the interface that has it (`pipes`).
//!
//! A bulk transfer is overlapped: started, waited for up to its time, and if the time
//! runs out aborted (`WinUsb_AbortPipe`) and then waited for without limit, so that
//! nothing is in flight when `bulk` returns. The count `WinUsb_GetOverlappedResult` gives
//! for an aborted read is what `bulk` reports as arrived. TO CHECK on a board: that this
//! count is the bytes that did arrive (Microsoft's documentation does not say), which
//! `ft600.zig` relies on; `tools/winusb_probe.zig` asks.

const std = @import("std");

pub const Error = error{
    /// No matching device.
    NotFound,
    /// The device is there but may not be opened.
    AccessDenied,
    /// Another program has claimed the interface.
    Busy,
    /// The device went away.
    NoDevice,
    /// The endpoint stalled.
    Stall,
    /// Any other transfer or system error.
    Io,
};

const BOOL = c_int;
const DWORD = u32;
const HANDLE = ?*anyopaque;
const invalid_handle: HANDLE = @ptrFromInt(std.math.maxInt(usize));

pub const Guid = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };

/// The device interface of `ftd3xxwu.inf` (FTDI's D3XX 1.4.0.1), read from the registry of
/// a machine the Open Ephys GUI 1.1.0 installed it on:
/// {2AFDD907-DFA5-4D07-BA68-FC608637F28A}.
pub const ftdi_interface: Guid = .{ .d1 = 0x2AFDD907, .d2 = 0xDFA5, .d3 = 0x4D07, .d4 = .{ 0xBA, 0x68, 0xFC, 0x60, 0x86, 0x37, 0xF2, 0x8A } };

const Overlapped = extern struct {
    internal: usize = 0,
    internal_high: usize = 0,
    offset: DWORD = 0,
    offset_high: DWORD = 0,
    event: HANDLE = null,
};

const InterfaceData = extern struct { size: DWORD, class: Guid, flags: DWORD, reserved: usize };

/// SP_DEVICE_INTERFACE_DETAIL_DATA_W with room for the path. `size` is that of the
/// system's own struct (8 on 64-bit Windows), not of this one.
const InterfaceDetail = extern struct { size: DWORD, path: [max_path]u16 };

const InterfaceDescriptor = extern struct {
    length: u8,
    descriptor_type: u8,
    number: u8,
    alternate: u8,
    endpoints: u8,
    class: u8,
    subclass: u8,
    protocol: u8,
    string: u8,
};

const PipeInformation = extern struct { pipe_type: c_int, id: u8, max_packet: u16, interval: u8 };

const SetupPacket = extern struct { request_type: u8, request: u8, value: u16 align(1), index: u16 align(1), length: u16 align(1) };

extern "setupapi" fn SetupDiGetClassDevsW(class: ?*const Guid, enumerator: ?[*:0]const u16, parent: HANDLE, flags: DWORD) callconv(.winapi) HANDLE;
extern "setupapi" fn SetupDiEnumDeviceInterfaces(set: HANDLE, info: ?*anyopaque, class: *const Guid, index: DWORD, data: *InterfaceData) callconv(.winapi) BOOL;
extern "setupapi" fn SetupDiGetDeviceInterfaceDetailW(set: HANDLE, data: *InterfaceData, detail: ?*InterfaceDetail, size: DWORD, required: ?*DWORD, info: ?*anyopaque) callconv(.winapi) BOOL;
extern "setupapi" fn SetupDiDestroyDeviceInfoList(set: HANDLE) callconv(.winapi) BOOL;

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, security: ?*anyopaque, disposition: DWORD, flags: DWORD, template: HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn CreateEventW(security: ?*anyopaque, manual: BOOL, initial: BOOL, name: ?[*:0]const u16) callconv(.winapi) HANDLE;
extern "kernel32" fn WaitForSingleObject(h: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;

extern "winusb" fn WinUsb_Initialize(device: HANDLE, interface: *HANDLE) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_Free(interface: HANDLE) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_GetAssociatedInterface(interface: HANDLE, index: u8, associated: *HANDLE) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_QueryInterfaceSettings(interface: HANDLE, alternate: u8, descriptor: *InterfaceDescriptor) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_QueryPipe(interface: HANDLE, alternate: u8, index: u8, info: *PipeInformation) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_GetDescriptor(interface: HANDLE, descriptor_type: u8, index: u8, language: u16, buf: [*]u8, len: DWORD, moved: *DWORD) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_ControlTransfer(interface: HANDLE, setup: SetupPacket, buf: ?[*]u8, len: DWORD, moved: ?*DWORD, overlapped: ?*Overlapped) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_ReadPipe(interface: HANDLE, pipe: u8, buf: [*]u8, len: DWORD, moved: ?*DWORD, overlapped: ?*Overlapped) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_WritePipe(interface: HANDLE, pipe: u8, buf: [*]const u8, len: DWORD, moved: ?*DWORD, overlapped: ?*Overlapped) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_AbortPipe(interface: HANDLE, pipe: u8) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_ResetPipe(interface: HANDLE, pipe: u8) callconv(.winapi) BOOL;
extern "winusb" fn WinUsb_GetOverlappedResult(interface: HANDLE, overlapped: *Overlapped, moved: *DWORD, wait: BOOL) callconv(.winapi) BOOL;

const max_path = 512;
const digcf_present = 0x02;
const digcf_deviceinterface = 0x10;
const generic_read = 0x80000000;
const generic_write = 0x40000000;
const share_read_write = 0x3;
const open_existing = 3;
const flag_overlapped = 0x40000000;
const wait_timeout = 258;
const infinite = 0xFFFFFFFF;

const error_file_not_found = 2;
const error_access_denied = 5;
const error_gen_failure = 31;
const error_sharing_violation = 32;
const error_sem_timeout = 121;
const error_bad_command = 22;
const error_device_not_connected = 1167;
const error_no_such_device = 433;
const error_operation_aborted = 995;
const error_io_pending = 997;

/// What a failed call's `GetLastError` means in the contract's errors. WinUSB reports a
/// stalled endpoint as ERROR_GEN_FAILURE, and so the same number for other failures of a
/// transfer; `Stall` is its commonest cause.
pub fn errorOf(code: DWORD) Error {
    return switch (code) {
        error_file_not_found, error_device_not_connected, error_no_such_device, error_bad_command => error.NoDevice,
        error_access_denied, error_sharing_violation => error.Busy,
        error_gen_failure => error.Stall,
        else => error.Io,
    };
}

pub const Location = struct {
    /// Windows has no bus and device number for a device; `dev` is its place in the list
    /// of the interface's devices, which is in the order of their paths.
    bus: u32 = 0,
    dev: u32 = 0,
    speed: u32 = 0,
    path: [max_path]u16 = @splat(0),

    pub fn bulkPacketSize(self: Location) usize {
        return if (self.speed >= 5000) 1024 else if (self.speed >= 480) 512 else 64;
    }
};

/// Whether a device path (`\\?\usb#vid_0403&pid_601e&mi_00#...`) names this vendor and one
/// of these products. Windows writes the numbers as four hex digits, in either case.
pub fn pathMatches(path: []const u16, vendor: u16, products: []const u16) bool {
    var lower: [max_path]u8 = undefined;
    const n = @min(path.len, lower.len);
    for (path[0..n], lower[0..n]) |w, *b| b.* = if (w < 128) std.ascii.toLower(@intCast(w)) else '?';
    var want: [8]u8 = undefined;
    const vid = std.fmt.bufPrint(&want, "vid_{x:0>4}", .{vendor}) catch unreachable;
    if (std.mem.indexOf(u8, lower[0..n], vid) == null) return false;
    for (products) |p| {
        const pid = std.fmt.bufPrint(&want, "pid_{x:0>4}", .{p}) catch unreachable;
        if (std.mem.indexOf(u8, lower[0..n], pid) != null) return true;
    }
    return false;
}

fn pathLess(_: void, a: Location, b: Location) bool {
    return std.mem.order(u16, std.mem.sliceTo(&a.path, 0), std.mem.sliceTo(&b.path, 0)) == .lt;
}

/// The boards bound to WinUSB under FTDI's interface, in the order of their paths. A
/// board that cannot be opened to read its product string (another program has it) is
/// counted as a match, so that opening it says `Busy` and not that there is no board.
pub fn find(vendor: u16, products: []const u16, product_string: []const u8, out: []Location) usize {
    const set = SetupDiGetClassDevsW(&ftdi_interface, null, null, digcf_present | digcf_deviceinterface);
    if (set == invalid_handle) return 0;
    defer _ = SetupDiDestroyDeviceInfoList(set);

    var all: [16]Location = undefined;
    var n: usize = 0;
    var index: DWORD = 0;
    while (n < all.len) : (index += 1) {
        var data: InterfaceData = .{ .size = @sizeOf(InterfaceData), .class = undefined, .flags = 0, .reserved = 0 };
        if (SetupDiEnumDeviceInterfaces(set, null, &ftdi_interface, index, &data) == 0) break;
        var detail: InterfaceDetail = .{ .size = 8, .path = @splat(0) };
        if (SetupDiGetDeviceInterfaceDetailW(set, &data, &detail, @sizeOf(InterfaceDetail), null, null) == 0) continue;
        const path = std.mem.sliceTo(&detail.path, 0);
        if (!pathMatches(path, vendor, products)) continue;
        var loc: Location = .{};
        @memcpy(loc.path[0..path.len], path);
        var dev = Device.open(loc) catch |e| {
            if (e != error.Busy) continue;
            all[n] = loc;
            n += 1;
            continue;
        };
        defer dev.close();
        var name: [128]u8 = undefined;
        const got = dev.productString(&name) orelse continue;
        if (!std.mem.eql(u8, got, product_string)) continue;
        loc.speed = dev.speed();
        all[n] = loc;
        n += 1;
    }
    std.mem.sort(Location, all[0..n], {}, pathLess);
    for (all[0..n], 0..) |*loc, i| loc.dev = @intCast(i);
    const take = @min(n, out.len);
    @memcpy(out[0..take], all[0..take]);
    return n;
}

pub const Transfer = struct { actual: usize, timed_out: bool };

const Pipe = struct { endpoint: u8, interface: u8, max_packet: u16 };

pub const Device = struct {
    /// Unused; there so that a `Device` can be written `.{ .fd = -1 }`, as `ft600.zig`'s
    /// test does: such a one has no handles and every call on it fails.
    fd: i32 = -1,
    file: HANDLE = null,
    /// The handles of interface 0 (from `WinUsb_Initialize`) and 1 (associated).
    interfaces: [2]HANDLE = .{ null, null },
    event: HANDLE = null,
    pipes: [8]Pipe = undefined,
    n_pipes: usize = 0,

    pub fn open(location: Location) Error!Device {
        const path: [*:0]const u16 = @ptrCast(&location.path);
        const file = CreateFileW(path, generic_read | generic_write, share_read_write, null, open_existing, flag_overlapped, null);
        if (file == invalid_handle) return errorOf(GetLastError());
        errdefer _ = CloseHandle(file);
        var self: Device = .{ .file = file };
        if (WinUsb_Initialize(file, &self.interfaces[0]) == 0) return errorOf(GetLastError());
        errdefer _ = WinUsb_Free(self.interfaces[0]);
        self.event = CreateEventW(null, 1, 0, null);
        if (self.event == null) return error.Io;
        self.addPipes(0);
        return self;
    }

    pub fn close(self: *Device) void {
        if (self.interfaces[1] != null) _ = WinUsb_Free(self.interfaces[1]);
        if (self.interfaces[0] != null) _ = WinUsb_Free(self.interfaces[0]);
        if (self.event != null) _ = CloseHandle(self.event);
        if (self.file != null) _ = CloseHandle(self.file);
        self.* = .{};
    }

    fn addPipes(self: *Device, interface: u8) void {
        var desc: InterfaceDescriptor = undefined;
        if (WinUsb_QueryInterfaceSettings(self.interfaces[interface], 0, &desc) == 0) return;
        var i: u8 = 0;
        while (i < desc.endpoints and self.n_pipes < self.pipes.len) : (i += 1) {
            var info: PipeInformation = undefined;
            if (WinUsb_QueryPipe(self.interfaces[interface], 0, i, &info) == 0) continue;
            self.pipes[self.n_pipes] = .{ .endpoint = info.id, .interface = interface, .max_packet = info.max_packet };
            self.n_pipes += 1;
        }
    }

    /// Opening the device is the claim of interface 0. Interface 1 is asked for here.
    pub fn claimInterface(self: *Device, interface: u32) Error!void {
        if (self.interfaces[0] == null) return error.NoDevice;
        if (interface == 0) return;
        if (interface != 1) return error.Io;
        if (self.interfaces[1] != null) return;
        if (WinUsb_GetAssociatedInterface(self.interfaces[0], 0, &self.interfaces[1]) == 0) return errorOf(GetLastError());
        self.addPipes(1);
    }

    /// Nothing: the interfaces are let go when the device is closed.
    pub fn releaseInterface(self: *Device, interface: u32) void {
        _ = .{ self, interface };
    }

    fn pipeOf(self: *const Device, endpoint: u8) ?Pipe {
        for (self.pipes[0..self.n_pipes]) |p| if (p.endpoint == endpoint) return p;
        return null;
    }

    pub fn clearHalt(self: *Device, endpoint: u8) void {
        const p = self.pipeOf(endpoint) orelse return;
        _ = WinUsb_ResetPipe(self.interfaces[p.interface], endpoint);
    }

    /// 5000 where a bulk endpoint's packets are 1024 bytes (SuperSpeed), 480 for 512, else 0.
    pub fn speed(self: *const Device) u32 {
        for (self.pipes[0..self.n_pipes]) |p| {
            if (p.max_packet >= 1024) return 5000;
            if (p.max_packet == 512) return 480;
        }
        return 0;
    }

    /// The device's product string in `buf` (its UTF-16 as UTF-8), or null.
    pub fn productString(self: *Device, buf: []u8) ?[]const u8 {
        var dd: [18]u8 = undefined;
        var moved: DWORD = 0;
        if (WinUsb_GetDescriptor(self.interfaces[0], 1, 0, 0, &dd, dd.len, &moved) == 0 or moved < 18) return null;
        const index = dd[15];
        if (index == 0) return null;
        var raw: [255]u8 align(2) = undefined;
        if (WinUsb_GetDescriptor(self.interfaces[0], 3, index, 0x0409, &raw, raw.len, &moved) == 0 or moved < 2) return null;
        const len = @min(@as(usize, raw[0]), moved);
        const units = std.mem.bytesAsSlice(u16, raw[2 .. len & ~@as(usize, 1)]);
        const n = std.unicode.utf16LeToUtf8(buf, units) catch return null;
        return buf[0..n];
    }

    pub fn control(self: *Device, request_type: u8, request: u8, value: u16, index: u16, data: []u8, timeout_ms: u32) Error!usize {
        _ = timeout_ms; // WinUSB's own: 5 s for a control transfer.
        if (self.interfaces[0] == null) return error.NoDevice;
        const setup: SetupPacket = .{ .request_type = request_type, .request = request, .value = value, .index = index, .length = @intCast(data.len) };
        var moved: DWORD = 0;
        if (WinUsb_ControlTransfer(self.interfaces[0], setup, if (data.len == 0) null else data.ptr, @intCast(data.len), &moved, null) == 0)
            return errorOf(GetLastError());
        return moved;
    }

    pub fn bulk(self: *Device, endpoint: u8, buf: []u8, timeout_ms: i32) Error!Transfer {
        if (self.interfaces[0] == null) return error.NoDevice;
        const p = self.pipeOf(endpoint) orelse return error.Io;
        const h = self.interfaces[p.interface];
        var ov: Overlapped = .{ .event = self.event };
        const started = if (endpoint & 0x80 != 0)
            WinUsb_ReadPipe(h, endpoint, buf.ptr, @intCast(buf.len), null, &ov)
        else
            WinUsb_WritePipe(h, endpoint, buf.ptr, @intCast(buf.len), null, &ov);
        if (started == 0) {
            const code = GetLastError();
            if (code != error_io_pending) return errorOf(code);
        }
        var timed_out = false;
        if (WaitForSingleObject(self.event, @intCast(@max(timeout_ms, 0))) == wait_timeout) {
            timed_out = true;
            _ = WinUsb_AbortPipe(h, endpoint);
        }
        // Without limit: the transfer has finished or is being given up, and nothing of
        // it may be in flight when this returns.
        var moved: DWORD = 0;
        if (WinUsb_GetOverlappedResult(h, &ov, &moved, 1) == 0) {
            const code = GetLastError();
            // Given up by the abort above, or by WinUSB's own time for the pipe.
            if (code == error_operation_aborted or code == error_sem_timeout) return .{ .actual = moved, .timed_out = true };
            return errorOf(code);
        }
        return .{ .actual = moved, .timed_out = timed_out and moved < buf.len };
    }

    /// One interrupt transfer: WinUSB reads and writes an interrupt pipe with the calls it
    /// has for a bulk one, so this is `bulk`. Compiled, never run on a device.
    pub fn interrupt(self: *Device, endpoint: u8, buf: []u8, timeout_ms: i32) Error!Transfer {
        return self.bulk(endpoint, buf, timeout_ms);
    }
};

test "a device path is matched by vendor and product, in either case" {
    const path = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\usb#vid_0403&pid_601e&mi_00#6&18a1ad0c&1&0000#{2afdd907-dfa5-4d07-ba68-fc608637f28a}");
    try std.testing.expect(pathMatches(path, 0x0403, &.{ 0x601e, 0x601f }));
    const upper = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\USB#VID_0403&PID_601F&MI_00#x");
    try std.testing.expect(pathMatches(upper, 0x0403, &.{ 0x601e, 0x601f }));
    try std.testing.expect(!pathMatches(path, 0x0403, &.{0x601f}));
    try std.testing.expect(!pathMatches(path, 0x0404, &.{0x601e}));
}

test "FTDI's interface identifier is the one their INF registers" {
    var buf: [40]u8 = undefined;
    const g = ftdi_interface;
    const text = try std.fmt.bufPrint(&buf, "{X:0>8}-{X:0>4}-{X:0>4}-{X:0>2}{X:0>2}-{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{ g.d1, g.d2, g.d3, g.d4[0], g.d4[1], g.d4[2], g.d4[3], g.d4[4], g.d4[5], g.d4[6], g.d4[7] });
    try std.testing.expectEqualStrings("2AFDD907-DFA5-4D07-BA68-FC608637F28A", text);
    try std.testing.expectEqual(16, @sizeOf(Guid));
}

test "system errors as the contract's" {
    try std.testing.expectEqual(error.Busy, errorOf(error_access_denied));
    try std.testing.expectEqual(error.NoDevice, errorOf(error_device_not_connected));
    try std.testing.expectEqual(error.Stall, errorOf(error_gen_failure));
    try std.testing.expectEqual(error.Io, errorOf(87));
}
