//! The Master-8, on a thread of its own: found, read, and set at a press, without the
//! window or the acquisition thread ever waiting for it.
//!
//! What is sent, and when (master8.zig has the two allowed lists):
//! - On connecting (the port opened, at dimna's start, or again after it was lost): one
//!   `H A E`, the whole paradigm. Nothing else.
//! - At a press of "read again" in the window: `H A E`.
//! - At Apply in the window: `H c E` and `H X E` (the channel and the links, afresh), the
//!   one set, and `H c E` again (master8.zig's `setChannel`).
//! Nothing is sent on a timer: a read-back sent while someone types at the box's own
//! keys would land in the middle of what they type. That the port is still there is
//! looked at every two seconds without sending anything (its node).
//!
//! The window and a recording read `shared`, the last snapshot. Lines for events.tsv go
//! into `changes`, which the acquisition thread takes between two blocks and stamps.

const std = @import("std");
const m8 = @import("master8.zig");
const m8_config = @import("master8_config.zig");
const events = @import("events.zig");
const Published = @import("published.zig").Published;
const Atomic = std.atomic.Value;
const log = std.log.scoped(.master8);

const ns_per_ms = std.time.ns_per_ms;

pub const Link = enum(u8) {
    /// The config has no `[master8]` table.
    off,
    /// Not found (no port, or no answer) and never read in this run.
    absent,
    answering,
    /// Read before, and gone or silent now.
    lost,
};

pub const Why = enum(u8) {
    none,
    not_found,
    access_denied,
    busy,
    no_reply,
    unsupported,

    pub fn words(self: Why) []const u8 {
        return switch (self) {
            .none => "",
            .not_found => ": its port is not there",
            .access_denied => ": its port cannot be opened (the udev rule gives access)",
            .busy => ": another program has its port",
            .no_reply => ": its port is there and the box does not answer (switched off, another baud rate, or the rear switch on the other connector)",
            .unsupported => ": this build cannot open a serial port",
        };
    }
};

fn whyOf(e: m8.Error) Why {
    return switch (e) {
        error.NotFound, error.NoDevice => .not_found,
        error.AccessDenied => .access_denied,
        error.Busy => .busy,
        error.Unsupported => .unsupported,
        else => .no_reply,
    };
}

const blank_paradigm: m8.Paradigm = .{ .number = 0, .links = @splat(@splat(.none)), .channels = @splat(.{}) };

/// The box as last read. Plain data: published whole.
pub const Snapshot = struct {
    link: Link = .off,
    why: Why = .none,
    has_state: bool = false,
    paradigm: m8.Paradigm = blank_paradigm,
    /// Wall clock, hh:mm:ss, of the read the paradigm is from; and when it was lost.
    read_at: [8]u8 = "--:--:--".*,
    lost_at: [8]u8 = "--:--:--".*,
    reads: u32 = 0,
    sets: u32 = 0,

    pub fn answering(self: *const Snapshot) bool {
        return self.link == .answering and self.has_state;
    }

    /// One line on how things stand.
    pub fn statusLine(self: *const Snapshot, buf: []u8, style: m8.Style) []const u8 {
        return switch (self.link) {
            .off => "no Master-8",
            .absent => std.fmt.bufPrint(buf, "no Master-8{s}", .{self.why.words()}) catch "no Master-8",
            .lost => std.fmt.bufPrint(buf, "Master-8 not answering since {s}", .{&self.lost_at}) catch "",
            .answering => if (self.has_state) m8.summary(buf, &self.paradigm, style) else "Master-8 found: reading it",
        };
    }
};

/// What can be asked of the poller from another thread.
pub const Ask = union(enum) {
    /// `H A E` again.
    reread,
    /// One change, checked against the channel as the window showed it (`shown`).
    set: struct { change: m8.Change, shown: m8.ChannelState },
};

pub const Answer = struct {
    /// The read went through; or the set was sent and reads back as asked.
    ok: bool = false,
    /// A set: something was sent.
    sent: bool = false,
    text_buf: [300]u8 = undefined,
    text_len: usize = 0,

    pub fn text(self: *const Answer) []const u8 {
        return self.text_buf[0..self.text_len];
    }
    fn say(self: *Answer, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.text_buf);
        w.print(fmt, args) catch {};
        self.text_len = w.buffered().len;
    }
};

