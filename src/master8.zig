//! The A.M.P.I. Master-8 pulse generator over its serial line: what dimna may send it,
//! and the box's state as dimna reads it.
//!
//! The protocol is the box's front-panel keys as ASCII letters, with no framing and no
//! acknowledgement: sending a letter is pressing the key. master8 (vendor/master8, by the
//! same author, MIT) has the keystrokes and the manual's limits (`protocol`), the parser
//! of the box's CHECK replies, written against replies captured from the real box
//! (`readback`), and a fake box (`sim`). This file adds what dimna allows itself:
//!
//! - **Two allowed lists**, checked in the one function that writes to the line for each
//!   (`Box.query`, `Box.set`). Read-backs: `H A E` (the whole paradigm: the links, every
//!   channel's mode and times), `H c E` (one channel), `H X E` (the links). Sets: a
//!   channel to OFF, TRIG or TRAIN (`O c E`, `G c E`, `N c E`), its duration, delay or
//!   interval (`D c m E x E`, `L c ...`, `I c ...`, with an exponent of 0, 3 or 6 and a
//!   mantissa the box holds exactly) and its pulses in a train (`M c n E 0 E`, or
//!   `E 1 E` above 9,999). Nothing else: no paradigm switch (`A p E`), no clearing a
//!   paradigm or the memory (`O A A E`, `O A A A E`), no all off (`O A E`), no links
//!   (`X`, `Z`), no manual trigger (a digit alone), no echo (`B`), no FREE-RUN, DC or
//!   GATE, which would put out pulses or a level with no trigger.
//! - **A set that is checked and read back** (`setChannel`): the channel and the links
//!   are read afresh; the change is refused if the channel is no longer what the window
//!   showed, or if the manual's limits (Table 1, with the channel's other settings) would
//!   be broken; then the keys go out once, and the channel is read back. A difference is
//!   reported, never sent again.
//!
//! Serial-sent keys arrive with USB jitter of milliseconds: dimna never takes a time from
//! the PC side for a pulse. The box's output, wired to an ADC of the 1401, says when it
//! fired.

const std = @import("std");
const lib = @import("master8");
const ced1401 = @import("ced1401.zig");

pub const protocol = lib.protocol;
pub const readback = lib.readback;
pub const Sim = lib.sim.Sim;
pub const Clock = ced1401.Clock;
pub const Mode = protocol.Mode;
pub const Quantity = protocol.Quantity;
pub const Paradigm = readback.Paradigm;
pub const ChannelState = readback.ChannelState;
pub const Links = readback.Links;

const ns_per_ms = std.time.ns_per_ms;

pub const Error = error{
    /// The keys are not on the allowed list. Nothing was sent.
    NotAllowed,
    /// No reply, or none that was whole, in the time allowed.
    Timeout,
    /// A reply that is not what the read-back should get.
    BadReply,
    /// No such port.
    NotFound,
    /// The port may not be opened by this user (the udev rule).
    AccessDenied,
    /// Another program has the port.
    Busy,
    /// The port went away (the box switched off or unplugged).
    NoDevice,
    Io,
    /// This build cannot open a serial port.
    Unsupported,
    /// The caller is stopping. Nothing more was sent.
    Cancelled,
};

// --- the allowed lists -------------------------------------------------------------------

/// Whether `keys` is a read-back dimna sends: `HAE`, `HXE`, or `H1E` to `H8E`.
pub fn queryAllowed(keys: []const u8) bool {
    if (std.mem.eql(u8, keys, "HAE") or std.mem.eql(u8, keys, "HXE")) return true;
    return keys.len == 3 and keys[0] == 'H' and keys[1] >= '1' and keys[1] <= '8' and keys[2] == 'E';
}

/// The modes a channel may be switched to from dimna. FREE-RUN puts out pulses with no
/// trigger, and DC a level; GATE's code in the box's replies has not been seen.
pub const settable_modes = [_]Mode{ .off, .trig, .train };

pub fn modeSettable(m: Mode) bool {
    return std.mem.indexOfScalar(Mode, &settable_modes, m) != null;
}

/// Whether `keys` is a set dimna may send: a mode of `settable_modes`, or one time or the
/// count of one channel, written exactly as `protocol` writes it for a value within the
/// manual's ranges. Anything else, however near, is refused.
pub fn setAllowed(keys: []const u8) bool {
    const change = Change.parse(keys) orelse return false;
    const canon = change.keys() catch return false;
    return std.mem.eql(u8, canon.slice(), keys);
}

