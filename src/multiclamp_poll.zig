//! Reads the MultiClamp 700B over and over, on a thread of its own, so that what the
//! window shows and what a recording says of the amplifier is what the amplifier is set
//! to now, also after a change made at Commander or by another program.
//!
//! Nothing here can stall sampling: the acquisition thread never waits for this one. It
//! takes the lines for events.tsv out of `changes` (a queue this thread fills) between
//! two blocks, and stamps each with the sample it had reached. The display and a
//! recording's start read `shared`, the last snapshot published.
//!
//! One round: the meters, then the channel's mode and every setting of the slot in
//! force (27 questions in voltage clamp, 18 in current clamp), with the meters again
//! after every eighth, so that they come about three times a second while the settings
//! come every second or so. Only questions are sent (multiclamp.zig).
//!
//! The amplifier not there at the start, or gone later (unplugged, switched off, handed
//! to a virtual machine): the snapshot says so, and it is looked for again every two
//! seconds, quietly. One reply missed is tried again; two in a row, or the device gone,
//! is "not answering".

const std = @import("std");
const mc = @import("multiclamp.zig");
const mc_config = @import("multiclamp_config.zig");
const ced_config = @import("ced_config.zig");
const config_report = @import("config_report.zig");
const events = @import("events.zig");
const Published = @import("published.zig").Published;
const Atomic = std.atomic.Value;
const log = std.log.scoped(.multiclamp);

const ns_per_ms = std.time.ns_per_ms;

pub const Link = enum(u8) {
    /// The config has no `[multiclamp]` table: the amplifier is not looked for.
    off,
    /// Looked for and not found (or not to be opened), and never seen in this run.
    absent,
    answering,
    /// It answered before, or is there and silent: not answering now.
    lost,
};

pub const Why = enum(u8) {
    none,
    not_found,
    access_denied,
    unsupported,
    /// An amplifier is there, with another serial number than the config's.
    other_serial,

    pub fn words(self: Why) []const u8 {
        return switch (self) {
            .none, .not_found => "",
            .access_denied => ": its USB node cannot be opened (packaging/70-multiclamp.rules gives access)",
            .unsupported => ": this build cannot talk to one (Linux only so far)",
            .other_serial => ": the one connected has another serial number than the config's",
        };
    }
};

/// The amplifier as last read. Plain data: published whole.
pub const Snapshot = struct {
    link: Link = .off,
    why: Why = .none,
    channel: u8 = 1,
    ident: mc.Identity = .{},
    has_ident: bool = false,
    state: mc.State = .{},
    has_state: bool = false,
    meters: mc.Meters = .{},
    /// The wall clock, hh:mm:ss, when it stopped answering.
    lost_at: [8]u8 = "--:--:--".*,
    /// How long the last read of all settings took (with the meter reads in it), and
    /// how many there have been.
    read_ms: u32 = 0,
    /// How many sets dimna has made (each changes `state` at once).
    sets: u32 = 0,
    reads: u32 = 0,

    pub fn answering(self: *const Snapshot) bool {
        return self.link == .answering and self.has_state;
    }

    /// As the top row of the patch display names it: "MultiClamp 700B ch 1".
    pub fn instrument(self: *const Snapshot, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s} ch {d}", .{ if (self.has_ident) self.ident.modelName() else "MultiClamp 700B", self.channel }) catch "";
    }

    /// One line on how things stand: the settings' summary, "no amplifier", or
    /// "amplifier not answering since hh:mm:ss".
    pub fn statusLine(self: *const Snapshot, buf: []u8, style: mc.Style) []const u8 {
        return switch (self.link) {
            .off => "no amplifier",
            .absent => std.fmt.bufPrint(buf, "no amplifier{s}", .{self.why.words()}) catch "no amplifier",
            .lost => std.fmt.bufPrint(buf, "amplifier not answering since {s}", .{&self.lost_at}) catch "",
            .answering => if (self.has_state) mc.summary(buf, &self.state, style) else "amplifier found: reading it",
        };
    }
};

/// What the config says of the signals the amplifier makes and takes, to hold against
/// what the amplifier is set to.
pub const Expect = struct {
    name_buf: [ced_config.max_name]u8 = undefined,
    name_len: usize = 0,
    /// The channel that carries the primary output: what one volt of it is. Null: no
    /// such channel is named, or it is in volts.
    primary: ?mc.Scale = null,
    /// mV at the cell for one volt at the DAC (the test pulse's). Null: none.
    command_mv_per_v: ?f64 = null,
    /// Which `[[ced1401.channel]]` (from 0) carries the primary output.
    channel: ?usize = null,

    pub fn name(self: *const Expect) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// From the two tables: the primary output is on `[multiclamp] primary`, or else on
    /// the test pulse's current channel.
    pub fn from(amp: *const mc_config.Config, ced: *const ced_config.Config) Expect {
        var e: Expect = .{};
        if (ced.test_pulse) |*p| e.command_mv_per_v = p.command_mv_per_v;
        const want = if (amp.primary().len > 0) amp.primary() else if (ced.test_pulse) |*p| p.current.get() else "";
        for (ced.channelSlice(), 0..) |*ch, index| {
            if (want.len == 0 or !std.mem.eql(u8, ch.name.get(), want)) continue;
            e.channel = index;
            @memcpy(e.name_buf[0..want.len], want);
            e.name_len = want.len;
            const u = ch.units.get();
            const is = std.mem.eql;
            e.primary = if (ch.per_volt == 0)
                null
            else if (is(u8, u, "pA"))
                .{ .units = .pA, .per_volt = ch.per_volt }
            else if (is(u8, u, "nA"))
                .{ .units = .pA, .per_volt = ch.per_volt * 1000 }
            else if (is(u8, u, "mV"))
                .{ .units = .mV, .per_volt = ch.per_volt }
            else if (is(u8, u, "V"))
                .{ .units = .mV, .per_volt = ch.per_volt * 1000 }
            else
                null;
        }
        return e;
    }

    /// Where the config and the amplifier disagree, a line each (at most two): the
    /// primary output's scale, and the command's. Nothing is rescaled by this: they are
    /// words for the experimenter.
    pub fn warnings(self: *const Expect, snap: *const Snapshot, bufs: *[2][320]u8) [2]?[]const u8 {
        var out: [2]?[]const u8 = .{ null, null };
        if (!snap.answering()) return out;
        var n: usize = 0;
        if (self.primary) |p| if (mc.primaryMismatch(&bufs[n], &snap.state, self.name(), p.units, p.per_volt)) |line| {
            out[n] = line;
            n += 1;
        };
        if (self.command_mv_per_v) |c| if (mc.commandMismatch(&bufs[n], &snap.state, c)) |line| {
            out[n] = line;
        };
        return out;
    }
};

