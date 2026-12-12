//! A stand-in for the MultiClamp 700B behind `multiclamp.Transport`, at the level of the
//! 16-byte reports: it takes the text commands, and answers a question with the reply the
//! owner's amplifier gave Commander for it (the captures of the Spike2v7_linux repository,
//! 2026-12-08 and 2026-12-11: model cell on headstage 1, both channels in voltage clamp,
//! 500 megohms, gain 1, Bessel 10 kHz).
//!
//! What is the amplifier's own behaviour here and what is guessed:
//!
//! - Seen: every reply in `recorded` but those marked; one report for each command, a
//!   bare `:\r` for a command that sets something; the meter record's layout and its
//!   status word for each combination of modes; nothing sent unasked; the meters at six
//!   holdings in voltage clamp and four in current clamp on the model cell
//!   (`meterRecord`).
//! - Guessed: `<E1S?>`, `<E3S?>` and `<E4S?>` (only `<E2S?>` was captured; the prototype
//!   asks all four of the amplifier and gets an index), `<C2FT?>` and `<C2SR?>`; that a
//!   question it does not know gets no reply.
//!
//! It counts every command that is not a question (`not_questions`): dimna must never
//! send one, and the tests look.
//!
//! It never sleeps on its own: where the amplifier would keep the host waiting (nothing
//! to read), it calls `clock.sleep` for the time the host said it would wait.

const std = @import("std");
const mc = @import("multiclamp.zig");

const report_len = mc.report_len;