fn systemWall(out: *[8]u8) void {
    var buf: [40]u8 = undefined;
    const t = @import("record.zig").localTime(&buf);
    if (t.len >= 19) @memcpy(out, t[11..19]);
}

pub const Poller = struct {
    config: m8_config.Config,
    opener: ?m8.Opener = null,
    serial: m8.SerialOpener = .{},
    clock: m8.Clock = .system,
    wall: *const fn (out: *[8]u8) void = systemWall,
    /// How often an absent box is looked for, and a lost one; how often the port is
    /// looked at (its node) while the box answers.
    retry_ns: u64 = 2000 * ns_per_ms,
    /// After a look that opened the port and got no answer: a read-back is sent, so not
    /// as often.
    retry_silent_ns: u64 = 10_000 * ns_per_ms,
    watch_ns: u64 = 2000 * ns_per_ms,

    box: ?m8.Box = null,
    snap: Snapshot = .{},
    shared: Published(Snapshot) = .{},
    changes: events.EventQueue = .{},
    looked: Atomic(bool) = .init(false),
    stop_flag: Atomic(bool) = .init(false),
    thread: ?std.Thread = null,
    next_try_ns: i128 = 0,
    next_watch_ns: i128 = 0,
    ever: bool = false,
    said: Link = .off,
    said_why: Why = .none,
    said_late: bool = false,

    /// `ask`: 0 nothing, 1 asked, 3 being served, 2 answered.
    ask_state: Atomic(u8) = .init(0),
    ask_req: Ask = .reread,
    ask_ans: Answer = .{},

    pub fn init(config: m8_config.Config) Poller {
        var p: Poller = .{ .config = config };
        p.snap.link = .absent;
        return p;
    }

    /// `self` must stay where it is until `stop`.
    pub fn start(self: *Poller) !void {
        self.publish();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn stop(self: *Poller) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        self.closeBox();
    }

    pub fn read(self: *Poller, out: *Snapshot, seen: *u32) bool {
        return self.shared.read(out, seen);
    }

    /// Waits until the first look is over, at most `timeout_ms`. Not on the poller's
    /// thread.
    pub fn waitLooked(self: *Poller, timeout_ms: u32) bool {
        var waited: u32 = 0;
        while (!self.looked.load(.acquire) and waited < timeout_ms) : (waited += 10) self.clock.sleep(10 * ns_per_ms);
        return self.looked.load(.acquire);
    }

    fn run(self: *Poller) void {
        while (!self.stop_flag.load(.acquire)) {
            self.serveAsked();
            var wait = self.step();
            while (wait > 0 and !self.stop_flag.load(.acquire) and self.ask_state.load(.acquire) != 1) {
                const part = @min(wait, 20 * ns_per_ms);
                self.clock.sleep(part);
                wait -= part;
            }
        }
    }

    fn publish(self: *Poller) void {
        self.shared.publish(&self.snap);
    }

    fn event(self: *Poller, comptime fmt: []const u8, args: anytype) void {
        _ = self.changes.push(.init(0, "master8", fmt, args));
    }

    fn closeBox(self: *Poller) void {
        if (self.box) |*b| b.line.close();
        self.box = null;
    }

    /// One piece of work: a look for the box, or a look at its port. Returns how long to
    /// wait before the next, in ns.
    pub fn step(self: *Poller) u64 {
        defer self.looked.store(true, .release);
        const now = self.clock.now();
        if (self.box == null) {
            if (now < self.next_try_ns) return @intCast(@min(self.next_try_ns - now, 50 * ns_per_ms));
            self.connect() catch |e| {
                if (e == error.Cancelled) return 0;
                self.notThere(e);
                return 50 * ns_per_ms;
            };
            return 50 * ns_per_ms;
        }
        if (now >= self.next_watch_ns) {
            self.next_watch_ns = now + self.watch_ns;
            if (!self.box.?.line.alive()) self.lose(error.NoDevice);
        }
        return 50 * ns_per_ms;
    }

    fn connect(self: *Poller) m8.Error!void {
        const opener = self.opener orelse self.serial.opener();
        const line = try opener.open(self.config.port(), self.config.baud);
        var box: m8.Box = .{ .line = line, .clock = self.clock, .cancel = &self.stop_flag };
        // On connecting: read-backs only. One, the whole paradigm.
        const p = box.readParadigm() catch |e| {
            line.close();
            return e;
        };
        self.box = box;
        const again = self.ever;
        self.snap.link = .answering;
        self.snap.why = .none;
        log.info("Master-8 on {s}: paradigm {d}{s}", .{ self.config.port(), p.number, if (again) ", answering again" else "" });
        self.take(&p);
        if (again) self.event("answering again", .{});
        self.said = .answering;
    }

    fn notThere(self: *Poller, e: m8.Error) void {
        const why = whyOf(e);
        self.next_try_ns = self.clock.now() + if (why == .no_reply) self.retry_silent_ns else self.retry_ns;
        if (self.ever) {
            if (self.snap.link != .lost) self.lose(e);
            return;
        }
        self.snap.link = .absent;
        self.snap.why = why;
        self.said_late = true;
        if (self.said != .absent or self.said_why != why) {
            log.info("no Master-8 on {s}{s}; dimna runs without it and looks again every {d} s", .{ self.config.port(), why.words(), self.retry_ns / std.time.ns_per_s });
            self.said = .absent;
            self.said_why = why;
        }
        self.publish();
    }

    fn lose(self: *Poller, e: m8.Error) void {
        self.closeBox();
        self.snap.link = .lost;
        self.snap.why = whyOf(e);
        self.wall(&self.snap.lost_at);
        self.next_try_ns = self.clock.now() + self.retry_ns;
        log.warn("the Master-8 is not answering ({t}), since {s}; acquisition goes on, and it is looked for every {d} s", .{ e, &self.snap.lost_at, self.retry_ns / std.time.ns_per_s });
        self.event("not answering ({t})", .{e});
        self.said = .lost;
        self.publish();
    }

    /// A new read of the whole paradigm: what changed since the last is logged and
    /// queued for events.tsv, after the snapshot with it is published.
    fn take(self: *Poller, p: *const m8.Paradigm) void {
        const old = self.snap.paradigm;
        const had = self.snap.has_state;
        self.snap.paradigm = p.*;
        self.snap.has_state = true;
        self.snap.reads +%= 1;
        self.wall(&self.snap.read_at);
        const first = !self.ever;
        self.ever = true;
        self.publish();
        var buf: [400]u8 = undefined;
        if (!had) {
            log.info("Master-8 paradigm {d}: {s}", .{ p.number, m8.summary(&buf, p, .plain) });
            // Found after the run began: said whole (at the start meta.toml has it).
            if (!first or self.said_late) self.event("now paradigm {d}: {s}", .{ p.number, m8.summary(&buf, p, .plain) });
            return;
        }
        m8.diff(&old, p, self, tell);
    }

    fn tell(self: *Poller, line: []const u8) void {
        log.info("Master-8: {s}", .{line});
        self.event("{s}", .{line});
    }

    // --- a question or a set from another thread -----------------------------------------

    /// Asks for a read or a set without waiting for it: false if one is under way. The
    /// answer is taken with `takeAnswer`. With no thread running (the tests, step by
    /// step) it is done here, now.
    pub fn submit(self: *Poller, req: Ask) bool {
        if (self.ask_state.load(.acquire) != 0) return false;
        self.ask_req = req;
        if (self.thread == null) {
            self.ask_ans = self.serve(req);
            self.ask_state.store(2, .release);
            return true;
        }
        self.ask_state.store(1, .release);
        return true;
    }

    /// Whether a submitted request is not yet answered.
    pub fn busy(self: *Poller) bool {
        const s = self.ask_state.load(.acquire);
        return s == 1 or s == 3;
    }

    /// The answer to the request submitted, once it is there.
    pub fn takeAnswer(self: *Poller) ?Answer {
        if (self.ask_state.load(.acquire) != 2) return null;
        const a = self.ask_ans;
        self.ask_state.store(0, .release);
        return a;
    }

    fn serveAsked(self: *Poller) void {
        if (self.ask_state.cmpxchgStrong(1, 3, .acq_rel, .acquire) != null) return;
        self.ask_ans = self.serve(self.ask_req);
        self.ask_state.store(2, .release);
    }

    fn serve(self: *Poller, req: Ask) Answer {
        var a: Answer = .{};
        if (self.box == null or self.snap.link != .answering) {
            a.say("the Master-8 is not answering: nothing was sent", .{});
            return a;
        }
        const box = &self.box.?;
        switch (req) {
            .reread => {
                const p = box.readParadigm() catch |e| {
                    if (e == error.Cancelled) return a;
                    a.say("the Master-8 did not answer ({t})", .{e});
                    self.lose(e);
                    return a;
                };
                self.take(&p);
                a.ok = true;
                a.say("read at {s}", .{&self.snap.read_at});
            },
            .set => |s| self.serveSet(box, s.change, s.shown, &a),
        }
        return a;
    }

    fn serveSet(self: *Poller, box: *m8.Box, c: m8.Change, shown: m8.ChannelState, a: *Answer) void {
        var out: m8.SetOutcome = undefined;
        var v: [3][32]u8 = undefined;
        const f = c.field.name();
        const want = m8.changeText(&v[2], c, .plain);
        m8.setChannel(box, c, shown, &out) catch |e| {
            switch (e) {
                error.ChangedMeanwhile => a.say("channel {d}'s {s} is {s} now, not {s} as shown: nothing was sent. Look again", .{ c.channel, f, m8.valueText(&v[0], &out.was, c.field, .plain), m8.valueText(&v[1], &shown, c.field, .plain) }),
                error.WouldViolate => a.say("not sent: {s} (the box would show {c}{d} Err)", .{ out.violation.?.what, out.violation.?.letter, c.channel }),
                error.OutOfRange => a.say("not sent: {s} is out of the box's range, or more digits than it holds", .{want}),
                error.NotAllowed => a.say("refused by the list of what may be sent: nothing was sent", .{}),
                error.Cancelled => a.say("dimna is stopping: nothing more was sent", .{}),
                else => {
                    // A read-back failed. If the set itself went out, what the box holds
                    // is not known until it is read again.
                    const went = out.sent.len > 0;
                    a.sent = went;
                    a.say("the Master-8 did not answer ({t}){s}", .{ e, if (went) ": the set was sent, and what the box holds is not known until it is read again" else ": nothing was sent" });
                    if (went) {
                        log.warn("ch{d} set {s} -> {s} sent ({s}), and the read-back failed ({t}) (by dimna)", .{ c.channel, f, want, out.sent.slice(), e });
                        self.event("ch{d} set {s} -> {s} sent, read-back failed ({t}) (by dimna)", .{ c.channel, f, want, e });
                    }
                    self.lose(@errorCast(e));
                },
            }
            return;
        };
        a.sent = true;
        // What it reads now is what it is: shown from this turn on.
        self.snap.paradigm.channels[c.channel - 1] = out.now;
        self.snap.sets +%= 1;
        self.publish();
        const was = m8.valueText(&v[0], &out.was, c.field, .plain);
        const now = m8.valueText(&v[1], &out.now, c.field, .plain);
        if (out.matches()) {
            a.ok = true;
            a.say("ch{d} {s} {s} -> {s}", .{ c.channel, f, was, now });
            log.info("ch{d} set {s} {s} -> {s} (by dimna; sent {s})", .{ c.channel, f, was, now, out.sent.slice() });
            self.event("ch{d} set {s} {s} -> {s} (by dimna)", .{ c.channel, f, was, now });
        } else {
            a.say("ch{d} {s}: asked for {s}, and the box reads back {s} (sent {s}). Nothing more is sent", .{ c.channel, f, want, now, out.sent.slice() });
            log.warn("ch{d} set {s} {s} -> {s} asked (by dimna; sent {s}), and the box reads back {s}. Nothing more is sent", .{ c.channel, f, was, want, out.sent.slice(), now });
            self.event("ch{d} set {s} {s} -> {s} asked, reads back {s} (by dimna)", .{ c.channel, f, was, want, now });
        }
    }
};

