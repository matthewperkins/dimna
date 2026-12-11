// SPDX-License-Identifier: GPL-2.0-or-later
//
// Tests of a protocol that comes from CED's GPL Linux driver for the 1401 by way of the
// Python prototype ced1401.py; see the head of ced1401.zig.

//! The 1401's driver (`ced1401.zig`) against the fake (`ced1401_fake.zig`), on a clock the
//! tests move by hand: no device, no real time, no files. What the fake gives is a
//! function of the sample's number and the ADC input, so every value fetched is checked.
//!
//! These say that the driver and the fake agree, and that the driver does what the Python
//! prototype does. They say nothing about a real 1401 beyond what the fake copies from it.

const std = @import("std");
const testing = std.testing;
const ced1401 = @import("ced1401.zig");
const fake_ced = @import("ced1401_fake.zig");
const Ced1401 = ced1401.Ced1401;
const Stream = ced1401.Stream;
const FakeCed = fake_ced.FakeCed;
const sampleValue = fake_ced.sampleValue;

/// A fake 1401, its clock, and a driver on them.
const Rig = struct {
    clock: fake_ced.ManualClock = .{},
    fake: FakeCed = undefined,
    ced: Ced1401 = undefined,

    fn init(self: *Rig) void {
        self.fake = .{ .clock = self.clock.clock() };
        self.ced = .{ .transport = self.fake.transport(), .clock = self.clock.clock() };
    }
};

/// A command file as CED's are laid out: a 9-byte header whose last two bytes are the
/// image's size, the image, and here two bytes more that must not be sent.
const command_image_len = 300;
const command_file: [9 + command_image_len + 2]u8 = file: {
    @setEvalBranchQuota(10_000);
    var f: [9 + command_image_len + 2]u8 = undefined;
    @memcpy(f[0..5], "ADCME");
    f[5] = 0x08;
    f[6] = 0x1e;
    f[7] = command_image_len & 0xff;
    f[8] = command_image_len >> 8;
    for (f[9..][0..command_image_len], 0..) |*b, i| b.* = @truncate(i * 7 + 3);
    f[9 + command_image_len] = 0xee;
    f[9 + command_image_len + 1] = 0xee;
    break :file f;
};

test "ced1401: a command not on the allowed list is refused before a byte is sent" {
    var rig: Rig = .{};
    rig.init();
    for ([_][]const u8{ "RESET;", "KILL;", "CLEAR;", "CONFIG,W,1,2;", "DAC,0,100;", "DIG,O,255;", "WRADR,0,1;", "hello", "ERR;RESET;" }) |text| {
        try testing.expectError(error.NotAllowed, rig.ced.send(text));
    }
    var buf: [64]u8 = undefined;
    try testing.expectError(error.NotAllowed, rig.ced.queryLine("ROM;", &buf));
    try testing.expectEqual(0, rig.fake.chars_received);
    try testing.expectEqual(0, rig.fake.commands);

    // An allowed one arrives, and one longer than 64 characters arrives whole, in pieces
    // (the fake refuses a transfer of more than 64).
    try rig.ced.send("ERR;");
    try testing.expectEqual(4, rig.fake.chars_received);
    rig.fake.loaded = true;
    const long = "ADCMEM,I,2,0,6400,0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31,0,C,2,50;";
    try testing.expect(long.len > 64);
    try rig.ced.send(long);
    try testing.expectEqualStrings(long[0 .. long.len - 1], rig.fake.lastStart());
    try testing.expectEqual(0, (try rig.ced.status()).state);
}

test "ced1401: replies split across packets, with bit 7 set on some characters" {
    var rig: Rig = .{};
    rig.init();
    var buf: [1024]u8 = undefined;
    for ([_]usize{ 64, 3, 1 }) |packet_max| {
        rig.fake.packet_max = packet_max;
        rig.fake.set_bit7 = true;
        try testing.expectEqualStrings("268043876", try rig.ced.queryLine("MEMTOP,?;", &buf));
        try testing.expectEqualStrings("35", try rig.ced.queryLine("INFO,S,28;", &buf));
        try testing.expectEqualStrings("5000", try rig.ced.queryLine("GAIN,M,0;", &buf));
        try testing.expect((try rig.ced.err()).none());

        // A reply of unknown length is read until the 1401 goes quiet: 22 commands of its
        // own, one line each, then a line that is a comma.
        const t0 = rig.clock.now_ns;
        var lines = Ced1401.replyLines(try rig.ced.query("CLIST;", &buf, 500, null));
        var n: usize = 0;
        var last: []const u8 = "";
        while (lines.next()) |line| : (n += 1) {
            if (n == 0) try testing.expectEqualStrings("DAC,30.0", line);
            last = line;
        }
        try testing.expectEqual(23, n);
        try testing.expectEqualStrings(",", last);
        // Quiet for the 500 ms asked for, on the clock given.
        try testing.expect(rig.clock.now_ns - t0 >= 500 * std.time.ns_per_ms);
    }

    // An unknown command sets error 255, and ERR reads and clears it.
    try rig.ced.send("ADCMEM;");
    try testing.expectEqual(255, (try rig.ced.err()).code);
    try testing.expect((try rig.ced.err()).none());

    // A command that answers nothing: no reply, after the wait. Two lines where one is
    // expected: a bad reply.
    try testing.expectError(error.NoReply, rig.ced.queryLine("GAIN,N,0;", &buf));
    _ = try rig.ced.err();
    rig.fake.packet_max = 64;
    try testing.expectError(error.BadReply, rig.ced.queryLine("ERR;ERR;", &buf));
    // A reply longer than the room given for it.
    var small: [4]u8 = undefined;
    try testing.expectError(error.ReplyTooLong, rig.ced.queryLine("MEMTOP,?;", &small));
}