/// Says each of `Expect.warnings`' lines in the log once, when it comes to hold.
pub const WarnOnce = struct {
    said: [2][320]u8 = undefined,
    said_len: [2]usize = @splat(0),

    /// With the scales in force (the amplifier's where dimna follows it): only what
    /// still differs is said.
    pub fn checkInForce(self: *WarnOnce, expect: *const Expect, scales: Scales, snap: *const Snapshot) void {
        var e = expect.*;
        if (e.primary) |*p| if (p.units == .pA and scales.pa_from_amp) {
            p.per_volt = scales.pa_per_v;
        };
        if (e.command_mv_per_v != null and scales.command_from_amp) e.command_mv_per_v = scales.command_mv_per_v;
        self.check(&e, snap);
    }

    pub fn check(self: *WarnOnce, expect: *const Expect, snap: *const Snapshot) void {
        if (!snap.answering()) return;
        var bufs: [2][320]u8 = undefined;
        const lines = expect.warnings(snap, &bufs);
        for (lines, 0..) |line, i| {
            const text = line orelse "";
            if (std.mem.eql(u8, text, self.said[i][0..self.said_len[i]])) continue;
            @memcpy(self.said[i][0..text.len], text);
            self.said_len[i] = text.len;
            if (text.len > 0) log.warn("{s}. Nothing is rescaled: what a recording says a volt of a channel is comes from the config", .{text});
        }
    }
};

/// What is wrong with `[multiclamp] primary`, if it names no channel: for a warning.
pub fn primaryMistake(buf: []u8, amp: *const mc_config.Config, ced: *const ced_config.Config) ?[]const u8 {
    const want = amp.primary();
    if (want.len == 0) return null;
    var names_buf: [@import("ced1401.zig").max_channels][]const u8 = undefined;
    for (ced.channelSlice(), 0..) |*ch, i| {
        if (std.mem.eql(u8, ch.name.get(), want)) return null;
        names_buf[i] = ch.name.get();
    }
    var hint_buf: [300]u8 = undefined;
    var hint: std.Io.Writer = .fixed(&hint_buf);
    config_report.suggest(&hint, want, names_buf[0..ced.num_channels], '"');
    return std.fmt.bufPrint(buf, "[multiclamp]: primary = \"{s}\" is not the name of a [[ced1401.channel]]{s}", .{ want, hint.buffered() }) catch null;
}

fn systemWall(out: *[8]u8) void {
    var buf: [40]u8 = undefined;
    const t = @import("record.zig").localTime(&buf);
    if (t.len >= 19) @memcpy(out, t[11..19]);
}

/// What `Poller.ask` can be asked.
pub const Ask = union(enum) {
    /// The channel's mode, read now.
    mode,
    /// One of the four settings dimna may change (multiclamp.zig's `Setting`).
    set: mc.Setting,
};

pub const Answer = struct {
    /// The mode was read; or the set went out and reads back as asked.
    ok: bool = false,
    mode: ?mc.Mode = null,
    /// A set that sent something: what, and what was read back.
    outcome: ?mc.SetOutcome = null,
    text_buf: [280]u8 = undefined,
    text_len: usize = 0,

    /// What happened, in a line.
    pub fn text(self: *const Answer) []const u8 {
        return self.text_buf[0..self.text_len];
    }
    fn say(self: *Answer, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.text_buf);
        w.print(fmt, args) catch {};
        self.text_len = w.buffered().len;
    }
};

/// The two scales dimna takes from the amplifier when it reads one: what a volt of the
/// current channel is, and what a volt at the DAC is at the cell.
pub const Scales = struct {
    pa_per_v: f64,
    /// 0: the amplifier's external command input is off, and no output is accepted.
    command_mv_per_v: f64,
    /// Which of the two is the amplifier's word (and not the config's).
    pa_from_amp: bool = false,
    command_from_amp: bool = false,
    /// The amplifier's word as it was when it last answered: it does not answer now.
    stale: bool = false,

    /// The config's: where everything starts. Null: the config names no current channel
    /// in pA or nA, and no test pulse; then nothing is followed.
    pub fn fromConfig(expect: *const Expect) Scales {
        return .{
            .pa_per_v = if (expect.primary) |p| (if (p.units == .pA) p.per_volt else 0) else 0,
            .command_mv_per_v = expect.command_mv_per_v orelse 0,
        };
    }

    /// As the acquisition thread is told of them (`types.ScaleCommand`).
    pub fn command(self: Scales, expect: *const Expect) @import("types.zig").ScaleCommand {
        return .{ .pa_per_v = self.pa_per_v, .command_mv_per_v = self.command_mv_per_v, .channel = expect.channel };
    }

    pub fn eql(a: Scales, b: Scales) bool {
        return a.pa_per_v == b.pa_per_v and a.command_mv_per_v == b.command_mv_per_v;
    }

    /// The scales in force after `snap`: the amplifier's where it answers and they can
    /// be told (the primary output a current, the channel in voltage clamp), else as
    /// they were (`prev`: the config's at first, then the last the amplifier said).
    pub fn follow(prev: Scales, expect: *const Expect, snap: *const Snapshot) Scales {
        var s = prev;
        if (snap.link == .off) return s;
        s.stale = !snap.answering() and (prev.pa_from_amp or prev.command_from_amp);
        if (!snap.answering()) return s;
        if (expect.primary) |p| if (p.units == .pA) if (snap.state.primaryScale()) |k| if (k.units == .pA and k.per_volt > 0) {
            s.pa_per_v = k.per_volt;
            s.pa_from_amp = true;
        };
        if (expect.command_mv_per_v != null and snap.state.mode == .vc) if (snap.state.commandScale()) |k| if (k.units == .mV) {
            s.command_mv_per_v = k.per_volt;
            s.command_from_amp = true;
        };
        return s;
    }
};

/// Said when a command in mV is refused because the amplifier does not answer.
pub const not_answering_refusal = "the amplifier is not answering, so its mode is not known: fix its connection, or take the [multiclamp] table out of the config";

/// Why a command in mV (a protocol of steps, the test pulse) may not go out now: the
/// amplifier, asked its mode this moment (`<McC?>`), does not say voltage clamp, or does
/// not answer, or its external command input is off. Null: it may. The window's Run and
/// pulse on, and dimna-headless's --protocol and --test-pulse, ask this when the config
/// has a `[multiclamp]` table; nothing overrides it.
pub fn outputRefusal(p: *Poller, buf: []u8) ?[]const u8 {
    const a = p.ask(.mode, 1500);
    const m = (if (a.ok) a.mode else null) orelse return not_answering_refusal;
    if (m != .vc) return std.fmt.bufPrint(buf, "the amplifier is in {s} ({s}), not voltage clamp", .{ m.words(), m.name() }) catch "the amplifier is not in voltage clamp";
    var snap: Snapshot = .{};
    var seen: u32 = 0;
    _ = p.read(&snap, &seen);
    if (snap.answering() and snap.state.mode == .vc) if (snap.state.code(.command_sensitivity)) |c| if (c == 0)
        return "the amplifier's external command input is off: set it to 20 or 100 mV/V";
    return null;
}