// --- in a recording ------------------------------------------------------------------------

/// What a recording's meta.toml says of the box: the snapshot as the recording began, and
/// the config's port and wiring.
pub const ForRecord = struct {
    snap: Snapshot,
    config: m8_config.Config,
};

/// `[master8]` of meta.toml, and a `[master8.chN]` table for each channel.
pub fn writeToml(w: *std.Io.Writer, r: *const ForRecord) !void {
    const s = &r.snap;
    try w.writeAll(
        \\
        \\# The A.M.P.I. Master-8 as dimna last read it before the recording began (read_at, the
        \\# wall clock). dimna reads the whole box when it finds it, at "read again" in its window,
        \\# and reads a channel back after each change made from the window; a change made at the
        \\# box's own keys is not seen until the next read. Each change dimna made, and each one
        \\# seen at a read, is a `master8` line of events.tsv: "ch1 set duration 1 ms -> 2 ms (by
        \\# dimna)", "ch3 mode TRIG -> OFF". In [master8.chN] each time is as the box holds it, in
        \\# seconds (`_s`, exact) and in words; a value the box reads as unset is named in `unset`;
        \\# pulses is M, the pulses of a train. When the box fired is not here: its outputs, wired
        \\# to the 1401's inputs (outN), say that in the samples.
        \\[master8]
        \\
    );
    try w.print("answering = {}\nport = ", .{s.answering()});
    try m8.writeTomlStr(w, r.config.port());
    try w.print("\nbaud = {d}\n", .{r.config.baud});
    if (s.link == .lost) {
        try w.writeAll("not_answering_since = ");
        try m8.writeTomlStr(w, &s.lost_at);
        try w.writeAll("\n");
    }
    for (&r.config.ext, 1..) |*wire, i| if (wire.len > 0) {
        try w.print("ext{d} = ", .{i});
        try m8.writeTomlStr(w, wire.get());
        try w.writeAll("\n");
    };
    for (&r.config.out, 1..) |*wire, i| if (wire.len > 0) {
        try w.print("out{d} = ", .{i});
        try m8.writeTomlStr(w, wire.get());
        try w.writeAll("\n");
    };
    if (!s.has_state) return;
    if (!s.answering()) try w.writeAll("# As last read, before it stopped answering:\n");
    try w.writeAll("read_at = ");
    try m8.writeTomlStr(w, &s.read_at);
    try w.print("\nparadigm = {d}\n# Internal links, source -> target (\"inactive\": the target is not in TRIG or TRAIN,\n# or the source is OFF).\n", .{s.paradigm.number});
    try m8.writeLinks(w, &s.paradigm.links);
    try m8.writeChannels(w, "master8", &s.paradigm);
}

