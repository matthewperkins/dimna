//! Lists candidate serial ports, PL-2303 (the Master-8's internal USB bridge) first.
//!
//! - Windows: SetupAPI over the Ports device class, which gives the COM name, the friendly name
//!   and the hardware ID (USB VID/PID, or PCI vendor for a card).
//! - Linux: `/sys/class/tty/tty{USB,ACM}*`, with VID:PID from sysfs. Built-in and PCIe UARTs
//!   (`/dev/ttyS*`) are not listed: every kernel creates placeholder ttyS nodes, so name it
//!   yourself. NOT YET RUN on Linux.
//! - macOS: `/dev/cu.*`. NOT YET RUN on macOS.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const prolific_vid: u16 = 0x067B;
pub const pl2303_pid: u16 = 0x2303;
pub const sunix_pci_vendor: u16 = 0x1FD4;

pub const Kind = enum {
    /// Prolific USB-serial: the Master-8's own USB port (or another Prolific cable).
    prolific,
    /// Some other USB-serial adapter (FTDI, CH340, ...): the DB-9 route.
    usb_serial,
    /// A UART on the motherboard or a PCIe card (DB-9 route).
    native,
    /// Intel AMT Serial-over-LAN: a virtual port for remote management. Never the Master-8.
    amt_sol,
    unknown,

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .prolific => "Prolific USB-serial (Master-8 USB port?)",
            .usb_serial => "USB-serial adapter (DB-9 route)",
            .native => "built-in / PCIe UART (DB-9 route)",
            .amt_sol => "Intel AMT Serial-over-LAN: NOT a real port, do not use",
            .unknown => "",
        };
    }
};

pub const PortInfo = struct {
    /// What to pass to `serial.Port.open`: `COM5`, `/dev/ttyUSB0`, `/dev/cu.usbserial-1410`.
    name: []const u8,
    description: []const u8 = "",
    vid: ?u16 = null,
    pid: ?u16 = null,
    kind: Kind = .unknown,

    pub fn isPl2303(p: PortInfo) bool {
        return p.vid == prolific_vid and p.pid == pl2303_pid;
    }
};

/// Every result string is allocated in `arena`.
pub fn list(io: Io, arena: Allocator) ![]PortInfo {
    var out: std.ArrayList(PortInfo) = .empty;
    switch (builtin.os.tag) {
        .windows => try win.list(arena, &out),
        .linux => try listLinux(io, arena, &out),
        .macos => try listMac(io, arena, &out),
        else => {},
    }
    std.mem.sort(PortInfo, out.items, {}, lessThan);
    return out.items;
}

fn rank(k: Kind) u8 {
    return switch (k) {
        .prolific => 0,
        .usb_serial => 1,
        .native => 2,
        .unknown => 3,
        .amt_sol => 4,
    };
}

