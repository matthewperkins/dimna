//! Single-producer ring of preallocated blocks with up to `max_consumers` readers. The
//! producer (acquisition thread) fills a slot in place and commits it; every attached reader
//! sees every block, reads it in place and releases it. A slot is reused only after all
//! attached readers released it. A reader that fails (e.g. the recorder on a disk error)
//! detaches, so it can never stall acquisition. No allocation and no locks after `init`.
//!
//! Readers can come and go while the producer runs (`addConsumer`, `detach`, `free`): the
//! recorder attaches when a recording starts and leaves when it ends. One thread at a time
//! does the attaching and freeing.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const Block = @import("types.zig").Block;
const log = std.log.scoped(.ring);
const Atomic = std.atomic.Value;

pub const max_consumers = 4;

/// The pages a piece of memory lies in: from `first` up to, not including, `end`.
const PageSpan = struct {
    first: usize,
    end: usize,

    fn of(bytes: []const u8) PageSpan {
        if (bytes.len == 0) return .{ .first = 0, .end = 0 };
        const page = std.heap.page_size_min;
        const start = @intFromPtr(bytes.ptr);
        return .{ .first = start / page, .end = (start + bytes.len - 1) / page + 1 };
    }

    fn before(_: void, a: PageSpan, b: PageSpan) bool {
        return a.first < b.first;
    }
};

/// How many different pages `spans` cover between them (a page two pieces share counts
/// once). Sorts `spans`.
fn pagesCovered(spans: []PageSpan) usize {
    std.mem.sort(PageSpan, spans, {}, PageSpan.before);
    var pages: usize = 0;
    var covered_to: usize = 0;
    for (spans) |s| {
        const from = @max(s.first, covered_to);
        if (s.end > from) {
            pages += s.end - from;
            covered_to = s.end;
        }
    }
    return pages;
}

const Tail = struct {
    pos: Atomic(usize) align(std.atomic.cache_line) = .init(0),
    /// While true the producer does not reuse slots this reader has not released.
    attached: Atomic(bool) = .init(false),
    /// Taken by `addConsumer` until `free` (only the attaching thread looks at it).
    owned: bool = false,
};