// --- tests ---------------------------------------------------------------------------------

const testing = std.testing;
const FakeBox = @import("master8_fake.zig").FakeBox;
const ManualClock = @import("ced1401_fake.zig").ManualClock;

fn testWall(out: *[8]u8) void {
    out.* = "12:00:00".*;
}

const Rig = struct {
    clock: ManualClock = .{},
    fake: FakeBox = .{},
    poller: Poller = undefined,

    fn init(self: *Rig) void {
        self.fake.gpa = testing.allocator;
        self.fake.clock = self.clock.clock();
        self.poller = .init(m8_config.Config.withPort("/dev/master8"));
        self.poller.opener = self.fake.opener();
        self.poller.clock = self.clock.clock();
        self.poller.wall = testWall;
    }
    fn deinit(self: *Rig) void {
        self.poller.stop();
        self.fake.deinit();
    }
    fn snap(self: *Rig) Snapshot {
        var s: Snapshot = .{};
        var seen: u32 = 0;
        _ = self.poller.read(&s, &seen);
        return s;
    }
    fn lines(self: *Rig, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        while (self.poller.changes.pop()) |e| w.print("{s}\t{s}\n", .{ e.kind(), e.text() }) catch {};
        return w.buffered();
    }
    /// Every keystroke string the box got, each on the lists.
    fn expectOnlyAllowed(self: *Rig) !void {
        const b = &(self.poller.box orelse return);
        for (0..@min(b.sent_count, b.sent_log.len)) |i| {
            const k = b.sentText(i);
            if (!m8.queryAllowed(k) and !m8.setAllowed(k)) {
                std.debug.print("sent, not on a list: {s}\n", .{k});
                return error.TestUnexpectedResult;
            }
        }
    }
};

