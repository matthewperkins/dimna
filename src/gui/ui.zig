//! A small immediate-mode widget layer over `font.Batch`: text, buttons and steppers laid
//! out left to right in rows. Each frame the whole interface is described again; a widget
//! reports a click in the same call that draws it.
//!
//! Mirrored (`rtl`, for a language read right to left), the layout stays the same, in
//! left-to-right coordinates: only what is drawn and the pointer are mirrored. A box at
//! `x`..`x + w` is drawn at `width - x - w`, and the pointer's x is mirrored once, at
//! `begin`, so every hit test is the same as unmirrored. A row then starts at the right
//! edge, and what is placed near the right edge is near the left. A text keeps its own
//! order: its run is moved whole into its mirrored box.

const std = @import("std");
const font = @import("font.zig");
const theme = @import("theme.zig");

pub const Colour = font.Colour;

pub const Ui = struct {
    batch: *font.Batch,
    /// Pointer position in pixels, and whether the left button went down this frame.
    mouse_x: f32,
    mouse_y: f32,
    clicked: bool,
    /// Wheel movement this frame (axis units; a click is about 15), for steppers.
    wheel: f32 = 0,
    /// Where the next widget goes.
    x: f32 = 0,
    y: f32 = 0,
    left: f32 = 12,
    width: f32,
    /// Where a row continues when its widgets do not fit the window's width.
    indent: f32 = 64,
    /// Drawn mirrored, for a language read right to left (see the top of this file).
    rtl: bool = false,
    /// The colour of a stepper's value, when not the usual bright one (a value that
    /// is marked).
    value_colour: ?Colour = null,

    /// With `rtl`, `mouse_x` is the pointer's position in the window, as unmirrored; a
    /// negative one (no pointer) stays so.
    pub fn begin(batch: *font.Batch, width: f32, mouse_x: f32, mouse_y: f32, clicked: bool, wheel: f32, rtl: bool) Ui {
        batch.clear();
        return .{
            .batch = batch,
            .rtl = rtl,
            .mouse_x = if (rtl and mouse_x >= 0) width - mouse_x else mouse_x,
            .mouse_y = mouse_y,
            .clicked = clicked,
            .wheel = wheel,
            .x = 12,
            .y = 10,
            .width = width,
        };
    }

    fn lineHeight(self: *const Ui) f32 {
        return @round(self.batch.font.line_height);
    }

    /// Height of a row of widgets.
    pub fn rowHeight(self: *const Ui) f32 {
        return self.lineHeight() + 12;
    }

    pub fn newline(self: *Ui) void {
        self.x = self.left;
        self.y += self.rowHeight();
    }

    pub fn space(self: *Ui, px: f32) void {
        self.x += px;
    }

    /// Moves to column `px` from the left edge, if not already past it.
    pub fn column(self: *Ui, px: f32) void {
        self.x = @max(self.x, self.left + px);
    }

    /// Starts a continuation row if a widget `w` wide would not fit on this one.
    pub fn fit(self: *Ui, w: f32) void {
        if (self.x + w > self.width - 8 and self.x > self.left + self.indent + 1) {
            self.newline();
            self.x = self.left + self.indent;
        }
    }

    pub fn buttonWidth(self: *const Ui, label: []const u8) f32 {
        return @round(self.batch.font.width(label)) + 18;
    }

    /// A solid rectangle at a box of the layout (drawn mirrored with `rtl`).
    pub fn fill(self: *Ui, x: f32, y: f32, w: f32, h: f32, colour: Colour) void {
        self.batch.rect(if (self.rtl) self.width - x - w else x, y, w, h, colour);
    }

    /// `string` drawn from `x` of the layout, as `font.Batch.text` draws it; returns the x
    /// of the layout after it. With `rtl` its run is moved whole to the mirrored box (its
    /// glyphs keep their order).
    pub fn textAt(self: *Ui, x: f32, y: f32, string: []const u8, colour: Colour) f32 {
        const first = self.batch.len;
        const end = self.batch.text(x, y, string, colour);
        if (self.rtl) {
            // The run spans round(x)..end (the batch snaps its origin); its mirror starts
            // at width - end.
            const shift = (self.width - end) - @round(x);
            for (self.batch.vertices[first..self.batch.len]) |*v| v.pos[0] += shift;
        }
        return end;
    }

    pub fn separator(self: *Ui) void {
        self.fill(self.left, self.y + 2, self.width - 2 * self.left, 1, theme.rule);
        self.y += 8;
        self.x = self.left;
    }

    /// A text; one that would run past the right edge goes on a continuation row, as a
    /// widget does, and one too long for that row as well is broken between words over
    /// as many continuation rows as it needs (a word longer than a row runs over).
    pub fn text(self: *Ui, string: []const u8, colour: Colour) void {
        const f = self.batch.font;
        self.fit(f.width(string));
        var rest = string;
        while (self.x + f.width(rest) > self.width - 8) {
            // The longest run of whole words that fits from here.
            var cut: ?usize = null;
            var i: usize = 0;
            while (std.mem.indexOfScalarPos(u8, rest, i, ' ')) |sp| : (i = sp + 1) {
                if (sp > 0 and self.x + f.width(rest[0..sp]) <= self.width - 8) cut = sp else break;
            }
            if (cut) |c| {
                _ = self.textAt(self.x, self.y + 4, rest[0..c], colour);
                rest = std.mem.trimStart(u8, rest[c..], " ");
            } else if (self.x <= self.left + self.indent + 1) break; // no word fits a row
            self.newline();
            self.x = self.left + self.indent;
        }
        self.x = self.textAt(self.x, self.y + 4, rest, colour) + 8;
    }

    /// The space after a button, before what follows it on the row.
    pub const button_gap = 6;

    /// Moves to where a group of buttons with these labels ends at the right edge: at
    /// least `min_room` from it (so a short group stays where it always was), more if the
    /// labels need it (a longer language). Never moves back.
    pub fn alignEnd(self: *Ui, min_room: f32, labels: []const []const u8) void {
        var need: f32 = 8;
        for (labels) |l| need += self.buttonWidth(l) + button_gap;
        self.x = @max(self.x, self.width - @max(min_room, need));
    }

    /// Text in a box at least `min_width` wide (so what follows does not move as it changes).
    pub fn value(self: *Ui, string: []const u8, min_width: f32) void {
        const w = @max(min_width, self.batch.font.width(string));
        _ = self.textAt(self.x + (w - self.batch.font.width(string)) / 2, self.y + 4, string, self.value_colour orelse theme.text_bright);
        self.x += w + 6;
    }

    /// Whether the pointer is over the box `x`..`x + w` of the layout. A drawn box takes in
    /// its left edge and not its right: mirrored, that is the box's right edge in the layout.
    fn hovering(self: *const Ui, x: f32, y: f32, w: f32, h: f32) bool {
        const in_x = if (self.rtl) self.mouse_x > x and self.mouse_x <= x + w else self.mouse_x >= x and self.mouse_x < x + w;
        return in_x and self.mouse_y >= y and self.mouse_y < y + h;
    }

    /// The space after a link: four button gaps, so that it stands apart from buttons.
    pub const link_gap = 4 * button_gap;

    pub fn linkWidth(self: *const Ui, label: []const u8) f32 {
        return @round(self.batch.font.width(label));
    }

    /// A link: dim underlined text with no box, for what is looked up now and then and
    /// should not weigh as much as the buttons beside it; bright under the pointer. True
    /// when clicked.
    pub fn link(self: *Ui, label: []const u8) bool {
        const w = self.linkWidth(label);
        const h = self.lineHeight() + 8;
        self.fit(w);
        const hot = self.hovering(self.x, self.y, w, h);
        const colour = if (hot) theme.text_bright else theme.text_dim;
        _ = self.textAt(self.x, self.y + 4, label, colour);
        self.fill(self.x, self.y + 4 + self.lineHeight() + 1, w, 1, colour);
        self.x += w + link_gap;
        return hot and self.clicked;
    }

    /// A button; `on` draws it highlighted (a selected choice). True when clicked.
    pub fn button(self: *Ui, label: []const u8, on: bool) bool {
        const w = self.buttonWidth(label);
        const h = self.lineHeight() + 8;
        self.fit(w);
        const hot = self.hovering(self.x, self.y, w, h);
        self.fill(
            self.x,
            self.y,
            w,
            h,
            if (on) (if (hot) theme.button_on_hover else theme.button_on) else if (hot) theme.button_hover else theme.button_idle,
        );
        _ = self.textAt(self.x + 9, self.y + 4, label, theme.text_bright);
        self.x += w + button_gap;
        return hot and self.clicked;
    }

    /// A button that cannot be pressed now: as wide as `button` draws it, flat and dim.
    pub fn buttonOff(self: *Ui, label: []const u8) void {
        const w = self.buttonWidth(label);
        const h = self.lineHeight() + 8;
        self.fit(w);
        self.fill(self.x, self.y, w, h, theme.heading_idle);
        _ = self.textAt(self.x + 9, self.y + 4, label, theme.text_dim);
        self.x += w + button_gap;
    }

    /// A small toggle (a row number, say) of a fixed width, so a run of them lines up.
    pub fn chip(self: *Ui, label: []const u8, on: bool) bool {
        const w: f32 = 30;
        const h = self.lineHeight() + 8;
        self.fit(w);
        const hot = self.hovering(self.x, self.y, w, h);
        self.fill(
            self.x,
            self.y,
            w,
            h,
            if (on) (if (hot) theme.button_on_hover else theme.button_on) else if (hot) theme.button_hover else theme.button_idle,
        );
        _ = self.textAt(
            self.x + (w - self.batch.font.width(label)) / 2,
            self.y + 4,
            label,
            if (on) theme.text_bright else theme.text_dim,
        );
        self.x += w + 3;
        return hot and self.clicked;
    }

    /// A section's heading that opens and closes it: "▸ label" while closed, "▾ label"
    /// while open, on a flat bar as high as a button. True when clicked. Mirrored, the
    /// closed triangle points the other way: "◂ label".
    pub fn heading(self: *Ui, label: []const u8, open: bool) bool {
        var buf: [64]u8 = undefined;
        const closed = if (self.rtl) "\u{25C2}" else "\u{25B8}";
        const string = std.fmt.bufPrint(&buf, "{s} {s}", .{ if (open) "\u{25BE}" else closed, label }) catch label;
        const w = self.buttonWidth(string);
        const h = self.lineHeight() + 8;
        self.fit(w);
        const hot = self.hovering(self.x, self.y, w, h);
        self.fill(self.x, self.y, w, h, if (hot) theme.heading_hover else theme.heading_idle);
        _ = self.textAt(self.x + 9, self.y + 4, string, theme.text_bright);
        self.x += w + 6;
        return hot and self.clicked;
    }

    /// "label  [-] value [+]". Returns -1 or +1 when a button is clicked or the wheel turns
    /// over it, else 0.
    pub fn stepper(self: *Ui, label: []const u8, string: []const u8, value_width: f32) i32 {
        const value_w = @max(value_width, self.batch.font.width(string));
        self.fit((if (label.len > 0) self.batch.font.width(label) + 8 else 0) + self.buttonWidth("-") +
            self.buttonWidth("+") + 12 + value_w + 6);
        const x0 = self.x;
        if (label.len > 0) self.text(label, theme.text_dim);
        var step: i32 = 0;
        if (self.button("-", false)) step = -1;
        self.value(string, value_width);
        if (self.button("+", false)) step = 1;
        if (step == 0 and self.wheel != 0 and
            self.hovering(x0, self.y, self.x - x0, self.lineHeight() + 8)) step = if (self.wheel < 0) 1 else -1;
        self.x += 10;
        return step;
    }
};