const Recorded = struct { cmd: []const u8, reply: []const u8 };
/// Question and reply, as captured (guessed ones marked).
const recorded = [_]Recorded{
    .{ .cmd = "<S>", .reply = "MultiClamp 700B\r" },
    .{ .cmd = "<SN>", .reply = "00123456:\r" },
    .{ .cmd = "<SR1>", .reply = "2.0.00.25\r" },
    .{ .cmd = "<SD?>", .reply = "2.0.0.16:\r" },
    // Channel 1, voltage clamp (slot 1).
    .{ .cmd = "<M1C?>", .reply = "0:\r" },
    .{ .cmd = "<E1S?>", .reply = "1:\r" }, // guessed
    .{ .cmd = "<I1A?>", .reply = "+00015:\r" },
    .{ .cmd = "<I1AK?>", .reply = "03011E+00:\r" },
    .{ .cmd = "<I1AN?>", .reply = "+00015:\r" },
    .{ .cmd = "<I1G?>", .reply = "1:\r" },
    .{ .cmd = "<O1M?>", .reply = "03:\r" },
    .{ .cmd = "<O1P?>", .reply = "0:\r" },
    .{ .cmd = "<O1G?>", .reply = "0:\r" },
    .{ .cmd = "<O1F?>", .reply = "47:\r" },
    .{ .cmd = "<O1T?>", .reply = "0:\r" },
    .{ .cmd = "<O1C?>", .reply = "0:\r" },
    .{ .cmd = "<O1S?>", .reply = "0:\r" },
    .{ .cmd = "<O1A?>", .reply = "+00000:\r" },
    .{ .cmd = "<O1I?>", .reply = "0:\r" },
    .{ .cmd = "<O1B?>", .reply = "1:\r" },
    .{ .cmd = "<O1X?>", .reply = "0:\r" },
    .{ .cmd = "<O1L?>", .reply = "+00001:\r" },
    .{ .cmd = "<R1E?>", .reply = "0:\r" },
    .{ .cmd = "<R1C?>", .reply = "00224:\r" },
    .{ .cmd = "<R1R?>", .reply = "+02210:\r" },
    .{ .cmd = "<R1O?>", .reply = "00000:\r" },
    .{ .cmd = "<R1P?>", .reply = "00000:\r" },
    .{ .cmd = "<R1T?>", .reply = "+00016:\r" },
    .{ .cmd = "<C1FA?>", .reply = "01529:\r" },
    .{ .cmd = "<C1FAK?>", .reply = "01529E+01:\r" },
    .{ .cmd = "<C1FT?>", .reply = "00127:\r" },
    .{ .cmd = "<C1SA?>", .reply = "00000:\r" },
    .{ .cmd = "<C1ST?>", .reply = "00063:\r" },
    .{ .cmd = "<C1SR?>", .reply = "0:\r" },
    // Channel 2, voltage clamp (slot 2).
    .{ .cmd = "<M2C?>", .reply = "0:\r" },
    .{ .cmd = "<E2S?>", .reply = "1:\r" },
    .{ .cmd = "<I2A?>", .reply = "+00000:\r" },
    .{ .cmd = "<I2AK?>", .reply = "02988E+00:\r" },
    .{ .cmd = "<I2AN?>", .reply = "+00000:\r" },
    .{ .cmd = "<I2G?>", .reply = "1:\r" },
    .{ .cmd = "<O2M?>", .reply = "03:\r" },
    .{ .cmd = "<O2P?>", .reply = "0:\r" },
    .{ .cmd = "<O2G?>", .reply = "0:\r" },
    .{ .cmd = "<O2F?>", .reply = "47:\r" },
    .{ .cmd = "<O2T?>", .reply = "0:\r" },
    .{ .cmd = "<O2C?>", .reply = "0:\r" },
    .{ .cmd = "<O2S?>", .reply = "0:\r" },
    .{ .cmd = "<O2A?>", .reply = "+00000:\r" },
    .{ .cmd = "<O2I?>", .reply = "0:\r" },
    .{ .cmd = "<O2B?>", .reply = "1:\r" },
    .{ .cmd = "<O2X?>", .reply = "0:\r" },
    .{ .cmd = "<O2L?>", .reply = "+00001:\r" },
    .{ .cmd = "<R2E?>", .reply = "0:\r" },
    .{ .cmd = "<R2C?>", .reply = "00256:\r" },
    .{ .cmd = "<R2R?>", .reply = "+02200:\r" },
    .{ .cmd = "<R2O?>", .reply = "00000:\r" },
    .{ .cmd = "<R2P?>", .reply = "00000:\r" },
    .{ .cmd = "<R2T?>", .reply = "+00016:\r" },
    .{ .cmd = "<C2FA?>", .reply = "01517:\r" },
    .{ .cmd = "<C2FAK?>", .reply = "01517E+01:\r" },
    .{ .cmd = "<C2FT?>", .reply = "00127:\r" }, // guessed
    .{ .cmd = "<C2SA?>", .reply = "00000:\r" },
    .{ .cmd = "<C2ST?>", .reply = "00063:\r" },
    .{ .cmd = "<C2SR?>", .reply = "0:\r" }, // guessed
    // Channel 1, current clamp (slot 3).
    .{ .cmd = "<E3S?>", .reply = "1:\r" }, // guessed
    .{ .cmd = "<I3A?>", .reply = "-00031:\r" },
    .{ .cmd = "<I3AK?>", .reply = "03154E+01:\r" },
    .{ .cmd = "<I3AN?>", .reply = "-00031:\r" },
    .{ .cmd = "<I3G?>", .reply = "1:\r" },
    .{ .cmd = "<I3O?>", .reply = "-00291:\r" },
    .{ .cmd = "<O3M?>", .reply = "04:\r" },
    .{ .cmd = "<O3P?>", .reply = "0:\r" },
    .{ .cmd = "<O3G?>", .reply = "0:\r" },
    .{ .cmd = "<O3F?>", .reply = "47:\r" },
    .{ .cmd = "<O3T?>", .reply = "0:\r" },
    .{ .cmd = "<O3C?>", .reply = "0:\r" },
    .{ .cmd = "<O3S?>", .reply = "0:\r" },
    .{ .cmd = "<O3A?>", .reply = "+00000:\r" },
    .{ .cmd = "<O3I?>", .reply = "0:\r" },
    .{ .cmd = "<O3B?>", .reply = "1:\r" },
    .{ .cmd = "<O3X?>", .reply = "0:\r" },
    .{ .cmd = "<O3L?>", .reply = "+00268:\r" },
    .{ .cmd = "<C3FA?>", .reply = "07455:\r" },
    .{ .cmd = "<C3FAK?>", .reply = "07455E+00:\r" },
    // Channel 2, current clamp (slot 4).
    .{ .cmd = "<E4S?>", .reply = "1:\r" }, // guessed
    .{ .cmd = "<I4A?>", .reply = "+00018:\r" },
    .{ .cmd = "<I4AK?>", .reply = "03151E+01:\r" },
    .{ .cmd = "<I4AN?>", .reply = "+00018:\r" },
    .{ .cmd = "<I4G?>", .reply = "1:\r" },
    .{ .cmd = "<I4O?>", .reply = "+00205:\r" },
    .{ .cmd = "<O4M?>", .reply = "04:\r" },
    .{ .cmd = "<O4P?>", .reply = "0:\r" },
    .{ .cmd = "<O4G?>", .reply = "0:\r" },
    .{ .cmd = "<O4F?>", .reply = "47:\r" },
    .{ .cmd = "<O4T?>", .reply = "0:\r" },
    .{ .cmd = "<O4C?>", .reply = "0:\r" },
    .{ .cmd = "<O4S?>", .reply = "0:\r" },
    .{ .cmd = "<O4A?>", .reply = "+00000:\r" },
    .{ .cmd = "<O4I?>", .reply = "0:\r" },
    .{ .cmd = "<O4B?>", .reply = "1:\r" },
    .{ .cmd = "<O4X?>", .reply = "0:\r" },
    .{ .cmd = "<O4L?>", .reply = "+00000:\r" },
    .{ .cmd = "<C4FA?>", .reply = "07268:\r" },
    .{ .cmd = "<C4FAK?>", .reply = "07268E+00:\r" },
};