test "ced1401: a command is loaded when it is not there, and not again when it is" {
    var rig: Rig = .{};
    rig.init();
    // Not loaded and no file to load it from.
    try testing.expectError(error.CommandNotLoaded, rig.ced.load("ADCMEM", null));
    try testing.expectEqual(0, rig.fake.cloads);
    // A file shorter than its header says.
    try testing.expectError(error.BadCommandFile, rig.ced.load("ADCMEM", command_file[0..100]));
    try testing.expectError(error.BadCommandFile, rig.ced.load("ADCMEM", command_file[0..8]));
    try testing.expectEqual(0, rig.fake.cloads);

    // Loaded: one CLOAD, one block to the 1401, the image without header or what follows.
    try testing.expect(try rig.ced.load("adcmem", &command_file));
    try testing.expectEqual(1, rig.fake.cloads);
    try testing.expectEqual(1, rig.fake.blocks_done);
    try testing.expectEqual(1, rig.ced.blocks);
    try testing.expect(!rig.ced.last_block.to_host);
    try testing.expectEqual(command_image_len, rig.ced.last_block.size);
    try testing.expectEqualSlices(u8, command_file[9..][0..command_image_len], rig.fake.image[0..rig.fake.image_len]);
    try testing.expect(rig.ced.area == .none);
    try testing.expect((try rig.ced.err()).none());

    // There already: nothing is loaded, with or without a file.
    try testing.expect(!try rig.ced.load("ADCMEM", &command_file));
    try testing.expect(!try rig.ced.load("ADCMEM", null));
    try testing.expectEqual(1, rig.fake.cloads);
    try testing.expectEqual(1, rig.fake.blocks_done);

    // The two other command files are loaded the same way, each once.
    try testing.expectError(error.CommandNotLoaded, rig.ced.load("MEMDAC", null));
    try testing.expect(try rig.ced.load("MEMDAC", &command_file));
    try testing.expect(rig.fake.memdac_loaded and !rig.fake.digtim_loaded);
    try testing.expect(try rig.ced.load("DIGTIM", &command_file));
    try testing.expect(!try rig.ced.load("DIGTIM", null));
    try testing.expectEqual(3, rig.fake.cloads);
    // Nothing else is on the allowed list.
    const sent = rig.fake.chars_received;
    try testing.expectError(error.NotAllowed, rig.ced.load("ADCBST", &command_file));
    try testing.expectError(error.NotAllowed, rig.ced.load("RESET", null));
    try testing.expectEqual(sent, rig.fake.chars_received);
}

test "ced1401: a load the 1401 does not take is an error" {
    var rig: Rig = .{};
    rig.init();
    // The fake asks for two bytes more than the image has.
    rig.fake.request_extra = 2;
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.load("ADCMEM", &command_file));
    try testing.expect(rig.ced.area == .none);
}

test "ced1401: a sweep, every value checked" {
    const gpa = testing.allocator;
    var rig: Rig = .{};
    rig.init();

    // The sweep that was run on the Power1401: 2 s at 10 kHz on ADC 0.
    const n = 20_000;
    const out = try gpa.alloc(i16, n);
    defer gpa.free(out);
    const r = try rig.ced.sweep(&.{0}, 10_000, n, .C, &command_file, out);
    try testing.expectEqualStrings("ADCMEM,I,2,0,40000,0,1,C,2,50", rig.fake.lastStart());
    try testing.expectEqual(10_000.0, r.rate);
    // Seen done at the first status query after 2 s, which come every 5 ms.
    try testing.expect(r.took_ns >= 2 * std.time.ns_per_s and r.took_ns < 2 * std.time.ns_per_s + 6 * std.time.ns_per_ms);
    try testing.expectEqual(1, rig.fake.cloads);
    try testing.expectEqual(1, rig.fake.tohosts);
    for (out, 0..) |v, i| try testing.expectEqual(sampleValue(i, 0), v);

    // Three channels, not in order, on the 4 MHz clock; the block to the host comes as
    // several requests and each in several reads, with bit 7 set on the ESC.
    rig.fake.tohost_chunk = 1000;
    rig.fake.block_in_max = 333;
    rig.fake.set_bit7 = true;
    const channels = [_]u8{ 5, 0, 2 };
    const out3 = try gpa.alloc(i16, 3 * 1000);
    defer gpa.free(out3);
    const blocks_before = rig.ced.blocks;
    // 25 kHz a channel has no dividers (4 MHz / 75 kHz rounds to 53, a prime): 54 is used.
    const r3 = try rig.ced.sweep(&channels, 25_000, 1000, .H, null, out3);
    try testing.expectApproxEqAbs(24_691.358, r3.rate, 0.001);
    try testing.expectEqualStrings("ADCMEM,I,2,0,6000,5 0 2,1,H,2,27", rig.fake.lastStart());
    try testing.expectEqual(6, rig.ced.blocks - blocks_before);
    try testing.expectEqual(1, rig.fake.cloads);
    for (out3, 0..) |v, i| try testing.expectEqual(sampleValue(i / 3, channels[i % 3]), v);

    // An odd count, a buffer of the wrong length, no channel: refused before anything is sent.
    const sent = rig.fake.chars_received;
    try testing.expectError(error.BadArgument, rig.ced.sweep(&.{0}, 10_000, 999, .C, null, out[0..999]));
    try testing.expectError(error.BadArgument, rig.ced.sweep(&.{0}, 10_000, 1000, .C, null, out[0..999]));
    try testing.expectError(error.BadArgument, rig.ced.sweep(&.{}, 10_000, 1000, .C, null, out[0..0]));
    try testing.expectEqual(sent, rig.fake.chars_received);
}