pub const Poller = struct {
    config: mc_config.Config,
    /// Where the amplifier is opened from. Null: the system's own (`hidraw`).
    opener: ?mc.Opener = null,
    hidraw: mc.Hidraw = .{},
    clock: mc.Clock = .system,
    wall: *const fn (out: *[8]u8) void = systemWall,
    /// The pause between two rounds, and between two looks for an amplifier that is
    /// not there.
    round_gap_ns: u64 = 100 * ns_per_ms,
    retry_ns: u64 = 2000 * ns_per_ms,
    /// The wait after each reply before the next question (Commander: one every 31 ms).
    pace_ns: u64 = 30 * ns_per_ms,

    amp: ?mc.MultiClamp = null,
    snap: Snapshot = .{},
    /// The last snapshot, for the other threads.
    shared: Published(Snapshot) = .{},
    /// Lines for events.tsv (kind `multiclamp`), in the order things happened; the
    /// acquisition thread takes them and stamps them (`Acquisition.extra_events`).
    changes: events.EventQueue = .{},
    /// Set once the first look for the amplifier is over: found and read, or not there.
    looked: Atomic(bool) = .init(false),
    stop_flag: Atomic(bool) = .init(false),
    thread: ?std.Thread = null,

    next_try_ns: i128 = 0,
    failures: u32 = 0,
    /// It has answered in this run (a later silence is "not answering", and its return
    /// is told of).
    ever: bool = false,
    /// The reading after a change of mode is scaled wrongly: one is passed over.
    settle: bool = false,
    said: Link = .off,
    said_why: Why = .none,
    /// The amplifier was not there at the first look: its first answer is told of.
    said_late: bool = false,
    last_raw: ?mc.MetersRaw = null,

    /// `ask`: 0 nothing, 1 asked, 3 being served, 2 answered.
    ask_state: Atomic(u8) = .init(0),
    ask_req: Ask = .mode,
    ask_ans: Answer = .{},
    interrupt_flag: Atomic(bool) = .init(false),

    pub fn init(config: mc_config.Config) Poller {
        var p: Poller = .{ .config = config };
        p.snap.channel = config.channel;
        p.snap.link = .absent;
        return p;
    }

    /// `self` must stay where it is until `stop`.
    pub fn start(self: *Poller) !void {
        self.publish();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Stops the thread (within one reply's time) and lets the amplifier go.
    pub fn stop(self: *Poller) void {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        if (self.amp) |*a| a.close();
        self.amp = null;
    }

    /// The last snapshot, if it is newer than `seen` (start it at 0).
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
        // The sample is the acquisition thread's to give.
        _ = self.changes.push(.init(0, "multiclamp", "ch{d} " ++ fmt, .{self.config.channel} ++ args));
    }

    /// One piece of work: a look for the amplifier, or one round of reading it. Returns
    /// how long to wait before the next, in ns.
    pub fn step(self: *Poller) u64 {
        defer self.looked.store(true, .release);
        if (self.amp == null) {
            const now = self.clock.now();
            if (now < self.next_try_ns) return @intCast(@min(self.next_try_ns - now, 50 * ns_per_ms));
            self.connect() catch |e| {
                if (e == error.Cancelled) return 0;
                self.notThere(e);
                self.next_try_ns = self.clock.now() + self.retry_ns;
                return 50 * ns_per_ms;
            };
        }
        self.round() catch |e| {
            if (e == error.Cancelled) return 0;
            self.failures += 1;
            // One reply missed or wrong: tried again. Twice running, or gone: lost.
            if (e != error.NoDevice and self.failures < 2) return self.round_gap_ns;
            self.lose(e);
            return 50 * ns_per_ms;
        };
        self.failures = 0;
        return self.round_gap_ns;
    }

    fn connect(self: *Poller) mc.Error!void {
        const opener = self.opener orelse self.hidraw.opener();
        var other_serial = false;
        var index: usize = 0;
        while (true) : (index += 1) {
            const t = opener.openFn(opener.ctx, index) catch |e| {
                if (e == error.NotFound and other_serial) {
                    self.snap.why = .other_serial;
                }
                return e;
            };
            var amp: mc.MultiClamp = .{ .t = t, .clock = self.clock, .cancel = &self.stop_flag, .interrupt = &self.interrupt_flag, .pace_ns = self.pace_ns };
            // What another program's last command left on its way is let arrive first.
            amp.drain(50) catch |e| {
                amp.close();
                return e;
            };
            const id = amp.identify() catch |e| {
                amp.close();
                return e;
            };
            if (!std.mem.eql(u8, id.modelName(), "MultiClamp 700B")) {
                amp.close();
                return error.BadReply;
            }
            if (self.config.serial().len > 0 and !std.mem.eql(u8, id.serialNumber(), self.config.serial())) {
                amp.close();
                other_serial = true;
                continue;
            }
            const again = self.ever;
            if (again and !std.mem.eql(u8, id.serialNumber(), self.snap.ident.serialNumber())) {
                self.event("another amplifier: serial {s} (was {s})", .{ id.serialNumber(), self.snap.ident.serialNumber() });
                self.snap.has_state = false;
            }
            self.amp = amp;
            self.snap.ident = id;
            self.snap.has_ident = true;
            self.snap.link = .answering;
            self.snap.why = .none;
            self.failures = 0;
            log.info("{s}, serial {s}, firmware {s} (DSP {s}){s}", .{ id.modelName(), id.serialNumber(), id.firmwareVersion(), id.dspVersion(), if (again) ": answering again" else "" });
            if (again) self.event("answering again", .{}) else if (self.said_late) self.event("answering: serial {s}", .{id.serialNumber()});
            self.said = .answering;
            self.publish();
            return;
        }
    }

    /// The look found nothing to read.
    fn notThere(self: *Poller, e: mc.Error) void {
        const silent = e == error.Timeout or e == error.BadReply or e == error.Io or e == error.NoDevice;
        if (self.ever or silent) {
            // There and silent, or it answered before.
            if (self.snap.link != .lost) self.lose(e);
            return;
        }
        self.snap.link = .absent;
        self.said_late = true;
        if (self.snap.why != .other_serial) self.snap.why = switch (e) {
            error.AccessDenied => .access_denied,
            error.Unsupported => .unsupported,
            else => .not_found,
        };
        if (self.said != .absent or self.said_why != self.snap.why) {
            log.info("no amplifier{s}; dimna runs without it and looks again every {d} s", .{ self.snap.why.words(), self.retry_ns / std.time.ns_per_s });
            self.said = .absent;
            self.said_why = self.snap.why;
        }
        self.publish();
    }

    fn lose(self: *Poller, e: mc.Error) void {
        if (self.amp) |*a| a.close();
        self.amp = null;
        self.snap.link = .lost;
        self.snap.meters.valid = false;
        self.wall(&self.snap.lost_at);
        self.next_try_ns = self.clock.now() + self.retry_ns;
        log.warn("the amplifier is not answering ({t}), since {s}; acquisition goes on, and it is looked for every {d} s", .{ e, &self.snap.lost_at, self.retry_ns / std.time.ns_per_s });
        self.event("not answering ({t})", .{e});
        self.said = .lost;
        self.publish();
    }

    fn readMeters(self: *Poller) mc.Error!void {
        const raw = try self.amp.?.readMetersRaw();
        self.last_raw = raw;
        if (!self.snap.has_state) return;
        var m = mc.MultiClamp.meters(raw, &self.snap.state);
        // The mode the meters tell of is not the mode last read, or it has just
        // changed: the reading's scale is not to be trusted.
        if (raw.inVc(self.config.channel) != (self.snap.state.mode == .vc) or self.settle) m.valid = false;
        self.settle = false;
        self.snap.meters = m;
        self.publish();
    }

    fn between(ctx: *anyopaque, _: *mc.MultiClamp) mc.Error!void {
        const self: *Poller = @ptrCast(@alignCast(ctx));
        try self.readMeters();
    }

    fn round(self: *Poller) mc.Error!void {
        const t0 = self.clock.now();
        try self.readMeters();
        const s = try self.amp.?.readState(self.config.channel, between, self, 8);
        self.snap.read_ms = @intCast(@divTrunc(self.clock.now() - t0, ns_per_ms));
        self.take(&s);
    }

    /// A new read of the settings: what changed is logged and queued for events.tsv,
    /// after the snapshot with it is published (a recording that starts between the two
    /// has the new state in its meta.toml, and at worst the line as well).
    fn take(self: *Poller, new: *const mc.State) void {
        const old = self.snap.state;
        const had = self.snap.has_state;
        const first = !self.ever;
        self.snap.state = new.*;
        self.snap.has_state = true;
        self.snap.reads +%= 1;
        self.ever = true;
        if (had and old.mode != new.mode) {
            self.settle = true;
            self.snap.meters.valid = false;
        }
        // The first settings: the meters read on the way to them can now be scaled.
        if (!had) if (self.last_raw) |raw| {
            self.snap.meters = mc.MultiClamp.meters(raw, new);
            self.snap.meters.valid = raw.inVc(self.config.channel) == (new.mode == .vc);
        };
        self.publish();
        var buf: [200]u8 = undefined;
        if (!had) {
            log.info("channel {d}: {s}", .{ self.config.channel, mc.summary(&buf, new, .plain) });
            // Found after the run began: said whole (at the start meta.toml has it).
            if (!first or self.said_late) self.event("now {s}", .{mc.summary(&buf, new, .plain)});
            return;
        }
        mc.diff(&old, new, self, tell);
        if (old.mode != new.mode) {
            log.info("channel {d}: now {s}", .{ self.config.channel, mc.summary(&buf, new, .plain) });
            self.event("now {s}", .{mc.summary(&buf, new, .plain)});
        }
    }

    fn tell(self: *Poller, name: []const u8, was: []const u8, is: []const u8) void {
        log.info("channel {d}: {s} {s} -> {s}", .{ self.config.channel, name, was, is });
        self.event("{s} {s} -> {s}", .{ name, was, is });
    }

    // --- a question or a set from another thread -----------------------------------------

    /// Asks the amplifier now, from the window's thread (or headless's): the mode, read
    /// afresh, or one of the four settings set and read back. The poller's own round is
    /// broken off for it and begun again after. Waits for the answer, at most
    /// `timeout_ms`; with no thread running (the tests, step by step) it is done here.
    /// The only caller with a `.set` is the patch display's Apply (gui/patch.zig).
    pub fn ask(self: *Poller, req: Ask, timeout_ms: u32) Answer {
        if (self.thread == null) return self.serve(req);
        self.ask_req = req;
        self.ask_state.store(1, .release);
        self.interrupt_flag.store(true, .release);
        var waited: u32 = 0;
        while (self.ask_state.load(.acquire) != 2) : (waited += 2) {
            // Not begun in time: withdrawn, and nothing was sent. Begun: waited for to
            // the end (a set is never left half way, and every reply it waits for has a
            // time limit of its own), so that the answer read here is this question's.
            if (waited >= timeout_ms and self.ask_state.cmpxchgStrong(1, 0, .acq_rel, .acquire) == null) {
                self.interrupt_flag.store(false, .release);
                var a: Answer = .{};
                a.say("the amplifier's reader did not get to it in {d} ms: nothing was sent", .{timeout_ms});
                return a;
            }
            self.clock.sleep(2 * ns_per_ms);
        }
        const a = self.ask_ans;
        self.ask_state.store(0, .release);
        return a;
    }

    /// On the poller's thread: what was asked, if anything was.
    fn serveAsked(self: *Poller) void {
        if (self.ask_state.cmpxchgStrong(1, 3, .acq_rel, .acquire) != null) return;
        self.interrupt_flag.store(false, .release);
        self.ask_ans = self.serve(self.ask_req);
        self.ask_state.store(2, .release);
    }

    fn serve(self: *Poller, req: Ask) Answer {
        var a: Answer = .{};
        if (self.amp == null or self.snap.link != .answering) {
            a.say("the amplifier is not answering", .{});
            return a;
        }
        const amp = &self.amp.?;
        const ch = self.config.channel;
        switch (req) {
            .mode => {
                a.mode = amp.readMode(ch) catch |e| {
                    a.say("the amplifier did not answer ({t})", .{e});
                    return a;
                };
                a.ok = true;
            },
            .set => |what| {
                if (!self.snap.has_state) {
                    a.say("the amplifier's settings have not been read yet", .{});
                    return a;
                }
                const out = mc.setSetting(amp, ch, what) catch |e| {
                    switch (e) {
                        error.NotVoltageClamp => a.say("the amplifier is not in voltage clamp: nothing was sent", .{}),
                        error.OutOfRange => a.say("not a value that can be set: nothing was sent", .{}),
                        error.ScaleUnknown => a.say("the amplifier's scale for it is not known (its constants, or a filter that is not a Bessel): nothing was sent", .{}),
                        error.NotAllowed => a.say("refused by the list of what may be sent: nothing was sent", .{}),
                        else => a.say("the amplifier did not answer ({t}); what it is set to now is not known until it is read again", .{e}),
                    }
                    if (e != error.NotVoltageClamp and e != error.OutOfRange and e != error.ScaleUnknown and e != error.NotAllowed) {
                        log.warn("ch{d} set {t} failed ({t}) (by dimna): what it is set to now is not known until it is read again", .{ ch, what.field(), e });
                        self.event("set {t} failed ({t}) (by dimna)", .{ what.field(), e });
                    }
                    return a;
                };
                a.outcome = out;
                // As it was and as it reads now, in the words the section shows.
                var was_state = self.snap.state;
                var now_state = self.snap.state;
                var want_state = self.snap.state;
                for (0..out.n_fields) |k| {
                    const i = @backingInt(out.fields[k]);
                    was_state.codes[i] = out.was[k];
                    now_state.codes[i] = out.now[k];
                    want_state.codes[i] = out.wanted[k];
                }
                var b: [3][64]u8 = undefined;
                const f = what.field();
                const was = mc.valueText(&b[0], &was_state, f, .plain);
                const now = mc.valueText(&b[1], &now_state, f, .plain);
                const want = mc.valueText(&b[2], &want_state, f, .plain);
                // What it reads as is what it is: shown and followed from this turn on,
                // and not told again as a change seen.
                self.snap.state = now_state;
                self.snap.sets +%= 1;
                self.publish();
                var sent_buf: [40]u8 = undefined;
                var sw: std.Io.Writer = .fixed(&sent_buf);
                for (0..out.n_sent) |k| sw.print("{s}{s}", .{ if (k > 0) " " else "", out.sentText(k) }) catch {};
                if (out.matches()) {
                    a.ok = true;
                    a.say("{t} {s} -> {s}", .{ f, was, now });
                    log.info("ch{d} set {t} {s} -> {s} (by dimna; sent {s})", .{ ch, f, was, now, sw.buffered() });
                    self.event("set {t} {s} -> {s} (by dimna)", .{ f, was, now });
                } else {
                    a.say("{t}: asked for {s}, and the amplifier reads back {s} (sent {s}). Nothing more is sent", .{ f, want, now, sw.buffered() });
                    log.warn("ch{d} set {t} {s} -> {s} asked (by dimna; sent {s}), and the amplifier reads back {s}. Nothing more is sent", .{ ch, f, was, want, sw.buffered(), now });
                    self.event("set {t} {s} -> {s} asked, reads back {s} (by dimna)", .{ f, was, want, now });
                }
            },
        }
        return a;
    }
};

const testing = std.testing;
const FakeAmp = @import("multiclamp_fake.zig").FakeAmp;
const ManualClock = @import("ced1401_fake.zig").ManualClock;
const toml = @import("toml.zig");
const types = @import("types.zig");

fn testWall(out: *[8]u8) void {
    out.* = "14:16:08".*;
}

const Rig = struct {
    fake: FakeAmp = .{},
    clock: ManualClock = .{},
    poller: Poller = undefined,
    seen: u32 = 0,

    fn init(self: *Rig, config: mc_config.Config) void {
        self.fake.clock = self.clock.clock();
        self.poller = .init(config);
        self.poller.opener = self.fake.opener();
        self.poller.clock = self.clock.clock();
        self.poller.wall = testWall;
    }

    /// One step, and the time it asked to wait.
    fn step(self: *Rig) void {
        self.clock.now_ns += self.poller.step();
    }

    fn snap(self: *Rig) Snapshot {
        var out: Snapshot = .{};
        var seen: u32 = 0;
        _ = self.poller.read(&out, &seen);
        return out;
    }

    /// The lines queued for events.tsv since the last call, one a line.
    fn lines(self: *Rig, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        while (self.poller.changes.pop()) |e| w.print("{s} {s}\n", .{ e.kind(), e.text() }) catch unreachable;
        return w.buffered();
    }
};

test "no amplifier: the snapshot says so in one line, and it is looked for again every two seconds, with nothing sent" {
    var rig: Rig = .{};
    rig.init(.{});
    rig.fake.present = false;
    rig.step();
    var s = rig.snap();
    var buf: [400]u8 = undefined;
    try testing.expectEqual(.absent, s.link);
    try testing.expectEqualStrings("no amplifier", s.statusLine(&buf, .screen));
    try testing.expect(!s.answering());
    try testing.expect(rig.poller.looked.load(.acquire));
    // Looked for every two seconds; found when it is there, and then told of.
    for (0..100) |_| rig.step();
    try testing.expectEqual(0, rig.fake.opens);
    try testing.expect(rig.clock.now_ns >= 4 * std.time.ns_per_s);
    rig.fake.present = true;
    for (0..50) |_| rig.step();
    s = rig.snap();
    try testing.expect(s.answering());
    try testing.expectEqualStrings("VC \u{B7} 500 M\u{3A9} \u{B7} gain 1 \u{B7} 10 kHz \u{B7} hold 0 mV", s.statusLine(&buf, .screen));
    try testing.expectEqualStrings("MultiClamp 700B ch 1", s.instrument(&buf));
    try testing.expectEqualStrings("multiclamp ch1 answering: serial 00123456\nmulticlamp ch1 now VC, 500 MOhm, gain 1, 10 kHz, hold 0 mV\n", rig.lines(&buf));
    try testing.expectEqual(0, rig.fake.not_questions);

    // A node that cannot be opened, and a build with no backend: one line too.
    var denied: Rig = .{};
    denied.init(.{});
    denied.fake.denied = true;
    denied.step();
    try testing.expectEqualStrings("no amplifier: its USB node cannot be opened (packaging/70-multiclamp.rules gives access)", denied.snap().statusLine(&buf, .screen));
    // Without the table nothing is looked for at all.
    const off: Snapshot = .{};
    try testing.expectEqualStrings("no amplifier", off.statusLine(&buf, .screen));
}

test "found at the start: identity and settings in the snapshot, the meters three times a second, and no line for events.tsv" {
    var rig: Rig = .{};
    rig.init(.{});
    rig.step();
    const s = rig.snap();
    try testing.expect(s.answering());
    try testing.expectEqualStrings("00123456", s.ident.serialNumber());
    try testing.expectEqualStrings("2.0.00.25", s.ident.firmwareVersion());
    try testing.expectEqual(1, s.reads);
    // Identity (4), the meters, the mode, the slot's constants (3), 26 settings, and the
    // meters after every eighth: each 30 ms after its reply, and 50 ms of quiet first.
    try testing.expectEqual(4 + 1 + 1 + 3 + 26 + 3, rig.fake.commands);
    try testing.expectEqual(50 + 38 * 30 - 4 * 30, s.read_ms + 50);
    var buf: [400]u8 = undefined;
    try testing.expectEqualStrings("", rig.lines(&buf));
    // The next rounds: 31 questions each, in under a second; the meters valid.
    const before = rig.fake.commands;
    rig.step();
    try testing.expectEqual(before + 1 + 27 + 3, rig.fake.commands);
    const again = rig.snap();
    try testing.expectEqual(2, again.reads);
    try testing.expectEqual(31 * 30, again.read_ms);
    try testing.expect(again.meters.valid);
    try testing.expectApproxEqAbs(1.68, again.meters.i_pa, 0.01);
    try testing.expectEqualStrings("", rig.lines(&buf));
    try testing.expectEqual(0, rig.fake.not_questions);
}

test "a setting changed at the amplifier is one line for events.tsv; several are one each; a change of mode is the mode and the new state" {
    var rig: Rig = .{};
    rig.init(.{});
    rig.step();
    var buf: [600]u8 = undefined;
    rig.fake.setInt("<O1G?>", 2);
    rig.step();
    try testing.expectEqualStrings("multiclamp ch1 primary_gain 1 -> 5\n", rig.lines(&buf));
    try testing.expectEqual(1000 / 5.0 * 2, rig.snap().state.primaryScale().?.per_volt);
    // Nothing more until something changes.
    rig.step();
    rig.step();
    try testing.expectEqualStrings("", rig.lines(&buf));
    rig.fake.setInt("<I1A?>", -1792);
    rig.fake.setInt("<O1F?>", 38);
    rig.fake.setInt("<R1E?>", 1);
    rig.step();
    try testing.expectEqualStrings("multiclamp ch1 holding 0 mV -> -60 mV\nmulticlamp ch1 primary_filter 10 kHz -> 2 kHz\nmulticlamp ch1 whole_cell off -> on\n", rig.lines(&buf));
    // To current clamp: the mode, and the state whole (the settings are another slot's).
    rig.fake.setInt("<M1C?>", 1);
    rig.step();
    try testing.expectEqualStrings("multiclamp ch1 mode VC -> IC\nmulticlamp ch1 now IC, 500 MOhm, gain 1, 10 kHz, hold 0 pA\n", rig.lines(&buf));
    // The reading right after is not shown; the one after that is.
    try testing.expect(!rig.snap().meters.valid);
    rig.step();
    try testing.expect(rig.snap().meters.valid);
    try testing.expectEqualStrings("", rig.lines(&buf));
    try testing.expectEqual(0, rig.fake.not_questions);
}

test "one reply missed is tried again; the amplifier gone is 'not answering since', looked for every two seconds, and told of when it is back with what changed meanwhile" {
    var rig: Rig = .{};
    rig.init(.{});
    rig.step();
    var buf: [600]u8 = undefined;
    // One reply late: the round is given up and made again; nothing is said.
    rig.fake.late_next = true;
    rig.step();
    try testing.expectEqual(.answering, rig.snap().link);
    rig.step();
    try testing.expectEqual(3 - 1, rig.snap().reads);
    try testing.expectEqualStrings("", rig.lines(&buf));

    // Unplugged.
    rig.fake.present = false;
    rig.step();
    var s = rig.snap();
    try testing.expectEqual(.lost, s.link);
    try testing.expectEqualStrings("amplifier not answering since 14:16:08", s.statusLine(&buf, .screen));
    try testing.expect(!s.answering() and !s.meters.valid);
    // The last settings read are still there to be shown as they were.
    try testing.expect(s.has_state);
    try testing.expectEqualStrings("multiclamp ch1 not answering (NoDevice)\n", rig.lines(&buf));
    const opens = rig.fake.opens;
    const t0 = rig.clock.now_ns;
    while (rig.clock.now_ns < t0 + 10 * std.time.ns_per_s) rig.step();
    try testing.expectEqual(opens, rig.fake.opens);
    try testing.expectEqualStrings("", rig.lines(&buf));

    // Back, with the gain changed while it was away (at Commander, in the VM).
    rig.fake.present = true;
    rig.fake.setInt("<O1P?>", 1);
    while (rig.snap().link != .answering or rig.snap().reads < 3) rig.step();
    s = rig.snap();
    try testing.expect(s.answering());
    try testing.expectEqualStrings("multiclamp ch1 answering again\nmulticlamp ch1 primary_gain 1 -> 10\n", rig.lines(&buf));

    // There but silent (two rounds without a reply): not answering, and back again.
    rig.fake.silent = true;
    rig.step();
    try testing.expectEqual(.answering, rig.snap().link);
    rig.step();
    try testing.expectEqual(.lost, rig.snap().link);
    try testing.expectEqualStrings("multiclamp ch1 not answering (Timeout)\n", rig.lines(&buf));
    for (0..200) |_| rig.step();
    try testing.expectEqual(.lost, rig.snap().link);
    rig.fake.silent = false;
    for (0..200) |_| rig.step();
    try testing.expect(rig.snap().answering());
    try testing.expectEqualStrings("multiclamp ch1 answering again\n", rig.lines(&buf));
    try testing.expectEqual(0, rig.fake.not_questions);
}

test "replies another program left are not taken for the identity or the settings" {
    var rig: Rig = .{};
    rig.init(.{});
    rig.fake.leaveStale("1:\r");
    rig.fake.leaveStale("+02066:\r");
    rig.step();
    const s = rig.snap();
    try testing.expect(s.answering());
    try testing.expectEqualStrings("MultiClamp 700B", s.ident.modelName());
    try testing.expectEqual(.vc, s.state.mode);
    try testing.expectEqual(2, rig.poller.amp.?.stale);
}

test "a serial number in the config: another amplifier is not read" {
    var config: mc_config.Config = .{};
    @memcpy(config.serial_buf[0..8], "00999999");
    config.serial_len = 8;
    var rig: Rig = .{};
    rig.init(config);
    rig.step();
    var buf: [200]u8 = undefined;
    const s = rig.snap();
    try testing.expectEqual(.absent, s.link);
    try testing.expectEqualStrings("no amplifier: the one connected has another serial number than the config's", s.statusLine(&buf, .screen));
    // Only the four questions of who it is went out.
    try testing.expectEqual(4, rig.fake.commands);
    @memcpy(config.serial_buf[0..8], "00123456");
    var right: Rig = .{};
    right.init(config);
    right.step();
    try testing.expect(right.snap().answering());
}

test "channel 2: its own questions" {
    var rig: Rig = .{};
    rig.init(.{ .channel = 2 });
    rig.step();
    const s = rig.snap();
    try testing.expect(s.answering());
    try testing.expectEqual(2, s.state.channel);
    var buf: [100]u8 = undefined;
    try testing.expectEqualStrings("MultiClamp 700B ch 2", s.instrument(&buf));
    try testing.expectEqualStrings("<C2SR?>", rig.fake.lastCommand(0));
    try testing.expectApproxEqAbs(0.076, s.meters.v_mv, 0.01);
}

test "the config against the amplifier: the current channel's per_volt and the command's mV per volt, a line each where they differ" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const doc = try toml.parse(arena_state.allocator(),
        \\[ced1401]
        \\dac_limit_mv = 500
        \\[[ced1401.channel]]
        \\input = 0
        \\name = "Im1"
        \\units = "pA"
        \\per_volt = 2000
        \\[[ced1401.channel]]
        \\input = 1
        \\name = "Vcmd1"
        \\units = "mV"
        \\per_volt = 20
        \\[ced1401.test_pulse]
        \\command_mv_per_v = 20
        \\current = "Im1"
        \\command = "Vcmd1"
        \\[multiclamp]
        \\channel = 1
    , null);
    var cd: ced_config.Diagnostics = .{};
    const ced = try ced_config.read(doc, &cd);
    var md: mc_config.Diagnostics = .{};
    var amp_config = (try mc_config.read(doc, &md)).?;
    const expect = Expect.from(&amp_config, &ced);
    try testing.expectEqualStrings("Im1", expect.name());
    try testing.expectEqual(2000, expect.primary.?.per_volt);
    try testing.expectEqual(20, expect.command_mv_per_v.?);

    var rig: Rig = .{};
    rig.init(amp_config);
    rig.step();
    var bufs: [2][320]u8 = undefined;
    var w = expect.warnings(&rig.snap(), &bufs);
    try testing.expectEqual(null, w[0]);
    try testing.expectEqual(null, w[1]);
    // The gain turned to 10 at the amplifier.
    rig.fake.setInt("<O1P?>", 1);
    rig.step();
    w = expect.warnings(&rig.snap(), &bufs);
    try testing.expectEqualStrings("config says 2000 pA/V for Im1; the amplifier is set to 200 pA/V (500 M\u{3A9}, gain 10)", w[0].?);
    try testing.expectEqual(null, w[1]);
    // And the command sensitivity to 100 mV/V: both lines.
    rig.fake.setInt("<I1G?>", 2);
    rig.step();
    w = expect.warnings(&rig.snap(), &bufs);
    try testing.expect(w[0] != null);
    try testing.expectEqualStrings("config says 20 mV/V of command; the amplifier is set to 100 mV/V", w[1].?);
    // Not answering: nothing is said of scales that are not known.
    rig.fake.present = false;
    rig.step();
    w = expect.warnings(&rig.snap(), &bufs);
    try testing.expectEqual(null, w[0]);
    try testing.expectEqual(null, w[1]);

    // `primary` names the channel, when the pulse's current is not it; a name that is
    // no channel's is said.
    @memcpy(amp_config.primary_buf[0..5], "Vcmd1");
    amp_config.primary_len = 5;
    const other = Expect.from(&amp_config, &ced);
    try testing.expectEqualStrings("Vcmd1", other.name());
    try testing.expectEqual(.mV, other.primary.?.units);
    var buf: [400]u8 = undefined;
    try testing.expectEqual(null, primaryMistake(&buf, &amp_config, &ced));
    @memcpy(amp_config.primary_buf[0..4], "Im_1");
    amp_config.primary_len = 4;
    try testing.expectEqualStrings("[multiclamp]: primary = \"Im_1\" is not the name of a [[ced1401.channel]] (did you mean \"Im1\"?); it can be: \"Im1\", \"Vcmd1\"", primaryMistake(&buf, &amp_config, &ced).?);
    try testing.expectEqual(null, Expect.from(&amp_config, &ced).primary);
}