pub const FakeAmp = struct {
    clock: mc.Clock = .system,
    /// The replies, as they stand now (`set`, `setInt`).
    replies: [recorded.len][report_len]u8 = initial,
    /// The meters' raw values (V1, I1, V2, I2) at a holding of 0. With a holding they
    /// move as the model cell's did (`meterRecord`).
    meter: [4]i16 = .{ -2, 11, 1, -3 },
    /// The holding does not reach the cell: the meters stay as at a holding of 0
    /// whatever `<IsA?>` reads. Not something the amplifier was seen to do: it is here
    /// for the test of the display's check of the holding against the meter.
    holding_dead: bool = false,

    /// There is a hidraw node for it. False: `open` finds nothing.
    present: bool = true,
    /// The node cannot be opened.
    denied: bool = false,
    /// It takes commands and answers nothing (switched off at the mains with the node
    /// still there; or a reply lost).
    silent: bool = false,
    /// It went away: a send or a read fails.
    gone: bool = false,
    /// The next reply comes only after the host has given up waiting for it.
    late_next: bool = false,
    /// Garbage in place of the next reply.
    garble_next: bool = false,

    /// For a run with no amplifier to hand (`fromEnv`): it goes away this long after it
    /// was first opened, for this long.
    vanish_at_ns: ?i128 = null,
    vanish_for_ns: i128 = 0,
    first_open_ns: ?i128 = null,
    /// For a run with no amplifier to hand: its primary gain is turned to 5 this long
    /// after it was first opened, as if at Commander (`fromEnv`'s "gain5at=").
    gain5_at_ns: ?i128 = null,
    /// The same for channel 1's holding in voltage clamp (`fromEnv`'s "holdat="): its
    /// code from then on.
    hold_at_ns: ?i128 = null,
    hold_at_code: i32 = 0,

    /// Reports waiting to be read, the oldest first.
    pending: [8][report_len]u8 = undefined,
    n_pending: usize = 0,
    late: ?[report_len]u8 = null,

    /// What it was sent: how many commands, how many of them were not questions (dimna
    /// must send none), and the last few as text.
    commands: usize = 0,
    not_questions: usize = 0,
    /// The commands that set something, in order (the first 64), and how many.
    set_log: [64][report_len]u8 = undefined,
    sets: usize = 0,
    /// It acknowledges a set and does not carry it out (for the read-back's test).
    ignore_sets: bool = false,
    last: [64][report_len]u8 = undefined,
    opens: usize = 0,
    open_now: bool = false,
    /// For a test with the poller on its own thread: every access is under this.
    lock_flag: std.atomic.Value(bool) = .init(false),

    const initial: [recorded.len][report_len]u8 = blk: {
        var out: [recorded.len][report_len]u8 = undefined;
        for (recorded, &out) |r, *o| {
            o.* = @splat(0);
            @memcpy(o[0..r.reply.len], r.reply);
        }
        break :blk out;
    };

    pub fn lock(self: *FakeAmp) void {
        while (self.lock_flag.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *FakeAmp) void {
        self.lock_flag.store(false, .release);
    }

    fn indexOf(cmd: []const u8) ?usize {
        for (recorded, 0..) |r, i| if (std.mem.eql(u8, r.cmd, cmd)) return i;
        return null;
    }

    /// Makes the reply to `cmd` (a question of `recorded`) `text` (with its `:\r`).
    pub fn set(self: *FakeAmp, cmd: []const u8, text: []const u8) void {
        self.lock();
        defer self.unlock();
        const i = indexOf(cmd).?;
        self.replies[i] = @splat(0);
        @memcpy(self.replies[i][0..text.len], text);
    }

    /// Makes the reply to `cmd` the number `v`, written as the amplifier writes that
    /// reply (its sign and its digits).
    pub fn setInt(self: *FakeAmp, cmd: []const u8, v: i32) void {
        var buf: [report_len]u8 = undefined;
        self.set(cmd, self.intText(indexOf(cmd).?, v, &buf));
    }

    fn intText(self: *const FakeAmp, i: usize, v: i32, out: *[report_len]u8) []const u8 {
        const was = mc.replyText(&self.replies[i]);
        const signed = was.len > 0 and (was[0] == '+' or was[0] == '-');
        const digits = was.len - @intFromBool(signed);
        var w: std.Io.Writer = .fixed(out);
        if (signed) w.writeByte(if (v < 0) '-' else '+') catch unreachable;
        var num: [12]u8 = undefined;
        const text = std.fmt.bufPrint(&num, "{d}", .{@abs(v)}) catch unreachable;
        for (text.len..@max(digits, text.len)) |_| w.writeByte('0') catch unreachable;
        w.print("{s}:\r", .{text}) catch unreachable;
        return w.buffered();
    }

    /// A command that sets a number (`<I1A-286>`): the reply to its question (`<I1A?>`)
    /// is that number from now on, as the amplifier does. Under the lock.
    fn takeSet(self: *FakeAmp, cmd: []const u8) void {
        if (self.sets < self.set_log.len) {
            self.set_log[self.sets] = @splat(0);
            @memcpy(self.set_log[self.sets][0..cmd.len], cmd);
        }
        self.sets += 1;
        if (self.ignore_sets or cmd.len < 6) return;
        var at: usize = 3;
        while (at < cmd.len and std.ascii.isUpper(cmd[at])) at += 1;
        const v = std.fmt.parseInt(i32, cmd[at .. cmd.len - 1], 10) catch return;
        var q: [report_len]u8 = undefined;
        const question = std.fmt.bufPrint(&q, "{s}?>", .{cmd[0..at]}) catch return;
        const i = indexOf(question) orelse return;
        var buf: [report_len]u8 = undefined;
        const text = self.intText(i, v, &buf);
        self.replies[i] = @splat(0);
        @memcpy(self.replies[i][0..text.len], text);
    }

    /// The k-th set command it was sent, as text.
    pub fn setCommand(self: *const FakeAmp, k: usize) []const u8 {
        const r = &self.set_log[k];
        return r[0 .. std.mem.indexOfScalar(u8, r, 0) orelse r.len];
    }

    /// A report nobody asked for, waiting to be read: what another program's last
    /// command left behind.
    pub fn leaveStale(self: *FakeAmp, text: []const u8) void {
        self.lock();
        defer self.unlock();
        var r: [report_len]u8 = @splat(0);
        @memcpy(r[0..text.len], text);
        self.push(r);
    }

    fn push(self: *FakeAmp, r: [report_len]u8) void {
        if (self.n_pending == self.pending.len) return;
        self.pending[self.n_pending] = r;
        self.n_pending += 1;
    }

    /// The `k`-th command from the last (0: the last), as text.
    pub fn lastCommand(self: *const FakeAmp, k: usize) []const u8 {
        if (k >= self.commands or k >= self.last.len) return "";
        const r = &self.last[(self.commands - 1 - k) % self.last.len];
        return r[0 .. std.mem.indexOfScalar(u8, r, 0) orelse r.len];
    }

    /// The holding of `slot` (1 to 4) in its own units, mV in voltage clamp and pA in
    /// current clamp, from the replies as they stand: (code - N) over the codes a unit.
    fn holdingOf(self: *const FakeAmp, slot: u8) ?f64 {
        var q: [3][report_len]u8 = undefined;
        var v: [3]f64 = undefined;
        for ([_][]const u8{ "A", "AN", "AK" }, &q, &v) |rest, *buf, *out| {
            const i = indexOf(std.fmt.bufPrint(buf, "<I{d}{s}?>", .{ slot, rest }) catch return null) orelse return null;
            const text = mc.replyText(&self.replies[i]);
            const e = std.mem.indexOfScalar(u8, text, 'E') orelse text.len;
            out.* = std.fmt.parseFloat(f64, text[0..e]) catch return null;
            if (e < text.len) out.* *= std.math.pow(f64, 10, std.fmt.parseFloat(f64, text[e + 1 ..]) catch return null);
        }
        const per_unit = v[2] / @as(f64, if (slot <= 2) 100 else 2000);
        return if (per_unit > 0) (v[0] - v[1]) / per_unit else null;
    }

    /// The meter record. Each channel's two meters move with its holding as the owner's
    /// amplifier's did on the model cell (PROTOCOL.md of the captures): in voltage
    /// clamp 12.91 counts of V and 12.55 of I for a mV of holding (-60 mV: V -777,
    /// I -742; -90: -1163, -1118; +60: 772, 764), in current clamp 6.56 and 6.52 for a
    /// pA (100 pA: 646, 659; 300: 1960, 1962).
    fn meterRecord(self: *const FakeAmp) [report_len]u8 {
        var r: [report_len]u8 = @splat(0);
        var m = self.meter;
        for ([_][]const u8{ "<M1C?>", "<M2C?>" }, 0..) |mode, ch| {
            if (self.holding_dead) break;
            const vc = self.replies[indexOf(mode).?][0] == '0';
            const hold = self.holdingOf(@intCast(ch + 1 + @as(usize, if (vc) 0 else 2))) orelse continue;
            const per: [2]f64 = if (vc) .{ 12.91, 12.55 } else .{ 6.56, 6.52 };
            for (per, m[2 * ch ..][0..2]) |k, *count| count.* = @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(count.*)) + k * hold), -32768, 32767));
        }
        for ([_]usize{ 0, 3, 6, 9 }, m) |at, v| std.mem.writeInt(i16, r[at..][0..2], v, .little);
        // 0x0300 always; bit 12, 13: channel 1, 2 in voltage clamp.
        var status: u16 = 0x0300;
        if (self.replies[indexOf("<M1C?>").?][0] == '0') status |= 0x1000;
        if (self.replies[indexOf("<M2C?>").?][0] == '0') status |= 0x2000;
        std.mem.writeInt(u16, r[12..14], status, .little);
        r[14] = '\r';
        return r;
    }

    fn vanished(self: *const FakeAmp) bool {
        const at = self.vanish_at_ns orelse return false;
        const t = self.clock.now() - (self.first_open_ns orelse return false);
        return t >= at and t < at + self.vanish_for_ns;
    }

    /// The fake a run asks for with DIMNA_TEST_MULTICLAMP (dimna and dimna-headless,
    /// for trying the amplifier's side with none connected): "fake", and after it,
    /// colon by colon, what differs from the captures: "gain10" (primary gain 10),
    /// "cmd100" (command sensitivity 100 mV/V), "ic" (current clamp), "absent" (no
    /// amplifier), "vanish=AT,FOR" (gone AT seconds after it was found, for FOR
    /// seconds), "gain5at=AT" (its primary gain turned from 1 to 5 AT seconds after it
    /// was found), "hold=MV" (channel 1's holding in voltage clamp, as if set at
    /// Commander before the run), "holdat=AT,MV" (that holding changed AT seconds after
    /// it was found, as if at Commander), "holddead" (the meters do not move with the
    /// holding). Null: `text` does not begin with "fake".
    pub fn fromEnv(text: []const u8) ?FakeAmp {
        var it = std.mem.splitScalar(u8, text, ':');
        if (!std.mem.eql(u8, it.first(), "fake")) return null;
        var f: FakeAmp = .{};
        while (it.next()) |opt| {
            if (std.mem.eql(u8, opt, "gain10")) f.setInt("<O1P?>", 1);
            if (std.mem.eql(u8, opt, "cmd100")) f.setInt("<I1G?>", 2);
            if (std.mem.eql(u8, opt, "ic")) f.setInt("<M1C?>", 1);
            if (std.mem.eql(u8, opt, "absent")) f.present = false;
            if (std.mem.startsWith(u8, opt, "vanish=")) {
                var nums = std.mem.splitScalar(u8, opt["vanish=".len..], ',');
                const at = std.fmt.parseFloat(f64, nums.first()) catch continue;
                const dur = std.fmt.parseFloat(f64, nums.next() orelse "5") catch 5;
                f.vanish_at_ns = @intFromFloat(at * 1e9);
                f.vanish_for_ns = @intFromFloat(dur * 1e9);
            }
            if (std.mem.startsWith(u8, opt, "gain5at=")) {
                const at = std.fmt.parseFloat(f64, opt["gain5at=".len..]) catch continue;
                f.gain5_at_ns = @intFromFloat(at * 1e9);
            }
            if (std.mem.eql(u8, opt, "holddead")) f.holding_dead = true;
            if (std.mem.startsWith(u8, opt, "hold=")) {
                f.setInt("<I1A?>", holdingCode(std.fmt.parseFloat(f64, opt["hold=".len..]) catch continue));
            }
            if (std.mem.startsWith(u8, opt, "holdat=")) {
                var nums = std.mem.splitScalar(u8, opt["holdat=".len..], ',');
                const at = std.fmt.parseFloat(f64, nums.first()) catch continue;
                f.hold_at_code = holdingCode(std.fmt.parseFloat(f64, nums.next() orelse continue) catch continue);
                f.hold_at_ns = @intFromFloat(at * 1e9);
            }
        }
        return f;
    }

    /// Channel 1's code for a holding of `mv` in voltage clamp, by the captures'
    /// constants (15 at 0 mV, 30.11 codes a mV).
    pub fn holdingCode(mv: f64) i32 {
        return @intFromFloat(@round(15 + 30.11 * std.math.clamp(mv, -200, 200)));
    }

    pub fn opener(self: *FakeAmp) mc.Opener {
        return .{ .ctx = self, .openFn = open };
    }

    fn open(ctx: *anyopaque, index: usize) mc.Error!mc.Transport {
        const self: *FakeAmp = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        if (!self.present or index > 0 or self.vanished()) return error.NotFound;
        if (self.denied) return error.AccessDenied;
        if (self.first_open_ns == null) self.first_open_ns = self.clock.now();
        self.opens += 1;
        self.open_now = true;
        self.gone = false;
        return .{ .ctx = self, .sendFn = send, .readFn = read, .closeFn = close };
    }

    fn send(ctx: *anyopaque, report: *const [report_len]u8) mc.Error!void {
        const self: *FakeAmp = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        if (self.gone or !self.present or self.vanished()) return error.NoDevice;
        if (self.gain5_at_ns) |at| if (self.clock.now() - (self.first_open_ns orelse 0) >= at) {
            self.gain5_at_ns = null;
            self.takeSet("<O1G2>");
            self.sets -= 1;
        };
        if (self.hold_at_ns) |at| if (self.clock.now() - (self.first_open_ns orelse 0) >= at) {
            self.hold_at_ns = null;
            var buf: [report_len]u8 = undefined;
            self.takeSet(std.fmt.bufPrint(&buf, "<I1A{d}>", .{self.hold_at_code}) catch unreachable);
            self.sets -= 1;
        };
        const cmd = report[0 .. std.mem.indexOfScalar(u8, report, 0) orelse report.len];
        self.last[self.commands % self.last.len] = report.*;
        self.commands += 1;
        const question = std.mem.endsWith(u8, cmd, "?>") or std.mem.eql(u8, cmd, "<S>") or std.mem.eql(u8, cmd, "<SN>") or std.mem.eql(u8, cmd, "<SR1>") or std.mem.eql(u8, cmd, "<D>");
        if (!question) self.not_questions += 1;
        if (self.silent) return;
        var reply: [report_len]u8 = @splat(0);
        if (std.mem.eql(u8, cmd, "<D>")) {
            reply = self.meterRecord();
        } else if (indexOf(cmd)) |i| {
            reply = self.replies[i];
        } else if (!question) {
            self.takeSet(cmd);
            reply[0] = ':';
            reply[1] = '\r';
        } else return; // a question it does not know: nothing
        if (self.garble_next) {
            self.garble_next = false;
            reply = .{ 0xfe, 0xff, 0x07, 'x', 0x01, 0x02, 0x80, 0x81, 0, 0, 0, 0, 0, 0, 0, 0 };
        }
        if (self.late_next) {
            self.late_next = false;
            self.late = reply;
        } else self.push(reply);
    }

    fn read(ctx: *anyopaque, out: *[report_len]u8, timeout_ms: u32) mc.Error!bool {
        const self: *FakeAmp = @ptrCast(@alignCast(ctx));
        self.lock();
        if (self.gone or !self.present) {
            self.unlock();
            return error.NoDevice;
        }
        if (self.n_pending > 0) {
            out.* = self.pending[0];
            std.mem.copyForwards([report_len]u8, self.pending[0 .. self.n_pending - 1], self.pending[1..self.n_pending]);
            self.n_pending -= 1;
            self.unlock();
            return true;
        }
        // Nothing: the host waits its time out, and a late reply arrives after it.
        const late = self.late;
        self.late = null;
        if (late) |r| if (timeout_ms > 0) self.push(r) else {
            self.late = r;
        };
        self.unlock();
        if (timeout_ms > 0) self.clock.sleep(@as(u64, timeout_ms) * std.time.ns_per_ms);
        return false;
    }

    fn close(ctx: *anyopaque) void {
        const self: *FakeAmp = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        self.open_now = false;
        self.n_pending = 0;
        self.late = null;
    }
};