test "found: one H A E and nothing else on connecting; the paradigm in the snapshot; no line for events.tsv" {
    var rig: Rig = .{};
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    const s = rig.snap();
    try testing.expect(s.answering());
    try testing.expectEqualStrings("HAE", rig.fake.writtenText());
    try testing.expectEqual(m8.Mode.trig, s.paradigm.channels[0].mode);
    try testing.expectEqual(@as(?u64, 1_000_000), s.paradigm.channels[0].params.duration.?.toNanoseconds());
    try testing.expectEqualStrings("12:00:00", &s.read_at);
    var buf: [400]u8 = undefined;
    try testing.expectEqualStrings("", rig.lines(&buf));
    try testing.expectEqualStrings("1 TRIG 1 ms \u{B7} 2 TRAIN 400 of 8 ms every 50 ms \u{B7} 3 TRIG 8 ms \u{B7} 5 TRIG 200 ms \u{B7} 6 TRIG 200 ms \u{B7} 4,7,8 off", s.statusLine(&buf, .plain));
    // Nothing on a timer: a minute of steps sends nothing more.
    for (0..1200) |_| {
        rig.clock.advanceMs(50);
        _ = rig.poller.step();
    }
    try testing.expectEqualStrings("HAE", rig.fake.writtenText());
}