/// What can be set of a channel.
pub const Field = enum {
    mode,
    duration,
    delay,
    interval,
    /// M: pulses in a train.
    pulses,

    pub fn name(f: Field) []const u8 {
        return switch (f) {
            .mode => "mode",
            .duration => "duration",
            .delay => "delay",
            .interval => "interval",
            .pulses => "pulses",
        };
    }
    fn param(f: Field) ?protocol.Param {
        return switch (f) {
            .mode => null,
            .duration => .duration,
            .delay => .delay,
            .interval => .interval,
            .pulses => .m,
        };
    }
};

/// One change of one channel: what Apply sends.
pub const Change = struct {
    channel: u8,
    field: Field,
    mode: Mode = .off,
    /// For the times.
    ns: u64 = 0,
    /// For `pulses`.
    count: u32 = 0,

    pub fn keys(c: Change) (protocol.Error || error{NotAllowed})!protocol.Keys {
        return switch (c.field) {
            .mode => if (modeSettable(c.mode)) protocol.setMode(c.channel, c.mode) else error.NotAllowed,
            .pulses => protocol.setM(c.channel, c.count),
            else => protocol.setTime(c.field.param().?, c.channel, c.ns),
        };
    }

    /// The change that `k` would make, if it is one of the forms a set takes. Not a check
    /// of its value: `setAllowed` writes it again and compares.
    pub fn parse(k: []const u8) ?Change {
        if (k.len < 3 or k[1] < '1' or k[1] > '8' or k[k.len - 1] != 'E') return null;
        const ch = k[1] - '0';
        switch (k[0]) {
            'O', 'G', 'N' => {
                if (k.len != 3) return null;
                return .{ .channel = ch, .field = .mode, .mode = switch (k[0]) {
                    'O' => .off,
                    'G' => .trig,
                    else => .train,
                } };
            },
            'D', 'L', 'I', 'M' => {},
            else => return null,
        }
        // `<mantissa> E <exponent> E`
        const body = k[2 .. k.len - 1];
        const e = std.mem.indexOfScalar(u8, body, 'E') orelse return null;
        const mant = body[0..e];
        const exp = body[e + 1 ..];
        if (exp.len != 1 or mant.len == 0 or mant.len > 5) return null;
        var m: u64 = 0;
        var frac: u8 = 0;
        var point = false;
        for (mant) |c| switch (c) {
            '0'...'9' => {
                m = m * 10 + (c - '0');
                if (point) frac += 1;
            },
            '.' => {
                if (point) return null;
                point = true;
            },
            else => return null,
        };
        if (k[0] == 'M') {
            if (point) return null;
            const n: u64 = switch (exp[0]) {
                '0' => m,
                '1' => m * 10,
                else => return null,
            };
            return .{ .channel = ch, .field = .pulses, .count = std.math.cast(u32, n) orelse return null };
        }
        const unit: u64 = switch (exp[0]) {
            '0' => std.time.ns_per_s,
            '3' => ns_per_ms,
            '6' => std.time.ns_per_us,
            else => return null,
        };
        const div = std.math.powi(u64, 10, frac) catch return null;
        if ((m * unit) % div != 0) return null;
        return .{ .channel = ch, .field = switch (k[0]) {
            'D' => .duration,
            'L' => .delay,
            else => .interval,
        }, .ns = m * unit / div };
    }
};

// --- the line to the box -------------------------------------------------------------------

/// A byte stream to the box: its serial port, or the fake (master8_fake.zig).
pub const Line = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        write: *const fn (ctx: *anyopaque, bytes: []const u8) Error!void,
        /// Waits up to `timeout_ms` for a first byte; 0 bytes on a timeout.
        read: *const fn (ctx: *anyopaque, buf: []u8, timeout_ms: u32) Error!usize,
        /// Whether the port is still there (nothing is sent to find out).
        alive: *const fn (ctx: *anyopaque) bool,
        close: *const fn (ctx: *anyopaque) void,
    };

    pub fn write(l: Line, bytes: []const u8) Error!void {
        return l.vtable.write(l.ctx, bytes);
    }
    pub fn read(l: Line, buf: []u8, timeout_ms: u32) Error!usize {
        return l.vtable.read(l.ctx, buf, timeout_ms);
    }
    pub fn alive(l: Line) bool {
        return l.vtable.alive(l.ctx);
    }
    pub fn close(l: Line) void {
        l.vtable.close(l.ctx);
    }
};

/// Opens the line: the system's serial port (`SerialOpener`) or the fake.
pub const Opener = struct {
    ctx: *anyopaque,
    openFn: *const fn (ctx: *anyopaque, port: []const u8, baud: u32) Error!Line,

    pub fn open(o: Opener, port: []const u8, baud: u32) Error!Line {
        return o.openFn(o.ctx, port, baud);
    }
};