const testing = std.testing;
const ManualClock = @import("ced1401_fake.zig").ManualClock;

fn connect(fake: *FakeAmp, clock: *ManualClock) !mc.MultiClamp {
    fake.clock = clock.clock();
    return .{ .t = try fake.opener().openFn(fake, 0), .clock = clock.clock() };
}

test "identify, and a channel's settings as the captures have them: voltage clamp, 500 megohms, gain 1, 10 kHz" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    const id = try amp.identify();
    try testing.expectEqualStrings("MultiClamp 700B", id.modelName());
    try testing.expectEqualStrings("00123456", id.serialNumber());
    try testing.expectEqualStrings("2.0.00.25", id.firmwareVersion());
    try testing.expectEqualStrings("2.0.0.16", id.dspVersion());

    const before = fake.commands;
    const s = try amp.readState(1, null, null, 8);
    // The mode, the slot's three constants (once), and 26 settings.
    try testing.expectEqual(before + 27 + 3, fake.commands);
    try testing.expectEqual(.vc, s.mode);
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings("VC \u{B7} 500 M\u{3A9} \u{B7} gain 1 \u{B7} 10 kHz \u{B7} hold 0 mV", mc.summary(&buf, &s, .screen));
    const shown = [_]struct { mc.Field, []const u8 }{
        .{ .command_sensitivity, "20 mV/V" }, .{ .primary_signal, "Membrane Current" }, .{ .primary_filter_type, "Bessel" },
        .{ .primary_ac_coupling, "DC" },      .{ .scope_filter, "bypass" },             .{ .output_zero, "0 mV" },
        .{ .secondary_gain, "1" },            .{ .secondary_lowpass, "bypass" },        .{ .leak_subtraction, "off" },
        .{ .leak_resistance, "40.95 GOhm" },  .{ .whole_cell, "off" },                  .{ .whole_cell_cm, "32.9 pF" },
        .{ .whole_cell_rs, "10.01 MOhm" },    .{ .rs_correction, "code 0" },            .{ .rs_prediction, "code 0" },
        .{ .rs_bandwidth, "1.02 kHz" },       .{ .cp_fast, "0 pF" },                    .{ .cp_fast_tau, "0.5 us" },
        .{ .cp_slow, "0 pF" },                .{ .cp_slow_tau, "10 us" },               .{ .cp_slow_tau_x20, "off" },
        .{ .bridge_balance, "" },             .{ .ic_pipette_offset, "" },
    };
    for (shown) |f| try testing.expectEqualStrings(f[1], mc.valueText(&buf, &s, f[0], .plain));
    try testing.expectEqual(2000, s.primaryScale().?.per_volt);
    // A second read asks the constants no more.
    const again = fake.commands;
    _ = try amp.readState(1, null, null, 8);
    try testing.expectEqual(again + 27, fake.commands);
    // Channel 2: its own slot and its own constants (holding zero 0, Cp zero 1517).
    const s2 = try amp.readState(2, null, null, 8);
    try testing.expectEqualStrings("0 mV", mc.valueText(&buf, &s2, .holding, .plain));
    try testing.expectEqualStrings("0 pF", mc.valueText(&buf, &s2, .cp_fast, .plain));
    try testing.expectEqualStrings("<C2SR?>", fake.lastCommand(0));
    // The meters, by the resistor.
    const m = mc.MultiClamp.meters(try amp.readMetersRaw(), &s);
    try testing.expectApproxEqAbs(-0.15, m.v_mv, 0.01);
    try testing.expectApproxEqAbs(1.68, m.i_pa, 0.01);
    // Nothing but questions went out, at Commander's pace or slower.
    try testing.expectEqual(0, fake.not_questions);
    try testing.expectEqual(@as(i128, @intCast(fake.commands)) * 30 * std.time.ns_per_ms, clock.now_ns);
}