pub const BlockRing = struct {
    slots: []Block,
    mask: usize,
    /// Next slot the producer commits (monotonic, wraps via `mask`).
    head: Atomic(usize) align(std.atomic.cache_line) = .init(0),
    tails: [max_consumers]Tail = @splat(.{}),

    /// `n_slots` is rounded up to a power of two.
    pub fn init(gpa: std.mem.Allocator, n_slots: usize, num_channels: usize, block_samples: usize) !BlockRing {
        const n = std.math.ceilPowerOfTwo(usize, @max(n_slots, 2)) catch return error.OutOfMemory;
        const slots = try gpa.alloc(Block, n);
        var made: usize = 0;
        errdefer {
            for (slots[0..made]) |*b| b.deinit(gpa);
            gpa.free(slots);
        }
        for (slots) |*b| {
            b.* = try Block.init(gpa, num_channels, block_samples);
            // Touch every page now, so the hot path never takes a first-use page fault.
            @memset(b.data, 0);
            @memset(b.hw_time, 0);
            @memset(b.ttl, 0);
            made += 1;
        }
        if (builtin.os.tag == .windows) lockInRam(gpa, slots);
        return .{ .slots = slots, .mask = n - 1 };
    }

    /// Windows cannot lock all of a process in RAM (`os.lockMemory`), so the blocks, which
    /// the acquisition thread writes, are locked one by one. Said once if refused: the ring
    /// works the same, and a block may then wait for its page to be read back in.
    ///
    /// Windows counts locked memory in whole pages, so room is asked for the pages the
    /// pieces lie in, not for their bytes: thousands of small pieces touch more pages than
    /// their sizes add up to (asking for the bytes alone was refused on the tower,
    /// 2026-11-30, with "insufficient quota" at a 3 kB piece).
    fn lockInRam(gpa: std.mem.Allocator, slots: []const Block) void {
        const spans = gpa.alloc(PageSpan, slots.len * 3) catch {
            log.warn("could not lock the acquisition ring in memory (out of memory counting its pages); its pages may be swapped out", .{});
            return;
        };
        defer gpa.free(spans);
        for (slots, 0..) |*b, k| {
            spans[3 * k] = .of(std.mem.sliceAsBytes(b.data));
            spans[3 * k + 1] = .of(std.mem.sliceAsBytes(b.hw_time));
            spans[3 * k + 2] = .of(std.mem.sliceAsBytes(b.ttl));
        }
        const total = pagesCovered(spans) * std.heap.page_size_min;
        var locked = os.growLockable(total);
        if (locked) for (slots) |*b| {
            locked = os.lockRegion(std.mem.sliceAsBytes(b.data)) and
                os.lockRegion(std.mem.sliceAsBytes(b.hw_time)) and
                os.lockRegion(std.mem.sliceAsBytes(b.ttl));
            if (!locked) break;
        };
        if (!locked) log.warn("could not lock the acquisition ring ({d} MB) in memory; its pages may be swapped out", .{total >> 20});
    }

    pub fn deinit(self: *BlockRing, gpa: std.mem.Allocator) void {
        for (self.slots) |*b| b.deinit(gpa);
        gpa.free(self.slots);
    }

    pub fn capacity(self: *const BlockRing) usize {
        return self.slots.len;
    }

    /// Registers a reader that starts with the next block committed (or one of the last
    /// few, if the producer commits meanwhile: it starts at a block boundary either way and
    /// misses nothing after it). The producer may be running. Null if all `max_consumers`
    /// places are taken.
    pub fn addConsumer(self: *BlockRing) ?usize {
        for (&self.tails, 0..) |*t, id| {
            if (t.owned) continue;
            t.owned = true;
            // The position first: once `attached` is seen, the producer honours it. Blocks
            // committed between the two stores are simply this reader's first ones (their
            // slots are far from being reused).
            t.pos.store(self.head.load(.acquire), .release);
            t.attached.store(true, .release);
            return id;
        }
        return null;
    }

    /// Stops reader `id` from holding slots back. It must not read afterwards.
    pub fn detach(self: *BlockRing, id: usize) void {
        self.tails[id].attached.store(false, .release);
    }

    /// Gives reader `id`'s place back for a later `addConsumer`, once its thread is done.
    pub fn free(self: *BlockRing, id: usize) void {
        self.tails[id].attached.store(false, .release);
        self.tails[id].owned = false;
    }

    /// The position of the next block reader `id` will read (compare with `headPosition`).
    pub fn position(self: *const BlockRing, id: usize) usize {
        return self.tails[id].pos.load(.acquire);
    }

    /// The position of the next block the producer will commit.
    pub fn headPosition(self: *const BlockRing) usize {
        return self.head.load(.acquire);
    }

    /// Blocks committed but not yet released by reader `id`.
    pub fn backlog(self: *const BlockRing, id: usize) usize {
        return self.head.load(.acquire) -% self.tails[id].pos.load(.acquire);
    }

    // ---- producer ----
    /// The slot to fill next, or null if some attached reader still holds it.
    pub fn writeSlot(self: *BlockRing) ?*Block {
        const h = self.head.load(.monotonic);
        for (&self.tails) |*t| {
            if (t.attached.load(.acquire) and h -% t.pos.load(.acquire) >= self.slots.len) return null;
        }
        return &self.slots[h & self.mask];
    }
    pub fn commit(self: *BlockRing) void {
        _ = self.head.fetchAdd(1, .release);
    }

    // ---- reader `id` ----
    /// Its oldest unreleased block, or null if it has seen everything.
    pub fn readSlot(self: *BlockRing, id: usize) ?*const Block {
        const t = self.tails[id].pos.load(.monotonic);
        if (self.head.load(.acquire) == t) return null;
        return &self.slots[t & self.mask];
    }
    pub fn release(self: *BlockRing, id: usize) void {
        _ = self.tails[id].pos.fetchAdd(1, .release);
    }
};

/// A reader that never holds the producer back (for displays): it copies each block out and
/// then checks that the producer did not start reusing the slot meanwhile. When it has fallen
/// a whole ring behind it skips ahead and counts the blocks it lost. Not registered with the
/// ring, so any number may exist; each belongs to one thread.
pub const LossyReader = struct {
    ring: *BlockRing,
    /// Position of the next block to read (same numbering as the ring's head).
    pos: usize,
    lost: u64 = 0,

    /// Starts at the newest block.
    pub fn init(ring: *BlockRing) LossyReader {
        return .{ .ring = ring, .pos = ring.head.load(.acquire) };
    }

    /// Copies the next block into `out` (which must have the ring's block shape). Returns
    /// false when there is nothing new.
    pub fn next(self: *LossyReader, out: *Block) bool {
        const cap = self.ring.slots.len;
        while (true) {
            const h = self.ring.head.load(.acquire);
            if (self.pos == h) return false;
            // The producer fills the slot of position p + cap while head == p + cap, so
            // position p is intact only while head - p < cap.
            if (h -% self.pos >= cap) {
                const to = h -% cap / 2;
                self.lost += to -% self.pos;
                self.pos = to;
                continue;
            }
            const src = &self.ring.slots[self.pos & self.ring.mask];
            // These may be torn if the slot is being rewritten; the check below rejects that
            // case, the clamp keeps the copy in bounds meanwhile.
            const n = @min(src.len, src.capacity, out.capacity);
            out.first_sample = src.first_sample;
            out.acquired_ns = src.acquired_ns;
            out.len = n;
            @memcpy(out.data[0 .. n * out.num_channels], src.data[0 .. n * out.num_channels]);
            @memcpy(out.hw_time[0..n], src.hw_time[0..n]);
            @memcpy(out.ttl[0..n], src.ttl[0..n]);
            if (self.ring.head.load(.acquire) -% self.pos >= cap) continue; // overwritten: skip ahead
            self.pos +%= 1;
            return true;
        }
    }
};

