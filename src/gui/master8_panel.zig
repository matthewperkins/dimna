//! The Master-8 section of the patch display's column, under the Amplifier: the box as
//! it was last read (master8_poll.zig), when the config has a `[master8]` table.
//!
//! Folded, one line: the channels that are wired (the config's `ext1`, `outN`), each in
//! short, or every channel that is not OFF when the config says nothing of the wiring.
//! Open: a row for each channel that is not OFF or is wired, the rest in one row of
//! numbers; the links; what drives EXT 1 and 2; when it was read, and "read again".
//!
//! A channel's number opens its settings under its row: its mode (OFF, TRIG or TRAIN:
//! master8.zig's `settable_modes`) and its duration, delay, interval and pulses, each
//! with `-` and `+` (a 1-2-5 step) or typed (a click on the value: `2.5ms`, `500us`,
//! `1s`, or a number of ms). A press sends nothing: it makes one change pending, shown
//! on a line right under the section's heading, open or folded:
//!
//!   ch1 duration: was 1 ms, will be 2 ms      Apply  Enter     discard  Esc
//!
//! Apply (or Enter) asks the poller's thread to send it; discard (or Esc) lets it go.
//! Apply sends only the change whose line was drawn whole inside the window in the last
//! frame: a change pending out of sight is never sent (`apply`). The poller reads the
//! channel and the links afresh, refuses a change if the channel is no longer what the
//! window showed, or if the manual's limits would be broken, sends the keys once and
//! reads the channel back; this section then says what came of it. A difference is
//! said, and nothing is sent again.
//!
//! While a protocol runs, a channel that may be part of it is not changed: one that is
//! wired, or linked to one that is, by the box's internal links; with a config that says
//! nothing of the wiring, every channel.

const std = @import("std");
const dimna = @import("dimna");
const font = @import("font.zig");
const theme = @import("theme.zig");
const ui_mod = @import("ui.zig");
const Input = @import("window.zig").Input;
const m8 = dimna.master8;
const m8_poll = dimna.master8_poll;
const m8_config = dimna.master8_config;
const Colour = font.Colour;
const log = std.log.scoped(.master8);

pub const Box = [4]f32;
pub const Fold = enum { auto, open, closed };

/// What the patch display says of the column each frame.
pub const Frame = struct {
    /// The section may be open: folded by itself (`auto_open`), or opened by hand.
    auto_open: bool = true,
    open_ok: bool = true,
    /// The one line that says there is no box may be shown.
    line_ok: bool = true,
    /// A refusal may be said in full (else in a short line, the rest in the log).
    long_ok: bool = true,
    /// The window's height: what is drawn below it is not seen.
    frame_h: f32,
    /// The pass that acts on the pointer (the others only lay the column out).
    live: bool = true,
    /// A protocol runs.
    running: bool = false,
};

/// The fields as their steppers are laid out.
const fields = [_]m8.Field{ .duration, .delay, .interval, .pulses };

/// The 1-2-5 steps of a time, ns: 50 µs to 100 s.
const time_steps = blk: {
    var t: [20]u64 = undefined;
    var k: usize = 0;
    var decade: u64 = 10_000;
    while (k < t.len) : (decade *= 10) {
        for ([_]u64{ 1, 2, 5 }) |f| {
            if (k == t.len) break;
            if (decade * f >= 50_000) {
                t[k] = decade * f;
                k += 1;
            }
        }
    }
    break :blk t;
};
const count_steps = [_]u32{ 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000, 50000 };

