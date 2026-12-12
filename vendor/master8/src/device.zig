//! A Master-8 on a serial port: paced writes, CHECK replies collected and parsed, and every
//! change checked before it is sent and read back after.
//!
//! Rules from HANDOFF.md kept here:
//! - Nothing but read-backs is sent on connect.
//! - Every setting is validated against Table 1 (with the channel's other current settings)
//!   before it is sent, and read back after. A difference is reported, not hidden.
//! - No clear-paradigm / clear-all commands exist in this API.

const std = @import("std");
const Io = std.Io;
const serial = @import("serial.zig");
const protocol = @import("protocol.zig");
const readback = @import("readback.zig");

pub const Options = struct {
    /// Gap between characters. 0 worked for 3-character commands on the real box; 2 ms is
    /// kept as a margin for longer ones until measured.
    char_delay_ms: u32 = 2,
    /// Wait for the first byte of a CHECK reply.
    first_byte_ms: u32 = 1000,
    /// A reply is over after this long with no new byte, if it never looks complete. The real
    /// box pauses about 630 ms inside its H A E reply (after the connection table), so this
    /// must be well above that.
    quiet_ms: u32 = 1500,
    max_reply_ms: u32 = 5000,
};

pub const Error = error{
    /// The box did not answer a CHECK.
    NoReply,
    /// The proposed settings break a Table 1 rule; nothing was sent.
    WouldViolate,
    /// Read back after sending, the box does not hold what was sent.
    NotApplied,
} || readback.Error || serial.IoError || protocol.Error || Io.Cancelable || std.mem.Allocator.Error;

/// Called with every keystroke string sent, for logging (dimna puts these in the recording).
pub const SendHook = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, keys: []const u8) void,
};

