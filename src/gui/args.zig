//! The command line and the top-level keys of the config file.

const std = @import("std");
const builtin = @import("builtin");
const dimna = @import("dimna");
const gpu_mod = @import("gpu.zig");
const audio_out = @import("audio_out.zig");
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

/// Applies the config file's top-level keys to `a`. (`[[panel]]` tables are read later.)
pub fn applyConfig(a: *Args, doc: dimna.toml.Document) void {
    a.doc = doc;
    for (doc.entries) |e| {
        if (e.table.len != 0) {
            if (!std.mem.eql(u8, e.table, "panel") and !std.mem.eql(u8, e.table, "board") and
                !std.mem.eql(u8, e.table, "ttl") and !std.mem.eql(u8, e.table, "probe") and
                !std.mem.eql(u8, e.table, "notes") and !std.mem.eql(u8, e.table, dimna.ced_config.table) and
                !std.mem.eql(u8, e.table, dimna.ced_config.channel_table) and !std.mem.eql(u8, e.table, dimna.ced_config.pulse_table)) log.warn("config line {d}: unknown table [{s}]", .{ e.line, e.table });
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
            } else log.warn("config line {d}: audio_period {d} is not a power of two from 16 to 1024 frames; ignored", .{ e.line, n });
        } else if (std.mem.eql(u8, e.key, "volume_db") and e.value == .number) {
            a.volume_db = std.math.clamp(e.value.number, -60, 12);
        } else if (std.mem.eql(u8, e.key, "record_dir") and e.value == .string) {
            a.record_dir = e.value.string;
        } else if (std.mem.eql(u8, e.key, "control") and e.value == .boolean) {
            a.control = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "source") and e.value == .string) {
            // "ced1401" or "board"; anything else is refused with the [ced1401] tables
            // (ced_config.zig). The command line's --source and --sim go over it.
            if (std.mem.eql(u8, e.value.string, "ced1401")) a.source = .ced1401;
        } else if (std.mem.eql(u8, e.key, "mode")) {
            // Read with the panels.
        } else if (std.mem.eql(u8, e.key, "trace_reach") and e.value == .number) {
            if (e.value.number >= 0.5 and e.value.number <= 64) {
                a.trace_reach = @floatCast(e.value.number);
            } else log.warn("config line {d}: trace_reach {d} is not from 0.5 to 64 rows; ignored", .{ e.line, e.value.number });
        } else if (std.mem.eql(u8, e.key, "scheme_image") and e.value == .string) {
            a.scheme_image = e.value.string;
        } else if (std.mem.eql(u8, e.key, "scheme_invent") and e.value == .boolean) {
            a.scheme_invent = e.value.boolean;
        } else if (std.mem.eql(u8, e.key, "tearing") and e.value == .boolean) {
            a.tearing = e.value.boolean;
            // Windows has one present mode for each (`windowsModes`).
            if (a.tearing) a.present = .immediate else if (builtin.os.tag == .windows) a.present = .fifo;
        } else log.warn("config line {d}: unknown key '{s}' or wrong type", .{ e.line, e.key });
    }
}

pub fn parseArgs(args: []const [:0]const u8, doc: dimna.toml.Document) !Args {
    var a: Args = .{};
    applyConfig(&a, doc);
    // The [board] table; command-line options below win over it.
    var board_diag: dimna.board_config.Diagnostics = .{};
    dimna.board_config.read(doc, &a.settings, &board_diag) catch {
        log.err("config: {s}", .{board_diag.message()});
        return error.BadArgs;
    };
    var ced_diag: dimna.ced_config.Diagnostics = .{};
    a.ced = dimna.ced_config.read(doc, &ced_diag) catch {
        log.err("config: {s}", .{ced_diag.message()});
        return error.BadArgs;
    };
    var probe_diag: dimna.probe.Diagnostics = .{};
    a.probes = dimna.probe.read(doc, &probe_diag) catch {
        log.err("config: {s}", .{probe_diag.message()});
        return error.BadArgs;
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