/// The serial port, through master8's `serial` (termios, or Win32 COM). One port at a
/// time.
pub const SerialOpener = struct {
    port: ?lib.serial.Port = null,
    path_buf: [96]u8 = undefined,
    path_len: usize = 0,

    pub fn opener(self: *SerialOpener) Opener {
        return .{ .ctx = self, .openFn = open };
    }

    const vtable: Line.VTable = .{ .write = write, .read = read, .alive = alive, .close = close };

    fn open(ctx: *anyopaque, path: []const u8, baud: u32) Error!Line {
        const self: *SerialOpener = @ptrCast(@alignCast(ctx));
        if (self.port != null) return error.Busy;
        if (path.len > self.path_buf.len) return error.NotFound;
        self.port = lib.serial.Port.open(path, .{ .baud = baud }) catch |e| return switch (e) {
            error.PortNotFound, error.InvalidPortName => error.NotFound,
            error.PortBusy => error.Busy,
            error.AccessDenied => error.AccessDenied,
            else => error.Io,
        };
        @memcpy(self.path_buf[0..path.len], path);
        self.path_len = path.len;
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn write(ctx: *anyopaque, bytes: []const u8) Error!void {
        const self: *SerialOpener = @ptrCast(@alignCast(ctx));
        self.port.?.write(bytes) catch return error.Io;
    }
    fn read(ctx: *anyopaque, buf: []u8, timeout_ms: u32) Error!usize {
        const self: *SerialOpener = @ptrCast(@alignCast(ctx));
        return self.port.?.read(buf, timeout_ms) catch error.Io;
    }
    fn alive(ctx: *anyopaque) bool {
        const self: *SerialOpener = @ptrCast(@alignCast(ctx));
        if (@import("builtin").os.tag == .windows) {
            return true;
        } else {
            // A USB serial port that is unplugged loses its node.
            var path_z: [97]u8 = undefined;
            @memcpy(path_z[0..self.path_len], self.path_buf[0..self.path_len]);
            path_z[self.path_len] = 0;
            return std.c.access(@ptrCast(&path_z), 0) == 0;
        }
    }
    fn close(ctx: *anyopaque) void {
        const self: *SerialOpener = @ptrCast(@alignCast(ctx));
        if (self.port) |*p| p.close();
        self.port = null;
    }
};

/// The box on an open line: read-backs and sets, each through its allowed list.
pub const Box = struct {
    line: Line,
    clock: Clock = .system,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// The gap between two keys of a set. The box took 3-key read-backs at full speed;
    /// master8 keeps 2 ms for longer strings until measured.
    key_gap_ns: u64 = 2 * ns_per_ms,
    /// The wait for the first byte of a reply, and the silence after which a reply that
    /// never looked whole is given up. The box pauses about 630 ms inside its `H A E`
    /// reply, so the silence must be well above that.
    first_byte_ms: u32 = 1000,
    quiet_ms: u32 = 1500,
    max_reply_ms: u32 = 5000,
    reply_buf: [2048]u8 = undefined,
    reply_len: usize = 0,
    /// Every set's keys and every read-back's, in order: the last few (for the log, and
    /// for the tests, which hold them against the lists).
    sent_log: [16][16]u8 = undefined,
    sent_len: [16]u8 = @splat(0),
    sent_count: usize = 0,

    fn logSent(self: *Box, keys: []const u8) void {
        const i = self.sent_count % self.sent_log.len;
        const n = @min(keys.len, self.sent_log[i].len);
        @memcpy(self.sent_log[i][0..n], keys[0..n]);
        self.sent_len[i] = @intCast(n);
        self.sent_count += 1;
    }

    /// The `back`-th keys sent before the last (0: the last).
    pub fn sentText(self: *const Box, back: usize) []const u8 {
        if (back >= self.sent_count or back >= self.sent_log.len) return "";
        const i = (self.sent_count - 1 - back) % self.sent_log.len;
        return self.sent_log[i][0..self.sent_len[i]];
    }

    fn cancelled(self: *const Box) bool {
        return if (self.cancel) |c| c.load(.acquire) else false;
    }

    /// Bytes no request asked for (another program's reply, or an echo): read away.
    fn drain(self: *Box) Error!void {
        var junk: [256]u8 = undefined;
        var rounds: usize = 0;
        while (rounds < 64 and try self.line.read(&junk, 0) > 0) : (rounds += 1) {}
    }

    fn writeKeys(self: *Box, keys: []const u8, gap_ns: u64) Error!void {
        self.logSent(keys);
        for (keys, 0..) |b, i| {
            if (self.cancelled()) return error.Cancelled;
            try self.line.write(&.{b});
            if (gap_ns > 0 and i + 1 < keys.len) self.clock.sleep(gap_ns);
        }
    }

    /// Sends the read-back `keys` (refused unless on the list) and returns the reply,
    /// whole: as soon as master8's `readback.complete` says so, else after `quiet_ms` of
    /// silence. Valid until the next call.
    pub fn query(self: *Box, keys: []const u8) Error![]const u8 {
        if (!queryAllowed(keys)) return error.NotAllowed;
        try self.drain();
        // Read-backs went at full speed on the real box.
        try self.writeKeys(keys, 0);
        self.reply_len = 0;
        const start = self.clock.now();
        var last: ?i128 = null;
        while (true) {
            if (self.cancelled()) return error.Cancelled;
            const now = self.clock.now();
            const elapsed: i64 = @intCast(@divTrunc(now - start, ns_per_ms));
            if (elapsed >= self.max_reply_ms) break;
            const left: i64 = if (last) |t|
                @as(i64, self.quiet_ms) - @as(i64, @intCast(@divTrunc(now - t, ns_per_ms)))
            else
                @as(i64, self.first_byte_ms) - elapsed;
            if (left <= 0) break;
            if (self.reply_len == self.reply_buf.len) return error.BadReply;
            const n = try self.line.read(self.reply_buf[self.reply_len..], @intCast(@min(left, 50)));
            if (n > 0) {
                self.reply_len += n;
                last = self.clock.now();
                if (readback.complete(keys, self.reply_buf[0..self.reply_len])) return self.reply_buf[0..self.reply_len];
            }
        }
        return if (self.reply_len == 0) error.Timeout else error.BadReply;
    }

    /// Sends the set `keys`, refused unless on the list, paced. No read-back: `setChannel`
    /// reads back.
    pub fn set(self: *Box, keys: []const u8) Error!void {
        if (!setAllowed(keys)) return error.NotAllowed;
        try self.drain();
        try self.writeKeys(keys, self.key_gap_ns);
    }

    pub fn readParadigm(self: *Box) Error!Paradigm {
        return readback.parseParadigm(try self.query(protocol.check_all)) catch error.BadReply;
    }

    pub fn readChannel(self: *Box, ch: u8) Error!ChannelState {
        const k = protocol.checkChannel(ch) catch return error.NotAllowed;
        const r = readback.parseChannel(try self.query(k.slice())) catch return error.BadReply;
        if (r.channel != ch) return error.BadReply;
        return r.state;
    }

    pub fn readLinks(self: *Box) Error!Links {
        return readback.parseConnections(try self.query(protocol.check_connections)) catch error.BadReply;
    }
};

// --- a set, checked and read back -----------------------------------------------------------

pub const SetError = Error || error{
    /// The channel, read now, is not what the window showed as "was": nothing was sent.
    ChangedMeanwhile,
    /// The manual's limits would be broken (`SetOutcome.violation`): nothing was sent.
    WouldViolate,
    /// A value the box cannot hold exactly, or out of its range: nothing was sent.
    OutOfRange,
};

pub const SetOutcome = struct {
    change: Change,
    /// The channel as read just before, and just after.
    was: ChannelState = .{},
    now: ChannelState = .{},
    sent: protocol.Keys = .{},
    violation: ?protocol.Violation = null,

    /// The channel reads back what was asked.
    pub fn matches(o: *const SetOutcome) bool {
        return fieldEql(o.now, applied(o.was, o.change), o.change.field);
    }
};

/// The value of `field` in `st`, as the box holds it: equal when both are unset, or both
/// hold the same nanoseconds (or count).
pub fn fieldEql(a: ChannelState, b: ChannelState, field: Field) bool {
    return switch (field) {
        .mode => a.mode == b.mode,
        else => {
            const p = field.param().?;
            const qa = a.params.get(p);
            const qb = b.params.get(p);
            if (qa == null or qb == null) return qa == null and qb == null;
            if (field == .pulses) return qa.?.toCount() == qb.?.toCount();
            return qa.?.toNanoseconds() == qb.?.toNanoseconds();
        },
    };
}

/// A quantity as the box would hold `ns` (or a count): for comparing, not for sending.
fn quantityOf(ns: u64) Quantity {
    var m = ns;
    var p: i8 = -9;
    while (m % 10 == 0 and m > 0) : (p += 1) m /= 10;
    return .{ .m = @intCast(@min(m, std.math.maxInt(u32))), .p = p };
}

/// `st` with the change made: what the channel will be.
pub fn applied(st: ChannelState, c: Change) ChannelState {
    var s = st;
    switch (c.field) {
        .mode => s.mode = c.mode,
        .duration => s.params.duration = quantityOf(c.ns),
        .delay => s.params.delay = quantityOf(c.ns),
        .interval => s.params.interval = quantityOf(c.ns),
        .pulses => s.params.m = .{ .m = c.count, .p = 0 },
    }
    return s;
}

/// The first of the manual's rules (Table 1, and those between a channel's values) that
/// `c` would break on a channel that holds `st`, with the box's `links`. Null: none.
pub fn wouldViolate(st: ChannelState, links: Links, c: Change) ?protocol.Violation {
    var next = lib.device.settingsFrom(st, links, c.channel);
    switch (c.field) {
        .mode => next.mode = c.mode,
        .duration => next.duration = c.ns,
        .delay => next.delay = c.ns,
        .interval => next.interval = c.ns,
        .pulses => next.m = c.count,
    }
    return protocol.check(next);
}

/// Change `c`, checked, sent once and read back. `shown`: the channel as the window
/// showed it when the change was asked for; if the box holds another value of the field
/// now, nothing is sent. Read-backs before and after; the one set in between.
pub fn setChannel(box: *Box, c: Change, shown: ?ChannelState, out: *SetOutcome) SetError!void {
    out.* = .{ .change = c };
    if (c.channel < 1 or c.channel > 8) return error.NotAllowed;
    if (c.field == .mode and !modeSettable(c.mode)) return error.NotAllowed;
    const keys = c.keys() catch |e| return switch (e) {
        error.NotAllowed => error.NotAllowed,
        else => error.OutOfRange,
    };
    if (!setAllowed(keys.slice())) return error.NotAllowed;
    out.was = try box.readChannel(c.channel);
    out.now = out.was;
    if (shown) |s| if (!fieldEql(s, out.was, c.field)) return error.ChangedMeanwhile;
    const links = try box.readLinks();
    if (wouldViolate(out.was, links, c)) |v| {
        out.violation = v;
        return error.WouldViolate;
    }
    out.sent = keys;
    try box.set(keys.slice());
    out.now = try box.readChannel(c.channel);
}

// --- words --------------------------------------------------------------------------------

/// A mode as the window and the recording name it.
pub fn modeName(m: Mode) []const u8 {
    return switch (m) {
        .off => "OFF",
        .free_run => "FREE-RUN",
        .train => "TRAIN",
        .trig => "TRIG",
        .dc => "DC",
        .gate => "GATE",
    };
}

pub fn modeFromName(s: []const u8) ?Mode {
    for (std.enums.values(Mode)) |m| if (std.ascii.eqlIgnoreCase(s, modeName(m))) return m;
    return null;
}

/// Whether `field` does anything in `mode` (the manual: delay in TRIG only, pulses in
/// TRAIN only, interval in the modes that repeat).
pub fn fieldMatters(mode: Mode, field: Field) bool {
    return switch (field) {
        .mode => true,
        .duration => mode == .free_run or mode == .train or mode == .trig or mode == .gate,
        .delay => mode == .trig,
        .interval => mode == .free_run or mode == .train or mode == .gate,
        .pulses => mode == .train,
    };
}

pub const Style = enum { plain, screen };

/// Nanoseconds as people write them: `1 ms`, `16.66 ms`, `100 µs` (`100 us` plain).
pub fn nsText(buf: []u8, ns: u64, style: Style) []const u8 {
    var tmp: [32]u8 = undefined;
    const t = protocol.formatNs(ns, &tmp);
    if (style == .screen and std.mem.endsWith(u8, t, " us")) {
        return std.fmt.bufPrint(buf, "{s} \u{B5}s", .{t[0 .. t.len - 3]}) catch "?";
    }
    return std.fmt.bufPrint(buf, "{s}", .{t}) catch "?";
}

/// A field's value in `st`: "1 ms", "400", "unset" (the box reads FFFF), "?" (a value it
/// holds that is not a whole number of ns).
pub fn valueText(buf: []u8, st: *const ChannelState, field: Field, style: Style) []const u8 {
    if (field == .mode) return modeName(st.mode);
    const q = st.params.get(field.param().?) orelse return "unset";
    if (field == .pulses) {
        const n = q.toCount() orelse return "?";
        return std.fmt.bufPrint(buf, "{d}", .{n}) catch "?";
    }
    return nsText(buf, q.toNanoseconds() orelse return "?", style);
}

/// The value of `field` that the change `c` asks for, in words.
pub fn changeText(buf: []u8, c: Change, style: Style) []const u8 {
    return switch (c.field) {
        .mode => modeName(c.mode),
        .pulses => std.fmt.bufPrint(buf, "{d}", .{c.count}) catch "?",
        else => nsText(buf, c.ns, style),
    };
}

/// One channel in short, by its mode: "TRIG 1 ms, delay 100 µs", "TRAIN 400 of 8 ms
/// every 50 ms", "FREE-RUN 1 ms every 20 ms", "OFF".
pub fn channelSummary(buf: []u8, st: *const ChannelState, style: Style) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var v: [3][32]u8 = undefined;
    w.writeAll(modeName(st.mode)) catch {};
    switch (st.mode) {
        .trig => {
            w.print(" {s}", .{valueText(&v[0], st, .duration, style)}) catch {};
            if (st.params.delay != null) w.print(", delay {s}", .{valueText(&v[1], st, .delay, style)}) catch {};
        },
        .train => w.print(" {s} of {s} every {s}", .{ valueText(&v[0], st, .pulses, style), valueText(&v[1], st, .duration, style), valueText(&v[2], st, .interval, style) }) catch {},
        .free_run, .gate => w.print(" {s} every {s}", .{ valueText(&v[0], st, .duration, style), valueText(&v[1], st, .interval, style) }) catch {},
        .off, .dc => {},
    }
    return w.buffered();
}