pub const Panel = struct {
    /// The config's table; null: there is none, and nothing is drawn.
    config: ?m8_config.Config = null,
    snap: m8_poll.Snapshot = .{},
    /// The poller, through which reads and sets are asked. Null: none.
    gate: ?*m8_poll.Poller = null,
    fold: Fold = .auto,
    shown: bool = false,
    /// The channel whose settings are open, 1 to 8.
    selected: ?u8 = null,
    pending: ?m8.Change = null,
    /// The channel as it was shown when the change was made pending: the "was".
    pending_was: m8.ChannelState = .{},
    /// The pending change whose line was drawn whole inside the window in the last frame.
    visible: ?m8.Change = null,
    typing: ?m8.Field = null,
    typed_buf: [12]u8 = undefined,
    typed_len: usize = 0,
    /// A read or a set has been asked and not yet answered.
    waiting: bool = false,
    message_buf: [320]u8 = undefined,
    message_len: usize = 0,
    message_bad: bool = false,
    /// A script may press Apply (main.zig: the fake box, or the rig's check).
    script_ok: bool = false,
    script_stopped: bool = false,
    running: bool = false,

    heading_box: Box = @splat(0),
    row_boxes: [8]Box = @splat(@splat(0)),
    mode_boxes: [3]Box = @splat(@splat(0)),
    step_boxes: [4][2]Box = @splat(@splat(@splat(0))),
    value_boxes: [4]Box = @splat(@splat(0)),
    apply_box: Box = @splat(0),
    discard_box: Box = @splat(0),
    reread_box: Box = @splat(0),
    pending_box: Box = @splat(0),

    pub fn setSnapshot(self: *Panel, snap: *const m8_poll.Snapshot) void {
        self.snap = snap.*;
    }

    fn say(self: *Panel, bad: bool, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.message_buf);
        w.print(fmt, args) catch {};
        self.message_len = w.buffered().len;
        self.message_bad = bad;
        // In full in the log, for when the column has room only for a short line.
        if (bad) log.warn("{s}", .{self.message()});
    }

    pub fn message(self: *const Panel) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    /// Each turn: the answer to a read or a set asked, when it has come.
    pub fn poll(self: *Panel) void {
        const g = self.gate orelse return;
        if (!self.waiting) return;
        const a = g.takeAnswer() orelse return;
        self.waiting = false;
        self.say(!a.ok, "{s}{s}", .{ if (a.ok and a.sent) "set: " else "", a.text() });
        var seen: u32 = 0;
        _ = g.read(&self.snap, &seen);
        if (self.script_ok and !a.ok) self.script_stopped = true;
    }

    /// Whether channel `ch` may be part of what a protocol plays: wired, or linked (either
    /// way, through any number of links) to a channel that is. Every channel when the
    /// config says nothing of the wiring.
    pub fn inUse(self: *const Panel, ch: u8) bool {
        const cfg = self.config orelse return true;
        if (!cfg.wiringSaid()) return true;
        var used: [8]bool = undefined;
        for (&used, 0..) |*u, i| u.* = cfg.out[i].len > 0 or (i < 2 and cfg.ext[i].len > 0);
        const links = &self.snap.paradigm.links;
        for (0..8) |_| {
            for (0..8) |a| for (0..8) |b| {
                if (links[a][b] != .none and (used[a] or used[b])) {
                    used[a] = true;
                    used[b] = true;
                }
            };
        }
        return used[ch - 1];
    }

    /// Why channel `ch` cannot be changed now; null: it can.
    pub fn setRefusal(self: *const Panel, ch: u8) ?[]const u8 {
        if (self.gate == null or self.config == null) return "no Master-8 is read: nothing can be set";
        if (!self.snap.answering()) return "the Master-8 is not answering: nothing can be set";
        if (self.waiting) return "the Master-8 has not answered the last request yet";
        if (self.running and self.inUse(ch)) return if (self.config.?.wiringSaid())
            "a protocol runs, and this channel is wired (or linked to one that is): stop it first"
        else
            "a protocol runs, and the config does not say what is wired to the box: stop it first";
        return null;
    }

    /// The change made pending: what Apply would send. One that the channel already has
    /// is none. Checked against the manual's limits now (and again before it is sent).
    pub fn pend(self: *Panel, c: m8.Change) void {
        self.typing = null;
        if (c.channel < 1 or c.channel > 8) return;
        if (self.setRefusal(c.channel)) |why| return self.say(true, "{s}", .{why});
        const st = self.snap.paradigm.channels[c.channel - 1];
        if (c.field == .mode and !m8.modeSettable(c.mode)) return self.say(true, "{s} is not a mode set from here (OFF, TRIG and TRAIN are)", .{m8.modeName(c.mode)});
        _ = c.keys() catch return self.say(true, "not a value the box holds exactly, or out of its range: nothing is pending", .{});
        if (m8.fieldEql(st, m8.applied(st, c), c.field)) {
            self.pending = null;
            self.message_len = 0;
            return;
        }
        if (m8.wouldViolate(st, self.snap.paradigm.links, c)) |v| return self.say(true, "{s} (the box would show {c}{d} Err): nothing is pending", .{ v.what, v.letter, c.channel });
        self.pending = c;
        self.pending_was = st;
        self.visible = null;
        self.message_len = 0;
    }

    pub fn discard(self: *Panel) void {
        self.pending = null;
        self.typing = null;
        self.visible = null;
        self.message_len = 0;
    }

    /// Apply: the pending change, if its line was in the window in the last frame, goes
    /// to the poller's thread, which checks, sends and reads back. The one place a
    /// setting of the Master-8 is asked to change.
    pub fn apply(self: *Panel) void {
        const c = self.pending orelse return;
        if (self.visible == null or !std.meta.eql(self.visible.?, c))
            return self.say(true, "the change pending is not in the window: nothing was sent (make the window taller, or let it go with Esc)", .{});
        if (self.setRefusal(c.channel)) |why| {
            self.pending = null;
            return self.say(true, "{s}", .{why});
        }
        const g = self.gate.?;
        if (!g.submit(.{ .set = .{ .change = c, .shown = self.pending_was } })) return self.say(true, "the Master-8 has not answered the last request yet: nothing was sent", .{});
        self.pending = null;
        self.visible = null;
        self.waiting = true;
        self.say(false, "sending to the Master-8 ...", .{});
        self.poll();
    }

    /// "read again": the whole paradigm, `H A E`.
    pub fn reread(self: *Panel) void {
        const g = self.gate orelse return;
        if (!g.submit(.reread)) return self.say(true, "the Master-8 has not answered the last request yet", .{});
        self.waiting = true;
        self.say(false, "reading the Master-8 ...", .{});
        self.poll();
    }

    /// One step of a field's value from the pending one, or else from what the box has.
    pub fn step(self: *Panel, ch: u8, field: m8.Field, by: i32) void {
        const st = self.snap.paradigm.channels[ch - 1];
        var base = st;
        if (self.pending) |p| if (p.channel == ch and p.field == field) {
            base = m8.applied(st, p);
        };
        var c: m8.Change = .{ .channel = ch, .field = field };
        if (field == .pulses) {
            const now: u64 = if (base.params.m) |q| q.toCount() orelse 1 else 10;
            c.count = if (by > 0) for (count_steps) |v| {
                if (v > now) break v;
            } else count_steps[count_steps.len - 1] else blk: {
                var best: u32 = count_steps[0];
                for (count_steps) |v| if (v < now) {
                    best = v;
                };
                break :blk best;
            };
        } else {
            const q = base.params.get(paramOf(field).?);
            const now: u64 = if (q) |x| x.toNanoseconds() orelse std.time.ns_per_ms else switch (field) {
                .interval => 100 * std.time.ns_per_ms,
                else => std.time.ns_per_ms,
            };
            c.ns = if (q == null) now else if (by > 0) for (time_steps) |v| {
                if (v > now) break v;
            } else time_steps[time_steps.len - 1] else blk: {
                var best: u64 = time_steps[0];
                for (time_steps) |v| if (v < now) {
                    best = v;
                };
                break :blk best;
            };
        }
        self.pend(c);
    }

    pub fn startTyping(self: *Panel, field: m8.Field) void {
        const ch = self.selected orelse return;
        if (self.setRefusal(ch)) |why| return self.say(true, "{s}", .{why});
        self.typing = field;
        self.typed_len = 0;
    }

    /// Enter and Esc while a change is pending or a value is typed, and what is typed.
    /// Enter sends a pending change (or makes a typed one pending); Esc lets it go.
    /// Called before the display's keys.
    pub fn takeKeys(self: *Panel, in: *Input) void {
        if (self.typing == null and self.pending == null) return;
        var enter = false;
        var esc = false;
        var kept: usize = 0;
        for (in.keys[0..in.num_keys]) |k| {
            if (k.isNamed(.enter)) {
                enter = true;
            } else if (k.isNamed(.escape)) {
                esc = true;
            } else if (self.typing != null and k.isNamed(.backspace)) {
                self.typed_len -|= 1;
            } else if (self.typing == null) {
                in.keys[kept] = k;
                kept += 1;
            }
        }
        in.num_keys = kept;
        if (self.typing != null) {
            for (in.text[0..in.text_len]) |ch| {
                const ok = (ch >= '0' and ch <= '9') or ch == '.' or ch == 'u' or ch == 'm' or ch == 's' or ch == ' ';
                if (ok and self.typed_len < self.typed_buf.len) {
                    self.typed_buf[self.typed_len] = ch;
                    self.typed_len += 1;
                }
            }
            in.text_len = 0;
        }
        if (esc) return self.discard();
        if (!enter) return;
        if (self.typing) |field| {
            self.typing = null;
            const ch = self.selected orelse return;
            const c = typedChange(ch, field, self.typed_buf[0..self.typed_len]) orelse
                return self.say(true, "not a value: a time is typed as 2ms, 500us or 1.5s (a number alone is ms); pulses as a whole number", .{});
            // Typed and Enter: pending; one more Enter (or Apply) sends it.
            return self.pend(c);
        }
        self.apply();
    }

    /// A script's step: `m8=1:duration:2ms` makes a change pending, as the buttons do;
    /// `m8=apply` presses Apply (in a later frame, so that its line has been drawn);
    /// `m8=read` presses "read again". Applying only with the fake box, or in a run for
    /// the rig's check (DIMNA_RIG_CHECK_MASTER8_SET=1; main.zig).
    pub fn script(self: *Panel, what: []const u8) void {
        if (std.mem.eql(u8, what, "read")) return self.reread();
        if (std.mem.eql(u8, what, "apply")) {
            if (self.script_stopped) {
                log.warn("script: a set before did not go as asked, so this one is not sent", .{});
                return self.say(true, "the script's sets stopped after one that did not go as asked: nothing was sent", .{});
            }
            if (!self.script_ok) {
                log.warn("a script may set the Master-8 only when it is the fake one (DIMNA_TEST_MASTER8=fake): nothing was sent", .{});
                return self.say(true, "a script may not set a real Master-8: nothing was sent", .{});
            }
            if (self.pending == null) {
                log.warn("script: m8=apply with nothing pending", .{});
                self.script_stopped = true;
                return;
            }
            self.apply();
            if (self.message_bad) self.script_stopped = true;
            log.info("script: Master-8: {s}", .{self.message()});
            return;
        }
        var parts = std.mem.splitScalar(u8, what, ':');
        const ch = std.fmt.parseInt(u8, parts.first(), 10) catch 0;
        const name = parts.next() orelse "";
        const val = parts.rest();
        if (ch < 1 or ch > 8) return log.err("script: '{s}' is not a change of the Master-8 (m8=CH:FIELD:VALUE)", .{what});
        self.selected = ch;
        const c: ?m8.Change = if (std.mem.eql(u8, name, "mode"))
            (if (m8.modeFromName(val)) |m| m8.Change{ .channel = ch, .field = .mode, .mode = m } else null)
        else if (std.meta.stringToEnum(m8.Field, name)) |f| typedChange(ch, f, val) else null;
        if (c) |change| self.pend(change) else log.err("script: '{s}' is not a change of the Master-8 (m8=CH:FIELD:VALUE)", .{what});
        if (self.message_bad) {
            log.warn("script: Master-8: {s}", .{self.message()});
            self.script_stopped = true;
        }
    }

    // --- drawing --------------------------------------------------------------------------

    /// The section, from `ui`'s row on. Nothing with no `[master8]` table.
    pub fn draw(self: *Panel, ui: *ui_mod.Ui, batch: *font.Batch, x0: f32, right: f32, line_h: f32, f: Frame) void {
        if (f.live) self.running = f.running;
        self.heading_box = @splat(0);
        self.row_boxes = @splat(@splat(0));
        self.mode_boxes = @splat(@splat(0));
        self.step_boxes = @splat(@splat(@splat(0)));
        self.value_boxes = @splat(@splat(0));
        self.apply_box = @splat(0);
        self.discard_box = @splat(0);
        self.reread_box = @splat(0);
        self.pending_box = @splat(0);
        if (f.live) self.visible = null;
        if (self.config == null) return;
        var text: [400]u8 = undefined;
        const s = &self.snap;
        const before_rule = batch.len;
        batch.rect(x0 + 12, ui.y, right - x0 - 24, 1, theme.rule);
        ui.y += 10;
        ui.x = ui.left;
        ui.indent = 0;
        const can_open = s.has_state and (s.link == .answering or s.link == .lost);
        if (!can_open) {
            if (s.link != .lost and !f.line_ok and self.pending == null) {
                ui.y -= 10;
                batch.len = before_rule;
                return;
            }
            ui.y -= 6;
            // One line, each of whose forms names the box: "no Master-8 at ...: ...".
            var none: [200]u8 = undefined;
            const line = s.statusLine(&none, .screen);
            _ = ui.textAt(ui.left, ui.y, if (batch.font.width(line) <= ui.width - 8 - ui.left) line else switch (s.link) {
                .lost => "Master-8 not answering",
                else => "no Master-8",
            }, if (s.link == .lost) theme.text_warn else theme.text_dim);
            ui.y += line_h + 4;
            ui.x = ui.left;
            return;
        }
        self.shown = switch (self.fold) {
            .auto => f.auto_open,
            .open => f.open_ok,
            .closed => false,
        };
        self.heading_box = .{ ui.x, ui.y, @round(batch.font.width("\u{25BE} Master-8")) + 18, line_h + 8 };
        if (ui.heading("Master-8", self.shown) and f.live) self.fold = if (self.shown) .closed else .open;
        ui.indent = self.heading_box[2] + 6;
        if (s.link == .lost) {
            ui.text(std.fmt.bufPrint(&text, "not answering since {s}{s}", .{ &s.lost_at, if (self.shown) ": as last read" else "" }) catch "", theme.text_warn);
        } else if (self.shown) {
            ui.text(std.fmt.bufPrint(&text, "paradigm {d}, read at {s}", .{ s.paradigm.number, &s.read_at }) catch "", theme.text_dim);
        } else {
            ui.text(self.foldedLine(&text), theme.text_bright);
        }
        ui.newline();
        ui.indent = 0;

        // The change pending: here, under the heading, open or folded.
        if (self.pending) |c| {
            var v: [2][32]u8 = undefined;
            const line = std.fmt.bufPrint(&text, "ch{d} {s}: was {s}, will be {s}", .{ c.channel, c.field.name(), m8.valueText(&v[0], &self.pending_was, c.field, .screen), m8.changeText(&v[1], c, .screen) }) catch "";
            const y0 = ui.y;
            ui.x = ui.left;
            ui.indent = 12;
            ui.text(line, theme.text_warn);
            ui.fit(ui.buttonWidth("Apply   Enter"));
            self.apply_box = .{ ui.x, ui.y, ui.buttonWidth("Apply   Enter"), line_h + 8 };
            const pressed_apply = ui.button("Apply   Enter", true);
            ui.fit(ui.buttonWidth("discard   Esc"));
            self.discard_box = .{ ui.x, ui.y, ui.buttonWidth("discard   Esc"), line_h + 8 };
            const pressed_discard = ui.button("discard   Esc", false);
            ui.newline();
            ui.indent = 0;
            self.pending_box = .{ ui.left, y0, right - ui.left, ui.y - y0 };
            // Seen whole: below the window's top bar and above its bottom edge.
            if (f.live and ui.y <= f.frame_h + 0.5) self.visible = c;
            if (f.live and pressed_apply) self.apply() else if (f.live and pressed_discard) self.discard();
        }
        if (self.waiting) {
            ui.text(self.message(), theme.text_dim);
            ui.newline();
        } else if (self.message_len > 0) {
            const long = self.message();
            ui.text(if (f.long_ok or !self.message_bad) long else "not done: why is in the log", if (self.message_bad) theme.text_warn else theme.text_bright);
            ui.newline();
        }
        if (!self.shown) return;
        self.drawChannels(ui, batch, line_h, f);
        ui.indent = 0;
        ui.y += 4;
    }

    /// Folded: the wired channels in short ("1 TRIG 1 ms to ADC 2"), or, with no wiring in
    /// the config, every channel that is not OFF.
    fn foldedLine(self: *const Panel, buf: []u8) []const u8 {
        const cfg = &self.config.?;
        if (!cfg.wiringSaid()) return m8.summary(buf, &self.snap.paradigm, .screen);
        var w: std.Io.Writer = .fixed(buf);
        var v: [96]u8 = undefined;
        var n: usize = 0;
        var others: usize = 0;
        for (&self.snap.paradigm.channels, 1..) |*st, ch| {
            const out = cfg.out[ch - 1].get();
            const ext = if (ch <= 2) cfg.ext[ch - 1].get() else "";
            if (out.len == 0 and ext.len == 0) {
                others += 1;
                continue;
            }
            w.print("{s}{d} {s}", .{ if (n > 0) " \u{B7} " else "", ch, m8.channelSummary(&v, st, .screen) }) catch {};
            if (out.len > 0) w.print(" to {s}", .{out}) catch {};
            n += 1;
        }
        if (others > 0) w.print("{s}{d} not wired", .{ if (n > 0) " \u{B7} " else "", others }) catch {};
        return w.buffered();
    }

    fn drawChannels(self: *Panel, ui: *ui_mod.Ui, batch: *font.Batch, line_h: f32, f: Frame) void {
        const cfg = &self.config.?;
        const p = &self.snap.paradigm;
        var text: [300]u8 = undefined;
        var v: [96]u8 = undefined;
        const colour: Colour = if (self.snap.link == .answering) theme.text_bright else theme.text_dim;
        var off_list: [8]u8 = undefined;
        var n_off: usize = 0;
        for (&p.channels, 1..) |*st, ch_us| {
            const ch: u8 = @intCast(ch_us);
            const out = cfg.out[ch - 1].get();
            const ext = if (ch <= 2) cfg.ext[ch - 1].get() else "";
            if (st.mode == .off and out.len == 0 and ext.len == 0 and self.selected != ch) {
                off_list[n_off] = ch;
                n_off += 1;
                continue;
            }
            ui.x = ui.left;
            self.row_boxes[ch - 1] = .{ ui.x, ui.y, 30, line_h + 8 };
            var label: [2]u8 = .{ '0' + ch, 0 };
            if (ui.chip(label[0..1], self.selected == ch) and f.live) self.select(ch);
            ui.indent = 36;
            ui.text(m8.channelSummary(&v, st, .screen), if (st.mode == .off) theme.text_dim else colour);
            var w: std.Io.Writer = .fixed(&text);
            if (ext.len > 0) w.print("from {s} (EXT {d})", .{ ext, ch }) catch {};
            if (out.len > 0) w.print("{s}to {s}", .{ if (ext.len > 0) ", " else "", out }) catch {};
            if (w.buffered().len > 0) ui.text(w.buffered(), theme.text_dim);
            ui.newline();
            ui.indent = 0;
            if (self.selected == ch) self.drawEditor(ui, batch, line_h, ch, f);
        }
        if (n_off > 0) {
            ui.x = ui.left;
            for (off_list[0..n_off]) |ch| {
                self.row_boxes[ch - 1] = .{ ui.x, ui.y, 30, line_h + 8 };
                var label: [2]u8 = .{ '0' + ch, 0 };
                if (ui.chip(label[0..1], false) and f.live) self.select(ch);
            }
            ui.text(if (n_off == 1) "OFF" else "OFF, not wired", theme.text_dim);
            ui.newline();
        }
        // The links, and when it was read.
        ui.x = ui.left;
        var lw: std.Io.Writer = .fixed(&text);
        var i: usize = 0;
        var lb: [48]u8 = undefined;
        while (m8.linkText(&lb, &p.links, i)) |t| : (i += 1) lw.print("{s}{s}", .{ if (i > 0) ", " else "links ", t }) catch {};
        if (i == 0) lw.writeAll("no links") catch {};
        ui.text(lw.buffered(), theme.text_dim);
        ui.fit(ui.buttonWidth("read again"));
        self.reread_box = .{ ui.x, ui.y, ui.buttonWidth("read again"), line_h + 8 };
        if (self.snap.link == .answering and !self.waiting) {
            if (ui.button("read again", false) and f.live) self.reread();
        } else ui.buttonOff("read again");
        ui.newline();
    }

    fn select(self: *Panel, ch: u8) void {
        self.selected = if (self.selected == ch) null else ch;
        self.typing = null;
    }

    /// The settings of channel `ch`: its mode, and a stepper for each value.
    fn drawEditor(self: *Panel, ui: *ui_mod.Ui, batch: *font.Batch, line_h: f32, ch: u8, f: Frame) void {
        const st = &self.snap.paradigm.channels[ch - 1];
        var v: [32]u8 = undefined;
        var text: [64]u8 = undefined;
        const refusal = self.setRefusal(ch);
        ui.x = ui.left + 36;
        ui.indent = 36;
        _ = ui.textAt(ui.x, ui.y + 4, "mode", theme.text_dim);
        const label_w = @round(batch.font.width("interval")) + 12;
        ui.x = ui.left + 36 + label_w;
        for (m8.settable_modes, 0..) |m, k| {
            self.mode_boxes[k] = .{ ui.x, ui.y, ui.buttonWidth(m8.modeName(m)), line_h + 8 };
            const pend_mode = if (self.pending) |p| p.channel == ch and p.field == .mode and p.mode == m else false;
            if (refusal != null) {
                ui.buttonOff(m8.modeName(m));
            } else if (ui.button(m8.modeName(m), st.mode == m or pend_mode) and f.live) {
                self.pend(.{ .channel = ch, .field = .mode, .mode = m });
            }
        }
        if (!m8.modeSettable(st.mode)) ui.text(std.fmt.bufPrint(&text, "now {s}", .{m8.modeName(st.mode)}) catch "", theme.text_warn);
        ui.newline();
        const value_w = @round(batch.font.width("1000 ms_")) + 8;
        const btn = ui.buttonWidth("+");
        const one = 36 + label_w + 2 * (btn + ui_mod.Ui.button_gap) + value_w + 18;
        const two_a_row = ui.left + 2 * one <= ui.width - 8;
        for (fields, 0..) |field, k| {
            if (!two_a_row or k % 2 == 0) ui.x = ui.left + 36 else ui.x = ui.left + one;
            const x_label = ui.x;
            _ = ui.textAt(x_label, ui.y + 4, field.name(), theme.text_dim);
            ui.x = x_label + label_w;
            const pending: ?m8.Change = if (self.pending) |p| (if (p.channel == ch and p.field == field) p else null) else null;
            var shown = m8.valueText(&v, st, field, .screen);
            if (pending) |p| shown = m8.changeText(&v, p, .screen);
            self.step_boxes[k][0] = .{ ui.x, ui.y, btn, line_h + 8 };
            var by: i32 = 0;
            if (refusal != null) ui.buttonOff("-") else if (ui.button("-", false)) by = -1;
            self.value_boxes[k] = .{ ui.x, ui.y, value_w, line_h + 8 };
            if (self.typing == field) {
                ui.fill(ui.x, ui.y, value_w, line_h + 8, theme.button_on);
                ui.value_colour = theme.text_bright;
                ui.value(std.fmt.bufPrint(&text, "{s}_", .{self.typed_buf[0..self.typed_len]}) catch "", value_w);
            } else {
                if (f.live and refusal == null and ui.clicked and inBox(self.value_boxes[k], .{ ui.mouse_x, ui.mouse_y })) self.startTyping(field);
                ui.value_colour = if (pending != null) theme.text_warn else if (m8.fieldMatters(st.mode, field)) null else theme.text_dim;
                ui.value(shown, value_w);
            }
            ui.value_colour = null;
            self.step_boxes[k][1] = .{ ui.x, ui.y, btn, line_h + 8 };
            if (refusal != null) ui.buttonOff("+") else if (ui.button("+", false)) by = 1;
            if (by != 0 and f.live) self.step(ch, field, by);
            if (!two_a_row or k % 2 == 1) ui.newline();
        }
        if (refusal) |why| {
            ui.x = ui.left + 36;
            ui.text(if (f.long_ok) why else "not changed now: see why above", theme.text_dim);
            ui.newline();
        }
        ui.indent = 0;
    }
};