/// Streams `channels` for `polls` position queries at uneven intervals and checks every
/// value fetched and how many there were.
fn streamAndCheck(channels: []const u8, div: u64, tohost_chunk: usize, polls: usize) !void {
    const gpa = testing.allocator;
    var rig: Rig = .{};
    rig.init();
    rig.fake.tohost_chunk = tohost_chunk;
    const k = channels.len;

    // A 50 ms buffer, so that it goes round many times.
    var stream = try Stream.start(&rig.ced, channels, 10_000, .{ .buffer_s = 0.05, .command_file = &command_file });
    const t_start = rig.clock.now_ns;
    try testing.expectEqual(1, rig.fake.starts);
    const frames_in_buffer = stream.size / stream.frame;
    try testing.expect(frames_in_buffer >= 498 and frames_in_buffer <= 506 and frames_in_buffer % 2 == 0);

    const out = try gpa.alloc(i16, frames_in_buffer * k);
    defer gpa.free(out);
    // Milliseconds between polls: all under 90% of the buffer (45 ms), some none at all,
    // most not a whole number of frames.
    const steps = [_]f64{ 20, 3.7, 11.3, 0, 41, 7.77, 0.05, 29.9, 20, 44.9, 1, 13.31 };
    var total: u64 = 0;
    var empty: usize = 0;
    var wrapped: usize = 0;
    for (0..polls) |poll| {
        rig.clock.advanceMs(steps[poll % steps.len]);
        const rd_before = stream.rd;
        const got = try stream.next(out);
        if (got == 0) empty += 1;
        if (got > 0 and stream.rd <= rd_before) wrapped += 1;
        for (out[0 .. got * k], 0..) |v, i| {
            const want = sampleValue(total + i / k, channels[i % k]);
            if (v != want) {
                std.debug.print("poll {d}: frame {d} channel {d} is {d}, expected {d}\n", .{ poll, total + i / k, i % k, v, want });
                return error.TestUnexpectedResult;
            }
        }
        total += got;
    }
    // Every whole frame the 1401 had sampled by the last query was fetched, once. No time
    // passes inside `next` on this clock.
    const elapsed: u128 = @intCast(rig.clock.now_ns - t_start);
    const samples: u64 = @intCast(elapsed * 1_000_000 / (@as(u128, div) * std.time.ns_per_s));
    try testing.expectEqual(samples / k, total);
    try testing.expectEqual(samples, rig.fake.samplesWritten());
    // Many times round the buffer, with fetches that went round its end in two pieces.
    try testing.expect(total > 30 * frames_in_buffer);
    try testing.expect(wrapped > 30);
    try testing.expect(empty > 0);
    try testing.expectEqual(0, rig.fake.kills);

    try stream.stop();
    try testing.expectEqual(1, rig.fake.kills);
    try testing.expectError(error.NotRunning, stream.next(out));
    try stream.stop();
    try testing.expectEqual(1, rig.fake.kills);
    try testing.expect((try rig.ced.err()).none());
}

test "ced1401: continuous sampling on one channel, round the buffer many times, every value checked" {
    try streamAndCheck(&.{0}, 100, ced1401.huff_max, 1200);
}

test "ced1401: continuous sampling on three channels, every value checked" {
    // 1 MHz / 30 kHz rounds to 33 ticks a sample: 10 101.01 Hz a channel, and positions
    // that fall inside a frame.
    try streamAndCheck(&.{ 2, 0, 5 }, 33, ced1401.huff_max, 1200);
}

test "ced1401: continuous sampling when each fetch comes as several blocks" {
    try streamAndCheck(&.{ 2, 0, 5 }, 33, 100, 600);
}

test "ced1401: the command that starts continuous sampling" {
    var rig: Rig = .{};
    rig.init();
    // As the prototype: 4 s of 10 kHz on two channels is 40 000 frames of 4 bytes.
    var stream = try Stream.start(&rig.ced, &.{ 0, 1 }, 10_000, .{ .command_file = &command_file });
    try testing.expectEqualStrings("ADCMEM,I,2,0,160000,0 1,0,C,2,25", rig.fake.lastStart());
    try testing.expectEqual(10_000.0, stream.rate);
    try stream.stop();
    // Three channels: 4 s at 10 101.01 Hz is 40 404 frames, and the buffer's halves hold
    // whole frames.
    stream = try Stream.start(&rig.ced, &.{ 0, 1, 2 }, 10_000, .{});
    try testing.expectEqualStrings("ADCMEM,I,2,0,242424,0 1 2,0,C,3,11", rig.fake.lastStart());
    try testing.expectEqual(0, stream.size % 12);
    try stream.stop();
    // Not loaded and no file; no channel; a buffer of under two frames.
    rig.fake.loaded = false;
    try testing.expectError(error.CommandNotLoaded, Stream.start(&rig.ced, &.{0}, 10_000, .{}));
    rig.fake.loaded = true;
    try testing.expectError(error.BadArgument, Stream.start(&rig.ced, &.{}, 10_000, .{}));
    try testing.expectError(error.BadArgument, Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 0.0001 }));
    try testing.expectEqual(2, rig.fake.starts);
}

