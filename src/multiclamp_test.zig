//! The amplifier beside a recording, end to end with no hardware and no window: the fake
//! 1401 -> `CedSource` -> the acquisition thread -> the ring -> the recorder, with the
//! fake MultiClamp read by the poller on its own thread meanwhile. During the recording a
//! setting is changed at the amplifier, the amplifier is unplugged, and it comes back
//! with another setting changed. Then the recording is read back: every sample is there
//! in one run without a gap, meta.toml has the amplifier as it was at the start, and
//! events.tsv has one line for each thing that happened, each stamped with a sample of
//! the recording, in order.
//!
//! Files go to <tmp>/dimna-multiclamp-test-<pid>/ and are removed afterwards.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const types = @import("types.zig");
const record = @import("record.zig");
const os = @import("os.zig");
const toml = @import("toml.zig");
const ced_config = @import("ced_config.zig");
const fake_ced = @import("ced1401_fake.zig");
const CedSource = @import("ced_source.zig").CedSource;
const BlockRing = @import("ring.zig").BlockRing;
const Acquisition = @import("acquisition.zig").Acquisition;
const poll = @import("multiclamp_poll.zig");
const FakeAmp = @import("multiclamp_fake.zig").FakeAmp;
const IndexRecord = record.IndexRecord;

fn readFile(dir: []const u8, name: []const u8) ![]u8 {
    var buf: [512]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name });
    return Io.Dir.cwd().readFileAlloc(testing.io, p, testing.allocator, .limited(1 << 30));
}