fn paramOf(f: m8.Field) ?m8.protocol.Param {
    return switch (f) {
        .mode => null,
        .duration => .duration,
        .delay => .delay,
        .interval => .interval,
        .pulses => .m,
    };
}

fn inBox(b: Box, at: [2]f32) bool {
    return at[0] >= b[0] and at[0] < b[0] + b[2] and at[1] >= b[1] and at[1] < b[1] + b[3];
}

/// A value typed for `field`: `2ms`, `500us`, `1.5s`, or a number alone (ms; pulses: a
/// count).
pub fn typedChange(ch: u8, field: m8.Field, typed: []const u8) ?m8.Change {
    const t = std.mem.trim(u8, typed, " ");
    if (t.len == 0) return null;
    var c: m8.Change = .{ .channel = ch, .field = field };
    if (field == .mode) return null;
    if (field == .pulses) {
        c.count = std.fmt.parseInt(u32, t, 10) catch return null;
        return c;
    }
    const last = t[t.len - 1];
    var buf: [24]u8 = undefined;
    const with_unit = if (last >= '0' and last <= '9' or last == '.') (std.fmt.bufPrint(&buf, "{s}ms", .{t}) catch return null) else t;
    c.ns = m8.protocol.parseTime(with_unit) catch return null;
    return c;
}

