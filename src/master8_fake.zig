//! A fake Master-8, for trying dimna with none connected (`DIMNA_TEST_MASTER8=fake`) and
//! for the tests: master8's simulator (vendor/master8/src/sim.zig), which takes the same
//! keys as the box and answers its read-backs in the format captured from the real one,
//! behind a line that acts as the serial port.
//!
//! It starts as the real box answered `H A E` when its replies were captured, with
//! channel 1 in TRIG (1 ms), as it is on the rig: channel 1 triggered from EXT 1.
//!
//! After `fake`, colon by colon:
//!   absent     no port: as with the box switched off or unplugged
//!   silent     the port opens and the box answers nothing
//!   refuse     sets are lost on the way: the box keeps its values, and a set reads back
//!              as it was
//!   vanish=S   the port goes away S seconds after it was first opened (system clock)

const std = @import("std");
const m8 = @import("master8.zig");
const Sim = m8.Sim;

pub const FakeBox = struct {
    gpa: std.mem.Allocator = std.heap.page_allocator,
    clock: m8.Clock = .system,
    present: bool = true,
    silent: bool = false,
    refuse_sets: bool = false,
    vanish_after_s: ?f64 = null,
    first_open_ns: ?i128 = null,
    sim: ?Sim = null,
    out_pos: usize = 0,
    open: bool = false,
    opens: usize = 0,
    /// Every byte written to it, in order.
    written: [4096]u8 = undefined,
    written_len: usize = 0,
    /// Keys being typed, for `refuse`: a set is dropped whole, a read-back goes through.
    typing: [32]u8 = undefined,
    typing_len: usize = 0,

    pub fn fromEnv(text: []const u8) ?FakeBox {
        var it = std.mem.splitScalar(u8, text, ':');
        if (!std.mem.eql(u8, it.first(), "fake")) return null;
        var f: FakeBox = .{};
        while (it.next()) |opt| {
            if (std.mem.eql(u8, opt, "absent")) f.present = false;
            if (std.mem.eql(u8, opt, "silent")) f.silent = true;
            if (std.mem.eql(u8, opt, "refuse")) f.refuse_sets = true;
            if (std.mem.startsWith(u8, opt, "vanish=")) f.vanish_after_s = std.fmt.parseFloat(f64, opt[7..]) catch null;
        }
        return f;
    }

    /// The simulated box, made at first use: as the real one answered, with channel 1 in
    /// TRIG for 1 ms.
    pub fn box(self: *FakeBox) *Sim {
        if (self.sim == null) {
            self.sim = Sim.init(self.gpa);
            const p = m8.readback.parseParadigm(@embedFile("master8_fixture_all")) catch unreachable;
            self.sim.?.load(p);
            self.sim.?.cur().channels[0].mode = .trig;
        }
        return &self.sim.?;
    }

    pub fn deinit(self: *FakeBox) void {
        if (self.sim) |*s| s.deinit();
        self.sim = null;
    }

    pub fn opener(self: *FakeBox) m8.Opener {
        return .{ .ctx = self, .openFn = openFn };
    }

    pub fn writtenText(self: *const FakeBox) []const u8 {
        return self.written[0..self.written_len];
    }

    const vtable: m8.Line.VTable = .{ .write = write, .read = read, .alive = alive, .close = close };

    fn gone(self: *FakeBox) bool {
        if (!self.present) return true;
        if (self.vanish_after_s) |s| if (self.first_open_ns) |t0| {
            if (self.clock.now() - t0 >= @as(i128, @intFromFloat(s * 1e9))) return true;
        };
        return false;
    }

    fn openFn(ctx: *anyopaque, port: []const u8, baud: u32) m8.Error!m8.Line {
        _ = port;
        _ = baud;
        const self: *FakeBox = @ptrCast(@alignCast(ctx));
        if (self.gone()) return error.NotFound;
        if (self.open) return error.Busy;
        _ = self.box();
        self.open = true;
        self.opens += 1;
        if (self.first_open_ns == null) self.first_open_ns = self.clock.now();
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn write(ctx: *anyopaque, bytes: []const u8) m8.Error!void {
        const self: *FakeBox = @ptrCast(@alignCast(ctx));
        if (self.gone()) return error.NoDevice;
        const n = @min(bytes.len, self.written.len - self.written_len);
        @memcpy(self.written[self.written_len..][0..n], bytes[0..n]);
        self.written_len += n;
        const s = self.box();
        for (bytes) |b| {
            if (self.refuse_sets) {
                // Whole commands only: a set is dropped, a read-back passes.
                if (self.typing_len < self.typing.len) {
                    self.typing[self.typing_len] = b;
                    self.typing_len += 1;
                }
                const k = self.typing[0..self.typing_len];
                if (k.len > 0 and k[0] == 'H') {
                    if (b == 'E') {
                        s.feed(k) catch return error.Io;
                        self.typing_len = 0;
                    }
                } else if (m8.setAllowed(k)) {
                    self.typing_len = 0;
                }
                continue;
            }
            s.feed(&.{b}) catch return error.Io;
        }
        if (self.silent) s.out.clearRetainingCapacity();
    }

    fn read(ctx: *anyopaque, buf: []u8, timeout_ms: u32) m8.Error!usize {
        const self: *FakeBox = @ptrCast(@alignCast(ctx));
        if (self.gone()) return error.NoDevice;
        const s = self.box();
        const have = s.out.items[self.out_pos..];
        if (have.len == 0) {
            if (timeout_ms > 0) self.clock.sleep(@as(u64, timeout_ms) * std.time.ns_per_ms);
            return 0;
        }
        const n = @min(have.len, buf.len);
        @memcpy(buf[0..n], have[0..n]);
        self.out_pos += n;
        if (self.out_pos == s.out.items.len) {
            s.out.clearRetainingCapacity();
            self.out_pos = 0;
        }
        return n;
    }

    fn alive(ctx: *anyopaque) bool {
        const self: *FakeBox = @ptrCast(@alignCast(ctx));
        return !self.gone();
    }

    fn close(ctx: *anyopaque) void {
        const self: *FakeBox = @ptrCast(@alignCast(ctx));
        self.open = false;
    }
};