fn lessThan(_: void, a: PortInfo, b: PortInfo) bool {
    if (rank(a.kind) != rank(b.kind)) return rank(a.kind) < rank(b.kind);
    if (a.name.len != b.name.len) return a.name.len < b.name.len; // COM2 before COM10
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Parses `VID_067B&PID_2303` (Windows hardware ID), case-insensitively.
pub fn parseUsbIds(hwid: []const u8) struct { vid: ?u16, pid: ?u16 } {
    return .{ .vid = hexAfter(hwid, "VID_"), .pid = hexAfter(hwid, "PID_") };
}

fn hexAfter(s: []const u8, key: []const u8) ?u16 {
    const i = std.ascii.findIgnoreCase(s, key) orelse return null;
    const start = i + key.len;
    if (start + 4 > s.len) return null;
    return std.fmt.parseInt(u16, s[start..][0..4], 16) catch null;
}

pub fn classify(vid: ?u16, pid: ?u16, hwid: []const u8, description: []const u8, is_usb: bool) Kind {
    _ = pid;
    if (std.ascii.findIgnoreCase(description, "Active Management Technology") != null or
        std.ascii.findIgnoreCase(description, "- SOL") != null) return .amt_sol;
    if (vid) |v| {
        if (is_usb and v == prolific_vid) return .prolific;
        if (is_usb) return .usb_serial;
    }
    if (std.ascii.startsWithIgnoreCase(hwid, "ACPI\\") or std.ascii.startsWithIgnoreCase(hwid, "PCI\\") or
        std.ascii.startsWithIgnoreCase(hwid, "MF\\")) return .native;
    return .unknown;
}

test "usb ids from a hardware id" {
    const r = parseUsbIds("USB\\VID_067B&PID_2303&REV_0300");
    try std.testing.expectEqual(@as(?u16, 0x067B), r.vid);
    try std.testing.expectEqual(@as(?u16, 0x2303), r.pid);
    const n = parseUsbIds("ACPI\\PNP0501");
    try std.testing.expectEqual(@as(?u16, null), n.vid);
}

test "classify" {
    try std.testing.expectEqual(Kind.prolific, classify(0x067B, 0x2303, "USB\\VID_067B&PID_2303", "Prolific USB-to-Serial Comm Port (COM5)", true));
    try std.testing.expectEqual(Kind.amt_sol, classify(null, null, "PCI\\VEN_8086&DEV_A13D", "Intel(R) Active Management Technology - SOL (COM4)", false));
    try std.testing.expectEqual(Kind.native, classify(null, null, "ACPI\\PNP0501", "Communications Port (COM1)", false));
    try std.testing.expectEqual(Kind.usb_serial, classify(0x0403, 0x6001, "FTDIBUS\\VID_0403+PID_6001", "USB Serial Port (COM7)", true));
}

// ---------------------------------------------------------------- Windows

const win = if (builtin.os.tag == .windows) struct {
    const DWORD = u32;
    const BOOL = c_int;
    const HANDLE = std.os.windows.HANDLE;
    const INVALID_HANDLE_VALUE = std.os.windows.INVALID_HANDLE_VALUE;

    const GUID = extern struct { Data1: u32, Data2: u16, Data3: u16, Data4: [8]u8 };
    /// {4D36E978-E325-11CE-BFC1-08002BE10318}: the "Ports (COM & LPT)" class.
    const GUID_DEVCLASS_PORTS: GUID = .{
        .Data1 = 0x4D36E978,
        .Data2 = 0xE325,
        .Data3 = 0x11CE,
        .Data4 = .{ 0xBF, 0xC1, 0x08, 0x00, 0x2B, 0xE1, 0x03, 0x18 },
    };
    const SP_DEVINFO_DATA = extern struct { cbSize: DWORD, ClassGuid: GUID, DevInst: DWORD, Reserved: usize };

    const DIGCF_PRESENT: DWORD = 0x2;
    const SPDRP_HARDWAREID: DWORD = 0x1;
    const SPDRP_FRIENDLYNAME: DWORD = 0xC;
    const SPDRP_ENUMERATOR_NAME: DWORD = 0x16;
    const DICS_FLAG_GLOBAL: DWORD = 1;
    const DIREG_DEV: DWORD = 1;
    const KEY_READ: DWORD = 0x20019;

    extern "setupapi" fn SetupDiGetClassDevsW(ClassGuid: ?*const GUID, Enumerator: ?[*:0]const u16, hwndParent: ?*anyopaque, Flags: DWORD) callconv(.winapi) HANDLE;
    extern "setupapi" fn SetupDiEnumDeviceInfo(DeviceInfoSet: HANDLE, MemberIndex: DWORD, DeviceInfoData: *SP_DEVINFO_DATA) callconv(.winapi) BOOL;
    extern "setupapi" fn SetupDiGetDeviceRegistryPropertyW(DeviceInfoSet: HANDLE, DeviceInfoData: *SP_DEVINFO_DATA, Property: DWORD, PropertyRegDataType: ?*DWORD, PropertyBuffer: ?[*]u8, PropertyBufferSize: DWORD, RequiredSize: ?*DWORD) callconv(.winapi) BOOL;
    extern "setupapi" fn SetupDiOpenDevRegKey(DeviceInfoSet: HANDLE, DeviceInfoData: *SP_DEVINFO_DATA, Scope: DWORD, HwProfile: DWORD, KeyType: DWORD, samDesired: DWORD) callconv(.winapi) HANDLE;
    extern "setupapi" fn SetupDiDestroyDeviceInfoList(DeviceInfoSet: HANDLE) callconv(.winapi) BOOL;
    extern "advapi32" fn RegQueryValueExW(hKey: HANDLE, lpValueName: [*:0]const u16, lpReserved: ?*DWORD, lpType: ?*DWORD, lpData: ?[*]u8, lpcbData: ?*DWORD) callconv(.winapi) i32;
    extern "advapi32" fn RegCloseKey(hKey: HANDLE) callconv(.winapi) i32;

    fn list(arena: Allocator, out: *std.ArrayList(PortInfo)) !void {
        const set = SetupDiGetClassDevsW(&GUID_DEVCLASS_PORTS, null, null, DIGCF_PRESENT);
        if (set == INVALID_HANDLE_VALUE) return error.PortEnumerationFailed;
        defer _ = SetupDiDestroyDeviceInfoList(set);

        var i: DWORD = 0;
        while (true) : (i += 1) {
            var dev = std.mem.zeroes(SP_DEVINFO_DATA);
            dev.cbSize = @sizeOf(SP_DEVINFO_DATA);
            if (SetupDiEnumDeviceInfo(set, i, &dev) == 0) break;

            const name = (try portName(arena, set, &dev)) orelse continue;
            if (!std.ascii.startsWithIgnoreCase(name, "COM")) continue; // LPT ports share the class
            const friendly = (try property(arena, set, &dev, SPDRP_FRIENDLYNAME)) orelse "";
            const hwid = (try property(arena, set, &dev, SPDRP_HARDWAREID)) orelse "";
            const enumerator = (try property(arena, set, &dev, SPDRP_ENUMERATOR_NAME)) orelse "";
            const ids = parseUsbIds(hwid);
            const is_usb = std.ascii.eqlIgnoreCase(enumerator, "USB") or ids.vid != null;
            try out.append(arena, .{
                .name = name,
                .description = friendly,
                .vid = ids.vid,
                .pid = ids.pid,
                .kind = classify(ids.vid, ids.pid, hwid, friendly, is_usb),
            });
        }
    }

    /// A string (or the first string of a multi-string) device property, as UTF-8.
    fn property(arena: Allocator, set: HANDLE, dev: *SP_DEVINFO_DATA, prop: DWORD) !?[]const u8 {
        var buf: [1024]u16 = undefined;
        var size: DWORD = 0;
        const bytes: [*]u8 = @ptrCast(&buf);
        if (SetupDiGetDeviceRegistryPropertyW(set, dev, prop, null, bytes, @sizeOf(@TypeOf(buf)), &size) == 0) return null;
        const units = buf[0..@min(size / 2, buf.len)];
        const len = std.mem.findScalar(u16, units, 0) orelse units.len;
        return try std.unicode.wtf16LeToWtf8Alloc(arena, units[0..len]);
    }

    fn portName(arena: Allocator, set: HANDLE, dev: *SP_DEVINFO_DATA) !?[]const u8 {
        const key = SetupDiOpenDevRegKey(set, dev, DICS_FLAG_GLOBAL, 0, DIREG_DEV, KEY_READ);
        if (key == INVALID_HANDLE_VALUE) return null;
        defer _ = RegCloseKey(key);
        var buf: [64]u16 = undefined;
        var cb: DWORD = @sizeOf(@TypeOf(buf));
        const value_name = std.unicode.utf8ToUtf16LeStringLiteral("PortName");
        if (RegQueryValueExW(key, value_name, null, null, @ptrCast(&buf), &cb) != 0) return null;
        const units = buf[0..@min(cb / 2, buf.len)];
        const len = std.mem.findScalar(u16, units, 0) orelse units.len;
        return try std.unicode.wtf16LeToWtf8Alloc(arena, units[0..len]);
    }
} else struct {};

// ---------------------------------------------------------------- Linux

fn listLinux(io: Io, arena: Allocator, out: *std.ArrayList(PortInfo)) !void {
    var dir = Io.Dir.cwd().openDir(io, "/sys/class/tty", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const is_usb = std.mem.startsWith(u8, entry.name, "ttyUSB");
        const is_acm = std.mem.startsWith(u8, entry.name, "ttyACM");
        if (!is_usb and !is_acm) continue;
        // ttyUSB: device -> the interface's ttyUSBn node, USB device two levels up.
        // ttyACM: device -> the interface, USB device one level up.
        const up = if (is_usb) "../.." else "..";
        const vid = readHex(io, dir, arena, entry.name, up, "idVendor");
        const pid = readHex(io, dir, arena, entry.name, up, "idProduct");
        const product = readLine(io, dir, arena, entry.name, up, "product") orelse "";
        try out.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "/dev/{s}", .{entry.name}),
            .description = product,
            .vid = vid,
            .pid = pid,
            .kind = if (vid == prolific_vid) .prolific else .usb_serial,
        });
    }
}