/// The whole paradigm in one line: the channels that are not OFF, each in short, and the
/// rest as "2-8 off".
pub fn summary(buf: []u8, p: *const Paradigm, style: Style) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var off_list: [8]u8 = undefined;
    var n_off: usize = 0;
    var any = false;
    var v: [96]u8 = undefined;
    for (&p.channels, 1..) |*st, ch| {
        if (st.mode == .off) {
            off_list[n_off] = @intCast(ch);
            n_off += 1;
            continue;
        }
        w.print("{s}{d} {s}", .{ if (any) " \u{B7} " else "", ch, channelSummary(&v, st, style) }) catch {};
        any = true;
    }
    if (n_off > 0) {
        w.print("{s}", .{if (any) " \u{B7} " else ""}) catch {};
        for (off_list[0..n_off], 0..) |ch, i| w.print("{s}{d}", .{ if (i > 0) "," else "", ch }) catch {};
        w.writeAll(" off") catch {};
    }
    return w.buffered();
}

/// The links of the paradigm as "5 -> 6", "5 -> 6 (inactive)"; `index` from 0. Null
/// past the last.
pub fn linkText(buf: []u8, links: *const Links, index: usize) ?[]const u8 {
    var k: usize = 0;
    for (links, 1..) |row, a| for (row, 1..) |l, b| {
        if (l == .none) continue;
        if (k == index) return std.fmt.bufPrint(buf, "{d} -> {d}{s}", .{ a, b, if (l == .inactive) " (inactive)" else "" }) catch "?";
        k += 1;
    };
    return null;
}