test "the meters move with the holding as the model cell's did: six holdings in voltage clamp, four in current clamp; a dead holding leaves them where they were" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    // The holding, and the meters' counts as captured (V, I): within two counts.
    for ([_][3]i32{ .{ -90, -1163, -1118 }, .{ -60, -777, -742 }, .{ -30, -389, -366 }, .{ 0, -2, 11 }, .{ 30, 385, 386 }, .{ 60, 772, 764 } }) |row| {
        fake.setInt("<I1A?>", FakeAmp.holdingCode(@floatFromInt(row[0])));
        const raw = try amp.readMetersRaw();
        try testing.expect(@abs(raw.v[0] - row[1]) <= 2 and @abs(raw.i[0] - row[2]) <= 2);
        // Channel 2 is at its own holding, 0.
        try testing.expectEqual([2]i16{ 1, -3 }, .{ raw.v[1], raw.i[1] });
        const s = try amp.readState(1, null, null, 8);
        try testing.expectApproxEqAbs(@as(f64, @floatFromInt(row[0])), s.holding().?, 0.02);
        try testing.expectApproxEqAbs(s.holding().?, mc.MultiClamp.meters(raw, &s).v_mv, 1.5);
    }
    fake.holding_dead = true;
    try testing.expectEqual([2]i16{ -2, 11 }, .{ (try amp.readMetersRaw()).v[0], (try amp.readMetersRaw()).i[0] });
    fake.holding_dead = false;
    // Current clamp: pA of holding, and what the meters read on the model cell.
    fake.setInt("<M1C?>", 1);
    for ([_][4]i32{ .{ -100, -1608, -668, -645 }, .{ 50, 757, 318, 333 }, .{ 100, 1546, 646, 659 }, .{ 300, 4700, 1960, 1962 } }) |row| {
        fake.setInt("<I3A?>", row[1]);
        const raw = try amp.readMetersRaw();
        try testing.expect(@abs(raw.v[0] - row[2]) <= 14 and @abs(raw.i[0] - row[3]) <= 14);
    }
    // As a run asks for it: a holding from the start, and one changed later.
    var later = FakeAmp.fromEnv("fake:hold=-70:holdat=2,-80").?;
    later.clock = clock.clock();
    var amp2: mc.MultiClamp = .{ .t = try later.opener().openFn(&later, 0), .clock = clock.clock() };
    defer amp2.close();
    try testing.expectApproxEqAbs(-70, (try amp2.readState(1, null, null, 8)).holding().?, 0.02);
    clock.now_ns += 2 * std.time.ns_per_s;
    try testing.expectApproxEqAbs(-80, (try amp2.readState(1, null, null, 8)).holding().?, 0.02);
    try testing.expectEqual(0, later.sets);
    try testing.expectEqual(0, fake.not_questions + later.not_questions);
}