fn readLine(io: Io, dir: Io.Dir, arena: Allocator, tty: []const u8, up: []const u8, file: []const u8) ?[]const u8 {
    const path = std.fmt.allocPrint(arena, "{s}/device/{s}/{s}", .{ tty, up, file }) catch return null;
    var buf: [128]u8 = undefined;
    const s = dir.readFile(io, path, &buf) catch return null;
    return arena.dupe(u8, std.mem.trim(u8, s, " \r\n")) catch null;
}

fn readHex(io: Io, dir: Io.Dir, arena: Allocator, tty: []const u8, up: []const u8, file: []const u8) ?u16 {
    const s = readLine(io, dir, arena, tty, up, file) orelse return null;
    return std.fmt.parseInt(u16, s, 16) catch null;
}

// ---------------------------------------------------------------- macOS

fn listMac(io: Io, arena: Allocator, out: *std.ArrayList(PortInfo)) !void {
    var dir = Io.Dir.cwd().openDir(io, "/dev", .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "cu.")) continue;
        if (std.mem.find(u8, entry.name, "Bluetooth") != null) continue;
        if (std.mem.eql(u8, entry.name, "cu.debug-console")) continue;
        const usb = std.mem.find(u8, entry.name, "usbserial") != null;
        try out.append(arena, .{
            .name = try std.fmt.allocPrint(arena, "/dev/{s}", .{entry.name}),
            .kind = if (usb) .usb_serial else .unknown,
        });
    }
}