/// Waits until `poller`'s snapshot satisfies `want`, at most 5 s.
fn waitFor(poller: *poll.Poller, comptime want: fn (*const poll.Snapshot) bool) !poll.Snapshot {
    var s: poll.Snapshot = .{};
    for (0..1000) |_| {
        var seen: u32 = 0;
        _ = poller.read(&s, &seen);
        if (want(&s)) return s;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestUnexpectedResult;
}

test "the amplifier changed, unplugged and back during a recording: no gap in the samples, the start in meta.toml, a line for each in events.tsv" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();

    var diag: ced_config.Diagnostics = .{};
    const config = try ced_config.read(try toml.parse(arena_state.allocator(),
        \\[ced1401]
        \\sample_rate = 20000
        \\buffer_s = 1
        \\poll_ms = 5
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
    , null), &diag);
    const inputs = [_]u8{ 0, 1 };

    var src: CedSource = .{ .gpa = gpa, .io = io, .config = config, .backend = .fake };
    try src.open();
    defer src.close();
    src.fake.signal = .counter;
    const layout = src.layout();
    const nch = layout.numChannels();
    const bs = src.settings().block_samples;

    // The amplifier, read quickly so that the test is short: a round every 40 ms or so.
    var amp: FakeAmp = .{};
    var poller: poll.Poller = .init(.{});
    poller.opener = amp.opener();
    poller.pace_ns = std.time.ns_per_ms / 2;
    poller.round_gap_ns = 5 * std.time.ns_per_ms;
    poller.retry_ns = 60 * std.time.ns_per_ms;
    try poller.start();
    defer poller.stop();
    try testing.expect(poller.waitLooked(5000));
    const at_start = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.answering();
        }
    }.f);

    var tmp_buf: [200]u8 = undefined;
    var root_buf: [300]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}/dimna-multiclamp-test-{d}", .{ os.tempDir(&tmp_buf), os.getpid() });
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    var ring = try BlockRing.init(gpa, 1024, nch, bs);
    defer ring.deinit(gpa);
    var health: types.Health = .{};
    var acq: Acquisition = .{ .io = io, .source = .{ .ced = &src }, .ring = &ring, .health = &health, .scratch = try .init(gpa, nch, bs), .keep_awake = false };
    defer acq.scratch.deinit(gpa);
    acq.extra_events = &poller.changes;

    var rec = try record.Recorder.create(gpa, io, &ring, root, .{
        .layout = layout,
        .board_kind = src.boardKind(),
        .ced1401 = src.recordInfo(),
        .multiclamp = at_start,
    });
    rec.events_in = &acq.events;
    try rec.start();
    var path_buf: [400]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}", .{rec.path});
    try acq.start();

    // The gain turned to 5 at the amplifier.
    try io.sleep(.fromMilliseconds(150), .awake);
    amp.setInt("<O1G?>", 2);
    _ = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.state.primaryGain() == 5;
        }
    }.f);
    // Unplugged (or handed to the virtual machine).
    try io.sleep(.fromMilliseconds(100), .awake);
    amp.lock();
    amp.present = false;
    amp.unlock();
    const lost = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.link == .lost;
        }
    }.f);
    try testing.expect(!lost.answering() and lost.has_state);
    try testing.expect(!acq.done.load(.acquire));
    // Back, the filter changed meanwhile.
    try io.sleep(.fromMilliseconds(200), .awake);
    amp.setInt("<O1F?>", 38);
    amp.lock();
    amp.present = true;
    amp.unlock();
    _ = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.answering() and s.state.code(.primary_filter) == 38;
        }
    }.f);
    try io.sleep(.fromMilliseconds(150), .awake);
    try testing.expect(!acq.done.load(.acquire));
    acq.join();
    try testing.expectEqual(@as(?anyerror, null), acq.failure);
    const sum = rec.finish();
    try testing.expectEqual(@as(?anyerror, null), sum.failure);

    // The sampling never knew: one run, no gap, every value the fake's ADC gave.
    try testing.expect(sum.samples > 10_000);
    try testing.expectEqual(0, sum.gaps);
    try testing.expectEqual(sum.samples, health.samples.load(.monotonic));
    try testing.expectEqual(0, health.read_errors.load(.monotonic));
    try testing.expectEqual(1, src.fake.starts);
    const raw = try readFile(path, "samples.i16");
    defer gpa.free(raw);
    try testing.expectEqual(sum.samples * nch * 2, raw.len);
    for (0..sum.samples) |frame| {
        for (inputs, 0..) |input, ch| {
            const got = std.mem.readInt(i16, raw[(frame * nch + ch) * 2 ..][0..2], .little);
            try testing.expectEqual(fake_ced.sampleValue(frame, input), got);
        }
    }
    const index = try readFile(path, "index.bin");
    defer gpa.free(index);
    var next: i64 = 0;
    for (0..index.len / IndexRecord.size) |k| {
        const ir = IndexRecord.decode(index[k * IndexRecord.size ..][0..IndexRecord.size]);
        try testing.expectEqual(next, ir.first_sample);
        try testing.expectEqual(0, ir.flags);
        next += ir.n_samples;
    }
    try testing.expectEqual(@as(i64, @intCast(sum.samples)), next);

    // events.tsv: the amplifier's lines, in order, each at a sample of the recording.
    const ev = try readFile(path, "events.tsv");
    defer gpa.free(ev);
    const want = [_][]const u8{
        "ch1 primary_gain 1 -> 5",
        "ch1 not answering (NoDevice)",
        "ch1 answering again",
        "ch1 primary_filter 10 kHz -> 2 kHz",
    };
    var found: usize = 0;
    var last_sample: i64 = 0;
    var it = std.mem.tokenizeScalar(u8, ev, '\n');
    while (it.next()) |line| {
        var cols = std.mem.splitScalar(u8, line, '\t');
        // (The first line names the columns.)
        const sample = std.fmt.parseInt(i64, cols.first(), 10) catch continue;
        if (!std.mem.eql(u8, cols.next().?, "multiclamp")) continue;
        testing.expect(found < want.len) catch |e| {
            std.debug.print("one line too many: {s}\nevents.tsv:\n{s}\n", .{ line, ev });
            return e;
        };
        try testing.expectEqualStrings(want[found], cols.next().?);
        try testing.expect(sample > last_sample and sample <= @as(i64, @intCast(sum.samples)));
        last_sample = sample;
        found += 1;
    }
    testing.expectEqual(want.len, found) catch |e| {
        std.debug.print("events.tsv:\n{s}\n", .{ev});
        return e;
    };

    // meta.toml: the amplifier as it was when the recording began (gain 1, 10 kHz).
    const meta_text = try readFile(path, "meta.toml");
    defer gpa.free(meta_text);
    for ([_][]const u8{
        "[multiclamp]\nanswering = true\nmodel = \"MultiClamp 700B\"\nserial = \"00123456\"\nfirmware = \"2.0.00.25\"\ndsp_firmware = \"2.0.0.16\"\nchannel = 1\nmode = \"VC\"\n",
        "feedback_resistor_ohm = 500000000\n",
        "primary_units = \"pA\"\nprimary_per_volt = 2000\n",
        "command_units = \"mV\"\ncommand_per_volt = 20\n",
        "holding = \"0 mV\"\nholding_code = 15\n",
        "primary_signal = \"Membrane Current\"\nprimary_signal_code = 3\n",
        "primary_gain = \"1\"\nprimary_gain_code = 0\n",
        "primary_filter = \"10 kHz\"\nprimary_filter_code = 47\n",
        "whole_cell = \"off\"\nwhole_cell_code = 0\nwhole_cell_cm = \"32.9 pF\"\nwhole_cell_cm_code = 224\nwhole_cell_rs = \"10.01 MOhm\"\nwhole_cell_rs_code = 2210\n",
        "rs_correction = \"code 0\"\nrs_correction_code = 0\n",
        "cp_slow_tau_x20 = \"off\"\ncp_slow_tau_x20_code = 0\n",
        "multiclamp_events = 4\n",
        "format_version = 1\n",
    }) |text| {
        if (std.mem.indexOf(u8, meta_text, text) == null) {
            std.debug.print("meta.toml lacks:\n{s}\nit is:\n{s}\n", .{ text, meta_text });
            return error.TestUnexpectedResult;
        }
    }
    // Nothing but questions reached the amplifier, however it came and went.
    try testing.expectEqual(0, amp.not_questions);

    // The reference reader, if it can be run here: the format is still the one it reads.
    Io.Dir.cwd().access(io, "tools/dimna_read.py", .{}) catch return;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "python3", "-I", "tools/dimna_read.py", path } }) catch return;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (std.mem.indexOf(u8, res.stderr, "No module named") != null) return;
    if (!res.term.success() or std.mem.indexOf(u8, res.stdout, "PROBLEM") != null or std.mem.indexOf(u8, res.stdout, "complete") == null) {
        std.debug.print("dimna_read.py:\n{s}\n{s}\n", .{ res.stdout, res.stderr });
        return error.TestUnexpectedResult;
    }
}