// --- tests -----------------------------------------------------------------------------------

const testing = std.testing;
const FakeBox = dimna.master8_fake.FakeBox;
const ManualClock = dimna.ced1401_fake.ManualClock;
const ns_per_ms = std.time.ns_per_ms;

test "typed values: with a unit, or ms alone; pulses a count" {
    try testing.expectEqual(2_500_000, typedChange(1, .duration, "2.5ms").?.ns);
    try testing.expectEqual(500_000, typedChange(1, .delay, "500us").?.ns);
    try testing.expectEqual(20_000_000, typedChange(1, .interval, "20").?.ns);
    try testing.expectEqual(1_500_000_000, typedChange(1, .interval, "1.5s").?.ns);
    try testing.expectEqual(400, typedChange(1, .pulses, "400").?.count);
    try testing.expectEqual(null, typedChange(1, .duration, "fast"));
    try testing.expectEqual(null, typedChange(1, .pulses, "4.5"));
}

test "the 1-2-5 steps of a time" {
    try testing.expectEqual(50_000, time_steps[0]);
    try testing.expectEqual(ns_per_ms, time_steps[4]);
    try testing.expectEqual(100 * std.time.ns_per_s, time_steps[time_steps.len - 1]);
}

/// The panel on a fake box, read and set through a poller with no thread (each ask is
/// answered at once). Also patch.zig's tests'.
pub const Rig = struct {
    clock: ManualClock = .{},
    fake: FakeBox = .{},
    poller: m8_poll.Poller = undefined,
    panel: Panel = .{},

    pub fn init(self: *Rig, cfg: m8_config.Config) void {
        self.fake.gpa = testing.allocator;
        self.fake.clock = self.clock.clock();
        self.poller = .init(cfg);
        self.poller.opener = self.fake.opener();
        self.poller.clock = self.clock.clock();
        self.poller.wall = struct {
            fn f(out: *[8]u8) void {
                out.* = "12:00:00".*;
            }
        }.f;
        _ = self.poller.step();
        self.panel.config = cfg;
        self.panel.gate = &self.poller;
        self.show();
    }
    pub fn deinit(self: *Rig) void {
        self.poller.stop();
        self.fake.deinit();
    }
    pub fn show(self: *Rig) void {
        var s: m8_poll.Snapshot = .{};
        var seen: u32 = 0;
        _ = self.poller.read(&s, &seen);
        self.panel.setSnapshot(&s);
    }
};