test "current clamp: the channel's other slot, its holding in pA, bridge balance, and no whole cell" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    fake.setInt("<M1C?>", 1);
    fake.setInt("<I3A?>", 1546);
    fake.setInt("<O3X?>", 1);
    const s = try amp.readState(1, null, null, 8);
    try testing.expectEqual(.ic, s.mode);
    var buf: [200]u8 = undefined;
    try testing.expectEqualStrings("IC, 500 MOhm, gain 1, 10 kHz, hold 100 pA", mc.summary(&buf, &s, .plain));
    try testing.expectEqualStrings("on", mc.valueText(&buf, &s, .bridge_balance, .plain));
    try testing.expectEqualStrings("16.36 MOhm", mc.valueText(&buf, &s, .bridge_resistance, .plain));
    try testing.expectEqualStrings("code -291", mc.valueText(&buf, &s, .ic_pipette_offset, .plain));
    try testing.expectEqualStrings("0 pF", mc.valueText(&buf, &s, .cp_neutralization, .plain));
    try testing.expectEqualStrings("Membrane Potential", mc.valueText(&buf, &s, .primary_signal, .plain));
    try testing.expectEqualStrings("", mc.valueText(&buf, &s, .whole_cell, .plain));
    try testing.expectEqualStrings("<I3O?>", fake.lastCommand(0));
    try testing.expect(!(try amp.readMetersRaw()).inVc(1));
    // I=0 reads the same slot.
    fake.setInt("<M1C?>", 2);
    try testing.expectEqual(.i0, (try amp.readState(1, null, null, 8)).mode);
    try testing.expectEqualStrings("<I3O?>", fake.lastCommand(0));
    fake.setInt("<M1C?>", 3);
    try testing.expectError(error.BadReply, amp.readState(1, null, null, 8));
    try testing.expectEqual(0, fake.not_questions);
}