test "a recording whose amplifier was not there, or not answering, says so; one with no [multiclamp] table has no such table" {
    var buf: [4000]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var snap: poll.Snapshot = .{ .link = .absent, .why = .not_found, .channel = 2 };
    try record.writeMulticlampForTest(&w, &snap, null);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "[multiclamp]\nanswering = false\nchannel = 2\n"));
    // Lost: who it was, since when, and the settings as last read.
    var amp: FakeAmp = .{};
    var clock: fake_ced.ManualClock = .{};
    amp.clock = clock.clock();
    var poller: poll.Poller = .init(.{});
    poller.opener = amp.opener();
    poller.clock = clock.clock();
    _ = poller.step();
    amp.present = false;
    _ = poller.step();
    var seen: u32 = 0;
    try testing.expect(poller.read(&snap, &seen));
    w = .fixed(&buf);
    try record.writeMulticlampForTest(&w, &snap, null);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "[multiclamp]\nanswering = false\nnot_answering_since = \"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "serial = \"00123456\"\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "# As last read, before it stopped answering:\nchannel = 1\nmode = \"VC\"\n") != null);
}

/// A file's code without its tests.
fn codeOf(comptime text: []const u8) []const u8 {
    @setEvalBranchQuota(10_000_000);
    const at = std.mem.indexOf(u8, text, "\ntest \"") orelse text.len;
    return text[0..at];
}

const scanned_files = .{
    .{ "multiclamp.zig", codeOf(@embedFile("multiclamp.zig")) },
    .{ "multiclamp_poll.zig", codeOf(@embedFile("multiclamp_poll.zig")) },
    .{ "multiclamp_config.zig", codeOf(@embedFile("multiclamp_config.zig")) },
    .{ "multiclamp_linux.zig", codeOf(@embedFile("multiclamp_linux.zig")) },
    .{ "headless.zig", codeOf(@embedFile("headless.zig")) },
    .{ "ced_source.zig", codeOf(@embedFile("ced_source.zig")) },
    .{ "acquisition.zig", codeOf(@embedFile("acquisition.zig")) },
    .{ "record.zig", codeOf(@embedFile("record.zig")) },
    .{ "protocol.zig", codeOf(@embedFile("protocol.zig")) },
    .{ "gui/main.zig", codeOf(@embedFile("gui/main.zig")) },
    .{ "gui/patch.zig", codeOf(@embedFile("gui/patch.zig")) },
    .{ "gui/script.zig", codeOf(@embedFile("gui/script.zig")) },
};

test "one way to a set of the amplifier: a press in the Amplifier section; none from dimna-headless, the config, the start, a reconnect, or a protocol" {
    const Count = struct {
        fn of(comptime what: []const u8, comptime name: []const u8) usize {
            inline for (scanned_files) |f| if (comptime std.mem.eql(u8, f[0], name)) return std.mem.count(u8, f[1], what);
            unreachable;
        }
    };
    // The set goes out through `setSetting` (multiclamp.zig), called by the poller's
    // `serve` only, which runs what `ask` was given.
    inline for (scanned_files) |f| {
        const set_calls = std.mem.count(u8, f[1], "setSetting(");
        const want: usize = if (comptime std.mem.eql(u8, f[0], "multiclamp.zig") or std.mem.eql(u8, f[0], "multiclamp_poll.zig")) 1 else 0;
        testing.expectEqual(want, set_calls) catch |e| {
            std.debug.print("{s}: setSetting( {d} times\n", .{ f[0], set_calls });
            return e;
        };
        // One `ask` with a set in all of dimna: the Amplifier section's Apply.
        const asks = std.mem.count(u8, f[1], "ask(.{ .set");
        testing.expectEqual(@as(usize, if (comptime std.mem.eql(u8, f[0], "gui/patch.zig")) 1 else 0), asks) catch |e| {
            std.debug.print("{s}: a set asked {d} times\n", .{ f[0], asks });
            return e;
        };
    }
    try testing.expectEqual(1, Count.of("pub fn setSetting(", "multiclamp.zig"));
    try testing.expectEqual(1, Count.of("mc.setSetting(amp, ch, what)", "multiclamp_poll.zig"));
    // `serve` runs only for an `ask`: when no thread runs, and on the thread when asked.
    try testing.expectEqual(2, Count.of("self.serve(", "multiclamp_poll.zig"));
    // The `ask` with a set is in `ampSend`, which `ampApply` calls (a press: Apply, or
    // Enter while a value is pending, and only once its line was drawn) and a script's
    // step (only with the imitated amplifier, or in a run for the rig's check).
    const patch = scanned_files[10][1];
    const send_at = std.mem.indexOf(u8, patch, "fn ampSend(self: *Patch) void {").?;
    const next_fn = std.mem.indexOfPos(u8, patch, send_at + 10, "\n    pub fn ").?;
    const ask_at = std.mem.indexOf(u8, patch, "ask(.{ .set").?;
    try testing.expect(ask_at > send_at and ask_at < next_fn);
    try testing.expectEqual(2, Count.of("ampSend()", "gui/patch.zig"));
    try testing.expectEqual(1, Count.of("self.ampSend();\n    }\n\n    /// The pending value sent", "gui/patch.zig"));
    try testing.expectEqual(1, Count.of("if (self.amp_pending != null) self.ampSend();", "gui/patch.zig"));
    try testing.expectEqual(2, Count.of("ampApply()", "gui/patch.zig"));
    try testing.expectEqual(1, Count.of("if (ui.button(\"Apply   Enter\", true)) self.ampApply();", "gui/patch.zig"));
    try testing.expect(std.mem.indexOf(u8, patch, "if (!self.amp_script_ok) {") != null);
    // Nothing else reaches it: not dimna-headless (which has no set at all), not the
    // window's main loop, not the config.
    inline for (.{ "headless.zig", "gui/main.zig", "multiclamp_config.zig", "ced_source.zig", "acquisition.zig", "record.zig", "protocol.zig" }) |name| {
        try testing.expectEqual(0, Count.of("ampApply", name));
        try testing.expectEqual(0, Count.of("ampPend", name));
        try testing.expectEqual(0, Count.of("ampScript", name));
        try testing.expectEqual(0, Count.of("ask(.{ .set", name));
        try testing.expectEqual(0, Count.of("Ask{ .set", name));
    }
    try testing.expectEqual(1, Count.of("pt.ampScript(st)", "gui/script.zig"));
    try testing.expectEqual(0, Count.of("Poller", "multiclamp_config.zig"));
}