/// The rig's wiring: EXT 1 from the 1401's digital output 0, channel 1 to ADC 2.
pub fn rigConfig() m8_config.Config {
    var cfg = m8_config.Config.withPort("/dev/master8");
    const ext = "1401 digital output 0";
    @memcpy(cfg.ext[0].buf[0..ext.len], ext);
    cfg.ext[0].len = ext.len;
    @memcpy(cfg.out[0].buf[0..5], "ADC 2");
    cfg.out[0].len = 5;
    return cfg;
}

test "a change is pending until Apply; Apply sends it only once its line has been in the window" {
    var rig: Rig = .{};
    rig.init(rigConfig());
    defer rig.deinit();
    const p = &rig.panel;
    rig.fake.written_len = 0;
    p.selected = 1;
    p.step(1, .duration, 1);
    try testing.expectEqual(2 * ns_per_ms, p.pending.?.ns);
    // Not drawn yet: Apply (or Enter) sends nothing.
    p.apply();
    try testing.expect(p.message_bad);
    try testing.expectEqualStrings("the change pending is not in the window: nothing was sent (make the window taller, or let it go with Esc)", p.message());
    try testing.expectEqualStrings("", rig.fake.writtenText());
    try testing.expect(p.pending != null);
    // Drawn, but below the window's edge: still nothing.
    p.visible = null;
    p.apply();
    try testing.expectEqualStrings("", rig.fake.writtenText());
    // As the window draws it, inside: sent, read back.
    p.visible = p.pending;
    p.apply();
    try testing.expect(!p.message_bad);
    try testing.expectEqualStrings("set: ch1 duration 1 ms -> 2 ms", p.message());
    try testing.expectEqualStrings("H1EHXED12E3EH1E", rig.fake.writtenText());
    try testing.expectEqual(null, p.pending);
    try testing.expectEqual(@as(?u64, 2 * ns_per_ms), p.snap.paradigm.channels[0].params.duration.?.toNanoseconds());
}

