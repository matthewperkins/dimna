//! The recorder: a ring reader that writes the dimna recording format (v1). See `meta.toml` in
//! any recording for the layout; in short, one folder per recording:
//!
//!   samples.i16      int16 LE, sample-major [n_samples][num_channels], raw as acquired
//!   index.bin        one 48-byte LE record per chunk (~100 ms), see `IndexRecord`
//!   ttl_sample.i64   int64 LE, sample number of each TTL-input change (first entry: start)
//!   ttl_word.u16     uint16 LE, the 8-line input word from that sample on
//!   events.tsv       sample<TAB>kind<TAB>text, one line per event
//!   meta.toml        everything needed to read the above; rewritten with [final] at stop
//!
//! Crash safety: every file is append-only except meta.toml, which is replaced atomically.
//! Once a second the recorder syncs samples.i16, and only then appends that second's index
//! records, so an index record never points at data that is not on disk. A reader trusts
//! samples covered by the index (CRC-checked) and treats any tail beyond as unverified.
//!
//! The recorder never touches the board and never blocks acquisition: it reads blocks from
//! the ring, and on a write error it reports the failure and detaches from the ring.

const std = @import("std");
const protocol = @import("protocol.zig");
const builtin = @import("builtin");
const c = @import("c");
const build_info = @import("build_info");
const types = @import("types.zig");
const BlockRing = @import("ring.zig").BlockRing;
const events = @import("events.zig");
const probe_mod = @import("probe.zig");
const multiclamp = @import("multiclamp.zig");
const multiclamp_poll = @import("multiclamp_poll.zig");
const master8_poll = @import("master8_poll.zig");
const os = @import("os.zig");
const Block = types.Block;
const Io = std.Io;
const Atomic = std.atomic.Value;
const log = std.log.scoped(.record);

pub const format_version = 1;
const native_le = builtin.cpu.arch.endian() == .little;

/// One record per chunk in index.bin. Serialized field by field, little-endian, 48 bytes.
pub const IndexRecord = struct {
    /// Board sample number of the chunk's first sample.
    first_sample: i64,
    n_samples: u32,
    /// Bit 0: the chunk does not follow the previous one (samples were lost before it).
    flags: u32,
    /// Byte offset of the chunk in samples.i16.
    byte_offset: u64,
    /// Host wall-clock time (ns since the Unix epoch) when the chunk's first block arrived.
    wall_ns: i64,
    /// Board acquisition clock at the chunk's first sample (see meta.toml board_clock_hz).
    board_clock: u64,
    /// CRC-32 (ISO-HDLC, as zlib.crc32) of the chunk's bytes in samples.i16.
    crc32: u32,

    pub const size = 48;
    pub const flag_gap: u32 = 1;

    pub fn encode(self: IndexRecord, out: *[size]u8) void {
        std.mem.writeInt(i64, out[0..8], self.first_sample, .little);
        std.mem.writeInt(u32, out[8..12], self.n_samples, .little);
        std.mem.writeInt(u32, out[12..16], self.flags, .little);
        std.mem.writeInt(u64, out[16..24], self.byte_offset, .little);
        std.mem.writeInt(i64, out[24..32], self.wall_ns, .little);
        std.mem.writeInt(u64, out[32..40], self.board_clock, .little);
        std.mem.writeInt(u32, out[40..44], self.crc32, .little);
        std.mem.writeInt(u32, out[44..48], 0, .little);
    }

    /// The inverse of `encode` (the padding word is ignored).
    pub fn decode(in: *const [size]u8) IndexRecord {
        return .{
            .first_sample = std.mem.readInt(i64, in[0..8], .little),
            .n_samples = std.mem.readInt(u32, in[8..12], .little),
            .flags = std.mem.readInt(u32, in[12..16], .little),
            .byte_offset = std.mem.readInt(u64, in[16..24], .little),
            .wall_ns = std.mem.readInt(i64, in[24..32], .little),
            .board_clock = std.mem.readInt(u64, in[32..40], .little),
            .crc32 = std.mem.readInt(u32, in[40..44], .little),
        };
    }
};

/// What goes into meta.toml besides the counts.
pub const Info = struct {
    layout: types.Layout,
    /// The Open Ephys board's: written as `[settings]`, and with the three after it as
    /// `[board]`. Not written for a 1401 (`layout.source_kind`), which has `ced1401`.
    settings: types.Settings = .{},
    gateware: [4]u32 = @splat(0),
    board_id: u32 = 0,
    cable_delay: [4]i32 = @splat(0),
    /// A CED 1401's: written as `[ced1401]`. The strings are not copied.
    ced1401: ?Ced1401 = null,
    /// The MultiClamp 700B as it was last read when the recording began (the config
    /// has a `[multiclamp]` table): written as `[multiclamp]`. Null: no table.
    multiclamp: ?multiclamp_poll.Snapshot = null,
    /// With `multiclamp`: the scales in force as the recording begins, and which of them
    /// are the amplifier's word. Null: the amplifier is read and nothing is taken from it.
    multiclamp_scales: ?multiclamp_poll.Scales = null,
    /// The Master-8 as it was last read when the recording began, with the config's port
    /// and wiring (the config has a `[master8]` table): written as `[master8]`. Null: no
    /// table.
    master8: ?master8_poll.ForRecord = null,
    board_kind: []const u8 = "Open Ephys acquisition board (ECP5, FT600, ONI)",
    /// build.zig.zon's version, and the commit built ("-dirty" when the tree differed from
    /// it; null, and then not in meta.toml, when the build could not know). See build.zig's
    /// addBuildInfo.
    software: []const u8 = "dimna " ++ build_info.version,
    software_commit: ?[]const u8 = build_info.commit,
    /// Session layout: the files go into `<root>/<date_time>/ephys/` (so videos and notes of
    /// the same take can sit beside them), and `<root>/current` is made a link to the
    /// session folder. Otherwise the files go straight into `<root>/<date_time>/`.
    session: bool = false,
    /// What is plugged into the headstages (the config's `[[probe]]` tables): written as
    /// `[channels] group` and `[[probe]]`; neither when no probe is named.
    probes: probe_mod.Probes = .{},
    /// What the TTL input lines are connected to ("" = not named), written to meta.toml.
    ttl_names: [8][]const u8 = @splat(""),
    /// A session folder (absolute) this recording continues, after acquisition was
    /// restarted: the files go into its first free `ephys_<n>/` (n from 2), and the
    /// `current` link is left as it is. Needs `session`.
    continue_in: ?[]const u8 = null,
    /// The text of the `start` event in events.tsv (copied; "" by default).
    start_text: []const u8 = "",
    /// The recording this one continues after acquisition was restarted (its folder, its
    /// end and when its last block arrived: from its `Summary`), written to `[start]`.
    continues: ?Continues = null,

    /// What is known of the 1401 a recording was made from.
    pub const Ced1401 = struct {
        model: []const u8,
        serial: []const u8 = "",
        /// The minor revision of its monitor (`INFO,S,28;`).
        monitor: []const u8 = "",
        /// The range of its ADC inputs in mV either way (`GAIN,M,0;`).
        adc_range_mv: u32,
        /// The clock the samples were timed by (C 1 MHz, H 4 MHz, T 10 MHz) and its two dividers.
        clock: []const u8,
        clock_pre: u32,
        clock_cnt: u32,
        /// A test pulse was played on DAC 0 for the whole recording.
        test_pulse: ?TestPulse = null,

        pub const TestPulse = struct {
            /// The step in mV at the cell and at the DAC, as the DAC's nearest value gives it.
            amplitude_mv: f64,
            dac_mv: f64,
            /// One period, in samples: the step for its first half, from sample 0.
            period_samples: usize,
            command_mv_per_v: f64,
            dac_limit_mv: u32,
            /// The names of the channels that carry the current and the command.
            current: []const u8,
            command: []const u8,
            /// It was playing when the recording began. Later changes are lines of
            /// events.tsv (`test_pulse`).
            playing: bool = true,
        };
    };

    pub const Continues = struct {
        /// Absolute path of the earlier recording's folder (copied).
        path: []const u8,
        /// Its `end_sample`, in its own numbering.
        end_sample: i64,
        /// Host wall clock (ns since the Unix epoch) when its last block arrived.
        last_wall_ns: i64,
    };
};

pub const Stats = struct {
    samples: Atomic(u64) = .init(0),
    chunks: Atomic(u64) = .init(0),
    gaps: Atomic(u64) = .init(0),
    ttl_edges: Atomic(u64) = .init(0),
    bytes: Atomic(u64) = .init(0),
    syncs: Atomic(u64) = .init(0),
    max_write_us: Atomic(u64) = .init(0),
    max_sync_us: Atomic(u64) = .init(0),
};

const chunk_seconds = 0.1;
const sync_ms = 1000;
const max_pending_edges = 1 << 16;
/// events.tsv lines are held until the samples recorded are this many seconds past
/// them, and then written in sample order: a line can come up to that late. The latest
/// seen are the acquisition thread's, a block or a fetch of the 1401 after their
/// sample, and a note's, stamped with the newest sample the window drew.
const event_hold_s = 2.0;
/// The most lines held at once; more, and the earliest is written at once.
const max_held_events = 1024;

/// Makes `<root>/current` a link to the session folder `name`, replacing an older link in
/// one step (a link under a temporary name, renamed over it). Best effort: a recording is
/// not refused because the link could not be made.
fn pointCurrent(root_dir: Io.Dir, name: []const u8) void {
    var target_buf: [128]u8 = undefined;
    const target = std.fmt.bufPrintSentinel(&target_buf, "{s}", .{name}, 0) catch return;
    if (!os.swapLink(root_dir.handle, target, ".current.new", "current")) {
        log.warn("could not point the 'current' link at {s}", .{name});
    }
}