test "no box: said in one line, looked for every two seconds, nothing sent anywhere" {
    var rig: Rig = .{};
    rig.fake.present = false;
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    var buf: [400]u8 = undefined;
    var s = rig.snap();
    try testing.expectEqual(Link.absent, s.link);
    try testing.expectEqualStrings("no Master-8: its port is not there", s.statusLine(&buf, .plain));
    // Found later: its paradigm, and a line saying so.
    rig.fake.present = true;
    rig.clock.advanceMs(2100);
    _ = rig.poller.step();
    s = rig.snap();
    try testing.expect(s.answering());
    try testing.expect(std.mem.startsWith(u8, rig.lines(&buf), "master8\tnow paradigm 1: 1 TRIG 1 ms"));
    try testing.expectEqualStrings("HAE", rig.fake.writtenText());
}

test "a silent box: not answering, and asked again only every ten seconds" {
    var rig: Rig = .{};
    rig.fake.silent = true;
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    var buf: [400]u8 = undefined;
    const s = rig.snap();
    try testing.expectEqual(Link.absent, s.link);
    try testing.expect(std.mem.indexOf(u8, s.statusLine(&buf, .plain), "does not answer") != null);
    for (0..100) |_| {
        rig.clock.advanceMs(50);
        _ = rig.poller.step();
    }
    try testing.expectEqualStrings("HAE", rig.fake.writtenText());
    rig.clock.advanceMs(10_000);
    _ = rig.poller.step();
    try testing.expectEqualStrings("HAEHAE", rig.fake.writtenText());
}

test "a set: the channel and links read afresh, the one set, the read-back; a line for events.tsv; each sent string on a list" {
    var rig: Rig = .{};
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    const shown = rig.snap().paradigm.channels[0];
    rig.fake.written_len = 0;
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .duration, .ns = 2 * ns_per_ms }, .shown = shown } }));
    const a = rig.poller.takeAnswer().?;
    try testing.expect(a.ok);
    try testing.expectEqualStrings("ch1 duration 1 ms -> 2 ms", a.text());
    try testing.expectEqualStrings("H1EHXED12E3EH1E", rig.fake.writtenText());
    try testing.expectEqual(@as(?u64, 2_000_000), rig.snap().paradigm.channels[0].params.duration.?.toNanoseconds());
    var buf: [400]u8 = undefined;
    try testing.expectEqualStrings("master8\tch1 set duration 1 ms -> 2 ms (by dimna)\n", rig.lines(&buf));
    try rig.expectOnlyAllowed();
    // The mode, to TRAIN and back to TRIG.
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .mode, .mode = .train }, .shown = rig.snap().paradigm.channels[0] } }));
    try testing.expect(rig.poller.takeAnswer().?.ok);
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .mode, .mode = .trig }, .shown = rig.snap().paradigm.channels[0] } }));
    try testing.expectEqualStrings("ch1 mode TRAIN -> TRIG", rig.poller.takeAnswer().?.text());
    try rig.expectOnlyAllowed();
}

