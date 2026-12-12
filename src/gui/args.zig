//! The command line and the top-level keys of the config file.

const std = @import("std");
const builtin = @import("builtin");
const dimna = @import("dimna");
const gpu_mod = @import("gpu.zig");
const audio_out = @import("audio_out.zig");
const report_mod = dimna.config_report;
const log = std.log.scoped(.dimna);

/// On a Mac's screen (two pixels to the point) the default 14 px is 7 points. Unless the
/// config file says what `font_px` is, the display's text (titles, row labels, the key
/// summary) is 20 px there, and the control window's, which is read and clicked, 24 px.
/// The tiles keep `font_px`.
const mac_display_font_px = 20;
const mac_control_font_px = 24;

/// macOS waits for the refresh by default (the owner's choice by eye, 2026-11-16: about 20
/// ms behind, but the scroll is even on a 60 Hz screen); `--tearing` is the quick mode.
///
/// Windows has two ways and no others (`windowsModes`):
///
/// - by default one frame a refresh is queued (present mode `fifo`), with the steady
///   scroll: the smoothest, later by a refresh or two (not measured). The owner's choice
///   by eye on the tower, 2026-12-03; until then the other was the default;
/// - `--tearing` (`tearing = true`, or `--present immediate`) shows each frame at once,
///   drawn as samples arrive: the quick one, and even there, in a window and fullscreen,
///   also with the machine busy.
///
/// Frames aimed at the refresh and shown as soon as they can be (`mailbox`, Linux's way)
/// were uneven there whatever the refresh times were taken from: Windows tells a Vulkan
/// swapchain nothing of when a frame was shown, so the pacer cannot correct itself.
const present_default: gpu_mod.PresentMode = switch (builtin.os.tag) {
    .macos => .fifo,
    .windows => .fifo,
    else => .auto,
};

pub const Hum = struct { hz: f64, uv: f64 };

/// "HZ,UV": a frequency above 0 and below 15 kHz and a size of 0 or more. Null: not that.
fn parseHum(text: []const u8) ?Hum {
    var it = std.mem.tokenizeScalar(u8, text, ',');
    const hz = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    const uv = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    if (!(hz > 0 and hz < 15000) or !(uv >= 0) or it.next() != null) return null;
    return .{ .hz = hz, .uv = uv };
}

pub const Args = struct {
    seconds: f64 = 0,
    settings: dimna.types.Settings = .{},
    /// Null: not asked for (`Driver.pick` chooses).
    driver: ?dimna.board.Driver = null,
    sim: [8]usize = @splat(0),
    num_sim: usize = 0,
    /// `--sim none`: the simulator with no headstage (its analogue and TTL inputs only).
    sim_none: bool = false,
    /// `--sim-hum HZ,UV`: the simulator's mains hum (null: its own, 50 Hz at 4 uV).
    sim_hum: ?Hum = null,
    /// `--source`: what is acquired from, the Open Ephys board (or its simulator) or a CED
    /// 1401 (`ced_source.zig`).
    source: enum { board, ced1401 } = .board,
    /// `--sim ced` or `ced:N`: a simulated 1401, with N plain channels (0: the config's).
    sim_ced: ?usize = null,
    /// The config's `[ced1401]` and `[[ced1401.channel]]` tables: the 1401's rate, clock
    /// and channels.
    ced: dimna.ced_config.Config = .{},
    /// The config's `[multiclamp]` table: the amplifier is read. Null: there is none (or
    /// it has a mistake, which was warned of).
    multiclamp: ?dimna.multiclamp_config.Config = null,
    /// The config's `[master8]` table: the Master-8 is read, and set at a press in the
    /// window. Null: there is none (or it has a mistake).
    master8: ?dimna.master8_config.Config = null,
    present: gpu_mod.PresentMode = present_default,
    /// Fixed margin before the refresh at which to draw; negative = adapt.
    margin_ms: f64 = -1,
    script: []const u8 = "",
    monitor: []const u8 = "",
    tearing: bool = false,
    /// An image the GUI's colours are taken from (`scheme_image` in the config; "" = the
    /// built-in colours). Not resolved: see `scheme.resolvePath`.
    scheme_image: []const u8 = "",
    /// How many rows from its row's centre a trace may reach (`trace_reach` in the config).
    trace_reach: f32 = gpu_mod.default_trace_reach,
    /// Whether a picture with too few colours for the four trace colours gets hues it
    /// does not have (`scheme_invent` in the config, `--no-invent`).
    scheme_invent: bool = true,
    /// `--print-scheme`: print the scheme of this image and exit ("" = no).
    print_scheme: []const u8 = "",
    /// `--swatch`: also write a swatch PNG of it here.
    swatch: []const u8 = "",
    /// The config's `[[probe]]` tables: what is plugged into the headstages, for a
    /// recording's meta.toml (`dimna.probe`).
    probes: dimna.probe.Probes = .{},
    /// Where recordings go: one session folder per recording beneath it.
    record_dir: []const u8 = "~/dimna-recordings",
    /// The spike tiles (a third window).
    tiles: bool = true,
    /// The splash of the first seconds (splash.zig).
    splash: bool = true,
    /// The spike audio monitor.
    audio: bool = true,
    volume_db: f64 = -6,
    /// The sound device's period in frames, a power of two from 16 to 1024 (`audio_period`
    /// in the config). Not the default: PipeWire's quantum is asked to match (main.zig).
    audio_period: u32 = audio_out.default_period,
    /// The control window (a second, ordinary window with the panels' settings).
    control: bool = true,
    /// All panels in sweep mode (see `panels.Mode`).
    sweep: bool = false,
    /// Free-running: least interval between frames in ms; negative = paced to the refresh.
    free_ms: f64 = -1,
    /// The scrolling right edge follows the clock, a little behind the newest sample,
    /// and not each block's arrival (steady.zig): an even scroll, some 2 ms later. The
    /// default is `steadyDefault`.
    steady_scroll: bool = false,
    /// `steady_scroll` as the config or the command line gave it; null: not given.
    steady_asked: ?bool = null,
    /// The language of the GUI's texts (`language` in the config: "en", "de", ...; "" = from
    /// `LANG`). Not checked here: see `i18n.pick`.
    language: []const u8 = "",
    /// Font for labels: a fontconfig name and a size in pixels.
    font: []const u8 = "sans-serif",
    font_px: u32 = 14,
    /// The config file gave `font_px` (otherwise macOS draws the display's and the control
    /// window's text larger: `displayFontPx`, `controlFontPx`).
    font_px_given: bool = false,
    /// One window's text size, from `display_font_px`, `control_font_px` and `tiles_font_px`
    /// in the config; null: `font_px` (or, without that on macOS, that window's default).
    display_font_px: ?u32 = null,
    control_font_px: ?u32 = null,
    tiles_font_px: ?u32 = null,
    /// The view file (panel settings saved from the control window), applied on top of the
    /// config's panels.
    views_doc: dimna.toml.Document = .{ .entries = &.{} },
    /// The parsed config file (panels are read from it once the channel layout is known).
    doc: dimna.toml.Document = .{ .entries = &.{} },

    /// Each window's text size in pixels: its own key if the config has it; else `font_px`
    /// if the config has that; else the default (14, or on macOS the window's own).
    pub fn displayFontPx(self: *const Args) u32 {
        return self.display_font_px orelse self.sharedFontPx(mac_display_font_px);
    }

    pub fn controlFontPx(self: *const Args) u32 {
        return self.control_font_px orelse self.sharedFontPx(mac_control_font_px);
    }

    pub fn tilesFontPx(self: *const Args) u32 {
        return self.tiles_font_px orelse self.font_px;
    }

    fn sharedFontPx(self: *const Args, mac_default: u32) u32 {
        return if (builtin.os.tag == .macos and !self.font_px_given) mac_default else self.font_px;
    }
};