pub const Recorder = struct {
    gpa: std.mem.Allocator,
    io: Io,
    ring: *BlockRing,
    consumer: usize,
    info: Info,
    /// The layout's channel table as the recording began: `info.layout.adc_channels`
    /// points here. A 1401's source changes its own table when a scale follows the
    /// amplifier (`CedSource.setScales`); meta.toml keeps the scales the recording began
    /// with, and the changes are `scale` lines of events.tsv.
    adc_copy: []types.AdcChannel,
    dir: Io.Dir,
    /// Absolute path of the recording folder.
    path: []u8,
    created_local: [40]u8 = undefined,
    created_len: usize = 0,
    samples_file: Io.File,
    index_file: Io.File,
    ttl_sample_file: Io.File,
    ttl_word_file: Io.File,
    events_file: Io.File,

    nch: usize,
    chunk_target: usize,
    /// Little-endian chunk bytes as int16, capacity `chunk_target + block capacity` samples.
    chunk: []i16,
    chunk_len: usize = 0,
    chunk_first: i64 = 0,
    chunk_clock: u64 = 0,
    chunk_wall: i64 = 0,
    chunk_flags: u32 = 0,
    next_expected: ?i64 = null,
    byte_offset: u64 = 0,
    first_sample: ?i64 = null,
    last_sample_end: i64 = 0,

    /// Index records written but not yet synced behind their samples.
    pending_index: []u8,
    pending_index_len: usize = 0,
    ttl_last: ?u16 = null,
    edge_samples: []i64,
    edge_words: []u16,
    edge_len: usize = 0,
    wall_offset_ns: i96,
    last_sync: Io.Timestamp,

    /// Events from another thread (e.g. applied settings changes), written to events.tsv.
    events_in: ?*events.EventQueue = null,
    /// Notes typed by the user (from the display thread), written to events.tsv too.
    notes_in: ?*events.EventQueue = null,
    /// events.tsv lines not yet written, in the order they came: held until the samples
    /// recorded are `event_hold_s` past them, then written in the order of their
    /// samples (`writeHeld`), so that the file's lines never go back in sample.
    held: []events.Event,
    held_len: usize = 0,
    /// The sample of the last line written; and whether a line that came too late to
    /// be put in its place was logged.
    written_sample: i64 = std.math.minInt(i64),
    late_logged: bool = false,
    /// events.tsv lines written that change a value of [settings] (for [final]).
    settings_events: SettingsEvents = .{},
    /// The protocols run during the recording, from their events.tsv lines (for meta.toml).
    protocol_runs: ProtocolRuns = .{},
    /// What the two queues had refused (full) when this recording started: `[final]
    /// events_dropped` is what they refused since.
    refused_at_start: u64 = 0,

    stats: Stats = .{},
    /// For testing how failures are reported (set before `start`): fail the next write
    /// once this many samples are written; stall for `test_stall_ms` once, at
    /// `test_stall_after` samples.
    test_fail_after: ?u64 = null,
    test_stall_after: ?u64 = null,
    test_stall_ms: u32 = 0,
    /// The first sample in samples.i16, for readers on other threads (review); the lowest
    /// i64 until the first block has arrived.
    first_sample_shared: Atomic(i64) = .init(std.math.minInt(i64)),
    stop_flag: Atomic(bool) = .init(false),
    done: Atomic(bool) = .init(false),
    failure: ?anyerror = null,
    thread: ?std.Thread = null,
    /// Why the recording was stopped, if not by request (`setStopReason`): the `stop`
    /// event's text and `[final] reason`.
    stop_reason_buf: [200]u8 = undefined,
    stop_reason_len: usize = 0,
    start_text_buf: [300]u8 = undefined,
    start_text_len: usize = 0,
    /// `Info.continues`, its path copied here; and, once the first block is in, the
    /// estimated time between the two recordings (`[start] gap_estimate_s`).
    continues_path_buf: [std.fs.max_path_bytes]u8 = undefined,
    continues_path_len: usize = 0,
    gap_estimate_s: ?f64 = null,
    /// Host wall clock when the newest block recorded arrived (ns since the Unix epoch).
    last_wall_ns: i64 = 0,

    /// Creates `<root>/<local date_time>/` and its files, and writes the first meta.toml.
    /// Registers a ring reader: the recording starts with the next block acquired, whether
    /// or not acquisition is already running.
    pub fn create(gpa: std.mem.Allocator, io: Io, ring: *BlockRing, root: []const u8, info: Info) !*Recorder {
        const nch = info.layout.numChannels();
        const bs = ring.slots[0].capacity;
        const self = try gpa.create(Recorder);
        errdefer gpa.destroy(self);

        var name_buf: [64]u8 = undefined;
        var created_buf: [40]u8 = undefined;
        const lt = localNow(&name_buf, &created_buf);

        const root_path = info.continue_in orelse root;
        try Io.Dir.cwd().createDirPath(io, root_path);
        var root_dir = try Io.Dir.cwd().openDir(io, root_path, .{});
        defer root_dir.close(io);
        var final_name_buf: [72]u8 = undefined;
        var final_name: []const u8 = lt.name;
        var sub_buf: [96]u8 = undefined;
        var sub: []const u8 = undefined;
        if (info.continue_in != null) {
            // The next of ephys_2, ephys_3, ... in the session being continued.
            std.debug.assert(info.session);
            var n: usize = 2;
            while (true) : (n += 1) {
                sub = try std.fmt.bufPrint(&sub_buf, "ephys_{d}", .{n});
                root_dir.createDir(io, sub, .default_dir) catch |e| switch (e) {
                    error.PathAlreadyExists => continue,
                    else => return e,
                };
                break;
            }
        } else {
            // A second recording within the same second gets a suffix.
            var attempt: usize = 1;
            while (true) : (attempt += 1) {
                root_dir.createDir(io, final_name, .default_dir) catch |e| switch (e) {
                    error.PathAlreadyExists => {
                        final_name = try std.fmt.bufPrint(&final_name_buf, "{s}_{d}", .{ lt.name, attempt + 1 });
                        continue;
                    },
                    else => return e,
                };
                break;
            }
            sub = if (info.session) try std.fmt.bufPrint(&sub_buf, "{s}/ephys", .{final_name}) else final_name;
            if (info.session) try root_dir.createDir(io, sub, .default_dir);
        }
        // `iterate` gives a real descriptor (not O_PATH), which fsync needs (`syncDir`).
        var dir = try root_dir.openDir(io, sub, .{ .iterate = true });
        errdefer dir.close(io);
        const root_abs = try Io.Dir.cwd().realPathFileAlloc(io, root_path, gpa);
        defer gpa.free(root_abs);
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ root_abs, sub });
        errdefer gpa.free(path);
        if (info.session and info.continue_in == null) pointCurrent(root_dir, final_name);

        var files: [5]Io.File = undefined;
        const names = [5][]const u8{ "samples.i16", "index.bin", "ttl_sample.i64", "ttl_word.u16", "events.tsv" };
        var opened: usize = 0;
        errdefer for (files[0..opened]) |f| f.close(io);
        for (names, 0..) |n, k| {
            files[k] = try dir.createFile(io, n, .{ .exclusive = true });
            opened += 1;
        }

        const chunk_target: usize = @max(1, @as(usize, @intFromFloat(info.layout.sample_rate * chunk_seconds)));
        const chunk = try gpa.alloc(i16, (chunk_target + bs) * nch);
        errdefer gpa.free(chunk);
        const pending_index = try gpa.alloc(u8, IndexRecord.size * (sync_ms / 50 + 64));
        errdefer gpa.free(pending_index);
        const edge_samples = try gpa.alloc(i64, max_pending_edges);
        errdefer gpa.free(edge_samples);
        const edge_words = try gpa.alloc(u16, max_pending_edges);
        errdefer gpa.free(edge_words);
        const adc_copy = try gpa.dupe(types.AdcChannel, info.layout.adc_channels);
        errdefer gpa.free(adc_copy);
        const held = try gpa.alloc(events.Event, max_held_events);
        errdefer gpa.free(held);
        var own_info = info;
        own_info.layout.adc_channels = adc_copy;

        self.* = .{
            .gpa = gpa,
            .io = io,
            .ring = ring,
            .consumer = undefined,
            .info = own_info,
            .adc_copy = adc_copy,
            .dir = dir,
            .path = path,
            .samples_file = files[0],
            .index_file = files[1],
            .ttl_sample_file = files[2],
            .ttl_word_file = files[3],
            .events_file = files[4],
            .nch = nch,
            .chunk_target = chunk_target,
            .chunk = chunk,
            .pending_index = pending_index,
            .edge_samples = edge_samples,
            .edge_words = edge_words,
            .held = held,
            .wall_offset_ns = Io.Clock.real.now(io).nanoseconds - Io.Clock.awake.now(io).nanoseconds,
            .last_sync = Io.Clock.awake.now(io),
        };
        @memcpy(self.created_local[0..lt.created.len], lt.created);
        self.created_len = lt.created.len;
        self.start_text_len = @min(info.start_text.len, self.start_text_buf.len);
        @memcpy(self.start_text_buf[0..self.start_text_len], info.start_text[0..self.start_text_len]);
        self.info.start_text = "";
        self.info.continue_in = null;
        if (info.continues) |cont| {
            self.continues_path_len = @min(cont.path.len, self.continues_path_buf.len);
            @memcpy(self.continues_path_buf[0..self.continues_path_len], cont.path[0..self.continues_path_len]);
            self.info.continues.?.path = self.continues_path_buf[0..self.continues_path_len];
        }
        try self.events_file.writeStreamingAll(io, "sample\tkind\ttext\n");
        try self.writeMeta(null);
        try self.syncDir();
        // Last: once registered, the ring holds blocks for this reader.
        self.consumer = ring.addConsumer() orelse return error.TooManyRingReaders;
        log.info("recording to {s}", .{path});
        return self;
    }

    pub fn start(self: *Recorder) !void {
        self.refused_at_start = self.refusedNow();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.thread.?.setName(self.io, "recorder") catch {};
    }

    /// Events the queues have refused so far because they were full (never written).
    fn refusedNow(self: *const Recorder) u64 {
        var n: u64 = 0;
        if (self.events_in) |q| n += q.refused.load(.monotonic);
        if (self.notes_in) |q| n += q.refused.load(.monotonic);
        return n;
    }

    pub const Summary = struct {
        samples: u64,
        chunks: u64,
        gaps: u64,
        ttl_edges: u64,
        max_write_us: u64,
        max_sync_us: u64,
        failure: ?anyerror,
        /// The sample after the last one recorded (`[final] end_sample`), and the host wall
        /// clock when its block arrived (ns since the Unix epoch; 0 if none): what a
        /// recording that continues this one needs (`Info.continues`).
        end_sample: i64 = 0,
        last_wall_ns: i64 = 0,
    };

    /// Asks the thread to finish without waiting for it: it records up to the last block
    /// acquired at the moment it notices, writes the last chunk, syncs and writes the final
    /// meta.toml. `done` turns true when it has; then call `finish`, which no longer waits.
    pub fn requestStop(self: *Recorder) void {
        self.stop_flag.store(true, .release);
    }

    /// Says why the recording is being stopped, when it is not the user's request (for
    /// example "acquisition stopped by a read error (OniFailed)"): the `stop` event's text
    /// and `[final] reason`. Call before `requestStop` or `finish`. Cut to 200 bytes.
    pub fn setStopReason(self: *Recorder, reason: []const u8) void {
        const n = @min(reason.len, self.stop_reason_buf.len);
        @memcpy(self.stop_reason_buf[0..n], reason[0..n]);
        self.stop_reason_len = n;
    }

    fn stopReason(self: *const Recorder) []const u8 {
        return self.stop_reason_buf[0..self.stop_reason_len];
    }

    /// Stops the recording as `requestStop` does and waits for it. Acquisition may carry
    /// on or have stopped. Then frees everything and returns the final counts.
    pub fn finish(self: *Recorder) Summary {
        self.stop_flag.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
        self.ring.free(self.consumer);
        const st = &self.stats;
        const summary: Summary = .{
            .samples = st.samples.load(.monotonic),
            .chunks = st.chunks.load(.monotonic),
            .gaps = st.gaps.load(.monotonic),
            .ttl_edges = st.ttl_edges.load(.monotonic),
            .max_write_us = st.max_write_us.load(.monotonic),
            .max_sync_us = st.max_sync_us.load(.monotonic),
            .failure = self.failure,
            .end_sample = self.last_sample_end,
            .last_wall_ns = self.last_wall_ns,
        };
        defer self.gpa.destroy(self);
        self.samples_file.close(self.io);
        self.index_file.close(self.io);
        self.ttl_sample_file.close(self.io);
        self.ttl_word_file.close(self.io);
        self.events_file.close(self.io);
        self.dir.close(self.io);
        const gpa = self.gpa;
        gpa.free(self.chunk);
        gpa.free(self.held);
        gpa.free(self.pending_index);
        gpa.free(self.edge_samples);
        gpa.free(self.edge_words);
        gpa.free(self.adc_copy);
        gpa.free(self.path);
        return summary;
    }

    /// Backlog in blocks (how far the recorder is behind acquisition).
    pub fn backlog(self: *const Recorder) usize {
        return self.ring.backlog(self.consumer);
    }

    fn run(self: *Recorder) void {
        defer self.done.store(true, .release);
        self.loop() catch |e| {
            // What was held is written if it can be (the files may be what failed).
            self.writeHeld(null) catch {};
            self.failure = e;
            log.err("recording FAILED ({t}); acquisition continues, recording stopped at {s}", .{ e, self.path });
            self.ring.detach(self.consumer);
            return;
        };
        // Done: stop holding blocks back (acquisition may be carrying on).
        self.ring.detach(self.consumer);
    }

    fn loop(self: *Recorder) !void {
        // Once asked to stop: the ring position the recording ends before.
        var end: ?usize = null;
        while (true) {
            if (end == null and self.stop_flag.load(.acquire)) end = self.ring.headPosition();
            var any = false;
            while (self.ring.readSlot(self.consumer)) |b| {
                if (end) |e| {
                    if (self.ring.position(self.consumer) == e) break;
                }
                try self.consume(b);
                self.ring.release(self.consumer);
                any = true;
                if (self.sinceSyncMs() >= sync_ms) try self.sync();
            }
            try self.drainEvents();
            try self.writeHeld(self.last_sample_end - self.holdSamples());
            if (end) |e| {
                if (self.ring.position(self.consumer) == e) break;
            }
            if (self.sinceSyncMs() >= sync_ms) try self.sync();
            if (!any) try self.io.sleep(.fromMilliseconds(2), .awake);
        }
        try self.flushChunk();
        try self.drainEvents();
        try self.event(self.last_sample_end, "stop", self.stopReason());
        try self.writeHeld(null);
        try self.sync();
        try self.writeMeta(self.last_sample_end);
        try self.syncDir();
        log.info(
            "recording closed: {d} samples in {d} chunks, {d} gaps, {d} TTL edges",
            .{
                self.stats.samples.load(.monotonic),
                self.stats.chunks.load(.monotonic),
                self.stats.gaps.load(.monotonic),
                self.stats.ttl_edges.load(.monotonic),
            },
        );
    }

    fn sinceSyncMs(self: *Recorder) i64 {
        return self.last_sync.untilNow(self.io, .awake).toMilliseconds();
    }

    fn consume(self: *Recorder, b: *const Block) !void {
        if (b.len == 0) return;
        if (self.first_sample == null) {
            self.first_sample = b.first_sample;
            self.first_sample_shared.store(b.first_sample, .release);
            try self.event(b.first_sample, "start", self.start_text_buf[0..self.start_text_len]);
            if (self.info.continues) |cont| if (cont.last_wall_ns != 0) {
                // From the arrival of the earlier recording's last block to that of this
                // one's first, less this block's own samples: host clocks, an estimate.
                const between_s = @as(f64, @floatFromInt(@as(i64, @intCast(b.acquired_ns + self.wall_offset_ns)) - cont.last_wall_ns)) / 1e9;
                self.gap_estimate_s = @max(0, between_s - @as(f64, @floatFromInt(b.len)) / self.info.layout.sample_rate);
            };
        }
        self.last_wall_ns = @intCast(b.acquired_ns + self.wall_offset_ns);
        const gap = if (self.next_expected) |e| b.first_sample != e else false;
        if (gap) {
            try self.flushChunk();
            _ = self.stats.gaps.fetchAdd(1, .monotonic);
        }
        if (self.chunk_len == 0) {
            self.chunk_first = b.first_sample;
            self.chunk_clock = b.hw_time[0];
            self.chunk_wall = @intCast(b.acquired_ns + self.wall_offset_ns);
            self.chunk_flags = if (gap) IndexRecord.flag_gap else 0;
        }
        const n = b.len * self.nch;
        const dst = self.chunk[self.chunk_len * self.nch ..][0..n];
        if (native_le) {
            @memcpy(dst, b.samples());
        } else {
            for (dst, b.samples()) |*d, s| d.* = @byteSwap(s);
        }
        self.chunk_len += b.len;
        for (b.ttl[0..b.len], 0..) |w, i| {
            if (self.ttl_last == null or self.ttl_last.? != w) {
                self.ttl_last = w;
                if (self.edge_len == max_pending_edges) try self.flushEdges();
                self.edge_samples[self.edge_len] = b.first_sample + @as(i64, @intCast(i));
                self.edge_words[self.edge_len] = w;
                self.edge_len += 1;
            }
        }
        self.next_expected = b.first_sample + @as(i64, @intCast(b.len));
        self.last_sample_end = self.next_expected.?;
        if (self.chunk_len >= self.chunk_target) try self.flushChunk();
    }

    fn flushChunk(self: *Recorder) !void {
        if (self.chunk_len == 0) return;
        const bytes = std.mem.sliceAsBytes(self.chunk[0 .. self.chunk_len * self.nch]);
        const written = self.stats.samples.load(.monotonic);
        if (self.test_fail_after) |n| {
            if (written >= n) return error.InjectedFailure;
        }
        if (self.test_stall_after) |n| {
            if (written >= n) {
                self.test_stall_after = null;
                try self.io.sleep(.fromMilliseconds(self.test_stall_ms), .awake);
            }
        }
        const t0 = Io.Clock.awake.now(self.io);
        try self.samples_file.writeStreamingAll(self.io, bytes);
        maxStore(&self.stats.max_write_us, @intCast(t0.untilNow(self.io, .awake).toMicroseconds()));
        const rec: IndexRecord = .{
            .first_sample = self.chunk_first,
            .n_samples = @intCast(self.chunk_len),
            .flags = self.chunk_flags,
            .byte_offset = self.byte_offset,
            .wall_ns = self.chunk_wall,
            .board_clock = self.chunk_clock,
            .crc32 = std.hash.Crc32.hash(bytes),
        };
        if (self.pending_index_len + IndexRecord.size > self.pending_index.len) try self.sync();
        rec.encode(self.pending_index[self.pending_index_len..][0..IndexRecord.size]);
        self.pending_index_len += IndexRecord.size;
        self.byte_offset += bytes.len;
        _ = self.stats.samples.fetchAdd(self.chunk_len, .monotonic);
        _ = self.stats.chunks.fetchAdd(1, .monotonic);
        _ = self.stats.bytes.fetchAdd(bytes.len, .monotonic);
        self.chunk_len = 0;
    }

    fn flushEdges(self: *Recorder) !void {
        if (self.edge_len == 0) return;
        const s = self.edge_samples[0..self.edge_len];
        const w = self.edge_words[0..self.edge_len];
        if (!native_le) {
            for (s) |*x| x.* = @byteSwap(x.*);
            for (w) |*x| x.* = @byteSwap(x.*);
        }
        try self.ttl_sample_file.writeStreamingAll(self.io, std.mem.sliceAsBytes(s));
        try self.ttl_word_file.writeStreamingAll(self.io, std.mem.sliceAsBytes(w));
        _ = self.stats.ttl_edges.fetchAdd(self.edge_len, .monotonic);
        self.edge_len = 0;
    }

    /// Samples to disk first, then the index records that describe them.
    fn sync(self: *Recorder) !void {
        const t0 = Io.Clock.awake.now(self.io);
        try os.syncToDisk(self.io, self.samples_file);
        if (self.pending_index_len > 0) {
            try self.index_file.writeStreamingAll(self.io, self.pending_index[0..self.pending_index_len]);
            self.pending_index_len = 0;
        }
        try self.flushEdges();
        try os.syncToDisk(self.io, self.index_file);
        try os.syncToDisk(self.io, self.ttl_sample_file);
        try os.syncToDisk(self.io, self.ttl_word_file);
        try os.syncToDisk(self.io, self.events_file);
        maxStore(&self.stats.max_sync_us, @intCast(t0.untilNow(self.io, .awake).toMicroseconds()));
        _ = self.stats.syncs.fetchAdd(1, .monotonic);
        self.last_sync = Io.Clock.awake.now(self.io);
    }

    fn syncDir(self: *Recorder) !void {
        // Windows has no sync of a folder: the call is refused for one (seen on the tower,
        // 2026-11-30: AccessDenied). Both calls of this follow `writeMeta`, whose rename is
        // what must reach the disk, so there the file under its new name is synced
        // instead: that writes out the file's own record, which holds its name. To check:
        // that this is as good as Linux's sync of the folder (it rests on how NTFS keeps
        // names, not on a promise in Windows' documentation).
        if (builtin.os.tag == .windows) {
            var meta = try self.dir.openFile(self.io, "meta.toml", .{ .mode = .read_write });
            defer meta.close(self.io);
            return os.syncToDisk(self.io, meta);
        }
        const f: Io.File = .{ .handle = self.dir.handle, .flags = .{ .nonblocking = false } };
        try os.syncToDisk(self.io, f);
    }

    fn drainEvents(self: *Recorder) !void {
        if (self.events_in) |q| {
            while (q.pop()) |e| try self.event(e.sample, e.kind(), e.text());
        }
        if (self.notes_in) |q| {
            while (q.pop()) |e| try self.event(e.sample, e.kind(), e.text());
        }
    }

    /// An event line for events.tsv: held, and written in the order of the samples
    /// (`writeHeld`). Tabs and newlines in `text` become spaces. A line can come later
    /// than one with a larger sample: the acquisition thread writes a change of a scale
    /// at the sample it holds from, and the amplifier's line about the same change at
    /// the sample being read when it arrived, which is earlier (on the rig 329905 came
    /// before 329399).
    pub fn event(self: *Recorder, sample: i64, kind: []const u8, text: []const u8) !void {
        // Full (some hundreds of lines in two seconds): the earliest goes out now.
        if (self.held_len == self.held.len) try self.writeEarliest();
        self.held[self.held_len] = .init(sample, kind, "{s}", .{text});
        self.held_len += 1;
    }

    /// How many samples a line is held behind the last sample recorded.
    fn holdSamples(self: *const Recorder) i64 {
        return @intFromFloat(@ceil(event_hold_s * @max(self.info.layout.sample_rate, 1)));
    }

    /// Writes the held lines whose sample is at most `upto` (null: all of them), in the
    /// order of their samples, those of one sample in the order they came. A line
    /// earlier than one already written (it came more than `event_hold_s` late) is
    /// written all the same, at once, and the log says so once.
    fn writeHeld(self: *Recorder, upto: ?i64) !void {
        while (self.held_len > 0) {
            const i = self.earliestHeld();
            if (upto) |u| if (self.held[i].sample > u) return;
            try self.writeHeldAt(i);
        }
    }

    fn writeEarliest(self: *Recorder) !void {
        if (self.held_len > 0) try self.writeHeldAt(self.earliestHeld());
    }

    /// The held line with the smallest sample; of several, the first that came.
    fn earliestHeld(self: *const Recorder) usize {
        var best: usize = 0;
        for (self.held[0..self.held_len], 0..) |*e, i| {
            if (e.sample < self.held[best].sample) best = i;
        }
        return best;
    }

    fn writeHeldAt(self: *Recorder, i: usize) !void {
        const e = self.held[i];
        // Kept in the order they came: the rest move up.
        std.mem.copyForwards(events.Event, self.held[i .. self.held_len - 1], self.held[i + 1 .. self.held_len]);
        self.held_len -= 1;
        if (e.sample < self.written_sample and !self.late_logged) {
            self.late_logged = true;
            log.warn("events.tsv: a {s} line at sample {d} came after one at {d} was written: it is out of sample order (readers sort by sample)", .{ e.kind(), e.sample, self.written_sample });
        }
        self.written_sample = @max(self.written_sample, e.sample);
        try self.writeEvent(e.sample, e.kind(), e.text());
    }

    /// Appends an event line now. Tabs and newlines in `text` become spaces.
    fn writeEvent(self: *Recorder, sample: i64, kind: []const u8, text: []const u8) !void {
        var buf: [1024]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        try w.print("{d}\t{s}\t", .{ sample, kind });
        for (text[0..@min(text.len, 900)]) |ch| try w.writeByte(if (ch == '\t' or ch == '\n' or ch == '\r') ' ' else ch);
        try w.writeByte('\n');
        try self.events_file.writeStreamingAll(self.io, w.buffered());
        self.settings_events.count(kind, text);
        self.protocol_runs.note(sample, kind, text);
    }

    fn writeMeta(self: *Recorder, final_end: ?i64) !void {
        const tmp = "meta.toml.tmp";
        var f = try self.dir.createFile(self.io, tmp, .{});
        var buf: [16 * 1024]u8 = undefined;
        var fw = f.writer(self.io, &buf);
        try writeToml(&fw.interface, self, final_end);
        try fw.interface.flush();
        try os.syncToDisk(self.io, f);
        f.close(self.io);
        try Io.Dir.rename(self.dir, tmp, self.dir, "meta.toml", self.io);
    }
};