test "a set refused before anything is sent: changed meanwhile, the manual's limits, a mode not allowed" {
    var rig: Rig = .{};
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    var shown = rig.snap().paradigm.channels[0];
    // At the box's own keys, someone set 5 ms meanwhile.
    try rig.fake.box().feed("D15E3E");
    rig.fake.written_len = 0;
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .duration, .ns = 2 * ns_per_ms }, .shown = shown } }));
    var a = rig.poller.takeAnswer().?;
    try testing.expect(!a.ok and !a.sent);
    try testing.expectEqualStrings("channel 1's duration is 5 ms now, not 1 ms as shown: nothing was sent. Look again", a.text());
    try testing.expectEqualStrings("H1E", rig.fake.writtenText());
    // A delay no more than the duration / 10,000 (rule L): refused.
    try testing.expect(rig.poller.submit(.reread));
    _ = rig.poller.takeAnswer();
    shown = rig.snap().paradigm.channels[1];
    rig.fake.written_len = 0;
    // Channel 2 in TRAIN with 8 ms pulses: an interval of 8.05 ms breaks rule T.
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 2, .field = .interval, .ns = 8_050_000 }, .shown = shown } }));
    a = rig.poller.takeAnswer().?;
    try testing.expect(!a.sent);
    try testing.expectEqualStrings("not sent: in TRAIN, interval must be more than duration + 59 µs (the box would show T2 Err)", a.text());
    try testing.expectEqualStrings("H2EHXE", rig.fake.writtenText());
    // FREE-RUN, DC and GATE are not modes dimna switches to.
    for ([_]m8.Mode{ .free_run, .dc, .gate }) |m| {
        try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .mode, .mode = m }, .shown = rig.snap().paradigm.channels[0] } }));
        try testing.expectEqualStrings("refused by the list of what may be sent: nothing was sent", rig.poller.takeAnswer().?.text());
    }
    try testing.expectEqualStrings("H2EHXE", rig.fake.writtenText());
}

test "a set that reads back otherwise: said, a line of its own, and nothing sent again" {
    var rig: Rig = .{};
    rig.fake.refuse_sets = true;
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    rig.fake.written_len = 0;
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .duration, .ns = 2 * ns_per_ms }, .shown = rig.snap().paradigm.channels[0] } }));
    const a = rig.poller.takeAnswer().?;
    try testing.expect(!a.ok and a.sent);
    try testing.expectEqualStrings("ch1 duration: asked for 2 ms, and the box reads back 1 ms (sent D12E3E). Nothing more is sent", a.text());
    try testing.expectEqualStrings("H1EHXED12E3EH1E", rig.fake.writtenText());
    var buf: [400]u8 = undefined;
    try testing.expectEqualStrings("master8\tch1 set duration 1 ms -> 2 ms asked, reads back 1 ms (by dimna)\n", rig.lines(&buf));
    for (0..100) |_| {
        rig.clock.advanceMs(50);
        _ = rig.poller.step();
    }
    try testing.expectEqualStrings("H1EHXED12E3EH1E", rig.fake.writtenText());
}

