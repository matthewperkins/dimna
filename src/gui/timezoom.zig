//! A time axis that can be zoomed: the part of a stretch of samples that a panel shows,
//! chosen by a drag across the panel, by the wheel about the pointer, by moving along,
//! or outright. It knows nothing of what is drawn: the patch display's sweeps use it
//! (patch.zig), and any panel whose x axis is samples can.
//!
//! The stretch is `len` samples, numbered from 0; the part shown is from `from` to `to`,
//! in samples and fractions of them. A sample `s` is drawn at the fraction
//! `(s - from) / (to - from)` of the panel's width.

const std = @import("std");

pub const TimeZoom = struct {
    /// The part shown; null: the whole stretch.
    span: ?[2]f64 = null,
    /// A drag in progress: where the button went down, in pixels.
    drag_from: ?f32 = null,

    /// The fewest samples a panel shows.
    pub const least = 4;
    /// A drag shorter than this many pixels is a click, not a zoom.
    pub const drag_least_px = 5;

    pub fn zoomed(self: *const TimeZoom) bool {
        return self.span != null;
    }

    /// The part of a stretch of `len` samples that is shown.
    pub fn shown(self: *const TimeZoom, len: usize) [2]f64 {
        const whole_len: f64 = @floatFromInt(len);
        const s = self.span orelse return .{ 0, whole_len };
        // Within the stretch, whatever its length has become.
        const width = std.math.clamp(s[1] - s[0], @min(least, whole_len), whole_len);
        const from = std.math.clamp(s[0], 0, whole_len - width);
        return .{ from, from + width };
    }

    pub fn whole(self: *TimeZoom) void {
        self.span = null;
    }

    /// Shows `from` to `to` (either order), kept within the stretch and no narrower than
    /// `least` samples. All of the stretch: no longer zoomed.
    pub fn set(self: *TimeZoom, a: f64, b: f64, len: usize) void {
        const whole_len: f64 = @floatFromInt(len);
        if (len == 0) return self.whole();
        var from = @min(a, b);
        var to = @max(a, b);
        const narrowest = @min(least, whole_len);
        if (to - from < narrowest) {
            const mid = (from + to) / 2;
            from = mid - narrowest / 2;
            to = mid + narrowest / 2;
        }
        if (to - from >= whole_len) return self.whole();
        if (from < 0) {
            to -= from;
            from = 0;
        }
        if (to > whole_len) {
            from -= to - whole_len;
            to = whole_len;
        }
        self.span = .{ from, to };
    }

    /// The sample at the fraction `frac` of the panel's width.
    pub fn sampleAt(self: *const TimeZoom, frac: f64, len: usize) f64 {
        const s = self.shown(len);
        return s[0] + frac * (s[1] - s[0]);
    }

    /// The fraction of the panel's width at which sample `s` is (outside 0 to 1: not shown).
    pub fn fracOf(self: *const TimeZoom, sample: f64, len: usize) f64 {
        const s = self.shown(len);
        return (sample - s[0]) / (s[1] - s[0]);
    }

    /// `factor` times as much time across the panel (less than 1: closer), the sample at
    /// the fraction `frac` of its width staying where it is.
    pub fn zoomAbout(self: *TimeZoom, frac: f64, factor: f64, len: usize) void {
        if (!(factor > 0) or len == 0) return;
        const s = self.shown(len);
        const at = s[0] + frac * (s[1] - s[0]);
        const whole_len: f64 = @floatFromInt(len);
        const width = std.math.clamp((s[1] - s[0]) * factor, @min(least, whole_len), whole_len);
        self.set(at - frac * width, at - frac * width + width, len);
    }

    /// Along the stretch by `by` widths of what is shown (negative: earlier), no further
    /// than its ends. Nothing when the whole is shown.
    pub fn pan(self: *TimeZoom, by: f64, len: usize) void {
        if (self.span == null) return;
        const s = self.shown(len);
        const width = s[1] - s[0];
        const from = std.math.clamp(s[0] + by * width, 0, @as(f64, @floatFromInt(len)) - width);
        self.span = .{ from, from + width };
    }

    /// The left button went down at pixel `x` of a panel.
    pub fn press(self: *TimeZoom, x: f32) void {
        self.drag_from = x;
    }

    /// The pixels marked by the drag so far, the pointer now at `x` (left, right), kept
    /// within the panel (`box_x`, `box_w`); null: no drag, or one too short to be a zoom.
    pub fn marked(self: *const TimeZoom, x: f32, box_x: f32, box_w: f32) ?[2]f32 {
        const from = self.drag_from orelse return null;
        const a = std.math.clamp(@min(from, x), box_x, box_x + box_w);
        const b = std.math.clamp(@max(from, x), box_x, box_x + box_w);
        if (b - a < drag_least_px) return null;
        return .{ a, b };
    }

    /// The button came up at pixel `x`: what was marked is shown. True: it was a zoom.
    pub fn release(self: *TimeZoom, x: f32, box_x: f32, box_w: f32, len: usize) bool {
        const m = self.marked(x, box_x, box_w);
        self.drag_from = null;
        const px = m orelse return false;
        if (!(box_w > 0)) return false;
        const a = self.sampleAt((px[0] - box_x) / box_w, len);
        const b = self.sampleAt((px[1] - box_x) / box_w, len);
        self.set(a, b, len);
        return true;
    }
};