/// What changed between two reads of the paradigm, each told as a line:
/// "ch3 mode TRIG -> OFF", "ch1 duration 1 ms -> 2 ms", "link 5 -> 6 removed".
pub fn diff(old: *const Paradigm, new: *const Paradigm, ctx: anytype, comptime tell: fn (@TypeOf(ctx), []const u8) void) void {
    var line: [160]u8 = undefined;
    var v: [2][32]u8 = undefined;
    if (old.number != new.number) tell(ctx, std.fmt.bufPrint(&line, "paradigm {d} -> {d}", .{ old.number, new.number }) catch "paradigm changed");
    for (&old.channels, &new.channels, 1..) |*a, *b, ch| {
        for (std.enums.values(Field)) |f| if (!fieldEql(a.*, b.*, f)) {
            tell(ctx, std.fmt.bufPrint(&line, "ch{d} {s} {s} -> {s}", .{ ch, f.name(), valueText(&v[0], a, f, .plain), valueText(&v[1], b, f, .plain) }) catch "");
        };
    }
    for (old.links, new.links, 1..) |ra, rb, a| for (ra, rb, 1..) |la, lb, b| {
        if (la == lb) continue;
        tell(ctx, std.fmt.bufPrint(&line, "link {d} -> {d} {s} -> {s}", .{ a, b, @tagName(la), @tagName(lb) }) catch "");
    };
}