/// Counts of the events.tsv kinds that change what [settings] says: `amplifier` (band, DSP
/// high-pass, fast settle), `amplifier_failed` (a change that failed part way may have
/// taken effect), and `leds`. Every other key of [settings] needs a restart, which is
/// refused while recording.
pub const SettingsEvents = struct {
    amplifier: u64 = 0,
    amplifier_failed: u64 = 0,
    leds: u64 = 0,
    /// A LED change the board refused: kind "output_failed", text "set_leds <error>"
    /// (`acquisition.zig`). It may have taken effect.
    leds_failed: u64 = 0,
    /// `multiclamp`: a setting of the amplifier seen to change, or the amplifier seen
    /// to stop or start answering (multiclamp_poll.zig).
    multiclamp: u64 = 0,
    /// `scale`: a channel's or the command's scale followed the amplifier.
    scale: u64 = 0,
    /// `master8`: a change of the Master-8 made from dimna or seen at a read, or the box
    /// seen to stop or start answering (master8_poll.zig).
    master8: u64 = 0,

    fn count(self: *SettingsEvents, kind: []const u8, text: []const u8) void {
        if (std.mem.eql(u8, kind, "multiclamp")) self.multiclamp += 1;
        if (std.mem.eql(u8, kind, "scale")) self.scale += 1;
        if (std.mem.eql(u8, kind, "master8")) self.master8 += 1;
        if (std.mem.eql(u8, kind, "amplifier")) self.amplifier += 1;
        if (std.mem.eql(u8, kind, "amplifier_failed")) self.amplifier_failed += 1;
        if (std.mem.eql(u8, kind, "leds")) self.leds += 1;
        if (std.mem.eql(u8, kind, "output_failed") and std.mem.startsWith(u8, text, "set_leds")) self.leds_failed += 1;
    }
    pub fn any(self: SettingsEvents) bool {
        return self.amplifier + self.amplifier_failed + self.leds + self.leds_failed > 0;
    }
};