pub const Master8 = struct {
    port: *serial.Port,
    io: Io,
    gpa: std.mem.Allocator,
    opts: Options = .{},
    on_send: ?SendHook = null,
    /// The violation behind the last `error.WouldViolate`.
    last_violation: ?protocol.Violation = null,

    /// Sends keystrokes, paced. No read-back: use the checked setters for settings.
    pub fn send(m: *Master8, keys: []const u8) Error!void {
        if (m.on_send) |h| h.func(h.ctx, keys);
        for (keys, 0..) |b, i| {
            try m.port.write(&.{b});
            if (m.opts.char_delay_ms > 0 and i + 1 < keys.len)
                try m.io.sleep(.fromMilliseconds(m.opts.char_delay_ms), .awake);
        }
    }

    /// Sends a CHECK and returns the reply text (caller frees). Returns as soon as
    /// `readback.complete` says the reply is whole, else after `quiet_ms` of silence.
    pub fn request(m: *Master8, keys: []const u8) Error![]u8 {
        var junk: [256]u8 = undefined;
        while (try m.port.read(&junk, 0) > 0) {} // stale bytes belong to no request
        try m.send(keys);

        var got: std.ArrayList(u8) = .empty;
        errdefer got.deinit(m.gpa);
        var buf: [1024]u8 = undefined;
        const start = Io.Timestamp.now(m.io, .awake);
        var last: ?Io.Timestamp = null;
        while (true) {
            const now = Io.Timestamp.now(m.io, .awake);
            const elapsed = start.durationTo(now).toMilliseconds();
            if (elapsed >= m.opts.max_reply_ms) break;
            const left: i64 = if (last) |t|
                @as(i64, m.opts.quiet_ms) - t.durationTo(now).toMilliseconds()
            else
                @as(i64, m.opts.first_byte_ms) - elapsed;
            if (left <= 0) break;
            const n = try m.port.read(&buf, @intCast(left));
            if (n > 0) {
                try got.appendSlice(m.gpa, buf[0..n]);
                last = Io.Timestamp.now(m.io, .awake);
                if (readback.complete(keys, got.items)) break;
            }
        }
        if (got.items.len == 0) return error.NoReply;
        return got.toOwnedSlice(m.gpa);
    }

    pub fn paradigm(m: *Master8) Error!readback.Paradigm {
        const text = try m.request(protocol.check_all);
        defer m.gpa.free(text);
        return readback.parseParadigm(text);
    }

    pub fn channel(m: *Master8, ch: protocol.Channel) Error!readback.ChannelState {
        const keys = try protocol.checkChannel(ch);
        const text = try m.request(keys.slice());
        defer m.gpa.free(text);
        const r = try readback.parseChannel(text);
        if (r.channel != ch) return error.Malformed;
        return r.state;
    }

    pub fn connections(m: *Master8) Error!readback.Links {
        const text = try m.request(protocol.check_connections);
        defer m.gpa.free(text);
        return readback.parseConnections(text);
    }

    /// The channel's settings in the form `protocol.check` takes.
    pub fn settings(m: *Master8, ch: protocol.Channel) Error!protocol.Settings {
        const st = try m.channel(ch);
        const links = try m.connections();
        return settingsFrom(st, links, ch);
    }

    /// Sets a time parameter: validate with the channel's other settings, send, read back.
    pub fn setTime(m: *Master8, ch: protocol.Channel, which: protocol.Param, ns: u64) Error!void {
        const keys = try protocol.setTime(which, ch, ns);
        var next = try m.settings(ch);
        switch (which) {
            .duration => next.duration = ns,
            .delay => next.delay = ns,
            .interval => next.interval = ns,
            .m => unreachable,
        }
        try m.guard(next);
        try m.send(keys.slice());
        const got = (try m.channel(ch)).params.get(which);
        if (got == null or got.?.toNanoseconds() != ns) return error.NotApplied;
    }

    pub fn setM(m: *Master8, ch: protocol.Channel, n: u32) Error!void {
        const keys = try protocol.setM(ch, n);
        var next = try m.settings(ch);
        next.m = n;
        try m.guard(next);
        try m.send(keys.slice());
        const got = (try m.channel(ch)).params.m;
        if (got == null or got.?.toCount() != n) return error.NotApplied;
    }

    pub fn setMode(m: *Master8, ch: protocol.Channel, mode: protocol.Mode) Error!void {
        const keys = try protocol.setMode(ch, mode);
        var next = try m.settings(ch);
        next.mode = mode;
        try m.guard(next);
        try m.send(keys.slice());
        if ((try m.channel(ch)).mode != mode) return error.NotApplied;
    }

    /// Links `src` -> `dst` and reads the table back. The source then triggers others, so
    /// its interval must exceed 500 µs (rule C).
    pub fn connect(m: *Master8, src: protocol.Channel, dst: protocol.Channel) Error!readback.Links {
        const keys = try protocol.connect(src, dst);
        var next = try m.settings(src);
        next.triggers_others = true;
        try m.guard(next);
        try m.send(keys.slice());
        return m.connections();
    }

    pub fn disconnect(m: *Master8, src: protocol.Channel, dst: protocol.Channel) Error!readback.Links {
        try m.send((try protocol.disconnect(src, dst)).slice());
        return m.connections();
    }

    /// A manual trigger. Not timed: USB-serial jitters by milliseconds. Take stimulus times
    /// from the Master-8 output recorded on the acquisition board.
    pub fn trigger(m: *Master8, ch: protocol.Channel) Error!void {
        try m.send((try protocol.trigger(ch)).slice());
    }

    /// OFF, ALL, ENTER: every channel of the current paradigm off.
    pub fn allOff(m: *Master8) Error!void {
        try m.send(protocol.all_off);
    }

    fn guard(m: *Master8, s: protocol.Settings) Error!void {
        if (protocol.check(s)) |v| {
            m.last_violation = v;
            return error.WouldViolate;
        }
    }
};

pub fn settingsFrom(st: readback.ChannelState, links: readback.Links, ch: protocol.Channel) protocol.Settings {
    var triggers = false;
    for (links[ch - 1]) |l| triggers = triggers or l != .none;
    const p = st.params;
    return .{
        .mode = st.mode,
        .duration = if (p.duration) |q| q.toNanoseconds() else null,
        .delay = if (p.delay) |q| q.toNanoseconds() else null,
        .interval = if (p.interval) |q| q.toNanoseconds() else null,
        .m = if (p.m) |q| std.math.cast(u32, q.toCount() orelse 0) else null,
        .triggers_others = triggers,
    };
}
