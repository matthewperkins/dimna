//! The last states of a view, to step back and forward through: `u` and Shift+`u`, as
//! on the spike tiles (`tile_scale.zig`, whose history is of its ranges and is kept with
//! them; the depth and the resting time here are its own). It knows nothing of what a
//! state is: the patch display's sweeps keep their time span and current scale in one.
//!
//! - A change made at once (a button, a key that jumps, a drag let go) is pushed as it
//!   is made: `push`.
//! - A change that comes in a run (wheel clicks, arrow presses, a grab that is held) is
//!   one entry: `moved` at each, and `tick` pushes the state once nothing has moved for
//!   `settle_ms`.
//! - `undo` and `redo` step through the entries. A run still waiting is pushed first,
//!   so `undo` takes it back. A push after an undo drops what was undone.

const std = @import("std");
const tile_scale = @import("dimna").tile_scale;

pub const settle_ms: i64 = tile_scale.settle_ms;
pub const max_entries = tile_scale.max_entries;

pub fn History(comptime T: type) type {
    return struct {
        entries: [max_entries]T = undefined,
        len: usize = 0,
        /// The entry that is the view now (when nothing waits).
        at: usize = 0,
        /// A run of changes waits to be pushed, and when the last of them was.
        pending: bool = false,
        moved_ms: i64 = 0,

        const Self = @This();

        pub fn clear(self: *Self) void {
            self.* = .{};
        }

        /// `state` is the view now: an entry, unless it is the one the view is at.
        pub fn push(self: *Self, state: T) void {
            self.pending = false;
            if (self.len > 0 and std.meta.eql(self.entries[self.at], state)) return;
            var next: usize = if (self.len == 0) 0 else self.at + 1;
            if (next == max_entries) {
                std.mem.copyForwards(T, self.entries[0 .. max_entries - 1], self.entries[1..max_entries]);
                next -= 1;
            }
            self.entries[next] = state;
            self.len = next + 1;
            self.at = next;
        }

        /// The view changed as part of a run of changes.
        pub fn moved(self: *Self, now_ms: i64) void {
            self.pending = true;
            self.moved_ms = now_ms;
        }

        /// The run that waits is an entry now, whether it has rested or not.
        pub fn flush(self: *Self, state: T) void {
            if (self.pending) self.push(state);
        }

        /// Pushes the run that waits once it has rested. True if it did.
        pub fn tick(self: *Self, state: T, now_ms: i64) bool {
            if (!self.pending or now_ms - self.moved_ms < settle_ms) return false;
            self.push(state);
            return true;
        }

        /// Back one entry: the state to show, or null at the oldest. `state` is the view
        /// now (a run that waits is pushed first).
        pub fn undo(self: *Self, state: T) ?T {
            self.flush(state);
            if (self.len == 0 or self.at == 0) return null;
            self.at -= 1;
            return self.entries[self.at];
        }

        /// Forward one entry: the state to show, or null at the newest.
        pub fn redo(self: *Self, state: T) ?T {
            self.flush(state);
            if (self.at + 1 >= self.len) return null;
            self.at += 1;
            return self.entries[self.at];
        }
    };
}

const testing = std.testing;

test "a history of states: pushes, a run that rests, back and forward, and what a new change drops" {
    var h: History(i32) = .{};
    try testing.expectEqual(null, h.undo(0));
    h.push(0);
    h.push(0);
    try testing.expectEqual(1, h.len);
    h.push(1);
    h.push(2);
    try testing.expectEqual(1, h.undo(2).?);
    try testing.expectEqual(0, h.undo(1).?);
    // At the oldest: nothing.
    try testing.expectEqual(null, h.undo(0));
    try testing.expectEqual(1, h.redo(0).?);
    try testing.expectEqual(2, h.redo(1).?);
    // At the newest: nothing.
    try testing.expectEqual(null, h.redo(2));
    // A change after stepping back drops the states ahead.
    _ = h.undo(2);
    h.push(7);
    try testing.expectEqual(null, h.redo(7));
    try testing.expectEqual(1, h.undo(7).?);
    try testing.expectEqual(7, h.redo(1).?);

    // A run of changes is one entry, once it has rested 0.75 s.
    h.moved(1000);
    h.moved(1200);
    try testing.expect(!h.tick(9, 1900));
    try testing.expectEqual(3, h.len);
    try testing.expect(h.tick(9, 1950));
    try testing.expectEqual(4, h.len);
    try testing.expect(!h.tick(9, 5000));
    // Back before it has rested: the run is pushed first, and taken back.
    h.moved(6000);
    try testing.expectEqual(9, h.undo(12).?);
    try testing.expectEqual(12, h.redo(9).?);

    // Sixteen entries: the oldest go.
    h.clear();
    for (0..20) |k| h.push(@intCast(k));
    try testing.expectEqual(max_entries, h.len);
    var back: usize = 0;
    var now: i32 = 19;
    while (h.undo(now)) |s| : (back += 1) now = s;
    try testing.expectEqual(15, back);
    try testing.expectEqual(4, now);
}