fn maxStore(a: *Atomic(u64), v: u64) void {
    _ = a.fetchMax(v, .monotonic);
}

const LocalTime = struct { name: []const u8, created: []const u8 };

/// Folder name `YYYY-MM-DD_HH-MM-SS` and an RFC 3339 timestamp, both in local time.
/// The local time now, as "2026-11-12T14:03:22+01:00".
pub fn localTime(buf: *[40]u8) []const u8 {
    var name_buf: [64]u8 = undefined;
    return localNow(&name_buf, buf).created;
}

fn localNow(name_buf: []u8, created_buf: []u8) LocalTime {
    var t: c.time_t = c.time(null);
    var tm: c.struct_tm = undefined;
    _ = c.localtime_r(&t, &tm);
    const y = tm.tm_year + 1900;
    const mo: u32 = @intCast(tm.tm_mon + 1);
    const d: u32 = @intCast(tm.tm_mday);
    const h: u32 = @intCast(tm.tm_hour);
    const mi: u32 = @intCast(tm.tm_min);
    const s: u32 = @intCast(tm.tm_sec);
    // Seconds east of UTC: a field of `tm` except on Windows, which has none (`c.h`).
    const off_s: i64 = if (@hasField(c.struct_tm, "tm_gmtoff")) tm.tm_gmtoff else c.dimna_utc_offset_s(&tm, t);
    const off_min = @divTrunc(off_s, 60);
    const sign: u8 = if (off_min < 0) '-' else '+';
    const aoff: u64 = @abs(off_min);
    return .{
        .name = std.fmt.bufPrint(name_buf, "{d}-{d:0>2}-{d:0>2}_{d:0>2}-{d:0>2}-{d:0>2}", .{ y, mo, d, h, mi, s }) catch unreachable,
        .created = std.fmt.bufPrint(
            created_buf,
            "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}",
            .{ y, mo, d, h, mi, s, sign, aoff / 60, aoff % 60 },
        ) catch unreachable,
    };
}