// ---- Tests ----
//
// A font made by hand, without FreeType: every character 8 pixels wide and without a
// bitmap, lines 16 pixels high. Text then adds no quads, so every quad in the batch is a
// widget's rectangle.

const testing = std.testing;

var test_atlas: [1]u8 = .{0};
const test_font: font.Font = .{ .atlas = &test_atlas, .px = 14, .ascent = 12, .line_height = 16, .glyphs = @splat(.{ .advance = 8 }) };

const TestBatch = struct {
    vertices: [64 * 6]font.Vertex = undefined,
    batch: font.Batch = undefined,

    fn ui(self: *TestBatch, width: f32, mouse_x: f32, mouse_y: f32, clicked: bool, wheel: f32) Ui {
        self.batch = .{ .font = &test_font, .vertices = &self.vertices };
        return .begin(&self.batch, width, mouse_x, mouse_y, clicked, wheel, false);
    }

    /// The `i`-th rectangle drawn, as x, y, w, h.
    fn rect(self: *const TestBatch, i: usize) [4]f32 {
        const v = self.vertices[i * 6 ..][0..6];
        return .{ v[0].pos[0], v[0].pos[1], v[2].pos[0] - v[0].pos[0], v[2].pos[1] - v[0].pos[1] };
    }

    fn count(self: *const TestBatch) usize {
        return self.batch.len / 6;
    }
};