test "a gain set from dimna during a recording: its line, a scale line at its sample, meta.toml with the scale it began with and that it follows the amplifier; the reader scales piecewise" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diag: ced_config.Diagnostics = .{};
    const config = try ced_config.read(try toml.parse(arena_state.allocator(),
        \\[ced1401]
        \\sample_rate = 20000
        \\buffer_s = 1
        \\poll_ms = 5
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
        \\amplitude_mv = 5
        \\period_ms = 20
        \\command_mv_per_v = 20
        \\current = "Im1"
        \\command = "Vcmd1"
    , null), &diag);
    var src: CedSource = .{ .gpa = gpa, .io = io, .config = config, .backend = .fake, .test_pulse_on = true };
    try src.open();
    defer src.close();
    const layout = src.layout();
    const nch = layout.numChannels();
    const bs = src.settings().block_samples;

    var amp: FakeAmp = .{};
    var poller: poll.Poller = .init(.{});
    poller.opener = amp.opener();
    poller.pace_ns = std.time.ns_per_ms / 2;
    poller.round_gap_ns = 5 * std.time.ns_per_ms;
    try poller.start();
    defer poller.stop();
    const at_start = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.answering();
        }
    }.f);
    var amp_expect: poll.Expect = .{ .primary = .{ .units = .pA, .per_volt = 2000 }, .command_mv_per_v = 20, .channel = 0 };
    var scales: poll.Scales = poll.Scales.fromConfig(&amp_expect).follow(&amp_expect, &at_start);
    try testing.expect(scales.pa_from_amp and scales.command_from_amp);

    var tmp_buf: [200]u8 = undefined;
    var root_buf: [300]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}/dimna-multiclamp-set-test-{d}", .{ os.tempDir(&tmp_buf), os.getpid() });
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    var ring = try BlockRing.init(gpa, 1024, nch, bs);
    defer ring.deinit(gpa);
    var health: types.Health = .{};
    var acq: Acquisition = .{ .io = io, .source = .{ .ced = &src }, .ring = &ring, .health = &health, .scratch = try .init(gpa, nch, bs), .keep_awake = false };
    defer acq.scratch.deinit(gpa);
    acq.extra_events = &poller.changes;
    var rec = try record.Recorder.create(gpa, io, &ring, root, .{
        .layout = layout,
        .board_kind = src.boardKind(),
        .ced1401 = src.recordInfo(),
        .multiclamp = at_start,
        .multiclamp_scales = scales,
    });
    rec.events_in = &acq.events;
    try rec.start();
    var path_buf: [400]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}", .{rec.path});
    try acq.start();

    // A second of the pulse, then the gain set to 5 from dimna and followed, as the
    // window's loop does it (gui/main.zig), then a second more.
    try io.sleep(.fromMilliseconds(1000), .awake);
    const answer = poller.ask(.{ .set = .{ .primary_gain = 5 } }, 2000);
    try testing.expect(answer.ok);
    var snap: poll.Snapshot = .{};
    var seen: u32 = 0;
    _ = poller.read(&snap, &seen);
    const followed = scales.follow(&amp_expect, &snap);
    try testing.expectEqual(400, followed.pa_per_v);
    try acq.submit(.{ .scales = followed.command(&amp_expect) });
    scales = followed;
    try io.sleep(.fromMilliseconds(1000), .awake);
    acq.join();
    try testing.expectEqual(@as(?anyerror, null), acq.failure);
    const sum = rec.finish();
    try testing.expectEqual(@as(?anyerror, null), sum.failure);
    try testing.expectEqualStrings("<O1G2>", amp.setCommand(0));
    try testing.expectEqual(1, amp.not_questions);

    const ev = try readFile(path, "events.tsv");
    defer gpa.free(ev);
    var set_line: ?i64 = null;
    var scale_line: ?i64 = null;
    var last: i64 = std.math.minInt(i64);
    var it = std.mem.tokenizeScalar(u8, ev, '\n');
    while (it.next()) |line| {
        var cols = std.mem.splitScalar(u8, line, '\t');
        const sample = std.fmt.parseInt(i64, cols.first(), 10) catch continue;
        // The lines in sample order: the scale line came first, with the later sample.
        testing.expect(sample >= last) catch |e| {
            std.debug.print("events.tsv goes back in sample:\n{s}\n", .{ev});
            return e;
        };
        last = sample;
        const kind = cols.next().?;
        const text = cols.next().?;
        if (std.mem.eql(u8, kind, "multiclamp")) {
            try testing.expectEqualStrings("ch1 set primary_gain 1 -> 5 (by dimna)", text);
            set_line = sample;
        }
        if (std.mem.eql(u8, kind, "scale")) {
            try testing.expectEqualStrings("channel=Im1 per_volt=400 was=2000 units=pA from=amplifier", text);
            scale_line = sample;
        }
    }
    try testing.expect(set_line != null and scale_line != null);
    try testing.expect(scale_line.? > 15_000 and scale_line.? < @as(i64, @intCast(sum.samples)) - 15_000);

    const meta_text = try readFile(path, "meta.toml");
    defer gpa.free(meta_text);
    for ([_][]const u8{
        "signal_per_volt = [2000.0, 20.0]\n",
        "follows_primary = true\nfollows_command = true\n",
        "scale_events = 1\n",
        "multiclamp_events = 1\n",
        "primary_gain = \"1\"\n",
    }) |text| {
        if (std.mem.indexOf(u8, meta_text, text) == null) {
            std.debug.print("meta.toml lacks:\n{s}\nit is:\n{s}\n", .{ text, meta_text });
            return error.TestUnexpectedResult;
        }
    }

    // The reference reader, if it can be run here: the current in pA has the same spread
    // on both sides of the change (the counts have five times).
    Io.Dir.cwd().access(io, "tools/dimna_read.py", .{}) catch return;
    const script =
        \\import sys
        \\sys.path.insert(0, "tools")
        \\from dimna_read import Recording
        \\r = Recording(sys.argv[1])
        \\at = [s for s, k, t in r.events if k == "scale"][0]
        \\n = r.sample_numbers()
        \\pa = r.signal("Im1")
        \\raw = r.samples[:, 0].astype(float)
        \\b, a = (n < at - 2000) & (n > at - 12000), (n > at + 2000) & (n < at + 12000)
        \\print(r.scale_changes("Im1"), pa[b].std() / pa[a].std(), raw[a].std() / raw[b].std(), r.verify()[0])
    ;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "python3", "-I", "-c", script, path } }) catch return;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (std.mem.indexOf(u8, res.stderr, "No module named") != null) return;
    if (!res.term.success()) {
        std.debug.print("dimna_read.py:\n{s}\n{s}\n", .{ res.stdout, res.stderr });
        return error.TestUnexpectedResult;
    }
    var words = std.mem.tokenizeAny(u8, res.stdout, " \n");
    var buf: [200]u8 = undefined;
    const want_changes = try std.fmt.bufPrint(&buf, "[(0, 2000.0), ({d}, 400.0)]", .{scale_line.?});
    try testing.expect(std.mem.startsWith(u8, res.stdout, want_changes[0 .. want_changes.len - 1]));
    var last3: [3][]const u8 = undefined;
    var nw: usize = 0;
    while (words.next()) |w| : (nw += 1) last3[nw % 3] = w;
    // ... "<pa ratio> <raw ratio> []"
    const pa_ratio = try std.fmt.parseFloat(f64, last3[(nw - 3) % 3]);
    const raw_ratio = try std.fmt.parseFloat(f64, last3[(nw - 2) % 3]);
    testing.expect(pa_ratio > 0.8 and pa_ratio < 1.25 and raw_ratio > 4 and raw_ratio < 6 and std.mem.eql(u8, last3[(nw - 1) % 3], "[]")) catch |e| {
        std.debug.print("reader: {s}\n", .{res.stdout});
        return e;
    };
}