fn tomlStr(w: *Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn writeToml(w: *Io.Writer, r: *const Recorder, final_end: ?i64) !void {
    const l = &r.info.layout;
    try w.writeAll(
        \\# dimna recording. All binary files are little-endian and append-only.
        \\#   samples.i16     int16 [n_samples][num_channels]; physical value = raw * bit_volts
        \\#   index.bin       48-byte records, one per chunk:
        \\#                   first_sample i64, n_samples u32, flags u32 (bit 0 = gap before),
        \\#                   byte_offset u64, wall_ns i64, board_clock u64, crc32 u32, pad u32
        \\#   ttl_sample.i64  sample number of each TTL-input change (first entry: initial state)
        \\#   ttl_word.u16    8-line input word from that sample on (bit k = TTL line k+1)
        \\#   events.tsv      sample<TAB>kind<TAB>text
        \\# Samples are numbered by the board; sample n is at row n - first_sample when there are
        \\# no gaps (see index.bin flags). Data past the last index record is unverified.
        \\
        \\
    );
    try w.print("format = \"dimna-recording\"\nformat_version = {d}\nbyte_order = \"little\"\n", .{format_version});
    try w.writeAll("software = ");
    try tomlStr(w, r.info.software);
    if (r.info.software_commit) |commit| {
        try w.writeAll("\nsoftware_commit = ");
        try tomlStr(w, commit);
    }
    try w.print("\ncreated = {s}\n", .{r.created_local[0..r.created_len]});
    try w.print(
        "sample_rate = {f}\nboard_clock_hz = {f}\nnum_channels = {d}\nsamples_per_chunk = {d}\n",
        .{ fmtFloat(l.sample_rate), fmtFloat(l.hw_clock_hz), l.numChannels(), r.chunk_target },
    );

    try w.writeAll("\n[channels]\nname = [");
    var n: usize = 0;
    for (0..l.num_electrodes) |i| try listItem(w, &n, "CH", i + 1);
    for (0..l.num_aux) |i| try listItem(w, &n, "AUX", i + 1);
    for (0..l.num_adc) |i| {
        if (i < l.adc_channels.len) {
            if (n > 0) try w.writeAll(", ");
            try tomlStr(w, l.adc_channels[i].name);
            n += 1;
        } else try listItem(w, &n, "ADC", i + 1);
    }
    try w.writeAll("]\nkind = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        try tomlStr(w, if (i < l.num_electrodes) "electrode" else if (i < l.num_electrodes + l.num_aux) "aux" else "adc");
    }
    try w.writeAll("]\nunits = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        try tomlStr(w, if (i < l.num_electrodes) "uV" else "V");
    }
    try w.writeAll("]\nbit_volts = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        const bv: f64 = if (i < l.num_electrodes)
            types.electrode_uv_per_bit
        else if (i < l.num_electrodes + l.num_aux)
            types.aux_v_per_bit
        else
            l.adc_v_per_bit;
        try w.print("{f}", .{fmtFloat(bv)});
    }
    try w.writeAll("]\nheadstage = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        var name: []const u8 = "";
        for (l.headstageSlice()) |h| {
            if (i >= h.first_channel and i < h.first_channel + h.num_channels) name = types.headstage_names[h.slot];
        }
        try tomlStr(w, name);
    }
    try w.writeAll("]\n");
    if (l.source_kind == .open_ephys) try w.writeAll("# AUX values are raw - 32768, i.e. the true voltage minus 1.2255 V (as stock).\n");
    if (l.adc_channels.len > 0) try writeAdcChannels(w, l);
    const probes = &r.info.probes;
    if (probes.len > 0) {
        try w.writeAll("# Channels with the same group number may see the same unit and are to be sorted\n# together (see [[probe]]); -1: nothing is said (no probe named, or not an electrode).\n# A group's number is the index of its first channel.\ngroup = [");
        for (0..l.numChannels()) |i| {
            if (i > 0) try w.writeAll(", ");
            if (probes.groupOf(l, i)) |g| try w.print("{d}", .{g}) else try w.writeAll("-1");
        }
        try w.writeAll("]\n");
    }

    for (l.headstageSlice()) |h| {
        try w.writeAll("\n[[headstage]]\nslot = ");
        try tomlStr(w, types.headstage_names[h.slot]);
        try w.writeAll("\nchip = ");
        try tomlStr(w, h.chip);
        const half = std.mem.eql(u8, h.chip, "RHD2132") and h.num_channels == 16;
        try w.print("\nnum_channels = {d}\nfirst_channel = {d}\n", .{ h.num_channels, h.first_channel });
        if (half) try w.writeAll("# 16-channel RHD2132 headstage: channels are chip inputs 8..23.\nfirst_chip_input = 8\n");
    }

    // As the config gave them; a probe on a headstage that is not connected is left out.
    for (l.headstageSlice()) |h| {
        const p = probes.ofSlot(h.slot) orelse continue;
        try w.writeAll("\n[[probe]]\nheadstage = ");
        try tomlStr(w, types.headstage_names[h.slot]);
        try w.writeAll("\nname = ");
        try tomlStr(w, p.name());
        switch (p.grouping) {
            .each => try w.writeAll("\ngroup = \"each\"\n"),
            .all => try w.writeAll("\ngroup = \"all\"\n"),
            .of => |per| try w.print("\ngroup = {d}\n", .{per}),
        }
    }

    try w.writeAll("\n[board]\nkind = ");
    try tomlStr(w, r.info.board_kind);
    try w.writeAll("\n");
    if (l.source_kind == .open_ephys) try writeBoard(w, r);
    if (r.info.ced1401) |*ced| try writeCed1401(w, l, ced);
    if (r.info.multiclamp) |*amp| try writeMulticlamp(w, amp, r.info.multiclamp_scales);
    if (r.info.master8) |*box| try master8_poll.writeToml(w, box);

    try w.writeAll("\n# What the TTL input lines carry, line 1 first (\"\" = not named).\n[ttl]\nline_names = [");
    for (r.info.ttl_names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try tomlStr(w, name);
    }
    try w.writeAll("]\n");
    if (r.first_sample != null or r.info.continues != null) try w.writeAll("\n[start]\n");
    if (r.first_sample) |fs| try w.print("first_sample = {d}\n", .{fs});
    if (r.info.continues) |cont| {
        try w.writeAll("# Acquisition was restarted after a read error: this recording continues the one in\n# `continues`, which ends at its sample continues_end_sample (each numbers its own samples\n# from 0). gap_estimate_s: the host clock's estimate of the time acquired by neither.\ncontinues = ");
        try tomlStr(w, cont.path);
        try w.print("\ncontinues_end_sample = {d}\n", .{cont.end_sample});
        if (r.gap_estimate_s) |g| try w.print("gap_estimate_s = {f}\n", .{fmtFloat(@round(g * 1e6) / 1e6)});
    }
    if (final_end) |end| {
        var lt_name: [64]u8 = undefined;
        var lt_created: [40]u8 = undefined;
        const lt = localNow(&lt_name, &lt_created);
        const s = &r.stats;
        try w.print(
            "\n# Written at a clean stop. Absent if the recording was interrupted.\n[final]\nstopped = {s}\nend_sample = {d}\nsamples = {d}\nchunks = {d}\ngaps = {d}\nttl_edges = {d}\nbytes = {d}\n",
            .{
                lt.created,
                end,
                s.samples.load(.monotonic),
                s.chunks.load(.monotonic),
                s.gaps.load(.monotonic),
                s.ttl_edges.load(.monotonic),
                s.bytes.load(.monotonic),
            },
        );
        const se = r.settings_events;
        try w.writeAll(if (l.source_kind == .open_ephys)
            "# [settings] holds the values at the start. Each change after it is an events.tsv line\n# of the kind named below; settings_changed is true when there was any.\n"
        else
            "# Nothing of this source can be changed during a recording; the counts are here for\n# readers that look for them.\n");
        try w.print(
            "settings_changed = {}\namplifier_events = {d}\namplifier_failed_events = {d}\nleds_events = {d}\nleds_failed_events = {d}\n# Events that were never written because their queue was full: when not 0, the counts\n# above and events.tsv may be short.\nevents_dropped = {d}\n",
            .{ se.any(), se.amplifier, se.amplifier_failed, se.leds, se.leds_failed, r.refusedNow() -| r.refused_at_start },
        );
        if (r.info.master8 != null) try w.print("# Lines of events.tsv about the Master-8: a change made from dimna or seen at a read,\n# or the box seen to stop or start answering.\nmaster8_events = {d}\n", .{se.master8});
        if (r.info.multiclamp != null) try w.print("# Lines of events.tsv about the amplifier: a setting seen to change, or the amplifier\n# seen to stop or start answering.\nmulticlamp_events = {d}\n# Changes of a scale taken from the amplifier ([multiclamp]): each a `scale` line.\nscale_events = {d}\n", .{ se.multiclamp, se.scale });
        if (r.stop_reason_len > 0) {
            try w.writeAll("reason = ");
            try tomlStr(w, r.stopReason());
            try w.writeAll("\n");
        }
        try r.protocol_runs.write(w);
    }
}

/// The protocols a 1401 played during a recording (`protocol.zig`), kept from their lines
/// of events.tsv as they are written, for `[[ced1401.protocol_run]]` in the final
/// meta.toml: each as it was played, with the file it came from, so that the recording
/// does not need the file.
pub const ProtocolRuns = struct {
    runs: [max]Run = undefined,
    n: usize = 0,
    /// Runs begun in the recording, of which the first `max` are kept.
    total: u64 = 0,

    pub const max = 64;
    const Text = struct {
        buf: [400]u8 = undefined,
        len: usize = 0,
        fn set(self: *Text, text: []const u8) void {
            self.len = @min(text.len, self.buf.len);
            @memcpy(self.buf[0..self.len], text[0..self.len]);
        }
        fn get(self: *const Text) []const u8 {
            return self.buf[0..self.len];
        }
    };
    const Run = struct {
        start_sample: i64,
        /// The run's `start`, `as_played` and `file` lines, and the line that ended it.
        start: Text = .{},
        played: Text = .{},
        file: Text = .{},
        /// The file's own values, of a run whose values were changed in the window.
        file_values: Text = .{},
        end: Text = .{},
        end_sample: i64 = 0,
        sweeps_begun: u32 = 0,
        /// A `segments` run's `segment` lines, and the family's sweep (from 1) of each
        /// sweep begun, in the order played.
        segments: [protocol.max_segments]Text = undefined,
        n_segments: usize = 0,
        order: [protocol.max_sweeps]u16 = undefined,
    };

    pub fn note(self: *ProtocolRuns, sample: i64, kind: []const u8, text: []const u8) void {
        if (!std.mem.eql(u8, kind, "protocol")) return;
        const word = text[0 .. std.mem.indexOfScalar(u8, text, ' ') orelse text.len];
        if (std.mem.eql(u8, word, "start")) {
            self.total += 1;
            if (self.n == max) return;
            self.runs[self.n] = .{ .start_sample = sample };
            self.runs[self.n].start.set(text);
            self.n += 1;
            return;
        }
        // A line of the run kept last (a run begun before the recording has no start
        // line in it, and is not kept).
        if (self.n == 0 or self.total > max) return;
        const run = &self.runs[self.n - 1];
        const of = protocol.value(text, "run") orelse return;
        if (!std.mem.eql(u8, of, protocol.value(run.start.get(), "run") orelse "")) return;
        if (std.mem.eql(u8, word, "as_played")) {
            run.played.set(text);
        } else if (std.mem.eql(u8, word, "file")) {
            run.file.set(text);
        } else if (std.mem.eql(u8, word, "file_values")) {
            run.file_values.set(text);
        } else if (std.mem.eql(u8, word, "segment")) {
            if (run.n_segments < run.segments.len) {
                run.segments[run.n_segments] = .{};
                run.segments[run.n_segments].set(text);
                run.n_segments += 1;
            }
        } else if (std.mem.eql(u8, word, "sweep")) {
            if (run.sweeps_begun < run.order.len) run.order[run.sweeps_begun] = if (protocol.value(text, "family_sweep")) |v| std.fmt.parseInt(u16, v, 10) catch 0 else 0;
            run.sweeps_begun += 1;
        } else if (std.mem.eql(u8, word, "completed") or std.mem.eql(u8, word, "stopped")) {
            run.end.set(text);
            run.end_sample = sample;
        }
    }

    pub fn write(self: *const ProtocolRuns, w: *Io.Writer) !void {
        if (self.total == 0) return;
        try w.print(
            \\
            \\# The protocols played on DAC 0 during the recording ({d}), each as it was played: the
            \\# protocol as its file had it (mV at the cell, ms), its times in samples, the first
            \\# sample of its first sweep (sweep k, from 0, begins at start_sample + k *
            \\# interval_samples, and its step pre_samples after that), the file it was read from and
            \\# that file's SHA-256. edited = "yes": the values were changed in the window before the
            \\# run, the ones here are those played, and the file's own are the file_... ones.
            \\# events.tsv has the same in its `protocol` lines, and a line for every sweep.
            \\
        , .{self.total});
        for (self.runs[0..self.n]) |*run| {
            if (std.mem.eql(u8, protocol.value(run.start.get(), "kind") orelse "", "segments")) {
                try writeSegmentsRun(w, run);
                continue;
            }
            try w.print("[[ced1401.protocol_run]]\nstart_sample = {d}\n", .{run.start_sample});
            for ([_][]const u8{ "run", "name", "kind", "first_mv", "step_mv", "count", "repeats", "pre_ms", "step_ms", "post_ms", "interval_ms" }) |key| try writeValue(w, run.start.get(), key);
            for ([_][]const u8{ "sweeps", "pre_samples", "step_samples", "post_samples", "interval_samples", "command_mv_per_v", "dac_limit_mv", "test_pulse_was", "gap_samples" }) |key| try writeValue(w, run.played.get(), key);
            try writeValue(w, run.file.get(), "sha256");
            // Whether the values above are the file's, or were changed in the window:
            // then the file's own follow its path.
            const path_at = std.mem.indexOf(u8, run.file.get(), " path=") orelse run.file.len;
            try writeValue(w, run.file.get()[0..path_at], "edited");
            // The path is the rest of its line: it may hold spaces.
            if (std.mem.indexOf(u8, run.file.get(), " path=")) |at| {
                try w.writeAll("file = ");
                try tomlStr(w, run.file.get()[at + 6 ..]);
                try w.writeAll("\n");
            }
            for ([_][]const u8{ "first_mv", "step_mv", "count", "repeats", "pre_ms", "step_ms", "post_ms", "interval_ms" }) |key| {
                if (protocol.value(run.file_values.get(), key)) |v| try w.print("file_{s} = {s}\n", .{ key, v });
            }
            try w.print("sweeps_begun = {d}\nended = ", .{run.sweeps_begun});
            if (run.end.len > 0) {
                // A stop's sample is the host clock's estimate of where it took effect.
                const end = run.end.get();
                const cut = std.mem.indexOf(u8, end, " about_sample=") orelse end.len;
                const about = if (protocol.value(end, "about_sample")) |v| std.fmt.parseInt(i64, v, 10) catch run.end_sample else run.end_sample;
                try tomlStr(w, end[0..cut]);
                try w.print("\nend_sample = {d}\n", .{about});
            } else try w.writeAll("\"not in this recording\"\n");
        }
    }

    /// A `segments` run: what its file says, how it was played (from which holding, in
    /// which order), and a `segment` table for each segment as the file writes it. Each
    /// sweep's levels and durations as played are in its line of events.tsv.
    fn writeSegmentsRun(w: *Io.Writer, run: *const Run) !void {
        try w.print("[[ced1401.protocol_run]]\nstart_sample = {d}\n", .{run.start_sample});
        for ([_][]const u8{ "run", "name", "kind", "holding_mv", "repeats", "interval_ms", "order" }) |key| try writeValue(w, run.start.get(), key);
        for ([_][]const u8{ "sweeps", "family_sweeps", "amplifier_holding_mv", "holding_as_file", "seed", "sweep_samples", "interval_samples", "command_mv_per_v", "dac_limit_mv", "test_pulse_was", "gap_samples" }) |key| try writeValue(w, run.played.get(), key);
        try writeValue(w, run.file.get(), "sha256");
        const path_at = std.mem.indexOf(u8, run.file.get(), " path=") orelse run.file.len;
        try writeValue(w, run.file.get()[0..path_at], "edited");
        if (std.mem.indexOf(u8, run.file.get(), " path=")) |at| {
            try w.writeAll("file = ");
            try tomlStr(w, run.file.get()[at + 6 ..]);
            try w.writeAll("\n");
        }
        try w.print("sweeps_begun = {d}\n", .{run.sweeps_begun});
        try w.writeAll("# The family's sweep (from 1) of each sweep begun, in the order played.\nfamily_sweeps_played = [");
        for (run.order[0..@min(run.sweeps_begun, run.order.len)], 0..) |j, i| try w.print("{s}{d}", .{ if (i > 0) ", " else "", j });
        try w.writeAll("]\nended = ");
        if (run.end.len > 0) {
            const end = run.end.get();
            const cut = std.mem.indexOf(u8, end, " about_sample=") orelse end.len;
            const about = if (protocol.value(end, "about_sample")) |v| std.fmt.parseInt(i64, v, 10) catch run.end_sample else run.end_sample;
            try tomlStr(w, end[0..cut]);
            try w.print("\nend_sample = {d}\n", .{about});
        } else try w.writeAll("\"not in this recording\"\n");
        for (run.segments[0..run.n_segments]) |*seg| {
            const t = seg.get();
            try w.writeAll("[[ced1401.protocol_run.segment]]\n");
            try writeValue(w, t, "name");
            try writeSpec(w, protocol.value(t, "level_mv") orelse "", "level_mv", "level_step_mv");
            try writeSpec(w, protocol.value(t, "duration_ms") orelse "", "duration_ms", "duration_step_ms");
        }
    }

    /// A segment's value as the `segment` line has it (`protocol.writeValues`), as TOML:
    /// `-110+10/sweep` is a value and its step, `log(2,1000)` a spacing in { }, a list a
    /// list; `hold`, and a list too long for the line (`list(40)`), a text.
    fn writeSpec(w: *Io.Writer, v: []const u8, key: []const u8, step_key: []const u8) !void {
        if (v.len == 0) return;
        if (std.mem.startsWith(u8, v, "log(") and std.mem.endsWith(u8, v, ")")) {
            const inner = v[4 .. v.len - 1];
            const comma = std.mem.indexOfScalar(u8, inner, ',') orelse return;
            try w.print("{s} = {{ log_from = {s}, log_to = {s} }}\n", .{ key, inner[0..comma], inner[comma + 1 ..] });
            return;
        }
        if (v[0] == '[') {
            try w.print("{s} = [", .{key});
            var it = std.mem.splitScalar(u8, v[1 .. v.len - 1], ',');
            var first = true;
            while (it.next()) |x| : (first = false) try w.print("{s}{s}", .{ if (first) "" else ", ", x });
            try w.writeAll("]\n");
            return;
        }
        if (std.fmt.parseFloat(f64, v)) |_| {
            try w.print("{s} = {s}\n", .{ key, v });
            return;
        } else |_| {}
        if (std.mem.endsWith(u8, v, "/sweep")) {
            // The step's sign begins it: the last + or - that is not the first character.
            var at: usize = v.len - "/sweep".len;
            while (at > 1) {
                at -= 1;
                if ((v[at] == '+' or v[at] == '-') and v[at - 1] != 'e') break;
            }
            const step = v[at .. v.len - "/sweep".len];
            try w.print("{s} = {s}\n{s} = {s}\n", .{ key, v[0..at], step_key, if (step[0] == '+') step[1..] else step });
            return;
        }
        try w.print("{s} = ", .{key});
        try tomlStr(w, v);
        try w.writeAll("\n");
    }

    /// `key = value` for the word `key=value` of an event's text: a number as it is
    /// written there, anything else as a string. Nothing if the text has no such word.
    fn writeValue(w: *Io.Writer, text: []const u8, key: []const u8) !void {
        const v = protocol.value(text, key) orelse return;
        try w.print("{s} = ", .{key});
        const text_key = for ([_][]const u8{ "name", "kind", "sha256", "test_pulse_was", "edited", "order", "holding_as_file" }) |k| {
            if (std.mem.eql(u8, k, key)) break true;
        } else false;
        if (!text_key and std.fmt.parseFloat(f64, v) != error.InvalidCharacter) try w.writeAll(v) else try tomlStr(w, v);
        try w.writeAll("\n");
    }
};

/// The rest of `[board]` and the `[settings]` table: the Open Ephys board's.
fn writeBoard(w: *Io.Writer, r: *const Recorder) !void {
    const st = &r.info.settings;
    const fw = r.info.gateware;
    try w.print(
        "gateware = \"{d}.{d}.{d}\"\nboard_id = 0x{x}\ncable_delay = [{d}, {d}, {d}, {d}]\n",
        .{
            fw[0],
            fw[1],
            fw[2],
            r.info.board_id,
            r.info.cable_delay[0],
            r.info.cable_delay[1],
            r.info.cable_delay[2],
            r.info.cable_delay[3],
        },
    );
    try w.print(
        "\n[settings]\nlower_bandwidth_hz = {f}\nupper_bandwidth_hz = {f}\ndsp_enabled = {}\ndsp_cutoff_hz = {f}\nacquire_aux = {}\nacquire_adc = {}\nfast_settle = {}\nleds = {}\nusb_block_bytes = {d}\nblock_samples = {d}\n",
        .{
            fmtFloat(st.lower_bandwidth),
            fmtFloat(st.upper_bandwidth),
            st.dsp_enabled,
            fmtFloat(st.dsp_cutoff),
            st.acquire_aux,
            st.acquire_adc,
            st.fast_settle,
            st.leds,
            st.usb_block_bytes,
            st.block_samples,
        },
    );
}

/// The keys of `[channels]` that a source which names its ADC channels adds (allowed
/// within format version 1; a reader that does not know them ignores them).
fn writeAdcChannels(w: *Io.Writer, l: *const types.Layout) !void {
    try w.writeAll("# The ADC input each channel was sampled from, as the device numbers them (-1: not\n# such a channel).\nadc_input = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        if (l.adcChannel(i)) |a| try w.print("{d}", .{a.input}) else try w.writeAll("-1");
    }
    try w.writeAll("]\n# What each channel carries, from the config (\"\" = not said).\nsignal = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        try tomlStr(w, if (l.adcChannel(i)) |a| a.signal else "");
    }
    try w.writeAll("]\n# The physical units of that signal, and how many of them one volt at the input is\n# (0 = not known): signal = raw * bit_volts * signal_per_volt\nsignal_units = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        try tomlStr(w, if (l.adcChannel(i)) |a| a.signal_units else "");
    }
    try w.writeAll("]\nsignal_per_volt = [");
    for (0..l.numChannels()) |i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{f}", .{fmtFloat(if (l.adcChannel(i)) |a| a.signal_per_volt else 0)});
    }
    try w.writeAll("]\n");
}