test "ced1401: a stalled reader is an overrun, and sampling is killed" {
    var rig: Rig = .{};
    rig.init();
    var out: [1000]i16 = undefined;
    // A 100 ms buffer: 1000 frames.
    var stream = try Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 0.1, .command_file = &command_file });
    var total: u64 = 0;

    // 89 ms between queries is inside the 90%.
    rig.clock.advanceMs(89);
    try testing.expectEqual(890, try stream.next(&out));
    for (out[0..890], 0..) |v, i| try testing.expectEqual(sampleValue(total + i, 0), v);
    total += 890;
    rig.clock.advanceMs(89);
    try testing.expectEqual(890, try stream.next(&out));
    for (out[0..890], 0..) |v, i| try testing.expectEqual(sampleValue(total + i, 0), v);
    try testing.expectEqual(0, rig.fake.kills);

    // 91 ms is not, though the 1401 has not yet gone all the way round.
    const fetches = rig.fake.tohosts;
    rig.clock.advanceMs(91);
    try testing.expectError(error.Overrun, stream.next(&out));
    try testing.expectEqual(1, rig.fake.kills);
    try testing.expectEqual(fetches, rig.fake.tohosts);
    try testing.expectError(error.NotRunning, stream.next(&out));
    try testing.expectEqual(1, rig.fake.kills);

    // A long stall, the case the rule is for: the 1401 went round more than once, so what
    // a fetch would bring is not what follows the last frame fetched.
    stream = try Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 0.1 });
    rig.clock.advanceMs(150);
    try testing.expectError(error.Overrun, stream.next(&out));
    try testing.expectEqual(2, rig.fake.kills);
}

test "ced1401: less room than data: the oldest frames first, the rest counted against the overrun" {
    var rig: Rig = .{};
    rig.init();
    var out: [64]i16 = undefined;
    // A 50 ms buffer: 500 frames, so the limit is 450 unfetched.
    var stream = try Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 0.05, .command_file = &command_file });
    var total: u64 = 0;

    // 200 frames waiting, room for 64: four calls with no time between them drain it.
    rig.clock.advanceMs(20);
    for ([_]usize{ 64, 64, 64, 8, 0 }) |want| {
        const got = try stream.next(&out);
        try testing.expectEqual(want, got);
        for (out[0..got], 0..) |v, i| try testing.expectEqual(sampleValue(total + i, 0), v);
        total += got;
    }
    try testing.expectEqual(0, stream.behind);

    // 300 arrive and 64 are taken: 236 left behind. 20 ms later 200 more: 436, inside the
    // limit. 64 taken: 372 behind. 10 ms later 100 more: 472, over it, though only 10 ms
    // passed since the last query.
    rig.clock.advanceMs(30);
    try testing.expectEqual(64, try stream.next(&out));
    for (out[0..64], 0..) |v, i| try testing.expectEqual(sampleValue(total + i, 0), v);
    total += 64;
    try testing.expectEqual(236 * 2, stream.behind);
    rig.clock.advanceMs(20);
    try testing.expectEqual(64, try stream.next(&out));
    for (out[0..64], 0..) |v, i| try testing.expectEqual(sampleValue(total + i, 0), v);
    try testing.expectEqual(372 * 2, stream.behind);
    rig.clock.advanceMs(10);
    try testing.expectError(error.Overrun, stream.next(&out));
    try testing.expectEqual(1, rig.fake.kills);

    // Room for less than a frame takes nothing and is no error.
    var out3: [2]i16 = undefined;
    stream = try Stream.start(&rig.ced, &.{ 0, 1, 2 }, 10_000, .{ .buffer_s = 0.05 });
    rig.clock.advanceMs(20);
    try testing.expectEqual(0, try stream.next(&out3));
    try stream.stop();
}

test "ced1401: a block request for another area, beyond the area, or unexpected is an error" {
    var rig: Rig = .{};
    rig.init();
    var area: [100]u8 = undefined;

    // No block is expected.
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 0, 4 }));
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x09, 0, 4 }));

    rig.ced.area = .{ .to_host = &area };
    // Area 1, and area 7.
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x18, 0, 4 }));
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x78, 0, 4 }));
    // Beyond the area: 20 bytes from 90, 101 from 0 (0x80 0x65 is 101), and far beyond.
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 90, 20 }));
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 0, 0x80, 0x65 }));
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }));
    // The other way than expected, and a code that is neither.
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x09, 0, 4 }));
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x07, 0, 4 }));
    // Cut short.
    try testing.expectError(error.BadBlockRequest, rig.ced.serveBlock(&.{0x1b}));
    try testing.expectError(error.BadBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08 }));
    try testing.expectError(error.BadBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 0 }));
    try testing.expectError(error.BadBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 0, 0x80 }));
    rig.ced.area = .{ .to_1401 = &area };
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x08, 0, 4 }));
    try testing.expectError(error.UnexpectedBlockRequest, rig.ced.serveBlock(&.{ 0x1b, 0x09, 99, 2 }));
    rig.ced.area = .none;
    // Nothing was moved for any of them.
    try testing.expectEqual(0, rig.ced.blocks);
    try testing.expectEqual(0, rig.fake.block_in_calls);
    try testing.expectEqual(0, rig.fake.blocks_done);
}