test "a command that is not on the list never reaches the amplifier" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    var out: [report_len]u8 = undefined;
    for ([_][]const u8{ "<M1C1>", "<I1A-1792>", "<C1FZ>", "<R1Z>", "<T1E1>", "<O1G2>", "<E1S2>", "<T3Z>", "<L>", "<E1Z>" }) |cmd| {
        try testing.expectError(error.NotAllowed, amp.raw(cmd, &out));
    }
    try testing.expectEqual(0, fake.commands);
    try testing.expectEqual(0, amp.sent);
    try testing.expectEqual(0, clock.now_ns);
}

test "a reply left by another program is thrown away, not taken for this command's" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    // Mode asked while a stale "1" (current clamp) waits: the amplifier's own 0 is read.
    fake.leaveStale("1:\r");
    try testing.expectEqual(.vc, try amp.readMode(1));
    try testing.expectEqual(1, amp.stale);
    // Several, and a stale meter record before a text question.
    fake.leaveStale("+02066:\r");
    fake.leaveStale("\xfe\xff\x00\x05\x00\x00\x01\x00\x00\x02\x00\x00\x00\x33\x0d");
    try testing.expectEqual(47, try amp.int("<O1F?>"));
    try testing.expectEqual(3, amp.stale);
}

test "no reply is a timeout; a reply that comes late is waited out and thrown away" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    fake.silent = true;
    var t0 = clock.now_ns;
    try testing.expectError(error.Timeout, amp.int("<O1G?>"));
    try testing.expectEqual(500 * std.time.ns_per_ms, clock.now_ns - t0);
    fake.silent = false;
    // The next command first waits the line quiet (100 ms with nothing).
    t0 = clock.now_ns;
    try testing.expectEqual(0, try amp.int("<O1G?>"));
    try testing.expectEqual((100 + 30) * std.time.ns_per_ms, clock.now_ns - t0);

    // The gain's reply comes after the host gave up: the filter asked next must not
    // read it as its own.
    fake.setInt("<O1G?>", 2);
    fake.late_next = true;
    try testing.expectError(error.Timeout, amp.int("<O1G?>"));
    try testing.expectEqual(47, try amp.int("<O1F?>"));
    try testing.expectEqual(1, amp.stale);
    try testing.expectEqual(2, try amp.int("<O1G?>"));
}

