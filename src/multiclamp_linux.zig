//! The Linux backend of `multiclamp.zig`'s transport: the kernel's hidraw node of the
//! amplifier (`/dev/hidrawN`), found by its ids in sysfs, as the prototype
//! (multiclamp700b.py) does it. A command is sent with the HIDIOCSOUTPUT ioctl, which is a
//! HID SET_REPORT control transfer, the way Commander sends one; a reply is read from the
//! node. The logged-in user needs access to the node: packaging/70-multiclamp.rules.
//!
//! Nothing here decides what is sent: `multiclamp.MultiClamp.raw` does, by its allowed
//! list, and is the only caller of `send`.

const std = @import("std");
const linux = std.os.linux;
const mc = @import("multiclamp.zig");
const Error = mc.Error;
const Transport = mc.Transport;
const Opener = mc.Opener;
const report_len = mc.report_len;
const vendor = mc.vendor;
const product = mc.product;

/// The kernel's hidraw node of the amplifier (Linux). The kernel's HID driver keeps the
/// device; nothing is detached or claimed, as with the prototype.
pub const Hidraw = struct {
    fd: i32 = -1,

    // HIDIOCSOUTPUT(len) of <linux/hidraw.h>: _IOC(_IOC_WRITE|_IOC_READ, 'H', 0x0B, len).
    const hidiocsoutput = linux.IOCTL.IOWR('H', 0x0B, [report_len + 1]u8);
    const sys_dir = "/sys/class/hidraw";

    pub fn opener(self: *Hidraw) Opener {
        return .{ .ctx = self, .openFn = open };
    }

    /// The `index`-th hidraw node whose device is 09c0:0136, by sysfs.
    fn find(index: usize, name_out: *[32]u8) ?[]const u8 {
        const rc = linux.open(sys_dir, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const dir: i32 = @intCast(rc);
        defer _ = linux.close(dir);
        // The nodes that match, sorted by name so that `index` means the same each time.
        var names: [16][32]u8 = undefined;
        var lens: [16]usize = undefined;
        var n: usize = 0;
        var buf: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const got = linux.getdents64(dir, &buf, buf.len);
            if (linux.errno(got) != .SUCCESS or got == 0) break;
            var off: usize = 0;
            while (off < got) {
                const d: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
                off += d.reclen;
                const name = std.mem.span(@as([*:0]const u8, @ptrCast(&d.name)));
                if (!std.mem.startsWith(u8, name, "hidraw") or name.len > 31 or n == names.len) continue;
                var path_buf: [128]u8 = undefined;
                const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}/device/uevent", .{ sys_dir, name }, 0) catch continue;
                const frc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
                if (linux.errno(frc) != .SUCCESS) continue;
                const fd: i32 = @intCast(frc);
                defer _ = linux.close(fd);
                var text: [1024]u8 = undefined;
                const len = linux.read(fd, &text, text.len);
                if (linux.errno(len) != .SUCCESS) continue;
                var want_buf: [40]u8 = undefined;
                const want = std.fmt.bufPrint(&want_buf, "HID_ID=0003:{X:0>8}:{X:0>8}", .{ vendor, product }) catch unreachable;
                if (std.mem.indexOf(u8, text[0..len], want) == null) continue;
                @memcpy(names[n][0..name.len], name);
                lens[n] = name.len;
                n += 1;
            }
        }
        // The `index`-th in name order.
        var order: [16]usize = undefined;
        for (0..n) |i| order[i] = i;
        const Ctx = struct { names: *const [16][32]u8, lens: *const [16]usize };
        std.mem.sort(usize, order[0..n], Ctx{ .names = &names, .lens = &lens }, struct {
            fn less(c: Ctx, a: usize, b: usize) bool {
                return std.mem.lessThan(u8, c.names[a][0..c.lens[a]], c.names[b][0..c.lens[b]]);
            }
        }.less);
        if (index >= n) return null;
        const k = order[index];
        @memcpy(name_out[0..lens[k]], names[k][0..lens[k]]);
        return name_out[0..lens[k]];
    }

    fn open(ctx: *anyopaque, index: usize) Error!Transport {
        const self: *Hidraw = @ptrCast(@alignCast(ctx));
        if (self.fd >= 0) close(ctx);
        var name_buf: [32]u8 = undefined;
        const name = find(index, &name_buf) orelse return error.NotFound;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/{s}", .{name}, 0) catch return error.Io;
        const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .NONBLOCK = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .ACCES, .PERM => return error.AccessDenied,
            .NOENT, .NODEV, .NXIO => return error.NotFound,
            else => return error.Io,
        }
        self.fd = @intCast(rc);
        return .{ .ctx = self, .sendFn = send, .readFn = read, .closeFn = close };
    }

    fn send(ctx: *anyopaque, report: *const [report_len]u8) Error!void {
        const self: *Hidraw = @ptrCast(@alignCast(ctx));
        // A report number of 0 (the device has none), then the report.
        var buf: [report_len + 1]u8 = undefined;
        buf[0] = 0;
        @memcpy(buf[1..], report);
        const rc = linux.ioctl(self.fd, hidiocsoutput, @intFromPtr(&buf));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NODEV, .NOENT, .NXIO, .IO, .PIPE, .SHUTDOWN => return error.NoDevice,
            else => return error.Io,
        }
    }

    fn read(ctx: *anyopaque, out: *[report_len]u8, timeout_ms: u32) Error!bool {
        const self: *Hidraw = @ptrCast(@alignCast(ctx));
        var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
        const prc = linux.poll(&fds, 1, @intCast(timeout_ms));
        switch (linux.errno(prc)) {
            .SUCCESS => {},
            .INTR => return false,
            else => return error.Io,
        }
        if (prc == 0) return false;
        if (fds[0].revents & linux.POLL.IN == 0) return error.NoDevice; // hung up, or an error
        var buf: [64]u8 = @splat(0);
        const n = linux.read(self.fd, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return false,
            .NODEV, .NOENT, .NXIO, .IO => return error.NoDevice,
            else => return error.Io,
        }
        if (n == 0) return error.NoDevice;
        @memcpy(out, buf[0..report_len]);
        return true;
    }

    fn close(ctx: *anyopaque) void {
        const self: *Hidraw = @ptrCast(@alignCast(ctx));
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }
};