test "the holding in a recording: meta.toml has it as the recording began, events.tsv a line for a set from dimna and for a change seen at the amplifier in the middle of a family; the reader gives the command and the holding sample by sample" {
    const gpa = testing.allocator;
    const io = testing.io;
    const protocol = @import("protocol.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diag: ced_config.Diagnostics = .{};
    const config = try ced_config.read(try toml.parse(arena_state.allocator(),
        \\[ced1401]
        \\sample_rate = 20000
        \\buffer_s = 1
        \\poll_ms = 5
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
        \\amplitude_mv = 5
        \\period_ms = 20
        \\command_mv_per_v = 20
        \\current = "Im1"
        \\command = "Vcmd1"
    , null), &diag);
    var src: CedSource = .{ .gpa = gpa, .io = io, .config = config, .backend = .fake, .test_pulse_on = true, .interactive = true };
    try src.open();
    defer src.close();
    const layout = src.layout();
    const nch = layout.numChannels();
    const bs = src.settings().block_samples;

    // Held at -70 mV at the amplifier before the run; changed to -80 mV there 1.4 s after
    // it was found, as if at Commander, while the family below plays.
    var amp = FakeAmp.fromEnv("fake:hold=-70:holdat=1.4,-80").?;
    var poller: poll.Poller = .init(.{});
    poller.opener = amp.opener();
    poller.pace_ns = std.time.ns_per_ms / 2;
    poller.round_gap_ns = 5 * std.time.ns_per_ms;
    try poller.start();
    defer poller.stop();
    const at_start = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.answering();
        }
    }.f);
    try testing.expectApproxEqAbs(-70, at_start.state.holding().?, 0.01);

    var tmp_buf: [200]u8 = undefined;
    var root_buf: [300]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}/dimna-multiclamp-holding-test-{d}", .{ os.tempDir(&tmp_buf), os.getpid() });
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    var ring = try BlockRing.init(gpa, 1024, nch, bs);
    defer ring.deinit(gpa);
    var health: types.Health = .{};
    var acq: Acquisition = .{ .io = io, .source = .{ .ced = &src }, .ring = &ring, .health = &health, .scratch = try .init(gpa, nch, bs), .keep_awake = false };
    defer acq.scratch.deinit(gpa);
    acq.extra_events = &poller.changes;
    var rec = try record.Recorder.create(gpa, io, &ring, root, .{
        .layout = layout,
        .board_kind = src.boardKind(),
        .ced1401 = src.recordInfo(),
        .multiclamp = at_start,
    });
    rec.events_in = &acq.events;
    try rec.start();
    var path_buf: [400]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}", .{rec.path});
    try acq.start();

    // The holding set from dimna (the window's Apply): -60 mV. Then a family of six steps
    // of 100 ms every 300 ms, from about 0.5 s to 2.3 s.
    try io.sleep(.fromMilliseconds(300), .awake);
    const answer = poller.ask(.{ .set = .{ .holding_mv = -60 } }, 2000);
    try testing.expect(answer.ok);
    const text =
        \\name = "short"
        \\kind = "steps"
        \\first_mv = -10
        \\step_mv = 4
        \\count = 6
        \\pre_ms = 20
        \\step_ms = 100
        \\post_ms = 80
        \\interval_ms = 300
    ;
    var msg: protocol.Message = .{};
    var req: protocol.Request = .{ .p = try protocol.parse(arena_state.allocator(), text, "short", &msg) };
    const file = "/somewhere/short.toml";
    @memcpy(req.path_buf[0..file.len], file);
    req.path_len = file.len;
    try io.sleep(.fromMilliseconds(100), .awake);
    try acq.submit(.{ .protocol = .{ .run = req } });
    try io.sleep(.fromMilliseconds(2600), .awake);
    acq.join();
    try testing.expectEqual(@as(?anyerror, null), acq.failure);
    const sum = rec.finish();
    try testing.expectEqual(@as(?anyerror, null), sum.failure);
    try testing.expectEqual(1, amp.not_questions);

    // events.tsv: the set, the protocol's start, the change seen in the middle of the
    // family, the protocol's end, in that order.
    const ev = try readFile(path, "events.tsv");
    defer gpa.free(ev);
    var at: [4]?i64 = @splat(null);
    var it = std.mem.tokenizeScalar(u8, ev, '\n');
    while (it.next()) |line| {
        var cols = std.mem.splitScalar(u8, line, '\t');
        const sample = std.fmt.parseInt(i64, cols.first(), 10) catch continue;
        const kind = cols.next().?;
        const t = cols.next().?;
        if (std.mem.eql(u8, kind, "multiclamp") and std.mem.eql(u8, t, "ch1 set holding -70 mV -> -60 mV (by dimna)")) at[0] = sample;
        if (std.mem.eql(u8, kind, "protocol") and std.mem.startsWith(u8, t, "start ")) at[1] = sample;
        if (std.mem.eql(u8, kind, "multiclamp") and std.mem.eql(u8, t, "ch1 holding -60 mV -> -80 mV")) at[2] = sample;
        if (std.mem.eql(u8, kind, "protocol") and std.mem.startsWith(u8, t, "completed ")) at[3] = sample;
    }
    testing.expect(at[0] != null and at[1] != null and at[2] != null and at[3] != null and at[0].? < at[1].? and at[1].? < at[2].? and at[2].? < at[3].?) catch |e| {
        std.debug.print("events.tsv:\n{s}\n", .{ev});
        return e;
    };
    const meta_text = try readFile(path, "meta.toml");
    defer gpa.free(meta_text);
    for ([_][]const u8{ "mode = \"VC\"\n", "holding = \"-70 mV\"\n", "multiclamp_events = 2\n" }) |want| {
        if (std.mem.indexOf(u8, meta_text, want) == null) {
            std.debug.print("meta.toml lacks:\n{s}\nit is:\n{s}\n", .{ want, meta_text });
            return error.TestUnexpectedResult;
        }
    }

    // The reference reader: the holding's changes, and the command at the cell with the
    // holding added in the steps of the first sweep and of the last.
    Io.Dir.cwd().access(io, "tools/dimna_read.py", .{}) catch return;
    const script =
        \\import sys
        \\import numpy as np
        \\sys.path.insert(0, "tools")
        \\from dimna_read import Recording
        \\r = Recording(sys.argv[1])
        \\run = r.protocol_runs()[0]
        \\v = r.command_potential()
        \\n = r.sample_numbers()
        \\def step(k):
        \\    a = run["start_sample"] + k * run["interval_samples"] + run["pre_samples"] + 10
        \\    return float(np.mean(v[(n >= a) & (n < a + run["step_samples"] - 20)]))
        \\def rest(k):
        \\    a = run["start_sample"] + k * run["interval_samples"]
        \\    return float(np.mean(v[(n >= a) & (n < a + run["pre_samples"] - 10)]))
        \\print(r.holding_changes())
        \\print(f"{step(0):.2f} {rest(0):.2f} {step(5):.2f} {rest(5):.2f} {int(np.isnan(v).sum())} {r.verify()[0]}")
    ;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "python3", "-I", "-c", script, path } }) catch return;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (std.mem.indexOf(u8, res.stderr, "No module named") != null) return;
    if (!res.term.success()) {
        std.debug.print("dimna_read.py:\n{s}\n{s}\n", .{ res.stdout, res.stderr });
        return error.TestUnexpectedResult;
    }
    var buf: [200]u8 = undefined;
    const want_changes = try std.fmt.bufPrint(&buf, "[(0, -70.0), ({d}, -60.0), ({d}, -80.0)]\n", .{ at[0].?, at[2].? });
    // Sweep 1 (-10 mV) at -60, sweep 6 (+10 mV) at -80: -70 and -70, from rests of -60
    // and -80; the command channel's own offset is within a few hundredths of a mV.
    const want_values = "-70.00 -60.00 -70.00 -80.00 0 []\n";
    testing.expect(std.mem.startsWith(u8, res.stdout, want_changes)) catch |e| {
        std.debug.print("reader: {s}\nwanted first: {s}", .{ res.stdout, want_changes });
        return e;
    };
    var nums = std.mem.tokenizeAny(u8, res.stdout[want_changes.len..], " \n");
    var wnums = std.mem.tokenizeAny(u8, want_values, " \n");
    for (0..4) |_| {
        const got = try std.fmt.parseFloat(f64, nums.next().?);
        const want = try std.fmt.parseFloat(f64, wnums.next().?);
        testing.expectApproxEqAbs(want, got, 0.1) catch |e| {
            std.debug.print("reader: {s}\n", .{res.stdout});
            return e;
        };
    }
    try testing.expectEqualStrings("0", nums.next().?);
    try testing.expectEqualStrings("[]", nums.next().?);
}