fn tomlStr(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"', '\\' => try w.print("\\{c}", .{ch}),
        else => try w.writeByte(if (ch < 0x20) ' ' else ch),
    };
    try w.writeByte('"');
}

fn quantityToml(w: *std.Io.Writer, q: Quantity) !void {
    // m × 10^p written as a decimal, exactly: 0.001, 16.66, 400.
    var buf: [32]u8 = undefined;
    var digits = std.fmt.bufPrint(&buf, "{d}", .{q.m}) catch unreachable;
    if (q.p >= 0) {
        try w.writeAll(digits);
        for (0..@intCast(q.p)) |_| try w.writeByte('0');
        return;
    }
    const frac: usize = @intCast(-@as(i32, q.p));
    if (digits.len <= frac) {
        try w.writeAll("0.");
        for (0..frac - digits.len) |_| try w.writeByte('0');
        try w.writeAll(digits);
    } else {
        try w.writeAll(digits[0 .. digits.len - frac]);
        try w.writeByte('.');
        try w.writeAll(digits[digits.len - frac ..]);
    }
    _ = &digits;
}

/// The paradigm as tables of meta.toml: `[master8.chN]` with the mode, and each time in
/// seconds and in words, the count, as the box holds them. A value the box reads as unset
/// (FFFF) is left out, and named in `unset`.
pub fn writeChannels(w: *std.Io.Writer, prefix: []const u8, p: *const Paradigm) !void {
    for (&p.channels, 1..) |*st, ch| {
        try w.print("\n[{s}.ch{d}]\nmode = \"{s}\"\n", .{ prefix, ch, modeName(st.mode) });
        var unset: [4][]const u8 = undefined;
        var n_unset: usize = 0;
        const times = [_]struct { f: Field, key: []const u8 }{
            .{ .f = .duration, .key = "duration" },
            .{ .f = .delay, .key = "delay" },
            .{ .f = .interval, .key = "interval" },
        };
        var v: [32]u8 = undefined;
        for (times) |t| {
            const q = st.params.get(t.f.param().?) orelse {
                unset[n_unset] = t.key;
                n_unset += 1;
                continue;
            };
            try w.print("{s}_s = ", .{t.key});
            try quantityToml(w, q);
            try w.print("\n{s} = ", .{t.key});
            try tomlStr(w, valueText(&v, st, t.f, .plain));
            try w.writeByte('\n');
        }
        if (st.params.m) |q| {
            try w.writeAll("pulses = ");
            try quantityToml(w, q);
            try w.writeByte('\n');
        } else {
            unset[n_unset] = "pulses";
            n_unset += 1;
        }
        if (n_unset > 0) {
            try w.writeAll("unset = [");
            for (unset[0..n_unset], 0..) |u, i| try w.print("{s}\"{s}\"", .{ if (i > 0) ", " else "", u });
            try w.writeAll("]\n");
        }
    }
}