test "ced1401: a block request refused leaves the 1401 waiting, as the Power1401 was seen to" {
    var area: [100]u8 = undefined;
    var buf: [64]u8 = undefined;
    // From the fake, through TOHOST: another area, then two bytes beyond.
    for ([_]struct { area: u3, extra: u32 }{ .{ .area = 1, .extra = 0 }, .{ .area = 0, .extra = 2 } }) |c| {
        var rig: Rig = .{};
        rig.init();
        rig.fake.request_area = c.area;
        rig.fake.request_extra = c.extra;
        try testing.expectError(error.UnexpectedBlockRequest, rig.ced.tohost(0, &area));
        try testing.expectEqual(0, rig.fake.block_in_calls);
        try testing.expect(rig.ced.area == .none);
        // State 2, sending a block to the host; and it answers nothing meanwhile.
        try testing.expectEqual(2, (try rig.ced.status()).state);
        try testing.expectError(error.NoReply, rig.ced.queryLine("ERR;", &buf));
    }

    // In a stream: the error ends it and the kill is sent, though this 1401 will not act
    // on it while it waits.
    var rig: Rig = .{};
    rig.init();
    var out: [100]i16 = undefined;
    var stream = try Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 0.1, .command_file = &command_file });
    rig.clock.advanceMs(5);
    rig.fake.request_area = 3;
    const sent = rig.fake.chars_received;
    try testing.expectError(error.UnexpectedBlockRequest, stream.next(&out));
    try testing.expectEqual(sent + "ADCMEM,P;".len + "TOHOST,0,100,0;".len + "ADCMEM,K;".len, rig.fake.chars_received);
    try testing.expectEqualStrings("ADCMEM,K;", rig.fake.held[0..rig.fake.held_len]);
    try testing.expectError(error.NotRunning, stream.next(&out));
}