test "a segments family in a recording, shuffled, from the amplifier's holding: meta.toml has the run and its segments, events.tsv a line a sweep, and the reader gives each sweep's place in the family and each segment's level, which the command and the holding together show" {
    const gpa = testing.allocator;
    const io = testing.io;
    const protocol = @import("protocol.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diag: ced_config.Diagnostics = .{};
    const config = try ced_config.read(try toml.parse(arena_state.allocator(),
        \\[ced1401]
        \\sample_rate = 20000
        \\buffer_s = 1
        \\poll_ms = 5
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
        \\amplitude_mv = 5
        \\period_ms = 20
        \\command_mv_per_v = 20
        \\current = "Im1"
        \\command = "Vcmd1"
    , null), &diag);
    var src: CedSource = .{ .gpa = gpa, .io = io, .config = config, .backend = .fake, .test_pulse_on = true, .interactive = true };
    try src.open();
    defer src.close();
    const layout = src.layout();
    const nch = layout.numChannels();
    const bs = src.settings().block_samples;

    var amp = FakeAmp.fromEnv("fake:hold=-70").?;
    var poller: poll.Poller = .init(.{});
    poller.opener = amp.opener();
    poller.pace_ns = std.time.ns_per_ms / 2;
    poller.round_gap_ns = 5 * std.time.ns_per_ms;
    try poller.start();
    defer poller.stop();
    const at_start = try waitFor(&poller, struct {
        fn f(s: *const poll.Snapshot) bool {
            return s.answering();
        }
    }.f);

    var tmp_buf: [200]u8 = undefined;
    var root_buf: [300]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}/dimna-segments-test-{d}", .{ os.tempDir(&tmp_buf), os.getpid() });
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};
    var ring = try BlockRing.init(gpa, 1024, nch, bs);
    defer ring.deinit(gpa);
    var health: types.Health = .{};
    var acq: Acquisition = .{ .io = io, .source = .{ .ced = &src }, .ring = &ring, .health = &health, .scratch = try .init(gpa, nch, bs), .keep_awake = false };
    defer acq.scratch.deinit(gpa);
    acq.extra_events = &poller.changes;
    var rec = try record.Recorder.create(gpa, io, &ring, root, .{
        .layout = layout,
        .board_kind = src.boardKind(),
        .ced1401 = src.recordInfo(),
        .multiclamp = at_start,
    });
    rec.events_in = &acq.events;
    try rec.start();
    var path_buf: [400]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}", .{rec.path});
    try acq.start();

    const text =
        \\name = "shuffled pair"
        \\kind = "segments"
        \\holding_mv = -70
        \\interval_ms = 350
        \\order = "shuffled"
        \\seed = 5
        \\[[segment]]
        \\name = "baseline"
        \\level_mv = "hold"
        \\duration_ms = 20
        \\[[segment]]
        \\name = "pre"
        \\level_mv = -80
        \\duration_ms = [10, 40, 20]
        \\[[segment]]
        \\name = "test"
        \\level_mv = [-75, -65, -62]
        \\duration_ms = 100
        \\[[segment]]
        \\name = "return"
        \\level_mv = "hold"
        \\duration_ms = 30
    ;
    var msg: protocol.Message = .{};
    var req: protocol.Request = .{ .p = try protocol.parse(arena_state.allocator(), text, "pair", &msg) };
    const file = "/somewhere/pair.toml";
    @memcpy(req.path_buf[0..file.len], file);
    req.path_len = file.len;
    req.holding_mv = at_start.state.holding().?;
    req.chooseSeed(0);
    var plan = try protocol.Plan.init(gpa, &req.p, src.sampleRate(), req.holding_mv.?, req.seed);
    defer plan.deinit();
    try io.sleep(.fromMilliseconds(300), .awake);
    try acq.submit(.{ .protocol = .{ .run = req } });
    try io.sleep(.fromMilliseconds(2000), .awake);
    acq.join();
    try testing.expectEqual(@as(?anyerror, null), acq.failure);
    const sum = rec.finish();
    try testing.expectEqual(@as(?anyerror, null), sum.failure);
    try testing.expectEqual(0, amp.not_questions);

    const meta_text = try readFile(path, "meta.toml");
    defer gpa.free(meta_text);
    for ([_][]const u8{ "kind = \"segments\"\n", "amplifier_holding_mv = -70.01\n", "holding_as_file = \"yes\"\n", "seed = 5\n", "[[ced1401.protocol_run.segment]]\nname = \"pre\"\nlevel_mv = -80\nduration_ms = [10, 40, 20]\n" }) |want| {
        if (std.mem.indexOf(u8, meta_text, want) == null) {
            const ev = try readFile(path, "events.tsv");
            defer gpa.free(ev);
            std.debug.print("meta.toml lacks:\n{s}\nevents.tsv:\n{s}\n", .{ want, ev });
            return error.TestUnexpectedResult;
        }
    }

    // The reference reader: each sweep's place in the family, its levels and durations,
    // and the command with the holding, in the middle of each segment, at those levels.
    Io.Dir.cwd().access(io, "tools/dimna_read.py", .{}) catch return;
    const script =
        \\import sys
        \\import numpy as np
        \\sys.path.insert(0, "tools")
        \\from dimna_read import Recording
        \\r = Recording(sys.argv[1])
        \\run = r.protocol_runs()[0]
        \\s = r.segment_sweeps(0)
        \\v = r.command_potential()
        \\n = r.sample_numbers()
        \\worst = 0.0
        \\for k in range(len(s["first_samples"])):
        \\    at = s["first_samples"][k]
        \\    for i, (lv, ms) in enumerate(zip(s["levels_mv"][k], s["durations_ms"][k])):
        \\        m = int(round(ms * r.sample_rate / 1000))
        \\        a, b = at + m // 4, at + 3 * m // 4
        \\        worst = max(worst, abs(float(np.mean(v[(n >= a) & (n < b)])) - lv))
        \\        at += m
        \\print([int(x) for x in s["family_sweep"]], [[float(y) for y in x] for x in s["levels_mv"]], [[float(y) for y in x] for x in s["durations_ms"]], run["family_sweeps_played"], len(run["segment"]), f"{worst:.2f}", r.verify()[0])
    ;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "python3", "-I", "-c", script, path } }) catch return;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (std.mem.indexOf(u8, res.stderr, "No module named") != null) return;
    if (!res.term.success()) {
        std.debug.print("dimna_read.py:\n{s}\n{s}\n", .{ res.stdout, res.stderr });
        return error.TestUnexpectedResult;
    }
    // What the plan played, in the reader's words.
    var want_buf: [1200]u8 = undefined;
    var w: Io.Writer = .fixed(&want_buf);
    // "hold" is the amplifier's holding as read: -70 mV set is -70.01 mV.
    const levels = [3][]const u8{ "[-70.01, -80.0, -75.0, -70.01]", "[-70.01, -80.0, -65.0, -70.01]", "[-70.01, -80.0, -62.0, -70.01]" };
    const durations = [3][]const u8{ "[20.0, 10.0, 100.0, 30.0]", "[20.0, 40.0, 100.0, 30.0]", "[20.0, 20.0, 100.0, 30.0]" };
    try w.writeAll("[");
    for (plan.family, 0..) |j, k| try w.print("{s}{d}", .{ if (k > 0) ", " else "", j + 1 });
    try w.writeAll("] [");
    for (plan.family, 0..) |j, k| try w.print("{s}{s}", .{ if (k > 0) ", " else "", levels[j] });
    try w.writeAll("] [");
    for (plan.family, 0..) |j, k| try w.print("{s}{s}", .{ if (k > 0) ", " else "", durations[j] });
    try w.writeAll("] [");
    for (plan.family, 0..) |j, k| try w.print("{s}{d}", .{ if (k > 0) ", " else "", j + 1 });
    try w.writeAll("] 4 ");
    // The levels as the cell saw them: within a tenth of a mV.
    if (!std.mem.startsWith(u8, res.stdout, w.buffered())) {
        std.debug.print("reader: {s}\nwanted first: {s}\n", .{ res.stdout, w.buffered() });
        return error.TestUnexpectedResult;
    }
    var rest = std.mem.tokenizeAny(u8, res.stdout[w.buffered().len..], " \n");
    const worst = try std.fmt.parseFloat(f64, rest.next().?);
    testing.expect(worst < 0.1) catch |e| {
        std.debug.print("reader: {s}\n", .{res.stdout});
        return e;
    };
    try testing.expectEqualStrings("[]", rest.next().?);
}
