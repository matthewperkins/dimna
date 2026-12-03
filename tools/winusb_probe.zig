//! Windows: says what dimna's WinUSB backend (src/usb_windows.zig) finds, and nothing
//! more. It opens each board bound to WinUSB under FTDI's interface, reads its standard
//! descriptors (the product string, the endpoints of both interfaces) and closes it. It
//! sends no FT600 command, no vendor request and no data, so the board is as it was.
//!
//!     zig build -Dtarget=x86_64-windows        (makes zig-out/bin/winusb-probe.exe)
//!     winusb-probe.exe

const std = @import("std");
const dimna = @import("dimna");
const usb = dimna.usb;
const ft600 = dimna.ft600;

pub fn main() !void {
    var locs: [8]usb.Location = undefined;
    const product = "Open Ephys FT600 USB board";
    const found = usb.find(ft600.vendor_id, &ft600.product_ids, product, &locs);
    std.debug.print("boards bound to WinUSB under FTDI's interface, named \"{s}\": {d}\n", .{ product, found });
    for (locs[0..@min(found, locs.len)]) |loc| {
        var path: [512]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&path, std.mem.sliceTo(&loc.path, 0)) catch 0;
        std.debug.print("\n{d}: {s}\n", .{ loc.dev, path[0..n] });
        var dev = usb.Device.open(loc) catch |e| {
            std.debug.print("   not opened: {s} (Busy: another program has it)\n", .{@errorName(e)});
            continue;
        };
        defer dev.close();
        var name: [128]u8 = undefined;
        std.debug.print("   product string: {s}\n", .{dev.productString(&name) orelse "(not read)"});
        dev.claimInterface(1) catch |e| std.debug.print("   interface 1 not given: {s}\n", .{@errorName(e)});
        std.debug.print("   speed by packet size: {d} Mbit/s\n", .{dev.speed()});
        for (dev.pipes[0..dev.n_pipes]) |p|
            std.debug.print("   interface {d}: endpoint 0x{x:0>2}, packets of {d}\n", .{ p.interface, p.endpoint, p.max_packet });
    }
}
