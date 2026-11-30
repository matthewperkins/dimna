//! Frames a renderer saw reach the screen, handed to its window. On Windows the window
//! system reports nothing of the kind for a Vulkan swapchain, but the graphics driver may
//! (`VK_KHR_present_wait`: a thread of the renderer waits for each frame to be shown and
//! notes when it was; gpu_vulkan.zig). This is the mailbox between that thread and the
//! thread that pumps the window, which turns what it finds here into `Presented` reports
//! (window_win32.zig). The window owns it and gives the renderer its address in `Target`.
//!
//! One thread puts (the renderer's waiting thread), one takes (the window's). No locks.

const std = @import("std");
const Atomic = std.atomic.Value;

pub const Shown = struct {
    /// The tag the window gave the frame (`Window.beforePresent`).
    tag: u64,
    /// When the driver said it was shown, on the clock `nowNs` reads.
    time_ns: i128,
};

pub const PresentLog = struct {
    /// The tag of the frame about to be handed over: written by `Window.beforePresent`,
    /// read by the renderer straight after, on the same thread.
    next_tag: u64 = 0,
    /// The renderer reports frames here (set once, when it finds it can): the window then
    /// reports those, and works nothing out itself.
    reporting: Atomic(bool) = .init(false),
    /// Called by the putting thread after each `put`, to wake the window's thread from its
    /// wait; null: it finds the frame at its next look.
    wake: ?*const fn (context: ?*anyopaque) void = null,
    wake_context: ?*anyopaque = null,

    slots: [capacity]Shown = undefined,
    /// Frames put and taken so far; a slot's index is the count modulo `capacity`.
    put_count: Atomic(u64) = .init(0),
    taken_count: Atomic(u64) = .init(0),

    pub const capacity = 64;

    /// From the renderer's waiting thread. A frame that finds the mailbox full is left out
    /// (the window has not looked for 64 frames: it has other troubles).
    pub fn put(self: *PresentLog, tag: u64, time_ns: i128) void {
        const n = self.put_count.load(.monotonic);
        if (n - self.taken_count.load(.acquire) < capacity) {
            self.slots[n % capacity] = .{ .tag = tag, .time_ns = time_ns };
            self.put_count.store(n + 1, .release);
        }
        if (self.wake) |f| f(self.wake_context);
    }

    /// From the window's thread: the oldest frame not yet taken, or null.
    pub fn take(self: *PresentLog) ?Shown {
        const n = self.taken_count.load(.monotonic);
        if (n == self.put_count.load(.acquire)) return null;
        const shown = self.slots[n % capacity];
        self.taken_count.store(n + 1, .release);
        return shown;
    }
};

test "frames come out in the order they went in; a full mailbox leaves the newest out" {
    var log: PresentLog = .{};
    try std.testing.expectEqual(null, log.take());
    log.put(7, 1000);
    log.put(8, 2000);
    try std.testing.expectEqual(Shown{ .tag = 7, .time_ns = 1000 }, log.take().?);
    try std.testing.expectEqual(Shown{ .tag = 8, .time_ns = 2000 }, log.take().?);
    try std.testing.expectEqual(null, log.take());
    // More than it holds, with nothing taken: the first 64 stay, the rest are left out.
    for (0..PresentLog.capacity + 5) |k| log.put(100 + k, @intCast(k));
    for (0..PresentLog.capacity) |k| try std.testing.expectEqual(100 + k, log.take().?.tag);
    try std.testing.expectEqual(null, log.take());
    // And it goes on working after that, round the end of its slots.
    log.put(9, 3000);
    try std.testing.expectEqual(Shown{ .tag = 9, .time_ns = 3000 }, log.take().?);
}

test "the waker is called for every frame put, also one left out" {
    const Counter = struct {
        fn wake(context: ?*anyopaque) void {
            const n: *usize = @ptrCast(@alignCast(context.?));
            n.* += 1;
        }
    };
    var woken: usize = 0;
    var log: PresentLog = .{ .wake = Counter.wake, .wake_context = &woken };
    for (0..PresentLog.capacity + 3) |k| log.put(k, 0);
    try std.testing.expectEqual(PresentLog.capacity + 3, woken);
}

test "one thread puts while another takes: every frame once, in order" {
    var log: PresentLog = .{};
    const total = 20_000;
    const Putter = struct {
        fn run(l: *PresentLog) void {
            var tag: u64 = 0;
            while (tag < total) {
                const before = l.put_count.load(.monotonic);
                l.put(tag, tag);
                // Left out while full: the same frame again.
                if (l.put_count.load(.monotonic) != before) tag += 1 else std.atomic.spinLoopHint();
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Putter.run, .{&log});
    var expected: u64 = 0;
    while (expected < total) {
        const shown = log.take() orelse {
            std.atomic.spinLoopHint();
            continue;
        };
        try std.testing.expectEqual(expected, shown.tag);
        try std.testing.expectEqual(@as(i128, expected), shown.time_ns);
        expected += 1;
    }
    t.join();
    try std.testing.expectEqual(null, log.take());
}