test "ced1401: a fetch of more than 4 MB is made of pieces the 1401 can ask for" {
    const gpa = testing.allocator;
    var rig: Rig = .{};
    rig.init();
    // The sweep that left the Power1401 waiting when it was one TOHOST of 4 400 000 bytes.
    const n = 2_200_000;
    const out = try gpa.alloc(i16, n);
    defer gpa.free(out);
    _ = try rig.ced.sweep(&.{0}, 250_000, n, .C, &command_file, out);
    try testing.expectEqualStrings("ADCMEM,I,2,0,4400000,0,1,C,2,2", rig.fake.lastStart());
    try testing.expectEqual(4_400_000 / Ced1401.tohost_max, rig.fake.tohosts);
    try testing.expectEqual(rig.fake.tohosts, rig.ced.blocks - 1);
    for (out, 0..) |v, i| {
        if (v != sampleValue(i, 0)) {
            std.debug.print("sample {d} is {d}, expected {d}\n", .{ i, v, sampleValue(i, 0) });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expectEqual(0, (try rig.ced.status()).state);

    // What the Power1401 did with the one TOHOST, as the fake copies it: a request for
    // 205 696 bytes (the low 22 bits of 4 400 000), more sent than that, the read
    // overflowing in its last piece, and the 1401 left in state 2.
    const bytes = std.mem.sliceAsBytes(out);
    rig.ced.area = .{ .to_host = bytes };
    defer rig.ced.area = .none;
    try rig.ced.send("TOHOST,0,4400000,0;");
    try testing.expectError(error.Io, rig.ced.readChars(null, 5000, .{ .blocks = 1 }));
    try testing.expectEqual(4, rig.fake.block_in_calls - 4_400_000 / Ced1401.tohost_max);
    try testing.expectEqual(2, (try rig.ced.status()).state);
}

test "ced1401: a block that does not come is an error, after the wait" {
    var rig: Rig = .{};
    rig.init();
    var area: [100]u8 = undefined;

    // The 1401 asks for the block and then sends nothing.
    rig.fake.withhold_blocks = true;
    var t0 = rig.clock.now_ns;
    try testing.expectError(error.BlockStalled, rig.ced.tohost(0, &area));
    try testing.expect(rig.clock.now_ns - t0 >= 5 * std.time.ns_per_s);
    rig.fake.withhold_blocks = false;

    try testing.expectEqual(2, (try rig.ced.status()).state);

    // The 1401 does not ask at all (here: the memory asked for is beyond what it has).
    rig.init();
    rig.fake.memtop = 50;
    t0 = rig.clock.now_ns;
    try testing.expectError(error.TohostStalled, rig.ced.tohost(0, &area));
    try testing.expect(rig.clock.now_ns - t0 >= 5 * std.time.ns_per_s);
    try testing.expect(!(try rig.ced.err()).none());
}

// --- outputs ---------------------------------------------------------------------------

test "ced1401: DAC 0 is refused beyond the limit, which starts at 0, before a byte is sent" {
    var rig: Rig = .{};
    rig.init();
    // No limit set: only 0 V may be sent.
    try testing.expectError(error.DacLimit, rig.ced.dac0(1));
    try testing.expectError(error.DacLimit, rig.ced.dac0(-0.1));
    try testing.expectEqual(0, rig.fake.chars_received);
    try testing.expectEqual(0, try rig.ced.dac0(0));
    try testing.expectEqual(1, rig.fake.dac_writes);

    rig.ced.dac_limit_mv = 300;
    try testing.expectEqual(5000, try rig.ced.readDacRange());
    // 250 mV of 5000 is 1638 of 32768.
    try testing.expectEqual(1638, try rig.ced.dac0(250));
    try testing.expectEqual(-1966, try rig.ced.dac0(-300));
    try testing.expectEqual(1966, rig.fake.dac_peak);
    const sent = rig.fake.chars_received;
    try testing.expectError(error.DacLimit, rig.ced.dac0(300.5));
    try testing.expectError(error.DacLimit, rig.ced.dac0(-5000));
    try testing.expectError(error.DacLimit, rig.ced.dac0(std.math.nan(f64)));
    try testing.expectEqual(sent, rig.fake.chars_received);
    try testing.expect(rig.ced.withinLimit(1966) and rig.ced.withinLimit(-1966));
    try testing.expect(!rig.ced.withinLimit(1967) and !rig.ced.withinLimit(-32768));
    try testing.expectEqual(0, rig.fake.forbidden);
}

test "ced1401: a waveform with one sample beyond the limit is not written; MEMDAC plays only a checked waveform" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.loaded = true;
    rig.fake.memdac_loaded = true;
    rig.ced.dac_limit_mv = 300;
    var wave: [400]i16 = @splat(0);
    for (wave[0..200]) |*v| v.* = 1638;
    // Nothing written yet: nothing to play.
    try testing.expectError(error.NoWaveform, rig.ced.startMemdac(0, .C, true, 2, 25));
    wave[399] = 1967;
    const sent = rig.fake.chars_received;
    try testing.expectError(error.DacLimit, rig.ced.uploadWaveform(0, &wave));
    try testing.expectEqual(sent, rig.fake.chars_received);
    try testing.expectEqual(0, rig.fake.to1401s);
    wave[399] = -1966;
    try rig.ced.uploadWaveform(0, &wave);
    try testing.expectEqual(1, rig.fake.to1401s);
    try testing.expectEqual(1638, std.mem.readInt(i16, rig.fake.ram[0..2], .little));
    try testing.expectEqual(-1966, std.mem.readInt(i16, rig.fake.ram[798..800], .little));
    try testing.expectEqual(ced1401.Region{ .start = 0, .size = 800 }, rig.ced.wave.?);
    // Lowering the limit afterwards: the next upload of the same is refused.
    rig.ced.dac_limit_mv = 200;
    try testing.expectError(error.DacLimit, rig.ced.uploadWaveform(0, &wave));
    try testing.expect(rig.ced.wave != null);
    // Sampling into the waveform's memory is refused: MEMDAC would play the samples.
    try testing.expectError(error.NoWaveform, Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 1 }));
    try testing.expectError(error.NoWaveform, Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 1, .base = 798 }));
    try testing.expectEqual(0, rig.fake.starts);
    var s = try Stream.start(&rig.ced, &.{0}, 10_000, .{ .buffer_s = 1, .base = 800 });
    try s.stop();
    try rig.ced.startMemdac(0, .C, true, 2, 25);
    try testing.expectEqualStrings("MEMDAC,I,2,0,800,0,0,CT,2,25", rig.fake.lastMemdac());
}

/// A 5 mV pulse as the rig has it: 250 mV at the DAC for the first half of 400 points.
fn pulseWave(wave: *[400]i16) void {
    for (wave, 0..) |*v, i| v.* = if (i < 200) 1638 else 0;
}