test "a button's rectangle: its label's width plus 18, a line plus 8 high, then a 6-pixel gap" {
    var tb: TestBatch = .{};
    var ui = tb.ui(800, -1, -1, false, 0);
    try testing.expectEqual(28, ui.rowHeight());
    try testing.expect(!ui.button("ab", false));
    try testing.expectEqual([4]f32{ 12, 10, 34, 24 }, tb.rect(0));
    try testing.expectEqual(52, ui.x);
    _ = ui.button("Record", true);
    try testing.expectEqual([4]f32{ 52, 10, 66, 24 }, tb.rect(1));
    try testing.expectEqual(124, ui.x);
    // A chip is 30 wide whatever its label, with a 3-pixel gap.
    _ = ui.chip("12345", false);
    try testing.expectEqual([4]f32{ 124, 10, 30, 24 }, tb.rect(2));
    try testing.expectEqual(157, ui.x);
    // Text moves on by its width plus 8; a value box by at least its minimum width plus 6.
    ui.text("abc", theme.text_dim);
    try testing.expectEqual(157 + 24 + 8, ui.x);
    ui.value("ab", 50);
    try testing.expectEqual(157 + 32 + 56, ui.x);
    ui.value("abcdefgh", 50);
    try testing.expectEqual(157 + 32 + 56 + 70, ui.x);
    try testing.expectEqual(3, tb.count());

    ui.newline();
    try testing.expectEqual(12, ui.x);
    try testing.expectEqual(38, ui.y);
    ui.column(100);
    try testing.expectEqual(112, ui.x);
    ui.column(50); // already past it
    try testing.expectEqual(112, ui.x);
    ui.space(5);
    try testing.expectEqual(117, ui.x);
    ui.separator();
    try testing.expectEqual([4]f32{ 12, 40, 776, 1 }, tb.rect(3));
    try testing.expectEqual(46, ui.y);
    try testing.expectEqual(12, ui.x);
}