/// What `dimna --help` prints. Every option `parseArgs` accepts is listed here (a test checks).
pub const usage =
    \\dimna: the dimna display. Without --sim it opens the acquisition board.
    \\
    \\  --sim 32,16         simulate headstages of these channel counts instead of the board
    \\                      (--sim none: a board with no headstage; --sim ced or ced:N: a
    \\                      simulated CED 1401, with the config's channels or N plain ones)
    \\  --source ced1401    acquire from a CED 1401's ADC inputs instead of the board, as the
    \\                      config's [ced1401] and [[ced1401.channel]] tables say
    \\                      (docs/ced1401.md); --source board is the default
    \\  --sim-hum HZ,UV     with --sim: mains hum of this frequency and size on every
    \\                      channel, e.g. 60,200 (the simulator's own is 50 Hz at 4 uV)
    \\  --16ch A1,B1        these RHD2132 headstages carry 16 electrodes (half-channel mode)
    \\  --aux, --adc        also acquire the auxiliary inputs, the board's ADC inputs
    \\  --driver usb|d3xx   how to reach the FT600: our own USB code (default) or FTDI's D3XX
    \\  --monitor DP-2      fullscreen on that monitor (the neural display)
    \\  --print-scheme IMG  print the colours derived from a JPEG or PNG and exit (no window,
    \\                      no board); with --swatch OUT.png also draw them
    \\  --swatch OUT.png    where --print-scheme writes its swatch
    \\  --no-invent         a picture with too few colours gives shades of the ones it has,
    \\                      no hues of its own making (--invent: the default; in the
    \\                      config, scheme_invent)
    \\  --tearing           show each frame at once, mid-scan (lowest latency; implies
    \\                      --present immediate and --free 2; see docs/latency.md)
    \\  --no-tearing        one frame a refresh (the default; it undoes tearing = true
    \\                      in the config)
    \\  --free MS           draw whenever new samples have arrived, at most every MS ms
    \\  --steady-scroll     scroll evenly: the right edge follows the clock, about 2 ms
    \\                      behind the newest sample, not each block's arrival (the
    \\                      default wherever frames are shown one a refresh)
    \\  --no-steady-scroll  the right edge is the newest sample
    \\  --margin-ms MS      draw this long before each refresh (default: 3, adapted)
    \\  --present auto|mailbox|immediate|fifo    the Vulkan present mode
    \\  --sweep             all panels as a sweep (traces stand still, a cursor moves across)
    \\  --no-control        no control window
    \\  --no-tiles          no spike-tile window
    \\  --no-splash         no icon, version and line from the tales when dimna starts
    \\                      (in the config, splash = false)
    \\  --no-audio          no spike audio
    \\  --audio-period N    the sound device's period in frames: 16, 32, ... 1024 (default
    \\                      128); smaller is less latency (docs/tiles-and-audio.md)
    \\  --seconds S         quit after S seconds
    \\  --script STEPS      synthetic input for tests (see src/gui/script.zig)
    \\  --help
    \\
    \\Config file: $XDG_CONFIG_HOME/dimna/config.toml (default ~/.config/dimna); options above
    \\win. docs/display.md has its keys and the [[panel]] tables.
    \\
    \\On the display (? shows these there, with the spike-tile window's):
    \\  wheel                          Y scale (µV per row; also a two-finger scroll)
    \\  Ctrl+wheel                     Y scale of the row under the pointer alone
    \\  Shift+wheel                    rows further apart or closer together (no closer than they
    \\                                 all fit the panel); the traces stay the size they are
    \\  middle-drag, Shift+drag        scroll the rows, when they are further apart than fit
    \\  Ctrl+Shift+wheel               back and forth in time: scroll-back review, a tenth of the
    \\                                 time base a click; back from now enters it, forward to now
    \\                                 leaves it (from the recording's file while recording, else
    \\                                 the last half minute)
    \\  sideways scroll                the same as Ctrl+Shift+wheel
    \\  Alt+wheel                      time base (triggered: the window around the trigger)
    \\  touchpad pinch                 time base
    \\  - =                            Y scale
    \\  [ ]                            time base
    \\  r                              the panel as the config has it
    \\  m                              scroll <-> sweep (traces stand still, a cursor moves across)
    \\  f                              display filter on/off (electrode panels): raw <-> band-pass
    \\  , .                            the band's low corner: down, up
    \\  ; '                            the band's high corner: down, up
    \\  t                              triggered sweeps on/off: the signal around each rising edge of
    \\                                 a TTL input line, the last few overlaid
    \\  1-8                            triggered on TTL: the line
    \\  s                              triggered: spikes on the row under the pointer (a slope
    \\                                 trigger at that channel's threshold) <-> TTL
    \\  left-click a row               focus on that channel: an amber label, and its spike
    \\                                 threshold as a red line on its trace (where the row shows
    \\                                 about 300-6000 Hz; else "thr" beside the label); triggered
    \\                                 on spikes, the trigger moves to that row
    \\  right-click a row              listen to that channel alone (♪ before its label)
    \\  Ctrl+right-click               add a channel to what is heard, or take it out
    \\  middle-click                   no channel in focus
    \\  drag a red line                its channel's threshold, fixed at the µV under the pointer
    \\                                 (the pointer is a hand within 4 px of the line; dashed:
    \\                                 the trigger's); across the row's centre it changes sign
    \\  n                              the threshold of the row under the pointer: fixed <->
    \\                                 following the noise (fixed at its present value)
    \\  Space                          freeze: look at what just went by, or back to live
    \\  Left / Right                   back, forward a tenth of the window
    \\  PgUp / PgDn                    back, forward a whole window
    \\  Home / End                     the start of the recording / back to live
    \\  l                              back to live
    \\  /                              type a note (Enter saves, Esc drops, Tab keeps it as a draft)
    \\  `                              stamp the first draft note
    \\  1-9                            stamp the config's preset notes
    \\  ~                              hide / show the ADC panels (the others grow over them)
    \\  Shift+a                        acknowledge an alarm (the red bar: samples lost, or the
    \\                                 recording failed)
    \\  ?                              the keys, over the display (? or Esc closes them)
    \\  Ctrl+Q or Esc                  quit (while recording: asks first)
    \\
;

/// The config's top-level keys and what each takes (for the warnings; what each does is
/// in `applyConfig`).
pub const top_keys = [_]report_mod.Key{
    .{ .name = "monitor", .kind = .string },
    .{ .name = "margin_ms", .kind = .number },
    .{ .name = "free_ms", .kind = .number },
    .{ .name = "steady_scroll", .kind = .boolean },
    .{ .name = "language", .kind = .string },
    .{ .name = "font", .kind = .string },
    .{ .name = "font_px", .kind = .number, .min = 6, .max = 64 },
    .{ .name = "display_font_px", .kind = .number, .min = 6, .max = 64 },
    .{ .name = "control_font_px", .kind = .number, .min = 6, .max = 64 },
    .{ .name = "tiles_font_px", .kind = .number, .min = 6, .max = 64 },
    .{ .name = "tiles", .kind = .boolean },
    .{ .name = "splash", .kind = .boolean },
    .{ .name = "audio", .kind = .boolean },
    .{ .name = "audio_period", .kind = .number },
    .{ .name = "volume_db", .kind = .number, .min = -60, .max = 12 },
    .{ .name = "record_dir", .kind = .string },
    // The folder of the protocol files (ced_config.zig reads it; protocol.zig).
    .{ .name = "protocol_dir", .kind = .string },
    .{ .name = "control", .kind = .boolean },
    .{ .name = "source", .kind = .string },
    .{ .name = "mode", .kind = .any },
    .{ .name = "trace_reach", .kind = .number, .min = 0.5, .max = 64 },
    .{ .name = "scheme_image", .kind = .string },
    .{ .name = "scheme_invent", .kind = .boolean },
    .{ .name = "tearing", .kind = .boolean },
};

/// The tables the config can have, as they are written.
pub const table_names = [_][]const u8{ "panel", "board", "ttl", "probe", "notes", dimna.ced_config.table, dimna.ced_config.channel_table, dimna.ced_config.pulse_table, dimna.multiclamp_config.table, dimna.master8_config.table };

const ttl_keys = blk: {
    var keys: [8]report_mod.Key = undefined;
    for (&keys, 1..) |*k, n| k.* = .{ .name = std.fmt.comptimePrint("line{d}", .{n}), .kind = .string };
    break :blk keys;
};
const notes_keys = blk: {
    var keys: [9]report_mod.Key = undefined;
    for (&keys, 1..) |*k, n| k.* = .{ .name = std.fmt.comptimePrint("preset{d}", .{n}), .kind = .string };
    break :blk keys;
};

/// Applies the config file's top-level keys to `a`. (`[[panel]]` tables are read later.)
/// Whatever in the file is not in force as written is a warning in `config_report.report`,
/// with its line: a key or a table that there is no such thing as (with the name that may
/// have been meant), a value of the wrong kind, a number out of its range; the same for
/// the keys of `[[panel]]`, `[ttl]` and `[notes]`, which nothing else checks.
pub fn applyConfig(a: *Args, doc: dimna.toml.Document) void {
    const report = &report_mod.report;
    a.doc = doc;
    var top_names: [top_keys.len][]const u8 = undefined;
    for (top_keys, &top_names) |k, *name| name.* = k.name;
    // The last unknown table warned of: once for the table, not for each of its lines.
    var warned_table: []const u8 = "";
    var warned_index: usize = 0;
    for (doc.entries) |e| {
        if (e.table.len != 0) {
            const known = for (table_names) |name| {
                if (std.mem.eql(u8, e.table, name)) break true;
            } else false;
            if (!known and !(std.mem.eql(u8, warned_table, e.table) and warned_index == e.index)) {
                warned_table = e.table;
                warned_index = e.index;
                var hint_buf: [300]u8 = undefined;
                var w: std.Io.Writer = .fixed(&hint_buf);
                if (std.mem.eql(u8, e.table, "ced1401.protocol") or std.mem.eql(u8, e.table, "protocol")) {
                    // Protocols are not part of the config.
                    w.writeAll(": protocols are files in the protocols folder (" ++ dimna.protocol.default_dir ++ ", or protocol_dir), one protocol a file, not tables of the config") catch {};
                } else report_mod.suggest(&w, e.table, &table_names, '\'');
                report.warn("line {d}: there is no table '{s}' (the table above this line){s}" ++ report_mod.then ++ "Everything in it is ignored: none of it is in force", .{ e.line, e.table, w.buffered() });
            }
            continue;
        }
        if (std.mem.eql(u8, e.key, "monitor") and e.value == .string) {
            a.monitor = e.value.string;
        } else if (std.mem.eql(u8, e.key, "margin_ms") and e.value == .number) {
            a.margin_ms = e.value.number;
        } else if (std.mem.eql(u8, e.key, "free_ms") and e.value == .number) {
            a.free_ms = e.value.number;
        } else if (std.mem.eql(u8, e.key, "steady_scroll") and e.value == .boolean) {
            a.steady_asked = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "language") and e.value == .string) {
            a.language = e.value.string;
        } else if (std.mem.eql(u8, e.key, "font") and e.value == .string) {
            a.font = e.value.string;
        } else if (std.mem.eql(u8, e.key, "font_px") and e.value == .number and e.value.number >= 6 and e.value.number <= 64) {
            a.font_px = @intFromFloat(e.value.number);
            a.font_px_given = true;
        } else if (std.mem.eql(u8, e.key, "display_font_px") and e.value == .number and e.value.number >= 6 and e.value.number <= 64) {
            a.display_font_px = @intFromFloat(e.value.number);
        } else if (std.mem.eql(u8, e.key, "control_font_px") and e.value == .number and e.value.number >= 6 and e.value.number <= 64) {
            a.control_font_px = @intFromFloat(e.value.number);
        } else if (std.mem.eql(u8, e.key, "tiles_font_px") and e.value == .number and e.value.number >= 6 and e.value.number <= 64) {
            a.tiles_font_px = @intFromFloat(e.value.number);
        } else if (std.mem.eql(u8, e.key, "tiles") and e.value == .boolean) {
            a.tiles = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "splash") and e.value == .boolean) {
            a.splash = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "audio") and e.value == .boolean) {
            a.audio = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "audio_period") and e.value == .number) {
            const n = e.value.number;
            if (n >= 0 and n <= audio_out.max_period and n == @floor(n) and audio_out.validPeriod(@intFromFloat(n))) {
                a.audio_period = @intFromFloat(n);
            } else report.warn("line {d}: audio_period = {d} is not a power of two from 16 to 1024 frames (16, 32, 64, 128, 256, 512, 1024)" ++ report_mod.then ++ "The line is ignored: the period stays {d}", .{ e.line, n, a.audio_period });
        } else if (std.mem.eql(u8, e.key, "volume_db") and e.value == .number) {
            a.volume_db = std.math.clamp(e.value.number, -60, 12);
            if (a.volume_db != e.value.number) report.warn("line {d}: volume_db = {d} is not from -60 to 12 dB: {d} is used", .{ e.line, e.value.number, a.volume_db });
        } else if (std.mem.eql(u8, e.key, "record_dir") and e.value == .string) {
            a.record_dir = e.value.string;
        } else if (std.mem.eql(u8, e.key, "control") and e.value == .boolean) {
            a.control = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "source")) {
            // Which hardware: read with the [ced1401] tables (`parseArgs`), where a
            // name that is not one is never taken for the one it resembles.
        } else if (std.mem.eql(u8, e.key, "mode")) {
            // Read with the panels.
        } else if (std.mem.eql(u8, e.key, "trace_reach") and e.value == .number and e.value.number >= 0.5 and e.value.number <= 64) {
            a.trace_reach = @floatCast(e.value.number);
        } else if (std.mem.eql(u8, e.key, "scheme_image") and e.value == .string) {
            a.scheme_image = e.value.string;
        } else if (std.mem.eql(u8, e.key, "scheme_invent") and e.value == .boolean) {
            a.scheme_invent = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "protocol_dir")) {
            // Read with the 1401's part of the config, which says what is wrong with it
            // (ced_config.zig).
        } else if (std.mem.eql(u8, e.key, "tearing") and e.value == .boolean) {
            a.tearing = e.value.boolean;
            // Windows has one present mode for each (`windowsModes`).
            if (a.tearing) a.present = .immediate else if (builtin.os.tag == .windows) a.present = .fifo;
        } else {
            // Not taken: no such key, or one given something it does not take.
            var value_buf: [80]u8 = undefined;
            const value = report_mod.valueText(&value_buf, e.value);
            const key = for (&top_keys) |*k| {
                if (std.mem.eql(u8, k.name, e.key)) break k;
            } else {
                var hint_buf: [200]u8 = undefined;
                var w: std.Io.Writer = .fixed(&hint_buf);
                report_mod.suggest(&w, e.key, &top_names, '\'');
                // A key of a table, written before the first [table] line?
                if (w.buffered().len == 0) {
                    if (report_mod.closest(e.key, &panel_key_names)) |name| w.print("; '{s}' is a key of a [[panel]] table: it goes under a [[panel]] line", .{name}) catch {};
                }
                report.warn("line {d}: there is no key '{s}' (it is given {s}) outside the tables{s}" ++ report_mod.then ++ "The line is ignored: that setting is NOT in force", .{ e.line, e.key, value, w.buffered() });
                continue;
            };
            if (key.kind != report_mod.Kind.of(e.value)) {
                report.warn("line {d}: {s} = {s}: {s} takes {s}, and this is {s}" ++ report_mod.then ++ "The line is ignored: that setting is NOT in force", .{
                    e.line, e.key, value, e.key, key.kind.name(), report_mod.Kind.of(e.value).name(),
                });
            } else report.warn("line {d}: {s} = {s} is not from {d} to {d}" ++ report_mod.then ++ "The line is ignored: that setting is NOT in force", .{ e.line, e.key, value, key.min orelse 0, key.max orelse 0 });
        }
    }
    _ = report_mod.checkTable(report, doc, "panel", "[[panel]]", true, &dimna.panels.config_keys, &dimna.panels.retired_keys);
    _ = report_mod.checkTable(report, doc, "ttl", "[ttl]", false, &ttl_keys, &.{});
    _ = report_mod.checkTable(report, doc, "notes", "[notes]", false, &notes_keys, &.{});
}

const panel_key_names = blk: {
    var names: [dimna.panels.config_keys.len][]const u8 = undefined;
    for (dimna.panels.config_keys, &names) |k, *name| name.* = k.name;
    break :blk names;
};

pub fn parseArgs(args: []const [:0]const u8, doc: dimna.toml.Document) !Args {
    var a: Args = .{};
    applyConfig(&a, doc);
    // The [board] table; command-line options below win over it.
    // A mistake in it: none of the table is used, rather than the part before the mistake.
    var board_diag: dimna.board_config.Diagnostics = .{};
    const settings_before = a.settings;
    dimna.board_config.read(doc, &a.settings, &board_diag) catch {
        a.settings = settings_before;
        report_mod.report.warn("{s}" ++ report_mod.then ++ "The [board] table is not used at all: the board runs with dimna's defaults ({d} Hz, {d} to {d} Hz), unless the command line says otherwise", .{
            board_diag.message(), a.settings.sample_rate, a.settings.lower_bandwidth, a.settings.upper_bandwidth,
        });
    };
    // The 1401: a mistake in its tables enables no output, and one in `source` chooses
    // nothing (ced_config.zig, `readLenient`). The command line's --source and --sim go
    // over the config's `source`.
    a.ced = dimna.ced_config.readLenient(doc, &report_mod.report);
    if (a.ced.source_is_1401 orelse false) a.source = .ced1401;
    // The amplifier's table: there, it is read (and only read); a mistake in it, and
    // it is not.
    a.multiclamp = dimna.multiclamp_config.readLenient(doc, &report_mod.report);
    if (a.multiclamp) |*amp| {
        var mistake_buf: [400]u8 = undefined;
        if (dimna.multiclamp_poll.primaryMistake(&mistake_buf, amp, &a.ced)) |mistake| {
            report_mod.report.warn("{s}" ++ report_mod.then ++ "The line is ignored: the amplifier is read, and its primary output is held against the test pulse's current channel, if there is one", .{mistake});
            amp.primary_len = 0;
        }
    }
    // The Master-8's table: there, the box is read; a mistake in it, and it is not.
    a.master8 = dimna.master8_config.readLenient(doc, &report_mod.report);
    var probe_diag: dimna.probe.Diagnostics = .{};
    a.probes = dimna.probe.read(doc, &probe_diag) catch blk: {
        report_mod.report.warn("{s}" ++ report_mod.then ++ "The [[probe]] tables are not used at all: a recording will not say which channels belong together", .{probe_diag.message()});
        break :blk .{};
    };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const next = struct {
            fn f(list: []const [:0]const u8, idx: *usize, name: []const u8) ![]const u8 {
                idx.* += 1;
                if (idx.* >= list.len) {
                    log.err("{s} needs a value", .{name});
                    return error.BadArgs;
                }
                return list[idx.*];
            }
        }.f;
        if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return error.Help;
        } else if (std.mem.eql(u8, arg, "--seconds")) {
            a.seconds = try std.fmt.parseFloat(f64, try next(args, &i, arg));
        } else if (std.mem.eql(u8, arg, "--monitor")) {
            a.monitor = try next(args, &i, arg);
        } else if (std.mem.eql(u8, arg, "--print-scheme")) {
            a.print_scheme = try next(args, &i, arg);
        } else if (std.mem.eql(u8, arg, "--swatch")) {
            a.swatch = try next(args, &i, arg);
        } else if (std.mem.eql(u8, arg, "--invent")) {
            a.scheme_invent = true;
        } else if (std.mem.eql(u8, arg, "--no-invent")) {
            a.scheme_invent = false;
        } else if (std.mem.eql(u8, arg, "--no-tearing")) {
            // The default everywhere; it undoes `tearing = true` in the config.
            a.tearing = false;
            if (a.present == .immediate) a.present = if (builtin.os.tag == .windows) .fifo else .auto;
        } else if (std.mem.eql(u8, arg, "--tearing")) {
            a.tearing = true;
            a.present = .immediate;
        } else if (std.mem.eql(u8, arg, "--no-tiles")) {
            a.tiles = false;
        } else if (std.mem.eql(u8, arg, "--no-splash")) {
            a.splash = false;
        } else if (std.mem.eql(u8, arg, "--no-audio")) {
            a.audio = false;
        } else if (std.mem.eql(u8, arg, "--audio-period")) {
            const text = try next(args, &i, arg);
            a.audio_period = parsePeriod(text) orelse {
                log.err("--audio-period: '{s}' is not a power of two from 16 to 1024 frames", .{text});
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, arg, "--no-control")) {
            a.control = false;
        } else if (std.mem.eql(u8, arg, "--sweep")) {
            a.sweep = true;
        } else if (std.mem.eql(u8, arg, "--free")) {
            a.free_ms = try std.fmt.parseFloat(f64, try next(args, &i, arg));
        } else if (std.mem.eql(u8, arg, "--steady-scroll")) {
            a.steady_asked = true;
        } else if (std.mem.eql(u8, arg, "--no-steady-scroll")) {
            a.steady_asked = false;
        } else if (std.mem.eql(u8, arg, "--script")) {
            a.script = try next(args, &i, arg);
        } else if (std.mem.eql(u8, arg, "--margin-ms")) {
            a.margin_ms = try std.fmt.parseFloat(f64, try next(args, &i, arg));
        } else if (std.mem.eql(u8, arg, "--aux")) {
            a.settings.acquire_aux = true;
        } else if (std.mem.eql(u8, arg, "--adc")) {
            a.settings.acquire_adc = true;
        } else if (std.mem.eql(u8, arg, "--driver")) {
            const name = try next(args, &i, arg);
            a.driver = std.meta.stringToEnum(dimna.board.Driver, name) orelse {
                log.err("--driver: '{s}' is not usb or d3xx", .{name});
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, arg, "--present")) {
            const name = try next(args, &i, arg);
            a.present = std.meta.stringToEnum(gpu_mod.PresentMode, name) orelse {
                log.err("--present: '{s}' is not auto, mailbox, immediate or fifo", .{name});
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, arg, "--source")) {
            const name = try next(args, &i, arg);
            a.source = if (std.mem.eql(u8, name, "board")) .board else if (std.mem.eql(u8, name, "ced1401")) .ced1401 else {
                log.err("--source: '{s}' is not board or ced1401", .{name});
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, arg, "--sim")) {
            const list = try next(args, &i, arg);
            if (std.mem.eql(u8, list, "none")) {
                a.sim_none = true;
                continue;
            }
            if (std.mem.startsWith(u8, list, "ced")) {
                const n: usize = if (list.len == 3) 0 else if (list[3] == ':') std.fmt.parseInt(usize, list[4..], 10) catch 99 else 99;
                if (n > dimna.ced1401.max_channels or (n == 0 and list.len != 3)) {
                    log.err("--sim: '{s}' is not ced, or ced:N with N from 1 to {d}", .{ list, dimna.ced1401.max_channels });
                    return error.BadArgs;
                }
                a.source = .ced1401;
                a.sim_ced = n;
                if (n > 0) a.ced.setPlainChannels(n);
                continue;
            }
            // Simulated headstages are the board's, whatever the config's `source` says.
            a.source = .board;
            var it = std.mem.tokenizeScalar(u8, list, ',');
            while (it.next()) |n| {
                const ch = std.fmt.parseInt(usize, n, 10) catch 0;
                if ((ch != 16 and ch != 32 and ch != 64) or a.num_sim == a.sim.len) {
                    log.err("--sim: give up to 8 headstages of 16, 32 or 64 channels, e.g. 32,16; or none", .{});
                    return error.BadArgs;
                }
                a.sim[a.num_sim] = ch;
                a.num_sim += 1;
            }
        } else if (std.mem.eql(u8, arg, "--sim-hum")) {
            a.sim_hum = parseHum(try next(args, &i, arg)) orelse {
                log.err("--sim-hum: give the hum's frequency in Hz and its size in uV, e.g. 60,200", .{});
                return error.BadArgs;
            };
        } else if (std.mem.eql(u8, arg, "--16ch")) {
            var it = std.mem.tokenizeScalar(u8, try next(args, &i, arg), ',');
            while (it.next()) |name| {
                const slot = for (dimna.types.headstage_names, 0..) |n, k| {
                    if (std.ascii.eqlIgnoreCase(n, name)) break k;
                } else {
                    log.err("--16ch: unknown headstage slot '{s}' (use A1..D2)", .{name});
                    return error.BadArgs;
                };
                a.settings.rhd2132_16ch[slot] = true;
            }
        } else {
            log.err("unknown argument '{s}' (dimna --help lists them)", .{arg});
            return error.BadArgs;
        }
    }
    if (builtin.os.tag == .windows) {
        const modes = windowsModes(a.tearing, a.present);
        if (a.present == .mailbox or a.present == .auto) log.warn("--present {t} is not offered on Windows (frames aimed at the refresh are uneven there): {s}", .{
            a.present, if (modes.tearing) "frames are shown at once" else "frames are queued one a refresh (fifo)",
        });
        a.tearing = modes.tearing;
        a.present = modes.present;
    }
    // Tearing shows frames as they are presented, so draw as samples arrive.
    if (a.tearing and a.free_ms < 0) a.free_ms = 2;
    a.steady_scroll = a.steady_asked orelse steadyDefault(builtin.os.tag, a.tearing or a.free_ms >= 0);
    return a;
}

/// The two ways Windows has (see `present_default`), from what was asked for: `fifo` asked
/// for is the smooth one whatever `tearing` says, and `immediate` asked for the quick one;
/// otherwise `tearing` decides, and the present mode follows it.
fn windowsModes(tearing: bool, present: gpu_mod.PresentMode) struct { tearing: bool, present: gpu_mod.PresentMode } {
    if (present != .fifo and (tearing or present == .immediate)) return .{ .tearing = true, .present = .immediate };
    return .{ .tearing = false, .present = .fifo };
}

test "Windows' two ways of showing frames: at once, or queued one a refresh" {
    const T = @TypeOf(windowsModes(true, .auto));
    const at_once: T = .{ .tearing = true, .present = .immediate };
    const queued: T = .{ .tearing = false, .present = .fifo };
    // The default, --no-tearing, tearing = false in the config.
    try std.testing.expectEqual(queued, windowsModes(false, .fifo));
    // --tearing, tearing = true in the config.
    try std.testing.expectEqual(at_once, windowsModes(true, .immediate));
    // --present immediate alone.
    try std.testing.expectEqual(at_once, windowsModes(false, .immediate));
    // --present fifo after tearing was asked for.
    try std.testing.expectEqual(queued, windowsModes(true, .fifo));
    // The modes not offered fall to one of the two, by `tearing`.
    try std.testing.expectEqual(at_once, windowsModes(true, .mailbox));
    try std.testing.expectEqual(at_once, windowsModes(true, .auto));
    try std.testing.expectEqual(queued, windowsModes(false, .mailbox));
    try std.testing.expectEqual(queued, windowsModes(false, .auto));
}

/// `--audio-period`'s value, or null if it is not one `audio_out.validPeriod` accepts.
fn parsePeriod(text: []const u8) ?u32 {
    const n = std.fmt.parseInt(u32, text, 10) catch return null;
    return if (audio_out.validPeriod(n)) n else null;
}

test "audio_period: 128 unless the config or the command line says otherwise; the command line wins; only powers of two from 16 to 1024" {
    var diag: dimna.toml.Diagnostics = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const none = try parseArgs(&.{"dimna"}, .{ .entries = &.{} });
    try std.testing.expectEqual(128, none.audio_period);
    const doc = try dimna.toml.parse(arena.allocator(), "audio_period = 64\n", &diag);
    try std.testing.expectEqual(64, (try parseArgs(&.{"dimna"}, doc)).audio_period);
    try std.testing.expectEqual(32, (try parseArgs(&.{ "dimna", "--audio-period", "32" }, doc)).audio_period);
    try std.testing.expectEqual(1024, (try parseArgs(&.{ "dimna", "--audio-period", "1024" }, .{ .entries = &.{} })).audio_period);
    // Every power of two in the range, and nothing else up to 4096.
    for (0..4097) |n| {
        const want = n >= 16 and n <= 1024 and std.math.isPowerOfTwo(n);
        var buf: [8]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
        try std.testing.expectEqual(want, parsePeriod(text) != null);
        try std.testing.expectEqual(want, audio_out.validPeriod(n));
    }
    for ([_][]const u8{ "", "abc", "64.0", "-64", " 64", "0x40", "4294967296" }) |text|
        try std.testing.expectEqual(null, parsePeriod(text));
    // The command line refuses what parsePeriod refuses (not run here: it logs an error,
    // which fails a test). The config warns and keeps what it had.
    for ([_][]const u8{ "audio_period = 48\n", "audio_period = 8\n", "audio_period = 2048\n", "audio_period = 64.5\n", "audio_period = -64\n", "audio_period = \"64\"\n" }) |text| {
        const bad = try dimna.toml.parse(arena.allocator(), text, &diag);
        try std.testing.expectEqual(128, (try parseArgs(&.{"dimna"}, bad)).audio_period);
        try std.testing.expectEqual(256, (try parseArgs(&.{ "dimna", "--audio-period", "256" }, bad)).audio_period);
    }
}

test "text sizes: a window's own key, then font_px, then the default" {
    var diag: dimna.toml.Diagnostics = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const mac = builtin.os.tag == .macos;
    // Nothing given: 14 everywhere, except the display and the control window on macOS.
    const none = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena.allocator(), "", &diag));
    try std.testing.expectEqual(@as(u32, if (mac) mac_display_font_px else 14), none.displayFontPx());
    try std.testing.expectEqual(@as(u32, if (mac) mac_control_font_px else 14), none.controlFontPx());
    try std.testing.expectEqual(@as(u32, 14), none.tilesFontPx());
    // font_px alone: all three.
    const shared = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena.allocator(), "font_px = 18\n", &diag));
    try std.testing.expectEqual(@as(u32, 18), shared.displayFontPx());
    try std.testing.expectEqual(@as(u32, 18), shared.controlFontPx());
    try std.testing.expectEqual(@as(u32, 18), shared.tilesFontPx());
    // A window's own key wins over font_px; the others keep font_px.
    const own = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena.allocator(), "font_px = 18\ndisplay_font_px = 22\ntiles_font_px = 12\n", &diag));
    try std.testing.expectEqual(@as(u32, 22), own.displayFontPx());
    try std.testing.expectEqual(@as(u32, 18), own.controlFontPx());
    try std.testing.expectEqual(@as(u32, 12), own.tilesFontPx());
    // One window's key without font_px: the others keep their defaults. Out of range: ignored.
    const one = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena.allocator(), "control_font_px = 30\ndisplay_font_px = 200\n", &diag));
    try std.testing.expectEqual(@as(u32, 30), one.controlFontPx());
    try std.testing.expectEqual(@as(u32, if (mac) mac_display_font_px else 14), one.displayFontPx());
    try std.testing.expectEqual(@as(u32, 14), one.tilesFontPx());
}

test "--sim-hum takes a frequency and a size, and nothing else" {
    const none: dimna.toml.Document = .{ .entries = &.{} };
    try std.testing.expect((try parseArgs(&.{ "dimna", "--sim", "16" }, none)).sim_hum == null);
    // --sim none: the simulator with no headstage.
    const bare = try parseArgs(&.{ "dimna", "--sim", "none" }, none);
    try std.testing.expect(bare.sim_none);
    try std.testing.expectEqual(0, bare.num_sim);
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--sim", "16" }, none)).sim_none);
    const a = try parseArgs(&.{ "dimna", "--sim", "16", "--sim-hum", "60,200" }, none);
    try std.testing.expectEqual(60, a.sim_hum.?.hz);
    try std.testing.expectEqual(200, a.sim_hum.?.uv);
    for ([_][]const u8{ "60", "0,200", "60,-1", "60,200,3", "sixty,200", "" }) |bad|
        try std.testing.expectEqual(null, parseHum(bad));
}

/// Whether the scroll is steady when nothing says. `free`: frames are drawn whenever
/// samples have come (tearing, or `--free`), not one a refresh. With one frame a refresh:
/// yes, on every system, each the owner's choice by eye: on the tower in Windows
/// (2026-12-01), where it took the hum's jumping away for 1.6 ms; on the rig in Linux
/// (2026-12-02; 500 +/- 1 samples a frame at 4.4 ms); on the MacBook Air (2026-12-02, from
/// the board, fullscreen and in a window: 500 or 501 samples a frame whenever no frame was
/// skipped, at about 22 ms; "looks amazing"). Shown at once whenever samples come it
/// costs latency and cannot hold a signal still. The system is kept as a parameter for
/// the day one differs.
fn steadyDefault(os_tag: std.Target.Os.Tag, free: bool) bool {
    _ = os_tag;
    return !free;
}

test "the steady scroll's default: with a frame a refresh, on every system; never free-running" {
    for ([_]std.Target.Os.Tag{ .windows, .linux, .macos }) |os_tag| {
        try std.testing.expect(steadyDefault(os_tag, false));
        try std.testing.expect(!steadyDefault(os_tag, true));
    }
}

test "steady_scroll: what the config or the command line says wins over the default" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diag: dimna.toml.Diagnostics = .{};
    const none: dimna.toml.Document = .{ .entries = &.{} };
    // Nothing said: frames come one a refresh on every system, with the steady scroll.
    // Never with --free or --tearing.
    try std.testing.expectEqual(null, (try parseArgs(&.{"dimna"}, none)).steady_asked);
    try std.testing.expect((try parseArgs(&.{"dimna"}, none)).steady_scroll);
    try std.testing.expect(!(try parseArgs(&.{"dimna"}, none)).tearing);
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--no-tearing", "--free", "2" }, none)).steady_scroll);
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--tearing" }, none)).steady_scroll);
    try std.testing.expect((try parseArgs(&.{ "dimna", "--no-tearing" }, none)).steady_scroll);
    try std.testing.expect((try parseArgs(&.{ "dimna", "--steady-scroll" }, none)).steady_scroll);
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--no-tearing", "--no-steady-scroll" }, none)).steady_scroll);
    const on = try dimna.toml.parse(arena.allocator(), "steady_scroll = true\n", &diag);
    try std.testing.expect((try parseArgs(&.{"dimna"}, on)).steady_scroll);
    // The command line over the config.
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--no-steady-scroll" }, on)).steady_scroll);
    const off = try dimna.toml.parse(arena.allocator(), "steady_scroll = false\n", &diag);
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--no-tearing" }, off)).steady_scroll);
}

test "scheme_image is read from the config, and the scheme options from the command line" {
    var diag: dimna.toml.Diagnostics = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc = try dimna.toml.parse(arena.allocator(), "scheme_image = \"~/pics/lab.jpg\"\n", &diag);
    const a = try parseArgs(&.{ "dimna", "--print-scheme", "x.png", "--swatch", "out.png" }, doc);
    try std.testing.expectEqualStrings("~/pics/lab.jpg", a.scheme_image);
    try std.testing.expectEqualStrings("x.png", a.print_scheme);
    try std.testing.expect(a.scheme_invent);
    try std.testing.expectEqual(4, a.trace_reach);
    const reach = try dimna.toml.parse(arena.allocator(), "trace_reach = 1.5\n", &diag);
    try std.testing.expectEqual(1.5, (try parseArgs(&.{"dimna"}, reach)).trace_reach);
    const far = try dimna.toml.parse(arena.allocator(), "trace_reach = 500\n", &diag);
    try std.testing.expectEqual(4, (try parseArgs(&.{"dimna"}, far)).trace_reach);
    const off = try dimna.toml.parse(arena.allocator(), "scheme_invent = false\n", &diag);
    try std.testing.expect(!(try parseArgs(&.{"dimna"}, off)).scheme_invent);
    try std.testing.expect((try parseArgs(&.{ "dimna", "--invent" }, off)).scheme_invent);
    try std.testing.expect(!(try parseArgs(&.{ "dimna", "--no-invent" }, doc)).scheme_invent);
    try std.testing.expectEqualStrings("out.png", a.swatch);
}

test "language is read from the config" {
    var diag: dimna.toml.Diagnostics = .{};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const doc = try dimna.toml.parse(arena.allocator(), "language = \"de\"\n", &diag);
    const a = try parseArgs(&.{"dimna"}, doc);
    try std.testing.expectEqualStrings("de", a.language);
    try std.testing.expectEqual(@import("i18n.zig").Language.de, @import("i18n.zig").pick(a.language, "pl_PL.UTF-8"));
    const none = try parseArgs(&.{"dimna"}, .{ .entries = &.{} });
    try std.testing.expectEqualStrings("", none.language);
}

test "the usage text lists every option the parser accepts" {
    const source = @embedFile("args.zig");
    var rest: []const u8 = source;
    var found: usize = 0;
    while (std.mem.indexOf(u8, rest, "eql(u8, arg, \"--")) |at| {
        const name_start = at + "eql(u8, arg, \"".len;
        const name_end = std.mem.indexOfScalarPos(u8, rest, name_start, '"').?;
        const name = rest[name_start..name_end];
        if (std.mem.indexOf(u8, usage, name) == null) {
            std.debug.print("{s} is accepted but not in the usage text\n", .{name});
            return error.TestUnexpectedResult;
        }
        found += 1;
        rest = rest[name_end..];
    }
    try std.testing.expect(found >= 15);
}

test "--source ced1401 and --sim ced: the 1401, as the config's [ced1401] tables have it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const none: dimna.toml.Document = .{ .entries = &.{} };
    const plain = try parseArgs(&.{"dimna"}, none);
    try std.testing.expect(plain.source == .board and plain.sim_ced == null);
    const doc = try dimna.toml.parse(arena_state.allocator(),
        \\[ced1401]
        \\sample_rate = 20000
        \\[[ced1401.channel]]
        \\input = 0
        \\name = "Im1"
        \\units = "pA"
        \\per_volt = 2000
        \\[[ced1401.channel]]
        \\input = 1
        \\name = "Vcmd1"
    , null);
    const real = try parseArgs(&.{ "dimna", "--source", "ced1401" }, doc);
    try std.testing.expect(real.source == .ced1401 and real.sim_ced == null);
    try std.testing.expectEqual(20_000.0, real.ced.sample_rate);
    try std.testing.expectEqual(2, real.ced.num_channels);
    try std.testing.expectEqualStrings("Im1", real.ced.channels[0].name.get());
    // Simulated, with the config's channels, or with so many plain ones.
    const fake = try parseArgs(&.{ "dimna", "--sim", "ced" }, doc);
    try std.testing.expect(fake.source == .ced1401 and fake.sim_ced.? == 0);
    try std.testing.expectEqualStrings("Vcmd1", fake.ced.channels[1].name.get());
    // The config's `source` key chooses the 1401 without the option; the option, and
    // simulated headstages, go over it.
    const keyed = try dimna.toml.parse(arena_state.allocator(), "source = \"ced1401\"\n[ced1401]\nsample_rate = 10000\n", null);
    const by_key = try parseArgs(&.{"dimna"}, keyed);
    try std.testing.expect(by_key.source == .ced1401 and by_key.sim_ced == null);
    try std.testing.expectEqual(10_000.0, by_key.ced.sample_rate);
    try std.testing.expect((try parseArgs(&.{ "dimna", "--source", "board" }, keyed)).source == .board);
    try std.testing.expect((try parseArgs(&.{ "dimna", "--sim", "32" }, keyed)).source == .board);
    try std.testing.expect((try parseArgs(&.{ "dimna", "--sim", "ced" }, keyed)).sim_ced != null);
    const board_key = try dimna.toml.parse(arena_state.allocator(), "source = \"board\"\n", null);
    try std.testing.expect((try parseArgs(&.{"dimna"}, board_key)).source == .board);
    const four = try parseArgs(&.{ "dimna", "--sim", "ced:4" }, doc);
    try std.testing.expectEqual(4, four.ced.num_channels);
    try std.testing.expectEqualStrings("ADC3", four.ced.channels[3].name.get());
    try std.testing.expectEqual(20_000.0, four.ced.sample_rate);
}

test "what is wrong in the config is said with its line, key and value, and what may have been meant; nothing misspelt is in force" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ignored = ". The line is ignored: that setting is NOT in force";
    const cases = [_]struct { text: []const u8, says: []const u8 }{
        // A key of [[panel]] that there is no such thing as: until now not said at all.
        .{
            .text = "[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]\nscael = 400",
            .says = "line 4: [[panel]] table 1 has no key 'scael' (it is given 400) (did you mean 'scale'?)" ++ ignored,
        },
        .{
            .text = "[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]\n[[panel]]\nsource = \"B1\"\nrect = [0, 0, 1, 1]\ntriger_channel = 3",
            .says = "line 7: [[panel]] table 2 has no key 'triger_channel' (it is given 3) (did you mean 'trigger_channel'?)" ++ ignored,
        },
        .{
            .text = "[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]\ncolour = \"red\"",
            .says = "line 4: [[panel]] table 1 has no key 'colour' (it is given \"red\")" ++ ignored,
        },
        // A text where a number goes: not said either, and the default was used.
        .{
            .text = "[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]\nscale = \"400\"",
            .says = "line 4: [[panel]] table 1: scale = \"400\": scale takes a number, and this is a text in quotes" ++ ignored,
        },
        .{
            .text = "[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]\nfiltered = 1",
            .says = "line 4: [[panel]] table 1: filtered = 1: filtered takes true or false, and this is a number" ++ ignored,
        },
        // Out of range: the nearest is used, as before, and now it is said.
        .{
            .text = "[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]\nspan_s = 300",
            .says = "line 4: [[panel]] table 1: span_s = 300 is not from 0.05 to 30: the nearest of those is used",
        },
        // Outside the tables.
        .{ .text = "tiles = true\nfont_pt = 14", .says = "line 2: there is no key 'font_pt' (it is given 14) outside the tables (did you mean 'font_px'?)" ++ ignored },
        .{ .text = "font_px = \"14\"", .says = "line 1: font_px = \"14\": font_px takes a number, and this is a text in quotes" ++ ignored },
        .{ .text = "font_px = 140", .says = "line 1: font_px = 140 is not from 6 to 64" ++ ignored },
        .{ .text = "tearing = \"yes\"", .says = "line 1: tearing = \"yes\": tearing takes true or false, and this is a text in quotes" ++ ignored },
        .{ .text = "volume_db = 40", .says = "line 1: volume_db = 40 is not from -60 to 12 dB: 12 is used" },
        // A panel's key above the first [[panel]] line.
        .{ .text = "span_s = 2\n[[panel]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]", .says = "line 1: there is no key 'span_s' (it is given 2) outside the tables; 'span_s' is a key of a [[panel]] table: it goes under a [[panel]] line" ++ ignored },
        // A table that there is no such thing as: once, with the one that may be meant.
        .{
            .text = "[[panels]]\nsource = \"A1\"\nrect = [0, 0, 1, 1]",
            .says = "line 2: there is no table 'panels' (the table above this line) (did you mean 'panel'?); it can be: 'panel', 'board', 'ttl', 'probe', 'notes', 'ced1401', 'ced1401.channel', 'ced1401.test_pulse', 'multiclamp', 'master8'. Everything in it is ignored: none of it is in force",
        },
        // The tables nothing else reads key by key.
        .{ .text = "[ttl]\nline9 = \"x\"", .says = "line 2: [ttl] has no key 'line9' (it is given \"x\") (did you mean 'line1'?); it can be: 'line1', 'line2', 'line3', 'line4', 'line5', 'line6', 'line7', 'line8'" ++ ignored },
        .{ .text = "[notes]\npreset1 = 4", .says = "line 2: [notes]: preset1 = 4: preset1 takes a text in quotes, and this is a number" ++ ignored },
        // The board's table: none of it, not the part before the mistake.
        .{
            .text = "[board]\nlower_hz = 300\nsample_rat = 20000",
            .says = "line 3: [board] has no key 'sample_rat' (it is given 20000) (did you mean 'sample_rate'?); it can be: 'sample_rate', 'lower_hz', 'upper_hz', 'dsp', 'dsp_cutoff_hz', 'aux', 'adc', 'leds', 'half_channels'. The [board] table is not used at all: the board runs with dimna's defaults (30000 Hz, 1 to 7500 Hz), unless the command line says otherwise",
        },
        .{
            .text = "[board]\nsample_rate = \"20000\"",
            .says = "line 2: [board]: sample_rate = \"20000\": sample_rate takes a number, and this is a text in quotes. The [board] table is not used at all: the board runs with dimna's defaults (30000 Hz, 1 to 7500 Hz), unless the command line says otherwise",
        },
        .{
            .text = "[[probe]]\nheadstage = \"A1\"\ngroup = \"each\"\nx_um = 3",
            .says = "line 4: [[probe]] has no key 'x_um' (it is given 3); it can be: 'headstage', 'group', 'name'. The [[probe]] tables are not used at all: a recording will not say which channels belong together",
        },
    };
    for (cases) |c| {
        report_mod.report = .{};
        const doc = try dimna.toml.parse(arena, c.text, null);
        const a = try parseArgs(&.{"dimna"}, doc);
        std.testing.expectEqual(1, report_mod.report.count) catch |e| {
            std.debug.print("for:\n{s}\nfirst: {s}\n", .{ c.text, report_mod.report.first() });
            return e;
        };
        try std.testing.expectEqualStrings(c.says, report_mod.report.first());
        // Nothing of a table with a mistake is half in force.
        const plain: Args = .{};
        try std.testing.expectEqual(plain.settings.lower_bandwidth, a.settings.lower_bandwidth);
        try std.testing.expectEqual(plain.settings.sample_rate, a.settings.sample_rate);
        try std.testing.expectEqual(plain.font_px, a.font_px);
        try std.testing.expectEqual(0, a.probes.len);
    }
    // A config with nothing wrong says nothing; the retired keys are not mistakes.
    report_mod.report = .{};
    _ = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena,
        \\font_px = 14
        \\mode = "sweep"
        \\[[panel]]
        \\source = "A1"
        \\rect = [0, 0, 1, 1]
        \\scale = 400
        \\level_uv = 50
        \\car_ref = "all"
        \\hide = [1, 2]
        \\[ttl]
        \\line1 = "laser"
        \\[notes]
        \\preset1 = "x"
        \\[board]
        \\sample_rate = 20000
    , null));
    try std.testing.expectEqual(0, report_mod.report.count);
}

test "protocols are files of a folder, not part of the config: protocol_dir names the folder; a protocol table in the config is said to be in the wrong place, and enables nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    report_mod.report = .{};
    var a = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena, "protocol_dir = \"/data/protocols\"\n", null));
    try std.testing.expectEqual(0, report_mod.report.count);
    try std.testing.expectEqualStrings("/data/protocols", a.ced.protocol_dir.get());
    // Without the key: the folder in the home folder.
    a = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena, "source = \"ced1401\"\n", null));
    try std.testing.expectEqualStrings("~/dimna-protocols", a.ced.protocol_dir.get());
    // Not a path: said once, and the default kept.
    report_mod.report = .{};
    a = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena, "protocol_dir = 7\n", null));
    try std.testing.expectEqual(1, report_mod.report.count);
    try std.testing.expect(std.mem.indexOf(u8, report_mod.report.first(), "line 1: protocol_dir = 7 is not a folder's path in quotes") != null);
    try std.testing.expectEqualStrings("~/dimna-protocols", a.ced.protocol_dir.get());
    // A protocol written as a table of the config: there is no such table, the warning
    // says where protocols go, and no output is enabled by it.
    report_mod.report = .{};
    a = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena,
        \\source = "ced1401"
        \\[[ced1401.protocol]]
        \\name = "IV"
        \\kind = "steps"
        \\first_mv = -10
        \\
    , null));
    try std.testing.expectEqual(1, report_mod.report.count);
    try std.testing.expect(std.mem.indexOf(u8, report_mod.report.first(), "line 3: there is no table 'ced1401.protocol' (the table above this line): protocols are files in the protocols folder (~/dimna-protocols, or protocol_dir), one protocol a file, not tables of the config") != null);
    try std.testing.expect(a.ced.dac_limit_mv == 0 and a.ced.test_pulse == null);
}

test "a mistake in the 1401's part of the config: no output is enabled, the hardware is not guessed, and dimna starts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good =
        \\source = "ced1401"
        \\[ced1401]
        \\sample_rate = 20000
        \\dac_limit_mv = 300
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
        \\command_mv_per_v = 20
        \\current = "Im1"
        \\command = "Vcmd1"
        \\
    ;
    // As written: the 1401, two channels, the pulse within its limit.
    report_mod.report = .{};
    const whole = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena, good, null));
    try std.testing.expectEqual(0, report_mod.report.count);
    try std.testing.expect(whole.source == .ced1401 and whole.ced.test_pulse != null and whole.ced.dac_limit_mv == 300 and whole.ced.num_channels == 2);

    const no_output = "NO OUTPUT IS ENABLED: no test pulse, and DAC 0 is not driven (its limit is 0)";
    const tables_unused = ". With a 1401: none of the [ced1401] tables is used (one channel, ADC0, in volts, at 10000 Hz), and " ++ no_output;
    const pulse_unused = ". With a 1401: " ++ no_output ++ "; nothing in this table is guessed. The channels and the rate are as the config has them";
    const Edit = struct { from: []const u8, to: []const u8, says: []const u8, channels: usize, is_1401: bool = true };
    const cases = [_]Edit{
        // [ced1401]: a misspelt limit is not the limit.
        .{
            .from = "dac_limit_mv = 300",
            .to = "dac_limt_mv = 300",
            .says = "line 4: [ced1401] has no key 'dac_limt_mv' (it is given 300) (did you mean 'dac_limit_mv'?); it can be: 'sample_rate', 'clock', 'buffer_s', 'poll_ms', 'command_dir', 'dac_limit_mv', 'wave_s'" ++ tables_unused,
            .channels = 1,
        },
        .{ .from = "sample_rate = 20000", .to = "sample_rate = \"20000\"", .says = "line 3: [ced1401]: sample_rate = \"20000\": sample_rate takes a number, and this is a text in quotes" ++ tables_unused, .channels = 1 },
        .{ .from = "dac_limit_mv = 300", .to = "dac_limit_mv = 30000", .says = "line 4: [ced1401]: dac_limit_mv = 30000 is not a whole number from 0 to 10000 mV" ++ tables_unused, .channels = 1 },
        // [[ced1401.channel]].
        .{
            .from = "per_volt = 2000",
            .to = "per_vlt = 2000",
            .says = "line 9: [[ced1401.channel]] has no key 'per_vlt' (it is given 2000) (did you mean 'per_volt'?); it can be: 'input', 'name', 'signal', 'units', 'per_volt', 'scale'" ++ tables_unused,
            .channels = 1,
        },
        .{ .from = "input = 1", .to = "input = 40", .says = "line 11: [[ced1401.channel]]: input = 40 is not an ADC port from 0 to 31" ++ tables_unused, .channels = 1 },
        // [ced1401.test_pulse]: the channels stay, the output does not.
        .{
            .from = "amplitude_mv = 5",
            .to = "amplitude = 5",
            .says = "line 16: [ced1401.test_pulse] has no key 'amplitude' (it is given 5) (did you mean 'amplitude_mv'?); it can be: 'amplitude_mv', 'period_ms', 'dac', 'command_mv_per_v', 'current', 'command', 'average', 'edge_offset'" ++ pulse_unused,
            .channels = 2,
        },
        .{ .from = "amplitude_mv = 5", .to = "amplitude_mv = \"5\"", .says = "line 16: [ced1401.test_pulse]: amplitude_mv = \"5\": amplitude_mv takes a number, and this is a text in quotes" ++ pulse_unused, .channels = 2 },
        .{ .from = "amplitude_mv = 5", .to = "amplitude_mv = 500", .says = "line 16: [ced1401.test_pulse]: amplitude_mv = 500 is not a step of up to 200 mV, either sign" ++ pulse_unused, .channels = 2 },
        .{ .from = "current = \"Im1\"", .to = "current = \"Im\"", .says = "line 18: [ced1401.test_pulse]: current = \"Im\" is not the name of a channel (did you mean \"Im1\"?); it can be: \"Im1\", \"Vcmd1\"" ++ pulse_unused, .channels = 2 },
        .{ .from = "amplitude_mv = 5", .to = "amplitude_mv = 7", .says = "the test pulse needs 350.0 mV at the DAC, and dac_limit_mv in [ced1401] is 300" ++ pulse_unused, .channels = 2 },
        // The source: the name it resembles is said and not taken.
        .{
            .from = "source = \"ced1401\"",
            .to = "source = \"ced1402\"",
            .says = "line 1: source = \"ced1402\" is not a source (did you mean \"ced1401\"?); it can be: \"board\", \"ced1401\". Not acted on: which hardware is used is never guessed. The key is not in force: dimna acquires from the board, as if the line were not there, unless --source says otherwise",
            .channels = 2,
            .is_1401 = false,
        },
        .{
            .from = "source = \"ced1401\"",
            .to = "source = 1401",
            .says = "line 1: source = 1401 is not a source; it can be: \"board\", \"ced1401\". Not acted on: which hardware is used is never guessed. The key is not in force: dimna acquires from the board, as if the line were not there, unless --source says otherwise",
            .channels = 2,
            .is_1401 = false,
        },
    };
    for (cases) |c| {
        const text = try std.mem.replaceOwned(u8, arena, good, c.from, c.to);
        try std.testing.expect(!std.mem.eql(u8, text, good));
        report_mod.report = .{};
        const a = try parseArgs(&.{"dimna"}, try dimna.toml.parse(arena, text, null));
        std.testing.expectEqual(1, report_mod.report.count) catch |e| {
            std.debug.print("for: {s}\nfirst: {s}\n", .{ c.to, report_mod.report.first() });
            return e;
        };
        try std.testing.expectEqualStrings(c.says, report_mod.report.first());
        try std.testing.expectEqual(c.is_1401, a.source == .ced1401);
        try std.testing.expectEqual(c.channels, a.ced.num_channels);
        // Never an output, except where the mistake is in `source` alone (the tables are
        // as written, and the 1401 is not what is acquired from).
        if (c.is_1401) {
            try std.testing.expectEqual(0, a.ced.dac_limit_mv);
            try std.testing.expect(a.ced.test_pulse == null);
        }
        // The same with the 1401 asked for on the command line.
        const asked = try parseArgs(&.{ "dimna", "--sim", "ced" }, try dimna.toml.parse(arena, text, null));
        try std.testing.expect(asked.source == .ced1401);
        if (c.is_1401) try std.testing.expect(asked.ced.dac_limit_mv == 0 and asked.ced.test_pulse == null);
    }
    // Two mistakes, in the source and in the pulse: both said, neither guessed.
    report_mod.report = .{};
    const both = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, good, "\"ced1401\"", "\"ced1402\""), "amplitude_mv", "amplitud_mv");
    const a = try parseArgs(&.{ "dimna", "--source", "ced1401" }, try dimna.toml.parse(arena, both, null));
    try std.testing.expectEqual(2, report_mod.report.count);
    try std.testing.expect(a.source == .ced1401 and a.ced.num_channels == 2 and a.ced.dac_limit_mv == 0 and a.ced.test_pulse == null);
}