test "ced1401: a waveform for ever and sampling, started together: every frame, round the buffer many times" {
    var rig: Rig = .{};
    rig.init();
    // Nothing loaded: the three commands are loaded first, since loading undoes EVENT.
    rig.fake.loopback = .{ .rs_mohm = 0, .rm_mohm = 500 };
    rig.ced.dac_limit_mv = 300;
    var wave: [400]i16 = undefined;
    pulseWave(&wave);
    var loaded_now: [3]bool = @splat(false);
    var stream = try ced1401.startTogether(&rig.ced, &.{ 0, 1 }, 20_000, &wave, .{
        .buffer_s = 0.5,
        .files = .{ .adcmem = &command_file, .memdac = &command_file, .digtim = &command_file },
        .loaded_now = &loaded_now,
    });
    try testing.expectEqual([3]bool{ true, true, true }, loaded_now);
    try testing.expectEqual(3, rig.fake.cloads);
    try testing.expectEqual(24, rig.fake.event_d);
    try testing.expectEqualStrings("MEMDAC,I,2,0,800,0,0,CT,2,25", rig.fake.lastMemdac());
    try testing.expectEqualStrings("ADCMEM,I,2,131072,40000,0 1,0,CT,5,5", rig.fake.lastStart());
    try testing.expectEqual(131072, stream.base);
    // Only E3 and E4 were named in DIGTIM's slices: no digital output of the front panel.
    try testing.expectEqual(24, rig.fake.digtim_bits);
    try testing.expectEqual(0, rig.fake.forbidden);
    try testing.expect((try rig.ced.err()).none());

    // 5 mV on 500 megohms is 10 pA, 0.005 V at 2000 pA/V: 33 counts (32.77).
    var out: [2 * 4000]i16 = undefined;
    var frame: usize = 0;
    while (frame < 60_000) {
        rig.clock.advanceMs(20);
        const n = try stream.next(&out);
        for (0..n) |i| {
            const want = wave[(frame + i) % 400];
            const cur: i16 = if (want != 0) 33 else 0;
            if (out[2 * i + 1] != want or out[2 * i] != cur) {
                std.debug.print("frame {d}: command {d} (want {d}), current {d} (want {d})\n", .{ frame + i, out[2 * i + 1], want, out[2 * i], cur });
                return error.TestUnexpectedResult;
            }
        }
        frame += n;
    }
    // The position is counted from the buffer's start, wherever the buffer is.
    try testing.expect(stream.max_position <= stream.size);
    try testing.expect(rig.fake.tohosts > 100);

    try ced1401.stopTogether(&rig.ced, &stream);
    try testing.expectEqual(1, rig.fake.memdac_kills);
    try testing.expectEqual(1, rig.fake.kills);
    try testing.expectEqual(0, rig.fake.event_d);
    try testing.expectEqual(0, rig.fake.dacAt(rig.clock.now_ns));
    try testing.expectError(error.NotRunning, stream.next(&out));
    try testing.expect((try rig.ced.err()).none());
    try testing.expectEqual(0, rig.fake.forbidden);
}

test "ced1401: started together, nothing is sent if the waveform is beyond the limit; an error stops everything" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.loaded = true;
    rig.fake.memdac_loaded = true;
    rig.fake.digtim_loaded = true;
    var wave: [400]i16 = undefined;
    pulseWave(&wave);
    // The limit not set, then set too low.
    try testing.expectError(error.DacLimit, ced1401.startTogether(&rig.ced, &.{ 0, 1 }, 20_000, &wave, .{}));
    rig.ced.dac_limit_mv = 249;
    try testing.expectError(error.DacLimit, ced1401.startTogether(&rig.ced, &.{ 0, 1 }, 20_000, &wave, .{}));
    try testing.expectEqual(0, rig.fake.chars_received);

    // The 1401 refuses the table (here: DIGTIM not loaded and no file): what was started
    // is killed and the DAC is sent to 0.
    rig.ced.dac_limit_mv = 300;
    rig.fake.digtim_loaded = false;
    try testing.expectError(error.CommandNotLoaded, ced1401.startTogether(&rig.ced, &.{ 0, 1 }, 20_000, &wave, .{}));
    try testing.expectEqual(0, rig.fake.memdac_starts);
    rig.fake.digtim_loaded = true;
    rig.fake.memtop = 150_000; // too little for the buffer: ADCMEM refuses, ERR is not 0,0
    try testing.expectError(error.DeviceError, ced1401.startTogether(&rig.ced, &.{ 0, 1 }, 20_000, &wave, .{ .buffer_s = 4 }));
    try testing.expectEqual(1, rig.fake.memdac_starts);
    try testing.expectEqual(1, rig.fake.memdac_kills);
    try testing.expectEqual(0, rig.fake.event_d);
    try testing.expectEqual(0, rig.fake.dacAt(rig.clock.now_ns));
    try testing.expectEqual(0, rig.fake.digtim_runs);
}

test "ced1401 fake: the model cell's current is a series resistance into R and C, to the count" {
    var rig: Rig = .{};
    rig.init();
    rig.fake.loaded = true;
    rig.fake.memdac_loaded = true;
    rig.fake.digtim_loaded = true;
    const cell: fake_ced.Loopback = .{ .rs_mohm = 10, .rm_mohm = 500, .cm_pf = 33 };
    rig.fake.loopback = cell;
    rig.ced.dac_limit_mv = 300;
    var wave: [400]i16 = undefined;
    pulseWave(&wave);
    var stream = try ced1401.startTogether(&rig.ced, &.{ 0, 1 }, 20_000, &wave, .{ .buffer_s = 1 });
    rig.clock.advanceMs(100);
    var out: [2 * 2000]i16 = undefined;
    const n = try stream.next(&out);
    try testing.expect(n >= 1600);
    // I(t) = dV / (Rs + Rm) + dV * (1/Rs - 1/(Rs + Rm)) * exp(-t / tau), tau = Cm * (Rs || Rm),
    // from the frame the command rises on (the DAC moves as channel 0 of that frame is taken).
    const dv = 1638.0 * 5.0 / 32768.0 * 20.0; // mV
    const tau = cell.tau();
    try testing.expectApproxEqAbs(323.5e-6, tau, 0.1e-6);
    for ([_]usize{ 0, 1, 2, 5, 10, 40, 199 }) |k| {
        const t = @as(f64, @floatFromInt(k)) / 20_000.0;
        const pa = dv / 510.0 * 1000.0 + dv * (1.0 / 10.0 - 1.0 / 510.0) * 1000.0 * @exp(-t / tau);
        const counts = @round(pa / 2000.0 / 5.0 * 32768.0);
        // The second pass (frame 400 on) is the periodic state: the same to a count.
        try testing.expectApproxEqAbs(counts, @as(f64, @floatFromInt(out[2 * k])), 0.51);
        try testing.expectApproxEqAbs(counts, @as(f64, @floatFromInt(out[2 * (400 + k)])), 1.01);
    }
    // The falling edge: the same transient the other way, about nothing.
    try testing.expect(out[2 * 200] < -1500 and out[2 * 399] == 0);
    try ced1401.stopTogether(&rig.ced, &stream);
}

