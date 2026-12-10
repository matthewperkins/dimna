//! The 1401 source end to end with no hardware and no window: the fake 1401 on the real
//! clock -> `Ced1401` -> `CedSource` -> the acquisition thread -> the ring -> the recorder,
//! then the recording read back: every value of every channel is the one the fake's ADC
//! gives for that frame and input, the index is one gap-free run, and meta.toml describes
//! the channels as the config named them. Also verified with tools/dimna_read.py when
//! python3 with numpy can be run.
//!
//! (An overrun through the same chain is a read error, which the acquisition thread
//! reports with `log.err`, a failure to the test runner: `ced_source.zig` tests it on the
//! source alone, and `DIMNA_TEST_CED_STALL` with `dimna-headless --sim ced` shows it whole.)
//!
//! Files go to <tmp>/dimna-ced-e2e-test-<pid>/ and are removed afterwards.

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
const IndexRecord = record.IndexRecord;

fn readFile(dir: []const u8, name: []const u8) ![]u8 {
    var buf: [512]u8 = undefined;
    const p = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name });
    return Io.Dir.cwd().readFileAlloc(testing.io, p, testing.allocator, .limited(1 << 30));
}

test "fake 1401 -> source -> acquisition -> ring -> recorder: every sample read back" {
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
        \\signal = "membrane current"
        \\units = "pA"
        \\per_volt = 2000
        \\[[ced1401.channel]]
        \\input = 1
        \\name = "Vcmd1"
        \\units = "mV"
        \\per_volt = 20
        \\[[ced1401.channel]]
        \\input = 6
    , null), &diag);
    const inputs = [_]u8{ 0, 1, 6 };

    var src: CedSource = .{ .gpa = gpa, .io = io, .config = config, .backend = .fake };
    try src.open();
    defer src.close();
    src.fake.signal = .counter;
    const layout = src.layout();
    const nch = layout.numChannels();
    try testing.expectEqual(3, nch);
    const bs = src.settings().block_samples;
    try testing.expectEqual(64, bs);

    var tmp_buf: [200]u8 = undefined;
    var root_buf: [300]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}/dimna-ced-e2e-test-{d}", .{ os.tempDir(&tmp_buf), os.getpid() });
    Io.Dir.cwd().deleteTree(io, root) catch {};
    defer Io.Dir.cwd().deleteTree(io, root) catch {};

    var ring = try BlockRing.init(gpa, 1024, nch, bs);
    defer ring.deinit(gpa);
    var health: types.Health = .{};
    var acq: Acquisition = .{ .io = io, .source = .{ .ced = &src }, .ring = &ring, .health = &health, .scratch = try .init(gpa, nch, bs), .keep_awake = false };
    defer acq.scratch.deinit(gpa);

    var rec = try record.Recorder.create(gpa, io, &ring, root, .{
        .layout = layout,
        .board_kind = src.boardKind(),
        .ced1401 = src.recordInfo(),
    });
    try rec.start();
    var path_buf: [400]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}", .{rec.path});
    try acq.start();
    const t0 = Io.Clock.awake.now(io);
    while (t0.untilNow(io, .awake).toMilliseconds() < 700) {
        try testing.expect(!acq.done.load(.acquire));
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    acq.join();
    try testing.expectEqual(@as(?anyerror, null), acq.failure);
    const sum = rec.finish();
    try testing.expectEqual(@as(?anyerror, null), sum.failure);

    // About 0.7 s at 20 833.3 Hz (the nearest to 20 kHz that three channels on 1 MHz give).
    try testing.expectApproxEqAbs(20_833.333, layout.sample_rate, 0.001);
    try testing.expect(sum.samples > 12_000 and sum.samples < 18_000);
    try testing.expectEqual(0, sum.gaps);
    try testing.expectEqual(sum.samples, health.samples.load(.monotonic));
    try testing.expectEqual(0, health.read_errors.load(.monotonic));
    try testing.expectEqual(1, src.fake.starts);
    try testing.expectEqual(1, src.fake.kills);
    // Fetched every 5 ms or so: far from the megabyte the buffer holds.
    try testing.expect(src.largest_fetch < 4000);

    const raw = try readFile(path, "samples.i16");
    defer gpa.free(raw);
    try testing.expectEqual(sum.samples * nch * 2, raw.len);
    for (0..sum.samples) |frame| {
        for (inputs, 0..) |input, ch| {
            const got = std.mem.readInt(i16, raw[(frame * nch + ch) * 2 ..][0..2], .little);
            if (got != fake_ced.sampleValue(frame, input)) {
                std.debug.print("frame {d}, channel {d} (input {d}) is {d}, not {d}\n", .{ frame, ch, input, got, fake_ced.sampleValue(frame, input) });
                return error.TestUnexpectedResult;
            }
        }
    }
    const index = try readFile(path, "index.bin");
    defer gpa.free(index);
    try testing.expectEqual(0, index.len % IndexRecord.size);
    var next: i64 = 0;
    var offset: u64 = 0;
    for (0..index.len / IndexRecord.size) |k| {
        const ir = IndexRecord.decode(index[k * IndexRecord.size ..][0..IndexRecord.size]);
        try testing.expectEqual(next, ir.first_sample);
        try testing.expectEqual(offset, ir.byte_offset);
        try testing.expectEqual(0, ir.flags);
        const bytes = raw[offset..][0 .. ir.n_samples * nch * 2];
        try testing.expectEqual(std.hash.Crc32.hash(bytes), ir.crc32);
        next += ir.n_samples;
        offset += bytes.len;
    }
    try testing.expectEqual(raw.len, offset);

    const meta_text = try readFile(path, "meta.toml");
    defer gpa.free(meta_text);
    for ([_][]const u8{
        "sample_rate = 20833.333333333332\n",
        "board_clock_hz = 20833.333333333332\n",
        "name = [\"Im1\", \"Vcmd1\", \"ADC6\"]\n",
        "kind = [\"adc\", \"adc\", \"adc\"]\n",
        "units = [\"V\", \"V\", \"V\"]\n",
        "bit_volts = [0.000152587890625, 0.000152587890625, 0.000152587890625]\n",
        "adc_input = [0, 1, 6]\n",
        "signal = [\"membrane current\", \"\", \"\"]\n",
        "signal_units = [\"pA\", \"mV\", \"\"]\n",
        "signal_per_volt = [2000.0, 20.0, 0.0]\n",
        "[board]\nkind = \"simulated ced-power1401\"\n",
        "[ced1401]\nmodel = \"Power1401\"\n",
        "adc_range_mv = 5000\n",
        "clock = \"C\"\n",
        "channel_skew_s = 0.000016\n",
        "[final]\n",
    }) |want| {
        if (std.mem.indexOf(u8, meta_text, want) == null) {
            std.debug.print("meta.toml lacks:\n{s}\nit is:\n{s}\n", .{ want, meta_text });
            return error.TestUnexpectedResult;
        }
    }

    // The reference reader, if it can be run here.
    Io.Dir.cwd().access(io, "tools/dimna_read.py", .{}) catch return;
    const res = std.process.run(gpa, io, .{ .argv = &.{ "python3", "-I", "tools/dimna_read.py", path } }) catch return;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    if (std.mem.indexOf(u8, res.stderr, "No module named") != null) return;
    if (!res.term.success() or std.mem.indexOf(u8, res.stdout, "PROBLEM") != null or std.mem.indexOf(u8, res.stdout, "complete") == null) {
        std.debug.print("dimna_read.py {s}:\n{s}{s}", .{ path, res.stdout, res.stderr });
        return error.TestUnexpectedResult;
    }
}