/// The step between ticks of an axis `span` long (in any unit) with about `about` ticks
/// across: 1, 2 or 5 times a power of ten.
pub fn tickStep(span: f64, about: f64) f64 {
    if (!(span > 0) or !(about > 0)) return 1;
    const raw = span / about;
    const power = std.math.pow(f64, 10, @floor(@log10(raw)));
    const m = raw / power;
    const nice: f64 = if (m <= 1 + 1e-9) 1 else if (m <= 2 + 1e-9) 2 else if (m <= 5 + 1e-9) 5 else 10;
    return nice * power;
}

/// The decimals a tick's label needs for ticks `step` apart: 0 for 1, 2, 5; 1 for 0.5;
/// 2 for 0.05.
pub fn tickDecimals(step: f64) usize {
    if (!(step > 0) or step >= 1) return 0;
    return @intFromFloat(@min(6, @ceil(-@log10(step) - 1e-9)));
}

const testing = std.testing;

test "the whole stretch until a part is chosen; a part is kept inside it and no narrower than four samples" {
    var z: TimeZoom = .{};
    try testing.expect(!z.zoomed());
    try testing.expectEqual([2]f64{ 0, 4000 }, z.shown(4000));
    z.set(360, 840, 4000);
    try testing.expectEqual([2]f64{ 360, 840 }, z.shown(4000));
    try testing.expectEqual(600, z.sampleAt(0.5, 4000));
    try testing.expectEqual(0.25, z.fracOf(480, 4000));
    // Either order; beyond the ends it is moved in, as wide as asked.
    z.set(840, 360, 4000);
    try testing.expectEqual([2]f64{ 360, 840 }, z.shown(4000));
    z.set(-100, 300, 4000);
    try testing.expectEqual([2]f64{ 0, 400 }, z.shown(4000));
    z.set(3900, 4300, 4000);
    try testing.expectEqual([2]f64{ 3600, 4000 }, z.shown(4000));
    // Narrower than four samples: four, about the same middle.
    z.set(1000, 1001, 4000);
    try testing.expectEqual([2]f64{ 998.5, 1002.5 }, z.shown(4000));
    // All of it, or more: not zoomed.
    z.set(-5, 4001, 4000);
    try testing.expect(!z.zoomed());
    z.set(100, 200, 4000);
    z.whole();
    try testing.expect(!z.zoomed());
}

test "the wheel: closer and further about the pointer's sample, and along; never beyond the stretch" {
    var z: TimeZoom = .{};
    // Half as much time, about the sample a quarter of the way across: it stays there.
    z.zoomAbout(0.25, 0.5, 4000);
    try testing.expectEqual([2]f64{ 500, 2500 }, z.shown(4000));
    try testing.expectEqual(1000, z.sampleAt(0.25, 4000));
    z.zoomAbout(0.25, 0.5, 4000);
    try testing.expectEqual(1000, z.sampleAt(0.25, 4000));
    try testing.expectEqual([2]f64{ 750, 1750 }, z.shown(4000));
    // Along by half a width, and no further than the ends.
    z.pan(0.5, 4000);
    try testing.expectEqual([2]f64{ 1250, 2250 }, z.shown(4000));
    z.pan(-10, 4000);
    try testing.expectEqual([2]f64{ 0, 1000 }, z.shown(4000));
    z.pan(10, 4000);
    try testing.expectEqual([2]f64{ 3000, 4000 }, z.shown(4000));
    // Further out than the whole: the whole, and no longer zoomed; along does nothing then.
    z.zoomAbout(0.5, 100, 4000);
    try testing.expect(!z.zoomed());
    z.pan(0.5, 4000);
    try testing.expect(!z.zoomed());
    // As close as it goes: four samples.
    for (0..40) |_| z.zoomAbout(0.5, 0.5, 4000);
    const s = z.shown(4000);
    try testing.expectEqual(4, s[1] - s[0]);
    try testing.expectApproxEqAbs(2000, (s[0] + s[1]) / 2, 1e-6);
}

test "a drag across a panel: what is marked is shown; a short one is not a zoom; a second zooms within the first" {
    var z: TimeZoom = .{};
    // A panel from pixel 100, 800 wide, showing 4000 samples: 5 samples a pixel.
    z.press(300);
    try testing.expectEqual(null, z.marked(303, 100, 800));
    try testing.expectEqual([2]f32{ 300, 500 }, z.marked(500, 100, 800).?);
    try testing.expect(z.release(500, 100, 800, 4000));
    try testing.expectEqual([2]f64{ 1000, 2000 }, z.shown(4000));
    try testing.expectEqual(null, z.marked(600, 100, 800));
    // From right to left, and past the panel's edge: to the edge.
    z.press(500);
    try testing.expect(z.release(20, 100, 800, 4000));
    try testing.expectEqual([2]f64{ 1000, 1500 }, z.shown(4000));
    // Four pixels: a click. What is shown stays.
    z.press(400);
    try testing.expect(!z.release(404, 100, 800, 4000));
    try testing.expectEqual([2]f64{ 1000, 1500 }, z.shown(4000));
    try testing.expectEqual(null, z.drag_from);
}

test "ticks: 1, 2 or 5 times a power of ten, and the decimals their labels need" {
    try testing.expectEqual(50, tickStep(400, 8));
    try testing.expectEqual(5, tickStep(22, 8));
    try testing.expectEqual(2, tickStep(12, 8));
    try testing.expectEqual(0.5, tickStep(3, 8));
    try testing.expectApproxEqRel(0.05, tickStep(0.4, 8), 1e-12);
    try testing.expectEqual(0, tickDecimals(50));
    try testing.expectEqual(0, tickDecimals(1));
    try testing.expectEqual(1, tickDecimals(0.5));
    try testing.expectEqual(2, tickDecimals(0.05));
    try testing.expectEqual(2, tickDecimals(tickStep(0.4, 8)));
}