const testing = std.testing;

test "lossy reader follows, and skips ahead when a ring behind" {
    var r = try BlockRing.init(testing.allocator, 4, 1, 1);
    defer r.deinit(testing.allocator);
    var out = try Block.init(testing.allocator, 1, 1);
    defer out.deinit(testing.allocator);
    var rd = LossyReader.init(&r);
    try testing.expect(!rd.next(&out));
    // No gating reader is attached, so the producer never waits.
    for (0..3) |i| {
        const b = r.writeSlot().?;
        b.first_sample = @intCast(i);
        b.len = 1;
        r.commit();
    }
    for (0..3) |i| {
        try testing.expect(rd.next(&out));
        try testing.expectEqual(@as(i64, @intCast(i)), out.first_sample);
    }
    try testing.expect(!rd.next(&out));
    for (3..13) |i| {
        const b = r.writeSlot().?;
        b.first_sample = @intCast(i);
        b.len = 1;
        r.commit();
    }
    // Ten blocks behind a ring of four: jumps to two behind the head (position 11).
    try testing.expect(rd.next(&out));
    try testing.expectEqual(@as(i64, 11), out.first_sample);
    try testing.expectEqual(@as(u64, 8), rd.lost);
    try testing.expect(rd.next(&out));
    try testing.expectEqual(@as(i64, 12), out.first_sample);
    try testing.expect(!rd.next(&out));
}

test "lossy reader never returns a torn block while the producer laps it" {
    const nch = 8;
    const bs = 16;
    var r = try BlockRing.init(testing.allocator, 4, nch, bs);
    defer r.deinit(testing.allocator);
    const n_blocks = 300_000;
    const Producer = struct {
        fn run(ring: *BlockRing) void {
            var i: i64 = 0;
            while (i < n_blocks) : (i += 1) {
                const b = ring.writeSlot().?;
                b.first_sample = i;
                b.len = bs;
                // Every value in the block is derived from its number.
                @memset(b.data, @truncate(i));
                @memset(b.ttl, @truncate(@as(u64, @intCast(i))));
                ring.commit();
            }
        }
    };
    var out = try Block.init(testing.allocator, nch, bs);
    defer out.deinit(testing.allocator);
    var rd = LossyReader.init(&r);
    const t = try std.Thread.spawn(.{}, Producer.run, .{&r});
    var got: u64 = 0;
    var last: i64 = -1;
    var torn: u64 = 0;
    while (last < n_blocks - 1) {
        if (!rd.next(&out)) {
            if (r.head.load(.acquire) == n_blocks and rd.pos == n_blocks) break;
            std.atomic.spinLoopHint();
            continue;
        }
        got += 1;
        if (out.first_sample <= last or out.len != bs) torn += 1;
        last = out.first_sample;
        const want: i16 = @truncate(out.first_sample);
        for (out.data) |v| {
            if (v != want) {
                torn += 1;
                break;
            }
        }
        for (out.ttl) |v| {
            if (v != @as(u16, @truncate(@as(u64, @intCast(out.first_sample))))) {
                torn += 1;
                break;
            }
        }
    }
    t.join();
    try testing.expectEqual(@as(u64, 0), torn);
    try testing.expect(got > 0);
    try testing.expectEqual(@as(u64, n_blocks), got + rd.lost);
}

test "ring preserves order and reports full and empty" {
    var r = try BlockRing.init(testing.allocator, 3, 2, 4);
    defer r.deinit(testing.allocator);
    const c = r.addConsumer().?;
    try testing.expectEqual(4, r.capacity());
    try testing.expectEqual(null, r.readSlot(c));
    for (0..4) |i| {
        const b = r.writeSlot().?;
        b.first_sample = @intCast(i);
        r.commit();
    }
    try testing.expectEqual(null, r.writeSlot());
    for (0..10) |i| {
        const b = r.readSlot(c).?;
        try testing.expectEqual(@as(i64, @intCast(i)), b.first_sample);
        r.release(c);
        const w = r.writeSlot().?;
        w.first_sample = @intCast(i + 4);
        r.commit();
    }
    try testing.expectEqual(4, r.backlog(c));
}