pub const writeMulticlampForTest = writeMulticlamp;

/// `[multiclamp]`: the amplifier as it was read when the recording began.
fn writeMulticlamp(w: *Io.Writer, amp: *const multiclamp_poll.Snapshot, scales: ?multiclamp_poll.Scales) !void {
    try w.writeAll(
        \\
        \\# The MultiClamp 700B as dimna read it when the recording began. Each setting is here
        \\# as it is shown and as the code the amplifier gave (`_code`). A setting seen to change
        \\# during the recording is a `multiclamp` line of events.tsv ("ch1 primary_gain 1 -> 5"),
        \\# stamped with the sample dimna had reached when it noticed: the settings are read
        \\# about once a second, so the change itself was up to two seconds earlier. A setting
        \\# dimna set itself, at a press in its window, is a line that says so: "ch1 set
        \\# primary_gain 1 -> 5 (by dimna)". Without follows_primary below, the channels'
        \\# signal_per_volt come from the config, not from here: where the two differ, this
        \\# table is the amplifier's word.
        \\[multiclamp]
        \\
    );
    try w.print("answering = {}\n", .{amp.answering()});
    if (scales) |s| {
        try w.print(
            \\# dimna follows the amplifier for two scales: what a volt of the current channel is
            \\# (the primary output's signal, feedback resistor and gain) and what a volt at the DAC
            \\# is at the cell (the external command sensitivity). Where one is true here, that
            \\# scale in this file (signal_per_volt of [channels], command_mv_per_v) is the
            \\# amplifier's as the recording began, not the config's, and every later change of
            \\# it is a `scale` line of events.tsv at the sample from which the new value holds:
            \\# "channel=Im1 per_volt=400 was=2000 units=pA from=amplifier", or
            \\# "command_mv_per_v=100 was=20 from=amplifier". The samples are volts at the 1401
            \\# whatever the scale: a reader scales each stretch between two such lines with the
            \\# value that held in it (tools/dimna_read.py: signal()). The amplifier is read about
            \\# once a second, so a change made at the amplifier's own software was up to two
            \\# seconds before its line (in dimna-headless, up to three); one made from dimna's
            \\# window up to about half a second before it (the set is read back before its
            \\# line is written). On a model cell the 700B held its primary output still for
            \\# about 0.2 s while its gain changed: treat the half second before a `scale`
            \\# line of the current channel as not to be measured.
            \\follows_primary = {}
            \\follows_command = {}
            \\
        , .{ s.pa_from_amp, s.command_from_amp });
        if (s.stale) try w.writeAll("# The amplifier was not answering as the recording began: these are the scales it had last.\nscales_as_last_read = true\n");
    }
    if (amp.link == .lost) {
        try w.writeAll("not_answering_since = ");
        try tomlStr(w, &amp.lost_at);
        try w.writeAll("\n");
    }
    if (amp.has_ident) {
        try w.writeAll("model = ");
        try tomlStr(w, amp.ident.modelName());
        try w.writeAll("\nserial = ");
        try tomlStr(w, amp.ident.serialNumber());
        try w.writeAll("\nfirmware = ");
        try tomlStr(w, amp.ident.firmwareVersion());
        try w.writeAll("\ndsp_firmware = ");
        try tomlStr(w, amp.ident.dspVersion());
        try w.writeAll("\n");
    }
    if (!amp.has_state) {
        try w.print("channel = {d}\n", .{amp.channel});
        return;
    }
    if (!amp.answering()) try w.writeAll("# As last read, before it stopped answering:\n");
    try multiclamp.writeState(w, &amp.state);
}