test "the pending line is seen only when drawn whole inside the window's height" {
    var rig: Rig = .{};
    rig.init(rigConfig());
    defer rig.deinit();
    const p = &rig.panel;
    // A font made by hand, as ui.zig's tests make it: 8 pixels a character, lines of 16.
    var atlas: [1]u8 = .{0};
    const face: font.Font = .{ .atlas = &atlas, .px = 14, .ascent = 12, .line_height = 16, .glyphs = @splat(.{ .advance = 8 }) };
    var vertices: [4096]font.Vertex = undefined;
    var batch: font.Batch = .{ .font = &face, .vertices = &vertices };
    p.fold = .closed;
    p.step(1, .duration, 1);
    rig.fake.written_len = 0;
    for ([_]struct { h: f32, seen: bool }{ .{ .h = 40, .seen = false }, .{ .h = 2000, .seen = true }, .{ .h = 40, .seen = false } }) |t| {
        var ui = ui_mod.Ui.begin(&batch, 900, -1, -1, false, 0, false);
        p.draw(&ui, &batch, 0, 900, 16, .{ .frame_h = t.h });
        try testing.expectEqual(t.seen, p.visible != null);
    }
    // Last drawn below the window's edge: Apply sends nothing, and the change stays.
    p.apply();
    try testing.expectEqualStrings("", rig.fake.writtenText());
    try testing.expect(p.pending != null);
}