/// The links as a TOML list of texts, "5 -> 6".
pub fn writeLinks(w: *std.Io.Writer, links: *const Links) !void {
    try w.writeAll("links = [");
    var i: usize = 0;
    var buf: [48]u8 = undefined;
    while (linkText(&buf, links, i)) |t| : (i += 1) {
        if (i > 0) try w.writeAll(", ");
        try tomlStr(w, t);
    }
    try w.writeAll("]\n");
}

pub const writeTomlStr = tomlStr;

// --- tests ---------------------------------------------------------------------------------

const testing = std.testing;

test "the read-backs on the list, and nothing near them" {
    for ([_][]const u8{ "HAE", "HXE", "H1E", "H8E" }) |k| try testing.expect(queryAllowed(k));
    for ([_][]const u8{ "HE", "H9E", "H0E", "HXXE", "H A E", "B1E", "HAAE", "H1", "hAE", "Y" }) |k| try testing.expect(!queryAllowed(k));
}

test "the sets on the list: three modes, the four values written as master8 writes them, and nothing else" {
    const ok = [_][]const u8{ "O1E", "G1E", "N8E", "D11E3E", "D21.4E3E", "L1100E6E", "I120E3E", "I13999E0E", "M1400E0E", "M75990E1E", "D140E6E" };
    for (ok) |k| {
        if (!setAllowed(k)) {
            std.debug.print("refused: {s}\n", .{k});
            return error.TestUnexpectedResult;
        }
    }
    const refused = [_][]const u8{
        // Every channel, every paradigm, the memory: never.
        "OAE",        "OAAE",        "OAAAE",   "A1E",       "A2E",     "A12E",
        // Modes that put out pulses or a level with no trigger, and GATE.
        "F1E",        "C1E",         "T1E",
        // Links, triggers, echo, clear display.
            "X12E",      "XX12E",   "Z12E",
        "1",          "8",           "B1E",     "B0E",       "Y",       "HAE",
        // Values the box would refuse or round, or not as master8 writes them.
        "D139E6E",    "D1 1E3E",     "D11E2E",  "D1E3E",     "D11.E3E", "D101E3E",
        "D11000E6E",  "D11.2345E3E", "L199E6E", "I14000E0E", "M10E0E",  "M159901E0E",
        "M112345E0E", "M1400E",      "D11E3E1", "D91E3E",    "G9E",     "G1",
        "g1E",
    };
    for (refused) |k| {
        if (setAllowed(k)) {
            std.debug.print("allowed: {s}\n", .{k});
            return error.TestUnexpectedResult;
        }
    }
}