/// `[ced1401]`: the device, and how the samples were timed.
fn writeCed1401(w: *Io.Writer, l: *const types.Layout, ced: *const Info.Ced1401) !void {
    try w.writeAll("\n[ced1401]\nmodel = ");
    try tomlStr(w, ced.model);
    try w.writeAll("\nserial = ");
    try tomlStr(w, ced.serial);
    try w.writeAll("\nmonitor = ");
    try tomlStr(w, ced.monitor);
    try w.print("\nadc_range_mv = {d}\nsampling_command = \"ADCMEM\"\nclock = ", .{ced.adc_range_mv});
    try tomlStr(w, ced.clock);
    try w.print("\nclock_pre = {d}\nclock_cnt = {d}\n", .{ ced.clock_pre, ced.clock_cnt });
    // One channel is sampled per tick of the clock, in the order of [channels].
    const skew = 1.0 / (l.sample_rate * @as(f64, @floatFromInt(@max(l.numChannels(), 1))));
    try w.print("# The channels of a sample are not taken together: one per tick of the clock, in the\n# order of [channels]. Channel k (from 0) is taken k * channel_skew_s after channel 0.\nchannel_skew_s = {f}\n", .{fmtFloat(@round(skew * 1e12) / 1e12)});
    if (ced.test_pulse) |p| {
        try w.print(
            \\
            \\# A test pulse on DAC 0: a square step for the first half of every period. The
            \\# pulse and the sampling were started on one tick of the 1401's clock, so every
            \\# period is the same number of samples; where the steps are is on the command
            \\# channel. Switched off or changed during the recording: `test_pulse` lines of
            \\# events.tsv (switching it on starts sampling again: a gap).
            \\[ced1401.test_pulse]
            \\dac = 0
            \\playing_at_start = {}
            \\amplitude_mv = {f}
            \\dac_mv = {f}
            \\period_samples = {d}
            \\period_s = {f}
            \\command_mv_per_v = {f}
            \\dac_limit_mv = {d}
            \\
        , .{ p.playing, fmtFloat(@round(p.amplitude_mv * 1e6) / 1e6), fmtFloat(@round(p.dac_mv * 1e6) / 1e6), p.period_samples, fmtFloat(@round(@as(f64, @floatFromInt(p.period_samples)) / l.sample_rate * 1e9) / 1e9), fmtFloat(p.command_mv_per_v), p.dac_limit_mv });
        try w.writeAll("current = ");
        try tomlStr(w, p.current);
        try w.writeAll("\ncommand = ");
        try tomlStr(w, p.command);
        try w.writeAll("\n");
    }
}