test "read again: changes made at the box's keys are lines for events.tsv; the port gone is 'not answering since'" {
    var rig: Rig = .{};
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    try rig.fake.box().feed("O3E");
    try rig.fake.box().feed("I1120E3E");
    try testing.expect(rig.poller.submit(.reread));
    try testing.expect(rig.poller.takeAnswer().?.ok);
    var buf: [400]u8 = undefined;
    const got = rig.lines(&buf);
    try testing.expect(std.mem.indexOf(u8, got, "master8\tch3 mode TRIG -> OFF\n") != null);
    try testing.expect(std.mem.indexOf(u8, got, "master8\tch1 interval 20 ms -> 120 ms\n") != null);
    // Unplugged: seen at the next look at the port, without sending anything.
    rig.fake.present = false;
    const before = rig.fake.written_len;
    rig.clock.advanceMs(2100);
    _ = rig.poller.step();
    const s = rig.snap();
    try testing.expectEqual(Link.lost, s.link);
    try testing.expectEqualStrings("Master-8 not answering since 12:00:00", s.statusLine(&buf, .plain));
    try testing.expect(std.mem.indexOf(u8, rig.lines(&buf), "not answering (NoDevice)") != null);
    try testing.expectEqual(before, rig.fake.written_len);
    // A set while it is gone: refused, nothing sent.
    try testing.expect(rig.poller.submit(.{ .set = .{ .change = .{ .channel = 1, .field = .duration, .ns = 2 * ns_per_ms }, .shown = s.paradigm.channels[0] } }));
    try testing.expectEqualStrings("the Master-8 is not answering: nothing was sent", rig.poller.takeAnswer().?.text());
    // Back: read again, said.
    rig.fake.present = true;
    rig.fake.open = false;
    rig.clock.advanceMs(2100);
    _ = rig.poller.step();
    try testing.expect(rig.snap().answering());
    try testing.expect(std.mem.indexOf(u8, rig.lines(&buf), "answering again") != null);
}

test "the poller on its own thread: an asked set is answered, and it stops at once" {
    var fake: FakeBox = .{ .gpa = testing.allocator };
    defer fake.deinit();
    var p: Poller = .init(m8_config.Config.withPort("/dev/master8"));
    p.opener = fake.opener();
    p.wall = testWall;
    try p.start();
    try testing.expect(p.waitLooked(3000));
    var s: Snapshot = .{};
    var seen: u32 = 0;
    _ = p.read(&s, &seen);
    try testing.expect(s.answering());
    try testing.expect(p.submit(.{ .set = .{ .change = .{ .channel = 7, .field = .duration, .ns = 5 * ns_per_ms }, .shown = s.paradigm.channels[6] } }));
    try testing.expect(!p.submit(.reread));
    var a: ?Answer = null;
    var waited: usize = 0;
    while (a == null and waited < 5000) : (waited += 5) {
        a = p.takeAnswer();
        m8.Clock.system.sleep(5 * ns_per_ms);
    }
    try testing.expect(a.?.ok);
    p.stop();
}

test "meta.toml: the port, the wiring, when it was read, the links and every channel" {
    var rig: Rig = .{};
    rig.init();
    defer rig.deinit();
    _ = rig.poller.step();
    var cfg = m8_config.Config.withPort("/dev/master8");
    cfg.ext[0] = .{};
    @memcpy(cfg.ext[0].buf[0..21], "1401 digital output 0");
    cfg.ext[0].len = 21;
    @memcpy(cfg.out[0].buf[0..5], "ADC 2");
    cfg.out[0].len = 5;
    const r: ForRecord = .{ .snap = rig.snap(), .config = cfg };
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeToml(&w, &r);
    const t = w.buffered();
    for ([_][]const u8{
        "[master8]\nanswering = true\nport = \"/dev/master8\"\nbaud = 19200\next1 = \"1401 digital output 0\"\nout1 = \"ADC 2\"\nread_at = \"12:00:00\"\nparadigm = 1\n",
        "links = [\"5 -> 6\"]\n",
        "[master8.ch1]\nmode = \"TRIG\"\nduration_s = 0.001\nduration = \"1 ms\"\ninterval_s = 0.020\ninterval = \"20 ms\"\npulses = 1000\nunset = [\"delay\"]\n",
        "[master8.ch8]\n",
    }) |want| {
        if (std.mem.indexOf(u8, t, want) == null) {
            std.debug.print("not in:\n{s}\nwanted:\n{s}\n", .{ t, want });
            return error.TestUnexpectedResult;
        }
    }
    // It parses as TOML (dimna's own reader, as it reads protocol files: lists of texts).
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    _ = try @import("toml.zig").parseWith(arena_state.allocator(), t, null, .{ .extended = true });
}