test "the poller on its own thread: started, read from another thread, stopped at once" {
    var fake: FakeAmp = .{};
    var poller: Poller = .init(.{});
    poller.opener = fake.opener();
    // Quick, so that the test is: hardly a pace, a short pause.
    poller.round_gap_ns = 2 * ns_per_ms;
    poller.pace_ns = ns_per_ms / 4;
    try poller.start();
    try testing.expect(poller.waitLooked(5000));
    var s: Snapshot = .{};
    var seen: u32 = 0;
    var tries: usize = 0;
    while (!(poller.read(&s, &seen) and s.reads >= 2) and tries < 2000) : (tries += 1) mc.Clock.system.sleep(5 * ns_per_ms);
    try testing.expect(s.answering());
    const t0 = mc.Clock.system.now();
    poller.stop();
    // Within a reply's time, not a round's.
    try testing.expect(mc.Clock.system.now() - t0 < 600 * ns_per_ms);
    try testing.expectEqual(0, fake.not_questions);
    try testing.expect(!fake.open_now);
}

test "dimna's sets: each press sends what Commander sends for it (the captures), reads it back, and is a line of its own; nothing else is sent" {
    var rig: Rig = .{};
    rig.init(.{});
    rig.step();
    var buf: [600]u8 = undefined;
    _ = rig.lines(&buf);
    const Case = struct { what: mc.Setting, sent: []const []const u8, said: []const u8 };
    const cases = [_]Case{
        // Holding (20261208_160157_02_holding_mode_gain and session/20261208_161923).
        .{ .what = .{ .holding_mv = -60 }, .sent = &.{"<I1A-1792>"}, .said = "holding 0 mV -> -60 mV" },
        .{ .what = .{ .holding_mv = -90 }, .sent = &.{"<I1A-2695>"}, .said = "holding -60 mV -> -90 mV" },
        .{ .what = .{ .holding_mv = -30 }, .sent = &.{"<I1A-888>"}, .said = "holding -90 mV -> -30 mV" },
        .{ .what = .{ .holding_mv = 30 }, .sent = &.{"<I1A918>"}, .said = "holding -30 mV -> 30 mV" },
        .{ .what = .{ .holding_mv = 60 }, .sent = &.{"<I1A1822>"}, .said = "holding 30 mV -> 60 mV" },
        .{ .what = .{ .holding_mv = 0 }, .sent = &.{"<I1A15>"}, .said = "holding 60 mV -> 0 mV" },
        // Gain: one command within the 1-2-5 stage; across x10, the stage that lowers it
        // first (5 -> 10: <O1G0> <O1P1>; 10 -> 5: <O1P0> <O1G2>), as Commander's wheel.
        .{ .what = .{ .primary_gain = 2 }, .sent = &.{"<O1G1>"}, .said = "primary_gain 1 -> 2" },
        .{ .what = .{ .primary_gain = 5 }, .sent = &.{"<O1G2>"}, .said = "primary_gain 2 -> 5" },
        .{ .what = .{ .primary_gain = 10 }, .sent = &.{ "<O1G0>", "<O1P1>" }, .said = "primary_gain 5 -> 10" },
        .{ .what = .{ .primary_gain = 20 }, .sent = &.{"<O1G1>"}, .said = "primary_gain 10 -> 20" },
        .{ .what = .{ .primary_gain = 10 }, .sent = &.{"<O1G0>"}, .said = "primary_gain 20 -> 10" },
        .{ .what = .{ .primary_gain = 5 }, .sent = &.{ "<O1P0>", "<O1G2>" }, .said = "primary_gain 10 -> 5" },
        .{ .what = .{ .primary_gain = 1 }, .sent = &.{"<O1G0>"}, .said = "primary_gain 5 -> 1" },
        // The Bessel's corner.
        .{ .what = .{ .primary_filter_hz = 2000 }, .sent = &.{"<O1F38>"}, .said = "primary_filter 10 kHz -> 2 kHz" },
        .{ .what = .{ .primary_filter_hz = 10_000 }, .sent = &.{"<O1F47>"}, .said = "primary_filter 2 kHz -> 10 kHz" },
        // The external command sensitivity (20261211_gains_feedback_resistor).
        .{ .what = .{ .command_index = 2 }, .sent = &.{"<I1G2>"}, .said = "command_sensitivity 20 mV/V -> 100 mV/V" },
        .{ .what = .{ .command_index = 0 }, .sent = &.{"<I1G0>"}, .said = "command_sensitivity 100 mV/V -> off" },
        .{ .what = .{ .command_index = 1 }, .sent = &.{"<I1G1>"}, .said = "command_sensitivity off -> 20 mV/V" },
    };
    var sets: usize = 0;
    for (cases) |c| {
        const a = rig.poller.ask(.{ .set = c.what }, 1000);
        testing.expect(a.ok) catch |e| {
            std.debug.print("{any}: {s}\n", .{ c.what, a.text() });
            return e;
        };
        try testing.expectEqualStrings(c.said, a.text());
        try testing.expectEqual(sets + c.sent.len, rig.fake.sets);
        for (c.sent, 0..) |cmd, k| try testing.expectEqualStrings(cmd, rig.fake.setCommand(sets + k));
        sets += c.sent.len;
        var want: [200]u8 = undefined;
        try testing.expectEqualStrings(try std.fmt.bufPrint(&want, "multiclamp ch1 set {s} (by dimna)\n", .{c.said}), rig.lines(&buf));
        // Read again: the amplifier is as set, and that is no change seen.
        rig.step();
        try testing.expectEqualStrings("", rig.lines(&buf));
    }
    // Every command that was not a question was one of these.
    try testing.expectEqual(sets, rig.fake.not_questions);

    // Refused, with nothing sent: beyond +-200 mV, a gain or a corner not on Commander's
    // lists.
    for ([_]mc.Setting{ .{ .holding_mv = 250 }, .{ .holding_mv = -200.5 }, .{ .primary_gain = 3 }, .{ .primary_filter_hz = 2100 }, .{ .command_index = 3 } }) |what| {
        const a = rig.poller.ask(.{ .set = what }, 1000);
        try testing.expect(!a.ok);
        try testing.expectEqualStrings("not a value that can be set: nothing was sent", a.text());
    }
    try testing.expectEqual(sets, rig.fake.not_questions);

    // The amplifier sets something else than was asked (here: nothing): said, not retried.
    rig.fake.ignore_sets = true;
    var a = rig.poller.ask(.{ .set = .{ .holding_mv = -10 } }, 1000);
    try testing.expect(!a.ok);
    try testing.expectEqualStrings("holding: asked for -10 mV, and the amplifier reads back 0 mV (sent <I1A-286>). Nothing more is sent", a.text());
    try testing.expectEqualStrings("multiclamp ch1 set holding 0 mV -> -10 mV asked, reads back 0 mV (by dimna)\n", rig.lines(&buf));
    try testing.expectEqual(sets + 1, rig.fake.not_questions);
    rig.fake.ignore_sets = false;
    sets += 1;

    // Current clamp, read afresh at the press: nothing is sent.
    rig.fake.setInt("<M1C?>", 1);
    a = rig.poller.ask(.{ .set = .{ .primary_gain = 2 } }, 1000);
    try testing.expectEqualStrings("the amplifier is not in voltage clamp: nothing was sent", a.text());
    a = rig.poller.ask(.mode, 1000);
    try testing.expect(a.ok and a.mode == .ic);
    rig.fake.setInt("<M1C?>", 0);
    // Not answering: nothing is sent, nor can be.
    rig.fake.present = false;
    rig.step();
    rig.step();
    a = rig.poller.ask(.{ .set = .{ .primary_gain = 2 } }, 1000);
    try testing.expectEqualStrings("the amplifier is not answering", a.text());
    a = rig.poller.ask(.mode, 1000);
    try testing.expect(!a.ok);
    try testing.expectEqual(sets, rig.fake.not_questions);
}