test "a row of chips wraps to an indented continuation row" {
    var tb: TestBatch = .{};
    // 200 wide: a widget must end by x = 192. Chips step by 33 from x = 12.
    var ui = tb.ui(200, -1, -1, false, 0);
    for (0..11) |_| _ = ui.chip("1", false);
    const want = [_][2]f32{
        .{ 12, 10 },  .{ 45, 10 },  .{ 78, 10 },  .{ 111, 10 }, .{ 144, 10 },
        .{ 76, 38 },  .{ 109, 38 }, .{ 142, 38 }, .{ 76, 66 },  .{ 109, 66 },
        .{ 142, 66 },
    };
    for (want, 0..) |xy, i| {
        const r = tb.rect(i);
        try testing.expectEqual(xy, [2]f32{ r[0], r[1] });
    }
    // A widget wider than the window starts one continuation row and is drawn there,
    // overflowing (it does not wrap again from the indent); the next one starts another.
    ui = tb.ui(100, -1, -1, false, 0);
    _ = ui.chip("1", false);
    _ = ui.chip("1", false);
    _ = ui.button("a long label", false);
    _ = ui.button("another long one", false);
    try testing.expectEqual(4, tb.count());
    try testing.expectEqual([2]f32{ 76, 38 }, [2]f32{ tb.rect(2)[0], tb.rect(2)[1] });
    try testing.expectEqual([2]f32{ 76, 66 }, [2]f32{ tb.rect(3)[0], tb.rect(3)[1] });
    // At the left edge nothing wraps, however wide.
    ui = tb.ui(50, -1, -1, false, 0);
    _ = ui.button("a long label", false);
    try testing.expectEqual([2]f32{ 12, 10 }, [2]f32{ tb.rect(0)[0], tb.rect(0)[1] });
}

test "a button is clicked when the pointer is inside it as the button goes down" {
    var tb: TestBatch = .{};
    // The button "ab" spans x 12 to 46, y 10 to 34 (right and bottom edges excluded).
    const cases = [_]struct { x: f32, y: f32, clicked: bool, want: bool }{
        .{ .x = 12, .y = 10, .clicked = true, .want = true },
        .{ .x = 45.9, .y = 33.9, .clicked = true, .want = true },
        .{ .x = 46, .y = 20, .clicked = true, .want = false },
        .{ .x = 20, .y = 34, .clicked = true, .want = false },
        .{ .x = 11.9, .y = 20, .clicked = true, .want = false },
        .{ .x = 20, .y = 20, .clicked = false, .want = false },
    };
    for (cases) |c| {
        var ui = tb.ui(800, c.x, c.y, c.clicked, 0);
        try testing.expectEqual(c.want, ui.button("ab", false));
    }
    // Only the button under the pointer reports the click.
    var ui = tb.ui(800, 60, 20, true, 0);
    try testing.expect(!ui.button("ab", false));
    try testing.expect(ui.button("cd", false));
    try testing.expect(!ui.chip("1", false));
}