test "Esc lets a pending change go; Enter sends it; typed values become pending first" {
    var rig: Rig = .{};
    rig.init(rigConfig());
    defer rig.deinit();
    const p = &rig.panel;
    p.selected = 1;
    p.step(1, .duration, 1);
    var in: Input = .{};
    in.keys[0] = .{ .named = .escape };
    in.num_keys = 1;
    p.takeKeys(&in);
    try testing.expectEqual(null, p.pending);
    rig.fake.written_len = 0;
    // Typed: 5 ms (a number alone is ms), Enter makes it pending, Enter again sends it.
    p.startTyping(.duration);
    in = .{};
    @memcpy(in.text[0..1], "5");
    in.text_len = 1;
    in.keys[0] = .{ .named = .enter };
    in.num_keys = 1;
    p.takeKeys(&in);
    try testing.expectEqual(5 * ns_per_ms, p.pending.?.ns);
    try testing.expectEqualStrings("", rig.fake.writtenText());
    p.visible = p.pending;
    in = .{};
    in.keys[0] = .{ .named = .enter };
    in.num_keys = 1;
    p.takeKeys(&in);
    try testing.expectEqualStrings("set: ch1 duration 1 ms -> 5 ms", p.message());
}

test "refused: not answering, a protocol running on a wired channel (and its links), the manual's limits; nothing is sent" {
    var rig: Rig = .{};
    rig.init(rigConfig());
    defer rig.deinit();
    const p = &rig.panel;
    rig.fake.written_len = 0;
    p.running = true;
    // Channel 1 is wired; 5 and 6 are linked to each other but to nothing wired.
    try testing.expect(p.inUse(1));
    try testing.expect(!p.inUse(5) and !p.inUse(6) and !p.inUse(7));
    p.step(1, .duration, 1);
    try testing.expectEqual(null, p.pending);
    try testing.expectEqualStrings("a protocol runs, and this channel is wired (or linked to one that is): stop it first", p.message());
    // Channel 7, not wired, may be changed while it runs.
    p.pend(.{ .channel = 7, .field = .mode, .mode = .trig });
    try testing.expect(p.pending != null);
    p.discard();
    // A link from 7 to the wired channel 1 makes 7 part of it.
    rig.panel.snap.paradigm.links[6][0] = .active;
    try testing.expect(p.inUse(7));
    rig.panel.snap.paradigm.links[6][0] = .none;
    // With no wiring in the config, every channel.
    p.config = m8_config.Config.withPort("/dev/master8");
    try testing.expect(p.inUse(7));
    p.pend(.{ .channel = 7, .field = .mode, .mode = .trig });
    try testing.expectEqualStrings("a protocol runs, and the config does not say what is wired to the box: stop it first", p.message());
    p.running = false;
    // The manual's limits: channel 2 in TRAIN with 8 ms pulses, an interval of 8.05 ms.
    p.pend(.{ .channel = 2, .field = .interval, .ns = 8_050_000 });
    try testing.expectEqual(null, p.pending);
    try testing.expectEqualStrings("in TRAIN, interval must be more than duration + 59 \u{B5}s (the box would show T2 Err): nothing is pending", p.message());
    // FREE-RUN is not offered, and refused if asked.
    p.pend(.{ .channel = 1, .field = .mode, .mode = .free_run });
    try testing.expectEqualStrings("FREE-RUN is not a mode set from here (OFF, TRIG and TRAIN are)", p.message());
    // Not answering.
    rig.panel.snap.link = .lost;
    p.pend(.{ .channel = 7, .field = .mode, .mode = .trig });
    try testing.expectEqualStrings("the Master-8 is not answering: nothing can be set", p.message());
    try testing.expectEqualStrings("", rig.fake.writtenText());
}

test "a script pends, and applies only with the fake box (or the rig's check), in a later frame" {
    var rig: Rig = .{};
    rig.init(rigConfig());
    defer rig.deinit();
    const p = &rig.panel;
    rig.fake.written_len = 0;
    p.script("1:duration:2ms");
    try testing.expect(p.pending != null);
    p.script("apply");
    try testing.expectEqualStrings("a script may not set a real Master-8: nothing was sent", p.message());
    p.script_ok = true;
    p.script("apply");
    // Not drawn yet.
    try testing.expectEqualStrings("", rig.fake.writtenText());
    try testing.expect(p.script_stopped);
}