test "the scales followed: the config's until the amplifier answers, then its gain's and its command's; the last it said when it stops answering" {
    var rig: Rig = .{};
    rig.init(.{});
    var e: Expect = .{ .primary = .{ .units = .pA, .per_volt = 2000 }, .command_mv_per_v = 20, .channel = 0 };
    var s: Scales = .fromConfig(&e);
    try testing.expectEqual(2000, s.pa_per_v);
    try testing.expect(!s.pa_from_amp and !s.command_from_amp);
    rig.step();
    var snap = rig.snap();
    s = s.follow(&e, &snap);
    try testing.expect(s.pa_from_amp and s.command_from_amp and !s.stale);
    try testing.expectEqual(2000, s.pa_per_v);
    rig.fake.setInt("<O1G?>", 2);
    rig.fake.setInt("<I1G?>", 2);
    rig.step();
    snap = rig.snap();
    const t = s.follow(&e, &snap);
    try testing.expect(!t.eql(s));
    try testing.expectEqual(400, t.pa_per_v);
    try testing.expectEqual(100, t.command_mv_per_v);
    try testing.expectEqual(types.ScaleCommand{ .pa_per_v = 400, .command_mv_per_v = 100, .channel = 0 }, t.command(&e));
    rig.fake.present = false;
    rig.step();
    rig.step();
    snap = rig.snap();
    const u = t.follow(&e, &snap);
    try testing.expect(u.stale and u.eql(t));
    // A config with no table: nothing is followed.
    const off: Snapshot = .{};
    try testing.expect(Scales.fromConfig(&e).follow(&e, &off).eql(Scales.fromConfig(&e)));
    e.channel = null;
}