test "ced1401: the waveform, DIGTIM's table and the buffer never overlap, however long the waveform" {
    // Up to 32,768 points: where the rig first ran them.
    for ([_]usize{ 64, 400, 16_000, 32_768 }) |points| {
        const l = ced1401.memoryLayout(points);
        try testing.expectEqual(65_536, l.table.start);
        try testing.expectEqual(131_072, l.buffer_at);
    }
    for ([_]usize{ 1, 400, 32_768, 32_769, 80_000, 98_304, 600_000, 1_500_000 }) |points| {
        const l = ced1401.memoryLayout(points);
        try testing.expectEqual(ced1401.Region{ .start = 0, .size = 2 * points }, l.wave);
        try testing.expect(l.wave.start + l.wave.size <= l.table.start);
        try testing.expect(l.table.start + l.table.size <= l.buffer_at);
        try testing.expect(!l.wave.overlaps(l.table));
        try testing.expect(!l.wave.overlaps(.{ .start = l.buffer_at, .size = 1 << 20 }));
        try testing.expect(!l.table.overlaps(.{ .start = l.buffer_at, .size = 1 << 20 }));
        try testing.expectEqual(0, l.table.start % 65_536);
        try testing.expectEqual(l.buffer_at + 1000, l.end(1000));
    }
    // 4 s at 20 kHz.
    try testing.expectEqual(196_608, ced1401.memoryLayout(80_000).table.start);
    try testing.expectEqual(262_144, ced1401.memoryLayout(80_000).buffer_at);
}

test "ced1401: a long waveform is written in pieces, and a part of it rewritten: each piece checked, bounded and read back" {
    var rig: Rig = .{};
    rig.init();
    defer rig.fake.deinit();
    rig.fake.loaded = true;
    rig.fake.memdac_loaded = true;
    rig.ced.dac_limit_mv = 300;
    // No waveform yet: nothing to rewrite.
    try testing.expectError(error.NoWaveform, rig.ced.rewriteWaveform(0, &.{ 1, 2 }));
    const wave = try testing.allocator.alloc(i16, 80_000);
    defer testing.allocator.free(wave);
    for (wave, 0..) |*v, i| v.* = @intCast(i % 1900);
    // One point beyond the limit anywhere: nothing is sent.
    wave[79_999] = 1967;
    try testing.expectError(error.DacLimit, rig.ced.uploadWaveform(0, wave));
    try testing.expectEqual(0, rig.fake.to1401s);
    wave[79_999] = 7;
    try rig.ced.uploadWaveform(0, wave);
    try testing.expectEqual(8, rig.fake.to1401s);
    try testing.expectEqual(8, rig.fake.tohosts);
    try testing.expectEqual(2 * ced1401.wave_piece, rig.fake.biggest_transfer);
    try testing.expect(2 * ced1401.wave_piece <= ced1401.Ced1401.tohost_max);
    for (wave, 0..) |v, i| try testing.expectEqual(v, std.mem.readInt(i16, rig.fake.ram[2 * i ..][0..2], .little));
    try testing.expectEqual(ced1401.Region{ .start = 0, .size = 160_000 }, rig.ced.wave.?);

    // A part rewritten: those points and no others.
    const part = [_]i16{ -5, -6, -7 };
    try rig.ced.rewriteWaveform(70_000, &part);
    try testing.expectEqual(9, rig.fake.to1401s);
    try testing.expectEqual(wave[69_999], std.mem.readInt(i16, rig.fake.ram[2 * 69_999 ..][0..2], .little));
    try testing.expectEqual(-5, std.mem.readInt(i16, rig.fake.ram[2 * 70_000 ..][0..2], .little));
    try testing.expectEqual(-7, std.mem.readInt(i16, rig.fake.ram[2 * 70_002 ..][0..2], .little));
    try testing.expectEqual(wave[70_003], std.mem.readInt(i16, rig.fake.ram[2 * 70_003 ..][0..2], .little));
    // Past the waveform's end, nothing, more than a piece, or beyond the limit: refused,
    // and nothing is sent.
    const sent = rig.fake.chars_received;
    try testing.expectError(error.BadArgument, rig.ced.rewriteWaveform(79_998, &part));
    try testing.expectError(error.BadArgument, rig.ced.rewriteWaveform(0, &.{}));
    try testing.expectError(error.BadArgument, rig.ced.rewriteWaveform(0, wave[0 .. ced1401.wave_piece + 1]));
    try testing.expectError(error.DacLimit, rig.ced.rewriteWaveform(10, &.{ 0, 1967 }));
    try testing.expectError(error.DacLimit, rig.ced.rewriteWaveform(10, &.{ 0, -1967 }));
    try testing.expectEqual(sent, rig.fake.chars_received);
    try rig.ced.rewriteWaveform(79_997, &part);
    try rig.ced.rewriteWaveform(0, wave[0..ced1401.wave_piece]);
}