test "slowest reader gates the producer; a detached reader does not" {
    var r = try BlockRing.init(testing.allocator, 2, 1, 1);
    defer r.deinit(testing.allocator);
    const fast = r.addConsumer().?;
    const slow = r.addConsumer().?;
    for (0..2) |_| {
        _ = r.writeSlot().?;
        r.commit();
    }
    while (r.readSlot(fast)) |_| r.release(fast);
    try testing.expectEqual(null, r.writeSlot()); // slow still holds both
    r.detach(slow);
    try testing.expect(r.writeSlot() != null);
}

test "ring hands blocks across threads in order to two readers" {
    var r = try BlockRing.init(testing.allocator, 8, 1, 1);
    defer r.deinit(testing.allocator);
    const a = r.addConsumer().?;
    const b = r.addConsumer().?;
    const n = 200_000;
    const Producer = struct {
        fn run(ring: *BlockRing) void {
            var i: i64 = 0;
            while (i < n) {
                if (ring.writeSlot()) |blk| {
                    blk.first_sample = i;
                    blk.data[0] = @truncate(i);
                    ring.commit();
                    i += 1;
                } else std.atomic.spinLoopHint();
            }
        }
    };
    const Reader = struct {
        fn run(ring: *BlockRing, id: usize, ok: *bool) void {
            var expect: i64 = 0;
            while (expect < n) {
                if (ring.readSlot(id)) |blk| {
                    if (blk.first_sample != expect or blk.data[0] != @as(i16, @truncate(expect))) ok.* = false;
                    ring.release(id);
                    expect += 1;
                } else std.atomic.spinLoopHint();
            }
        }
    };
    var ok_a = true;
    var ok_b = true;
    const tp = try std.Thread.spawn(.{}, Producer.run, .{&r});
    const tb = try std.Thread.spawn(.{}, Reader.run, .{ &r, b, &ok_b });
    Reader.run(&r, a, &ok_a);
    tp.join();
    tb.join();
    try testing.expect(ok_a and ok_b);
}

test "a reader attaches while blocks flow, sees every block from then on, and its place is reused" {
    var r = try BlockRing.init(testing.allocator, 8, 1, 1);
    defer r.deinit(testing.allocator);
    // Nobody attached: the producer runs freely, round and round.
    for (0..20) |i| {
        const b = r.writeSlot().?;
        b.first_sample = @intCast(i);
        b.len = 1;
        r.commit();
    }
    const id = r.addConsumer().?;
    try testing.expectEqual(null, r.readSlot(id));
    for (20..24) |i| {
        const b = r.writeSlot().?;
        b.first_sample = @intCast(i);
        b.len = 1;
        r.commit();
    }
    for (20..24) |i| {
        try testing.expectEqual(@as(i64, @intCast(i)), r.readSlot(id).?.first_sample);
        r.release(id);
    }
    try testing.expectEqual(r.headPosition(), r.position(id));
    // All places taken, then one given back.
    var others: [max_consumers - 1]usize = undefined;
    for (&others) |*o| o.* = r.addConsumer().?;
    try testing.expectEqual(null, r.addConsumer());
    r.free(id);
    try testing.expectEqual(id, r.addConsumer().?);
    // A freed or detached reader no longer gates the producer.
    for (others) |o| r.free(o);
    r.detach(id);
    for (0..30) |_| {
        _ = r.writeSlot().?;
        r.commit();
    }
}

test "the pages pieces of memory lie in: shared pages once, gaps not at all" {
    const page = std.heap.page_size_min;
    // Three small pieces in one page, one straddling into the next, one far away, one empty.
    var spans = [_]PageSpan{
        .{ .first = 10, .end = 11 },
        .{ .first = 10, .end = 11 },
        .{ .first = 10, .end = 12 },
        .{ .first = 500, .end = 503 },
        .{ .first = 0, .end = 0 },
        .{ .first = 11, .end = 12 },
    };
    try std.testing.expectEqual(5, pagesCovered(&spans));
    var none = [_]PageSpan{};
    try std.testing.expectEqual(0, pagesCovered(&none));
    // From addresses: one byte is one page; a piece ending on a page's last byte stays in
    // it, one byte more reaches the next.
    const base: [*]const u8 = @ptrFromInt(64 * page);
    try std.testing.expectEqual(PageSpan{ .first = 64, .end = 65 }, PageSpan.of(base[0..1]));
    try std.testing.expectEqual(PageSpan{ .first = 64, .end = 65 }, PageSpan.of(base[0..page]));
    try std.testing.expectEqual(PageSpan{ .first = 64, .end = 66 }, PageSpan.of(base[0 .. page + 1]));
    try std.testing.expectEqual(PageSpan{ .first = 64, .end = 66 }, PageSpan.of(base[page - 1 .. page + 1]));
    try std.testing.expectEqual(PageSpan{ .first = 0, .end = 0 }, PageSpan.of(base[0..0]));
}