fn listItem(w: *Io.Writer, n: *usize, prefix: []const u8, k: usize) !void {
    if (n.* > 0) try w.writeAll(", ");
    try w.print("\"{s}{d}\"", .{ prefix, k });
    n.* += 1;
}

/// TOML needs a decimal point or exponent for floats; `{d}` of 30000.0 prints "30000".
const FmtFloat = struct {
    v: f64,
    pub fn format(self: FmtFloat, w: *Io.Writer) Io.Writer.Error!void {
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{self.v}) catch unreachable;
        try w.writeAll(s);
        if (std.mem.indexOfAny(u8, s, ".eEn") == null) try w.writeAll(".0");
    }
};
fn fmtFloat(v: f64) FmtFloat {
    return .{ .v = v };
}

test "index record encodes to 48 little-endian bytes" {
    var out: [IndexRecord.size]u8 = undefined;
    (IndexRecord{
        .first_sample = -2,
        .n_samples = 3000,
        .flags = 1,
        .byte_offset = 0x0102030405060708,
        .wall_ns = 7,
        .board_clock = 9,
        .crc32 = 0xdeadbeef,
    }).encode(&out);
    try std.testing.expectEqual(@as(i64, -2), std.mem.readInt(i64, out[0..8], .little));
    try std.testing.expectEqual(@as(u8, 0x08), out[16]);
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), std.mem.readInt(u32, out[40..44], .little));
}

test "the protocols run in a recording, from their events.tsv lines, as tables of meta.toml" {
    var runs: ProtocolRuns = .{};
    var buf: [4000]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try runs.write(&w);
    try std.testing.expectEqual(0, w.end);
    // The end of a run begun before the recording: not a run of this recording.
    runs.note(40, "protocol", "completed run=1 sweeps=11");
    runs.note(100, "test_pulse", "off");
    runs.note(2433, "protocol", "start run=2 name=\"IV steps\" kind=steps first_mv=-10 step_mv=2 count=11 repeats=1 pre_ms=20 step_ms=100 post_ms=80 interval_ms=500");
    runs.note(2433, "protocol", "as_played run=2 sweeps=11 pre_samples=400 step_samples=2000 post_samples=1600 interval_samples=10000 command_mv_per_v=20 dac_limit_mv=500 test_pulse_was=on");
    runs.note(2433, "protocol", "file run=2 sha256=43b4 edited=yes path=/home/some one/dimna-protocols/iv steps.toml");
    runs.note(2433, "protocol", "file_values run=2 first_mv=-20 step_mv=2 count=11 repeats=1 pre_ms=20 step_ms=50 post_ms=80 interval_ms=500");
    for (0..4) |k| runs.note(@intCast(2433 + k * 10_000), "protocol", "sweep run=2 sweep=1 of=11 level_mv=-10 dac_mv=-499.878 step_sample=2833");
    runs.note(34_000, "protocol", "stopped at sweep 4 of 11 run=2 reason=kill sweeps_completed=3 about_sample=34271");
    runs.note(50_000, "protocol", "start run=3 name=\"1\" kind=steps first_mv=1");
    try runs.write(&w);
    const text = w.buffered();
    for ([_][]const u8{
        "during the recording (2)",
        "[[ced1401.protocol_run]]\nstart_sample = 2433\nrun = 2\nname = \"IV steps\"\nkind = \"steps\"\nfirst_mv = -10\nstep_mv = 2\ncount = 11\n",
        "interval_samples = 10000\ncommand_mv_per_v = 20\ndac_limit_mv = 500\ntest_pulse_was = \"on\"\nsha256 = \"43b4\"\nedited = \"yes\"\nfile = \"/home/some one/dimna-protocols/iv steps.toml\"\nfile_first_mv = -20\nfile_step_mv = 2\nfile_count = 11\nfile_repeats = 1\nfile_pre_ms = 20\nfile_step_ms = 50\nfile_post_ms = 80\nfile_interval_ms = 500\nsweeps_begun = 4\nended = \"stopped at sweep 4 of 11 run=2 reason=kill sweeps_completed=3\"\nend_sample = 34271\n",
        // A name that reads as a number is a text all the same; a run not over is said.
        "start_sample = 50000\nrun = 3\nname = \"1\"\nkind = \"steps\"\nfirst_mv = 1\nsweeps_begun = 0\nended = \"not in this recording\"\n",
    }) |want| {
        if (std.mem.indexOf(u8, text, want) == null) {
            std.debug.print("not in:\n{s}\nis:\n{s}\n", .{ text, want });
            return error.TestUnexpectedResult;
        }
    }
}

test "a segments run in a recording: the file's values, how it was played, the order of its sweeps, and each segment as a table of its own" {
    const runs = try std.testing.allocator.create(ProtocolRuns);
    defer std.testing.allocator.destroy(runs);
    runs.* = .{};
    var buf: [6000]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    runs.note(1000, "protocol", "start run=4 name=\"T-type: recovery\" kind=segments holding_mv=-100 sweeps=3 repeats=1 interval_ms=3000 order=shuffled segments=4");
    runs.note(1000, "protocol", "segment run=4 segment=1 name=\"baseline\" level_mv=hold duration_ms=50");
    runs.note(1000, "protocol", "segment run=4 segment=2 name=\"pre\" level_mv=-110+10/sweep duration_ms=1000-100/sweep");
    runs.note(1000, "protocol", "segment run=4 segment=3 name=\"gap\" level_mv=-100 duration_ms=log(2,1000)");
    runs.note(1000, "protocol", "segment run=4 segment=4 name=\"\" level_mv=[-40,-45.5,-50] duration_ms=list(40)");
    runs.note(1000, "protocol", "as_played run=4 sweeps=3 family_sweeps=3 amplifier_holding_mv=-90 holding_as_file=no seed=7 sweep_samples=33000 interval_samples=60000 command_mv_per_v=20 dac_limit_mv=5000 test_pulse_was=off");
    runs.note(1000, "protocol", "file run=4 sha256=ab12 edited=no path=/data/protocols/ca-t-recovery.toml");
    for ([_]u16{ 3, 1, 2 }, 0..) |j, k| {
        var line: [200]u8 = undefined;
        runs.note(@intCast(1000 + k * 60_000), "protocol", try std.fmt.bufPrint(&line, "sweep run=4 sweep={d} of=3 family_sweep={d} levels_mv=-90,-110,-100,-40 durations_ms=50,1000,2,100 sweep_sample={d}", .{ k + 1, j, 1000 + k * 60_000 }));
    }
    runs.note(200_000, "protocol", "completed run=4 sweeps=3");
    try runs.write(&w);
    const text = w.buffered();
    const want =
        \\[[ced1401.protocol_run]]
        \\start_sample = 1000
        \\run = 4
        \\name = "T-type: recovery"
        \\kind = "segments"
        \\holding_mv = -100
        \\repeats = 1
        \\interval_ms = 3000
        \\order = "shuffled"
        \\sweeps = 3
        \\family_sweeps = 3
        \\amplifier_holding_mv = -90
        \\holding_as_file = "no"
        \\seed = 7
        \\sweep_samples = 33000
        \\interval_samples = 60000
        \\command_mv_per_v = 20
        \\dac_limit_mv = 5000
        \\test_pulse_was = "off"
        \\sha256 = "ab12"
        \\edited = "no"
        \\file = "/data/protocols/ca-t-recovery.toml"
        \\sweeps_begun = 3
        \\# The family's sweep (from 1) of each sweep begun, in the order played.
        \\family_sweeps_played = [3, 1, 2]
        \\ended = "completed run=4 sweeps=3"
        \\end_sample = 200000
        \\[[ced1401.protocol_run.segment]]
        \\name = "baseline"
        \\level_mv = "hold"
        \\duration_ms = 50
        \\[[ced1401.protocol_run.segment]]
        \\name = "pre"
        \\level_mv = -110
        \\level_step_mv = 10
        \\duration_ms = 1000
        \\duration_step_ms = -100
        \\[[ced1401.protocol_run.segment]]
        \\name = "gap"
        \\level_mv = -100
        \\duration_ms = { log_from = 2, log_to = 1000 }
        \\[[ced1401.protocol_run.segment]]
        \\name = ""
        \\level_mv = [-40, -45.5, -50]
        \\duration_ms = "list(40)"
        \\
    ;
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("not in:\n{s}\nwanted:\n{s}\n", .{ text, want });
        return error.TestUnexpectedResult;
    }
}