test "changes parse back from their keys" {
    const c = Change.parse("D21.4E3E").?;
    try testing.expectEqual(Field.duration, c.field);
    try testing.expectEqual(2, c.channel);
    try testing.expectEqual(1_400_000, c.ns);
    try testing.expectEqual(59_900, Change.parse("M75990E1E").?.count);
    try testing.expectEqual(Mode.train, Change.parse("N3E").?.mode);
}

test "words: a channel and a paradigm in short, values, links" {
    const p = try readback.parseParadigm(@embedFile("master8_fixture_all"));
    var buf: [400]u8 = undefined;
    try testing.expectEqualStrings("TRAIN 400 of 8 ms every 50 ms", channelSummary(&buf, &p.channels[1], .plain));
    try testing.expectEqualStrings("TRIG 8 ms", channelSummary(&buf, &p.channels[2], .plain));
    try testing.expectEqualStrings("2 TRAIN 400 of 8 ms every 50 ms \u{B7} 3 TRIG 8 ms \u{B7} 5 TRIG 200 ms \u{B7} 6 TRIG 200 ms \u{B7} 1,4,7,8 off", summary(&buf, &p, .plain));
    try testing.expectEqualStrings("unset", valueText(&buf, &p.channels[6], .duration, .plain));
    try testing.expectEqualStrings("16.66 ms", valueText(&buf, &p.channels[3], .interval, .plain));
    try testing.expectEqualStrings("100 \u{B5}s", nsText(&buf, 100_000, .screen));
    try testing.expectEqualStrings("5 -> 6", linkText(&buf, &p.links, 0).?);
    try testing.expectEqual(null, linkText(&buf, &p.links, 1));
}

test "meta.toml: every channel, its values exactly, and what is unset" {
    const p = try readback.parseParadigm(@embedFile("master8_fixture_all"));
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeChannels(&w, "master8", &p);
    try writeLinks(&w, &p.links);
    const t = w.buffered();
    for ([_][]const u8{
        "[master8.ch2]\nmode = \"TRAIN\"\nduration_s = 0.008\nduration = \"8 ms\"\ndelay_s = 0.0100\ndelay = \"10 ms\"\ninterval_s = 0.050\ninterval = \"50 ms\"\npulses = 400\n",
        "[master8.ch4]\nmode = \"OFF\"\nduration_s = 0.001\nduration = \"1 ms\"\ninterval_s = 0.01666\ninterval = \"16.66 ms\"\nunset = [\"delay\", \"pulses\"]\n",
        "[master8.ch8]\nmode = \"OFF\"\nunset = [\"duration\", \"delay\", \"interval\", \"pulses\"]\n",
        "links = [\"5 -> 6\"]\n",
    }) |want| {
        if (std.mem.indexOf(u8, t, want) == null) {
            std.debug.print("not in:\n{s}\nwanted:\n{s}\n", .{ t, want });
            return error.TestUnexpectedResult;
        }
    }
}

test "diff: each field and link that changed is a line" {
    const a = try readback.parseParadigm(@embedFile("master8_fixture_all"));
    var b = a;
    b.channels[0].mode = .trig;
    b.channels[0].params.duration = .{ .m = 2, .p = -3 };
    b.links[4][5] = .none;
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(testing.allocator);
    const Ctx = struct {
        list: *std.ArrayList(u8),
        fn tell(c: @This(), t: []const u8) void {
            c.list.appendSlice(testing.allocator, t) catch {};
            c.list.append(testing.allocator, '\n') catch {};
        }
    };
    diff(&a, &b, Ctx{ .list = &lines }, Ctx.tell);
    try testing.expectEqualStrings("ch1 mode OFF -> TRIG\nch1 duration 1 ms -> 2 ms\nlink 5 -> 6 active -> none\n", lines.items);
}