test "a reply that is not what the question gets is refused: garbage, a meter record, text for a number" {
    var fake: FakeAmp = .{};
    var clock: ManualClock = .{};
    var amp = try connect(&fake, &clock);
    defer amp.close();
    fake.garble_next = true;
    try testing.expectError(error.BadReply, amp.int("<O1G?>"));
    fake.set("<O1G?>", "2.0.00.25\r");
    try testing.expectError(error.BadReply, amp.int("<O1G?>"));
    fake.set("<O1G?>", "03011E+00:\r");
    try testing.expectError(error.BadReply, amp.int("<O1G?>"));
    fake.set("<O1G?>", "0:\r");
    // Text where the meters should be.
    fake.garble_next = true;
    try testing.expectError(error.BadReply, amp.readMetersRaw());
    _ = try amp.readMetersRaw();
    // Gone: the error says so.
    fake.gone = true;
    try testing.expectError(error.NoDevice, amp.int("<O1G?>"));
}

test "the number a reply is rewritten with keeps the amplifier's way of writing it" {
    var fake: FakeAmp = .{};
    fake.setInt("<I1A?>", -1792);
    try testing.expectEqualStrings("-01792", mc.replyText(&fake.replies[FakeAmp.indexOf("<I1A?>").?]));
    fake.setInt("<O1F?>", 38);
    try testing.expectEqualStrings("38", mc.replyText(&fake.replies[FakeAmp.indexOf("<O1F?>").?]));
    fake.setInt("<R1C?>", 25);
    try testing.expectEqualStrings("00025", mc.replyText(&fake.replies[FakeAmp.indexOf("<R1C?>").?]));
    // Every question dimna can ask has a reply here.
    var buf: [16]u8 = undefined;
    for ("MEIORC") |l| for ("1234") |d| for ([_][]const u8{ "C", "S", "A", "AK", "AN", "G", "O", "M", "P", "F", "T", "I", "B", "X", "L", "E", "R", "FA", "FAK", "FT", "SA", "ST", "SR" }) |rest| {
        const cmd = try std.fmt.bufPrint(&buf, "<{c}{c}{s}?>", .{ l, d, rest });
        if (mc.allowed(cmd)) testing.expect(FakeAmp.indexOf(cmd) != null) catch |e| {
            std.debug.print("no reply for {s}\n", .{cmd});
            return e;
        };
    };
}