test "a heading: a triangle, a space and its label on a bar as wide as a button with that text" {
    var tb: TestBatch = .{};
    // "▸ ab" is 4 characters: 32 + 18 wide, a line plus 8 high.
    var ui = tb.ui(800, 20, 20, true, 0);
    try testing.expect(ui.heading("ab", false));
    try testing.expectEqual([4]f32{ 12, 10, 50, 24 }, tb.rect(0));
    try testing.expectEqual(68, ui.x);
    // Open, the same size; only the heading under the pointer reports the click.
    ui = tb.ui(800, 80, 20, true, 0);
    try testing.expect(!ui.heading("ab", true));
    try testing.expect(ui.heading("cd", true));
    try testing.expectEqual([4]f32{ 68, 10, 50, 24 }, tb.rect(1));
    // Not clicked: false, hovered or not.
    ui = tb.ui(800, 20, 20, false, 0);
    try testing.expect(!ui.heading("ab", true));
}

test "a stepper steps on its buttons and on the wheel over it" {
    var tb: TestBatch = .{};
    // "gain" text 12..44 (x then 52), "-" 52..78, value 84..124, "+" 130..156, then x = 172.
    const Case = struct { x: f32, y: f32, clicked: bool, wheel: f32, want: i32 };
    const cases = [_]Case{
        .{ .x = 60, .y = 20, .clicked = true, .wheel = 0, .want = -1 },
        .{ .x = 140, .y = 20, .clicked = true, .wheel = 0, .want = 1 },
        .{ .x = 100, .y = 20, .clicked = true, .wheel = 0, .want = 0 },
        .{ .x = 60, .y = 20, .clicked = false, .wheel = 0, .want = 0 },
        // The wheel anywhere over it, label included: up (negative) steps up.
        .{ .x = 20, .y = 20, .clicked = false, .wheel = -15, .want = 1 },
        .{ .x = 100, .y = 20, .clicked = false, .wheel = 15, .want = -1 },
        .{ .x = 300, .y = 20, .clicked = false, .wheel = -15, .want = 0 },
        .{ .x = 100, .y = 40, .clicked = false, .wheel = -15, .want = 0 },
    };
    for (cases) |c| {
        var ui = tb.ui(800, c.x, c.y, c.clicked, c.wheel);
        try testing.expectEqual(c.want, ui.stepper("gain", "1.0", 40));
        try testing.expectEqual(172, ui.x);
        try testing.expectEqual([4]f32{ 52, 10, 26, 24 }, tb.rect(0));
        try testing.expectEqual([4]f32{ 130, 10, 26, 24 }, tb.rect(1));
    }
    // A stepper that does not fit moves to the continuation row as a whole.
    var ui = tb.ui(300, -1, -1, false, 0);
    // It needs 150 (label 40, buttons 26 + 26, value 40, gaps 18) and must end by 292.
    ui.column(100);
    ui.space(40); // x = 152: 152 + 150 > 292
    _ = ui.stepper("gain", "1.0", 40);
    try testing.expectEqual([4]f32{ 76 + 40, 38, 26, 24 }, tb.rect(0));
    try testing.expectEqual([4]f32{ 76 + 118, 38, 26, 24 }, tb.rect(1));
}

test "a text too long for its row is broken between words onto continuation rows" {
    var tb: TestBatch = .{};
    // 200 wide: text must end by x = 192; 8 pixels a character.
    var ui = tb.ui(200, -1, -1, false, 0);
    // 24 characters (192 px) from x 12: "aaaa bbbb cccc dddd" (152) fits, "eeee" goes on.
    ui.text("aaaa bbbb cccc dddd eeee", theme.text_dim);
    try testing.expectEqual(38, ui.y);
    try testing.expectEqual(76 + 32 + 8, ui.x);
    // One that fits is not broken.
    ui = tb.ui(200, -1, -1, false, 0);
    ui.text("aaaa bbbb", theme.text_dim);
    try testing.expectEqual(10, ui.y);
    try testing.expectEqual(12 + 72 + 8, ui.x);
    // A word longer than a row runs over, on its own row, and does not loop.
    ui = tb.ui(200, -1, -1, false, 0);
    ui.text("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", theme.text_dim);
    try testing.expectEqual(10, ui.y);
    ui.text("bb", theme.text_dim);
    try testing.expectEqual(38, ui.y); // the next text wraps, as a widget would
}
