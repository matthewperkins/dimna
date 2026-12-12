//! dimna: the GUI's main thread. It owns the neural display (a Wayland window drawn with
//! Vulkan, fullscreen on its own monitor in normal use) and runs the one loop that moves
//! samples from the acquisition ring into the GPU's history, takes input, and draws.
//!
//! Other threads, each started here and each fed by a lock-free snapshot or queue:
//!   acquisition (acquisition.zig)   board or simulator -> ring
//!   recorder (record.zig)           ring -> files; started and stopped from the control window
//!   control window (control.zig)    status and settings with buttons
//!   spike tiles (tiles.zig)         a third window
//!   audio (audio_out.zig)           the spike monitor
//! The display reads the ring with a lossy reader, so it can never hold acquisition or the
//! recorder back.
//!
//! What the loop does each turn is in `runDisplay` below, in order; the state each part keeps
//! between turns is in session.zig (recording, review, alarms, view file, board settings),
//! pacing.zig (when to draw, latency figures) and display.zig (panels, input, drawing).
//!
//! Options: args.zig (`dimna --help`). Keys and the mouse: docs/display.md. The config
//! file ($XDG_CONFIG_HOME/dimna/config.toml; command-line options win) and `[[panel]]`
//! tables: args.zig and src/panels.zig. How frames are paced and what latency was
//! measured: docs/latency.md. Scripted input for tests (--script): script.zig.

const std = @import("std");
const builtin = @import("builtin");
const dimna = @import("dimna");
const window_mod = @import("window.zig");
const Window = window_mod.Window;
const gpu_mod = @import("gpu.zig");
const Gpu = gpu_mod.Gpu;

/// Sums and maxima, over a second, of how long the parts of a frame took (ns): laying it
/// out, then `Gpu.stage_ns`, then the card's own time.
const FrameParts = struct {
    sum: [7]u64 = @splat(0),
    most: [7]u64 = @splat(0),
    n: u32 = 0,

    fn add(self: *FrameParts, k: usize, ns: u64) void {
        self.sum[k] += ns;
        self.most[k] = @max(self.most[k], ns);
    }
    fn avg(self: *const FrameParts, k: usize) f64 {
        return @as(f64, @floatFromInt(self.sum[k])) / @as(f64, @floatFromInt(@max(self.n, 1))) / 1e6;
    }
    fn max(self: *const FrameParts, k: usize) f64 {
        return @as(f64, @floatFromInt(self.most[k])) / 1e6;
    }
};
const font = @import("font.zig");
const fontfind = @import("fontfind.zig");
const format = @import("format.zig");
const i18n = @import("i18n.zig");
const shape = @import("shape.zig");
const fmtSpan = format.fmtSpan;
const fmtScale = format.fmtScale;
const control = @import("control.zig");
const audio_out = @import("audio_out.zig");
const audio_alsa = @import("audio_alsa.zig");
const notes_mod = @import("notes.zig");
const patch_mod = @import("patch.zig");
const tiles_mod = @import("tiles.zig");
const Status = display_mod.Status;
const Io = std.Io;
const log = std.log.scoped(.dimna);
const args_mod = @import("args.zig");
const scheme = @import("scheme.zig");
const theme = @import("theme.zig");
const Args = args_mod.Args;
const parseArgs = args_mod.parseArgs;
const runScript = @import("script.zig").runScript;
const display_mod = @import("display.zig");
const Display = display_mod.Display;
const Text = display_mod.Text;
const ReviewView = display_mod.ReviewView;
const makeDisplay = display_mod.makeDisplay;
const refilterSamples = display_mod.refilterSamples;
const channelName = display_mod.channelName;
const max_draws = display_mod.max_draws;
const max_fills = display_mod.max_fills;
const files = @import("files.zig");
const start_win32 = @import("start_win32.zig");
const splash_mod = @import("splash.zig");
/// The splash as a window of the system's own, up before anything else and above every
/// window: Windows (splash_win32.zig) and the Mac app (a panel, appkit_shim.m). Elsewhere
/// these do nothing, and the splash is in the terminal or drawn over the display.
const splash_window = switch (builtin.os.tag) {
    .windows => @import("splash_win32.zig"),
    .macos => struct {
        const appkit = @import("window_appkit.zig");
        fn show(version: []const u8, line: []const u8) void {
            appkit.splashShow(@embedFile("dimna-icon.png"), version, line, splash_mod.seconds);
        }
        const ready = appkit.splashReady;
        const close = appkit.splashClose;
    },
    else => struct {
        fn show(_: []const u8, _: []const u8) void {}
        fn ready() void {}
        fn close() void {}
    },
};
/// The splash drawn over the display, where there is neither a window of the system's
/// for it nor a terminal: its line, set by `start`.
var display_splash_line: ?[]const u8 = null;
const config_template = @import("config_template.zig");
const renderViews = files.renderViews;
const writeAtomic = files.writeAtomic;
const session = @import("session.zig");
const Pacer = @import("pacing.zig").Pacer;
const Steady = @import("steady.zig").Steady;
const env_mod = @import("env.zig");
const Env = env_mod.Env;
const Pipeline = @import("pipeline.zig").Pipeline;
const tile_link = @import("tile_link.zig");

pub const std_options: std.Options = .{ .log_level = .info };

const Input = @import("window.zig").Input;
const panels_mod = dimna.panels;
const Panel = panels_mod.Panel;
/// RAM for the overview of a recording: about 2.3 hours at 72 history columns in full
/// detail; beyond that the finest levels' oldest parts are let go.
const overview_budget = 1_500_000_000;

const nowNs = dimna.clock.nowNs;

/// The C library's (std.c does not declare it): the variable is for a library dimna loads,
/// PipeWire's ALSA plugin, which reads the C library's environment.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

/// Set by SIGTERM, SIGINT or SIGHUP (a shutdown, Ctrl-C in the terminal, the terminal
/// closed): the loop then ends as if quitting, so a recording in progress is closed
/// properly. Not asked about, unlike Ctrl+Q: whoever sends the signal has decided. The
/// handler is reset by its first signal, so a second one ends dimna at once.
var stop_signal: std.atomic.Value(std.posix.SIG) = .init(@fromBackingInt(@intCast(0)));

fn onStopSignal(sig: std.posix.SIG) callconv(.c) void {
    stop_signal.store(sig, .release);
}

/// Windows has no signals: Ctrl-C, Ctrl-Break and the console being closed set this
/// (`os.onInterrupt`), with the same effect. A logoff or a shutdown comes to the windows
/// instead, which report it as closed (window_win32.zig).
var stop_asked: std.atomic.Value(bool) = .init(false);

fn onInterrupt() void {
    stop_asked.store(true, .release);
}

fn catchStopSignals() void {
    if (builtin.os.tag == .windows) {
        dimna.os.onInterrupt(&onInterrupt);
        return;
    }
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.RESETHAND,
    };
    for ([_]std.posix.SIG{ .TERM, .INT, .HUP }) |sig| std.posix.sigaction(sig, &act, null);
}

pub fn main(init: std.process.Init) !u8 {
    // Windows: dimna.exe has no console of its own; where its log goes is settled first.
    start_win32.setUp(init.environ_map.get("LOCALAPPDATA"));
    // Started from a shortcut there, an error is said in a dialog: the log is in a file.
    const status = start(init) catch |e| {
        log.err("dimna stopped: {t}", .{e});
        splash_window.close();
        start_win32.stopped();
        return e;
    };
    // Before the dialog, which the splash would cover.
    splash_window.close();
    if (status != 0) start_win32.stopped();
    return status;
}

fn start(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    // Everything the environment can change, read once (see env.zig).
    const env = Env.read();
    // The config file, if there is one.
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    // Not a label: a path too long for the buffer is "", and the run starts without a
    // config, as if there were none, without saying why.
    const config_path = env_mod.configPath(
        &path_buf,
        builtin.os.tag,
        init.environ_map.get("XDG_CONFIG_HOME"),
        init.environ_map.get("HOME"),
        init.environ_map.get("APPDATA"),
    );
    const config_text: []const u8 = Io.Dir.cwd().readFileAlloc(io, config_path, init.arena.allocator(), .limited(1 << 16)) catch "";
    if (config_text.len > 0) log.info("config: {s}", .{config_path});
    // What is wrong in it is said with the file's name (config_report.zig), on the
    // terminal as it is found and over the display once there is one.
    dimna.config_report.report = .{ .path = config_path };
    var toml_diag: dimna.toml.Diagnostics = .{};
    // A line that cannot be read: what the rest of the file means is not known either
    // (a table's name may be the line at fault), so none of it is used.
    const doc = dimna.toml.parse(init.arena.allocator(), config_text, &toml_diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.Syntax => blk: {
            dimna.config_report.report.warn("line {d} cannot be read: {s}. The line is: {s}" ++ dimna.config_report.then ++ "The WHOLE file is not used: dimna starts with its defaults, as if there were no config, until that line is corrected", .{
                toml_diag.line, toml_diag.what(), toml_diag.text(),
            });
            break :blk dimna.toml.Document{ .entries = &.{} };
        },
    };
    var args = parseArgs(argv, doc) catch |e| return if (e == error.Help) 0 else 2;
    // PipeWire's quantum to match a period other than the default (audio_alsa.zig,
    // `pipewireLatency`). Here, before any thread is started and before the sound device is
    // opened: setting the environment is not safe once other threads may read it. Linux
    // only: PipeWire has no meaning on macOS.
    if (@import("builtin").os.tag == .linux and args.audio) {
        const existing = init.environ_map.get("PIPEWIRE_LATENCY");
        var latency_buf: [32]u8 = undefined;
        if (audio_alsa.pipewireLatency(&latency_buf, args.audio_period, existing)) |value| {
            if (setenv("PIPEWIRE_LATENCY", value.ptr, 0) == 0) {
                log.info("audio_period {d}: PIPEWIRE_LATENCY={s}", .{ args.audio_period, value });
            } else log.warn("audio_period {d}: could not set PIPEWIRE_LATENCY", .{args.audio_period});
        } else if (existing) |v| if (args.audio_period != audio_out.default_period)
            log.info("audio_period {d}: PIPEWIRE_LATENCY is set already ({s}); left as it is", .{ args.audio_period, v });
    }
    // The language of every text, before any window draws.
    i18n.current = i18n.pick(args.language, init.environ_map.get("LANG") orelse "");
    gpu_mod.trace_reach = args.trace_reach;
    // `--print-scheme`: derive and print the colours of an image, without a window or the board.
    if (args.print_scheme.len > 0) return scheme.printCommand(io, gpa, args.print_scheme, args.swatch, args.scheme_invent);
    // The splash now, before the graphics and the board, which take seconds. Where it
    // goes depends on how dimna was started:
    // - Windows: a window of its own, always;
    // - from a terminal (Linux, macOS): into that terminal, the icon in characters;
    // - the Mac app (no terminal): a panel of its own;
    // - Linux with no terminal (a desktop launcher): over the display, once it is there.
    if (splashWanted(&args)) {
        const line = splashLine(io, &env);
        if (builtin.os.tag == .windows) {
            splash_window.show(dimna.version, line);
        } else if (std.c.isatty(2) != 0) {
            terminalSplash(gpa, init.environ_map, line);
        } else if (builtin.os.tag == .macos) {
            splash_window.show(dimna.version, line);
        } else display_splash_line = line;
    }
    // No config file: one is written with every setting commented out, so that what can
    // be set is found in the file itself. Never over a file that is there.
    if (config_path.len > 0) {
        if (files.writeIfMissing(io, config_path, config_template.text)) |written| {
            if (written) log.info("no config file: wrote {s}, with every setting commented out", .{config_path});
        } else |e| log.warn("could not write a starting config file at {s}: {t}", .{ config_path, e });
    }
    // The view file sits beside the config.
    var views_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    // Not a label: too long a path is "", and the view file is not read, without saying why.
    const views_path = std.fmt.bufPrint(&views_path_buf, "{s}/views.toml", .{std.fs.path.dirname(config_path) orelse "."}) catch "";
    const views_text: []const u8 = Io.Dir.cwd().readFileAlloc(io, views_path, init.arena.allocator(), .limited(1 << 18)) catch "";
    if (views_text.len > 0) {
        if (dimna.toml.parse(init.arena.allocator(), views_text, &toml_diag)) |vd| {
            args.views_doc = vd;
        } else |_| log.warn("{s}: syntax error on line {d}; the view file is ignored", .{ views_path, toml_diag.line });
    }
    gpu_mod.trace_reach = args.trace_reach;
    // Everything else is the display's, run where this system's windowing wants it (on
    // Linux: here, on the main thread).
    return window_mod.run(runDisplay, .{ init, &env, &args, config_path, views_path });
}

/// The log is in a file and not on a terminal: started as the Mac app (its launcher sets
/// `DIMNA_APP` and writes ~/Library/Logs/dimna/dimna.log), or on Windows from the Start
/// menu, a shortcut or Explorer (start_win32.zig).
fn logIsFile() bool {
    return switch (builtin.os.tag) {
        .macos => std.c.getenv("DIMNA_APP") != null,
        .windows => start_win32.where == .file,
        else => false,
    };
}

extern "c" fn system(command: [*:0]const u8) c_int;

/// The next thing asked for by a press: in the patch display's second row or notes, if
/// there is one, else in the control window.
fn nextEdit(patch: ?*patch_mod.Patch, shared: *control.Shared) ?control.Edit {
    if (patch) |pt| if (pt.takeEdit()) |e| return e;
    return shared.pop();
}

/// Opens the log file in the system's viewer for it (the control window's button).
fn openLog() void {
    switch (builtin.os.tag) {
        .macos => _ = system("open \"$HOME/Library/Logs/dimna/dimna.log\""),
        .windows => start_win32.openLog(),
        else => {},
    }
}

/// No headstage is connected: the analogue inputs are acquired whatever the config says,
/// since there must be a channel of some kind. Said when that goes against the config.
fn forceAnalogueInputs(settings: *dimna.types.Settings) void {
    if (!settings.acquire_adc) log.warn("the analogue inputs are not asked for (adc in the config's [board] table, or --adc), but no headstage is connected and there must be a channel to acquire: they are on for this run, and in its recordings. With a headstage connected the config holds again", .{});
    settings.acquire_adc = true;
}

/// The splash is shown: asked for (the default), and not in a run with an end set or a
/// script (tests, measurements).
fn splashWanted(args: *const Args) bool {
    return args.splash and args.seconds == 0 and args.script.len == 0;
}

/// The splash's line for this start, and the count of starts moved on by one. The count
/// is kept beside the notes log; without it, the first line every time.
fn splashLine(io: Io, env: *const Env) []const u8 {
    var count: u64 = 0;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (splash_mod.countPath(&path_buf, env.home, env.state_home)) |path| {
        var number_buf: [24]u8 = undefined;
        if (Io.Dir.cwd().readFile(io, path, &number_buf)) |text| count = splash_mod.parseCount(text) else |_| {}
        // The folder is the notes log's, which may not have been made yet.
        if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch {};
        const next = std.fmt.bufPrint(&number_buf, "{d}\n", .{count +% 1}) catch "";
        files.writeAtomic(io, path, next) catch |e| log.info("the splash's count of starts could not be written to {s} ({t}); the same line next time", .{ path, e });
    }
    return splash_mod.line(count);
}

/// The splash in the terminal dimna was started from: the version, the line and the icon
/// in characters, tinted where the terminal has colours (splash.zig, `writeArt`). Above
/// the log, which follows it there.
fn terminalSplash(gpa: std.mem.Allocator, environ: *const std.process.Environ.Map, line: []const u8) void {
    const img = scheme.decode(@embedFile("dimna-icon.png")) catch return;
    defer img.deinit();
    const buf = gpa.alloc(u8, 96 * 1024) catch return;
    defer gpa.free(buf);
    var out: Io.Writer = .fixed(buf);
    var title_buf: [48]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "dimna {s}", .{dimna.version}) catch "dimna";
    const mode = splash_mod.termColour(environ.get("NO_COLOR"), environ.get("COLORTERM"), environ.get("TERM"));
    splash_mod.writeArt(&out, img.rgb, img.w, img.h, mode, title, line) catch return;
    std.debug.print("{s}", .{out.buffered()});
}

/// No board could be opened. Started with no terminal (the Mac app, whose launcher sets
/// `DIMNA_APP`; on Windows a shortcut or Explorer, `start_win32.where`), the reason is only
/// in a log file: dimna says so in a dialog and offers its simulator, so that a
/// double-click without a board does not look like an app that fails to start. True: run
/// the simulator instead. Anywhere else: false (the caller has logged the error).
fn simulateInstead(err: anyerror) bool {
    var buf: [700]u8 = undefined;
    const simulate = switch (builtin.os.tag) {
        .macos => blk: {
            if (std.c.getenv("DIMNA_APP") == null) return false;
            const text = std.fmt.bufPrintSentinel(&buf,
                \\dimna could not open an Open Ephys acquisition board ({t}).
                \\
                \\Connect the board's USB 3 cable and its power, and close any other program that is using it; then open dimna again.
                \\
                \\Or run the simulator, to try dimna with two simulated headstages and no board. The log is in ~/Library/Logs/dimna/dimna.log.
            , .{err}, 0) catch return false;
            break :blk window_mod.alert("No acquisition board found", text, "Run the Simulator", "Quit");
        },
        .windows => blk: {
            const text = std.fmt.bufPrint(&buf,
                \\dimna could not open an Open Ephys acquisition board ({t}).
                \\
                \\Connect the board's USB 3 cable and its power, and close any other program that is using it; then start dimna again. The board also needs the FTDI D3XX driver that the Open Ephys GUI's installer sets up.
                \\
                \\Run the simulator instead, to try dimna with two simulated headstages and no board?
                \\
                \\The log is in {s}.
            , .{ err, start_win32.log_path }) catch return false;
            // The splash is above every window, and would cover the dialog.
            splash_window.close();
            break :blk start_win32.alert("No acquisition board found", text, true);
        },
        else => return false,
    };
    if (simulate) log.info("no board: the simulator was chosen instead", .{});
    return simulate;
}

/// The display's work and its exit status: what has to be settled before any window draws
/// (the language, the colour scheme), the source, the display's window, the pipeline and
/// the other windows' threads, the loop, and the teardown in the reverse order. `main`
/// has read the environment, the config, the arguments and the view file.
fn runDisplay(init: std.process.Init, env: *const Env, args: *const Args, config_path: []const u8, views_path: []const u8) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    // The colour scheme, if the config names an image. Before any window or thread draws;
    // any failure is a warning and the built-in colours stay. Either way a banner says so
    // over the display for its first seconds, and where to change it.
    // The language: one this machine cannot show (no font with its script, or for Persian
    // no shaping libraries) falls back to English, and a banner says what to install.
    var language_notice: display_mod.Notice = .{};
    if (i18n.needs(i18n.current)) |n| {
        const has_shaping = !n.shaping or shape.libs() != null;
        if (i18n.missing(i18n.current, fontfind.anyFontHas(n.sample), has_shaping)) |what| {
            log.warn("language {s}: {s} needs {s}; showing English", .{ @tagName(i18n.current), n.name, what });
            i18n.current = .en;
            var where_buf: [std.fs.max_path_bytes]u8 = undefined;
            language_notice.say(.notice_language_missing, .{ .language = n.name, .what = what }, .notice_language_where, .{ .where = files.tildePath(&where_buf, config_path, env.home) });
        }
    }
    // Sentences of a language read right to left are laid out right to left, in every
    // window's font (set before any font is made; the control window mirrors itself).
    shape.start_rtl = i18n.rightToLeft(i18n.current);
    var scheme_notice: display_mod.Notice = .{};
    if (args.scheme_image.len > 0) {
        var spath_buf: [std.fs.max_path_bytes]u8 = undefined;
        var sdiag: scheme.Diagnostics = .{};
        var where_buf: [std.fs.max_path_bytes]u8 = undefined;
        const where = files.tildePath(&where_buf, config_path, env.home);
        if (scheme.resolvePath(&spath_buf, args.scheme_image, env.home, std.fs.path.dirname(config_path) orelse ".")) |spath| {
            if (scheme.loadFile(io, gpa, spath, args.scheme_invent, &sdiag)) |r| {
                theme.apply(r.scheme);
                log.info("colour scheme from {s}", .{spath});
                scheme_notice.say(.notice_colours_from, .{ .name = std.fs.path.basename(spath) }, .notice_colours_change, .{ .where = where });
            } else {
                log.warn("{s}; using the built-in colours", .{sdiag.message()});
                scheme_notice.say(.notice_colours_failed, .{ .reason = sdiag.message() }, .notice_colours_where, .{ .where = where });
            }
        } else log.warn("scheme image '{s}': the path is too long; using the built-in colours", .{args.scheme_image});
    } else if (builtin.os.tag == .macos or builtin.os.tag == .windows) {
        // On macOS and Windows, with no image named: the colours of dimna's icon (a
        // picture built into the program), which is what the owner's Linux rig names as
        // its `scheme_image`, so the three look alike. No banner: nothing was asked for.
        if (scheme.decode(@embedFile("dimna-icon.png"))) |img| {
            defer img.deinit();
            if (scheme.derivePixels(img.rgb, img.w, img.h, 4, args.scheme_invent)) |r| {
                theme.apply(r.scheme);
                log.info("colour scheme from dimna's icon (the default on macOS and Windows; scheme_image in the config file changes it)", .{});
            }
        } else |_| {}
    }

    // ---- the source: simulator or board ----
    var board: ?dimna.board.Board = null;
    defer if (board) |*b| b.close();
    var sim: ?dimna.sim.Sim = null;
    defer if (sim) |*sm| sm.deinit();
    // A CED 1401 (`--source ced1401`), or its simulation (`--sim ced`): its channels, rate
    // and clock are the config's `[ced1401]` tables; nothing of it is set from the windows.
    var ced: ?dimna.ced_source.CedSource = null;
    defer if (ced) |*c| {
        // Left as it should be: nothing sampling or playing, DAC 0 at 0 V (seen through
        // the input that reads it), no error.
        c.stop() catch |e| log.err("stopping the 1401 failed: {t}", .{e});
        if (c.test_pulse_on) {
            const input = c.inputs[c.command_index];
            if (c.readInputMv(input)) |mv| {
                log.info("1401: DAC 0 after the run, as ADC input {d} reads it: {d:.2} mV", .{ input, mv });
                if (@abs(mv) >= 10) log.err("DAC 0 was not left at 0 V", .{});
            } else |e| log.err("ADC input {d} could not be read after the run: {t}", .{ input, e });
        }
        cedState(c, "after the run");
        c.close();
    };
    var ced_dir_buf: [600]u8 = undefined;
    if (args.source == .ced1401) {
        ced = .{
            .gpa = gpa,
            .io = io,
            .config = args.ced,
            .backend = if (args.sim_ced != null) .fake else .device,
            .command_dir = args.ced.commandDir(&ced_dir_buf, init.environ_map.get("HOME")),
            // With a test pulse in the config the display is the patch display. The pulse
            // is off until it is switched on there: zeros play, in step with the sampling.
            .test_pulse_on = args.ced.test_pulse != null,
            .interactive = true,
        };
        const c = &ced.?;
        // For tests: what the simulated headstage has on it.
        if (init.environ_map.get("DIMNA_TEST_CED_CELL")) |v| {
            if (std.meta.stringToEnum(dimna.ced_source.CedSource.Stage, v)) |stage| c.fake_stage.store(stage, .monotonic);
        }
        c.open() catch |e| {
            log.err("could not open the 1401: {t}. {s}", .{ e, dimna.ced_source.advice(e) });
            ced = null;
            return 1;
        };
        log.info("{s}CED {s}: {d} channel(s) at {d:.4} Hz each (asked for {d}), clock {t} / {d} / {d}", .{
            if (args.sim_ced != null) "simulated " else "", c.modelName(),  c.nch,         c.sampleRate(),
            args.ced.sample_rate,                           args.ced.clock, c.divider.pre, c.divider.cnt,
        });
        cedState(c, "before the run");
        if (c.test_pulse_on) log.info("test pulse: off until it is switched on; then {d:.3} mV at the cell ({d:.1} mV on DAC 0, limit {d} mV), {d} samples a period, in a stretch of {d} samples that plays from the start", .{
            c.pulse_dac_mv / 1000 * args.ced.test_pulse.?.command_mv_per_v, c.pulse_dac_mv, args.ced.dac_limit_mv, c.wave_len, c.region_len,
        });
    }
    // The simulated headstages: those asked for, or, when dimna was started as the Mac app
    // and no board answered, the two the user chose to try it with (`simulateInstead`).
    var sim_spec: []const usize = args.sim[0..args.num_sim];
    // What the source is set to. With no headstage connected the analogue inputs are
    // acquired whatever the config says, so that there is something to show and record.
    var settings = args.settings;
    if (ced == null and sim_spec.len == 0 and !args.sim_none) {
        var dirbuf: [std.fs.max_path_bytes:0]u8 = undefined;
        const driver = args.driver orelse dimna.board.Driver.pick();
        const driver_dir: ?[]const u8 = if (driver == .d3xx) dimna.oni.configureDriverSearch(io, init.environ_map, &dirbuf) else null;
        // Windows has no such call: the ring is locked by itself there, and says so if it cannot.
        if (!dimna.acquisition.lockMemory() and builtin.os.tag != .windows) log.warn("mlockall failed; pages may be swapped out", .{});
        if (dimna.board.Board.open(io, driver)) |b| {
            board = b;
            if (b.layout().num_headstages == 0) forceAnalogueInputs(&settings);
            try board.?.applySettings(settings);
        } else |e| {
            log.err("could not open the board: {t} (liboni: {s})", .{ e, dimna.oni.errorStr(dimna.oni.lastError()) });
            var hint: [1024]u8 = undefined;
            if (e == error.DriverNotFound and driver == .d3xx) log.err("{s}", .{dimna.oni.driverNotFoundText(&hint, driver_dir, builtin.os.tag)});
            if (!simulateInstead(e)) return 1;
            sim_spec = &.{ 32, 16 };
        }
    }
    const source: dimna.source.Source = if (ced) |*c| .{ .ced = c } else if (board) |*b| .{ .board = b } else blk: {
        sim = try dimna.sim.Sim.init(gpa, io, sim_spec);
        if (sim_spec.len == 0) forceAnalogueInputs(&settings);
        try sim.?.applySettings(settings);
        if (args.sim_hum) |hum| {
            sim.?.hum_hz = hum.hz;
            sim.?.hum_uv = hum.uv;
        }
        sim.?.stall_at_s = env.sim_stall_at;
        sim.?.stall_s = env.sim_stall_s;
        sim.?.fail_at_s = env.sim_fail_at;
        sim.?.fail_times = env.sim_fail_times;
        log.info("simulated board: {d} headstages, {d} units", .{ sim_spec.len, sim.?.units.len });
        break :blk .{ .sim = &sim.? };
    };
    var health: dimna.types.Health = .{};
    // What of the loss counters the user has acknowledged (the alarm shows the rest).
    var alarms: session.Alarms = .{};
    // How long until the recording's disk is full (looked at every 5 s while recording).
    var disk: dimna.disk.DiskWatch = .{ .reserve = dimna.disk.reserveFrom(env.disk_reserve_gb, sim != null or args.sim_ced != null) };
    // While not recording: the free space where recordings go, and how long it would last.
    var idle_disk: ?dimna.disk.Left = null;
    var idle_disk_next_s: f64 = 0;

    // ---- window and renderer ----
    var win: Window = undefined;
    var app_id_buf: [64:0]u8 = @splat(0);
    const app_id = std.fmt.bufPrintSentinel(&app_id_buf, "{s}", .{env.app_id}, 0) catch "dimna";
    try win.init("dimna", app_id, env.key_debug);
    defer win.deinit();
    const fullscreen = args.monitor.len > 0;
    // The camera housing's cut-out in a Mac laptop's screen, which a fullscreen window covers.
    var top_cut: ?[3]f32 = null;
    if (fullscreen) {
        if (win.fullscreenOn(args.monitor)) {
            log.info("fullscreen on {s}", .{args.monitor});
            if (builtin.os.tag == .macos) top_cut = win.topCut();
            if (top_cut) |cut| log.info("the screen's cut-out: {d:.0} to {d:.0} px, {d:.0} px deep; titles keep clear of it", .{ cut[0], cut[1], cut[2] });
        } else {
            log.err("no monitor named '{s}'; there are:", .{args.monitor});
            var i: usize = 0;
            while (win.monitorName(i)) |name| : (i += 1) log.err("  {s}", .{name});
            return 2;
        }
    }
    _ = win.declareLowLatency();
    if (args.tearing and !win.preferTearing()) log.warn("the compositor has no tearing control; frames will wait for the refresh", .{});
    var gpu = try Gpu.init(gpa, win.gpuTarget(), args.present, null);
    defer gpu.deinit();
    var notes = notes_mod.Notes.init(args.doc, env.home, env.state_home);
    defer notes.deinit();

    // ---- the pipeline: ring, acquisition, feed, panels, history, audio and tiles ----
    // Everything that depends on the shape of the data, made here and again at each
    // restart by the same code (see pipeline.zig).
    var audio_shared: audio_out.Shared = .{};
    var tiles_shared: tiles_mod.Shared = .{};
    // The tile window's view (port shown, tile ranges): from the view file at first, then
    // as the tile window reports it; saved with the panels by "Save view".
    var tile_view = dimna.tile_view.TileView.read(args.views_doc);
    tiles_shared.initial_view = tile_view;
    var tile_report_seen: u32 = 0;
    // The amplifier (multiclamp_poll.zig): read on a thread of its own from now until
    // dimna ends, if the config has a [multiclamp] table. Nothing is ever sent to it
    // but questions. `DIMNA_TEST_MULTICLAMP=fake` reads an imitated one.
    var amp_fake: ?dimna.multiclamp_fake.FakeAmp = if (init.environ_map.get("DIMNA_TEST_MULTICLAMP")) |v| dimna.multiclamp_fake.FakeAmp.fromEnv(v) else null;
    var amp_poller: ?dimna.multiclamp_poll.Poller = if (args.multiclamp) |cfg| .init(cfg) else null;
    defer if (amp_poller) |*p| p.stop();
    var amp_snap: dimna.multiclamp_poll.Snapshot = .{};
    var amp_seen: u32 = 0;
    var amp_warned: dimna.multiclamp_poll.WarnOnce = .{};
    const amp_expect: dimna.multiclamp_poll.Expect = if (args.multiclamp) |*cfg| .from(cfg, &args.ced) else .{};
    // The two scales taken from the amplifier while it answers (the current channel's
    // pA per volt, the command's mV per volt): the config's until it first answers,
    // and the last it said whenever it does not.
    var amp_scales: dimna.multiclamp_poll.Scales = .fromConfig(&amp_expect);
    // A script may press the Amplifier section's Apply only with the imitated amplifier,
    // or in a run started for the rig's check.
    const amp_script_ok = amp_fake != null or std.mem.eql(u8, init.environ_map.get("DIMNA_RIG_CHECK_MULTICLAMP_SET") orelse "", "1");
    if (amp_poller) |*p| {
        if (amp_fake) |*f| {
            p.opener = f.opener();
            log.info("the amplifier is an imitated one (DIMNA_TEST_MULTICLAMP)", .{});
        }
        p.start() catch |e| {
            log.err("the amplifier's reader could not be started: {t}; dimna runs without the amplifier", .{e});
            amp_poller = null;
        };
    }
    // The Master-8 (master8_poll.zig): on a thread of its own from now until dimna ends,
    // if the config has a [master8] table. On connecting it is sent read-backs only; a
    // channel is set only at Apply in the patch display's Master-8 section.
    // `DIMNA_TEST_MASTER8=fake` reads a fake one.
    var stim_fake: ?dimna.master8_fake.FakeBox = if (init.environ_map.get("DIMNA_TEST_MASTER8")) |v| dimna.master8_fake.FakeBox.fromEnv(v) else null;
    defer if (stim_fake) |*f| f.deinit();
    var stim_poller: ?dimna.master8_poll.Poller = if (args.master8) |cfg| .init(cfg) else null;
    defer if (stim_poller) |*p| p.stop();
    var stim_snap: dimna.master8_poll.Snapshot = .{};
    var stim_seen: u32 = 0;
    // A script may press the section's Apply only with the fake box, or in a run started
    // for the rig's check.
    const stim_script_ok = stim_fake != null or std.mem.eql(u8, init.environ_map.get("DIMNA_RIG_CHECK_MASTER8_SET") orelse "", "1");
    if (stim_poller) |*p| {
        if (stim_fake) |*f| {
            p.opener = f.opener();
            log.info("the Master-8 is a fake one (DIMNA_TEST_MASTER8)", .{});
        }
        p.start() catch |e| {
            log.err("the Master-8's reader could not be started: {t}; dimna runs without it", .{e});
            stim_poller = null;
        };
    }
    var pl: Pipeline = .{
        .gpa = gpa,
        .io = io,
        .amp_events = if (amp_poller) |*p| &p.changes else null,
        .stim_events = if (stim_poller) |*p| &p.changes else null,
        .source = source,
        .args = args,
        .env = env,
        .gpu = &gpu,
        .health = &health,
        .audio_shared = &audio_shared,
        .tiles_shared = &tiles_shared,
    };
    // The detection thresholds: from the view file; the display keeps them from then on
    // (and across a restart).
    try pl.init(dimna.thresholds.Thresholds.read(args.views_doc));
    // Stops acquisition, the audio monitor and the tiles, then frees the ring. It runs
    // after the recording below is closed, which reads the ring to its end.
    defer pl.deinit();
    log.info("{d} channels ({d} electrode) at {d} Hz", .{ pl.nch, pl.layout.num_electrodes, pl.fs });
    // The parts the loop uses all the time. They stay at these addresses across a restart;
    // their contents, and pl.fs, pl.nch and pl.bs, change.
    const display = &pl.display;
    // The patch display, for a 1401 with a test pulse (patch.zig).
    var protocol_status: dimna.protocol.Status = .{};
    var protocol_status_seen: u32 = 0;
    var patch: ?patch_mod.Patch = null;
    defer if (patch) |*p| p.deinit();
    if (ced) |*c| if (c.test_pulse_on) {
        const tp = &args.ced.test_pulse.?;
        var title_buf: [96]u8 = undefined;
        var rate_buf: [24]u8 = undefined;
        // The protocols folder: read, never made or written.
        var protocol_dir_buf: [600]u8 = undefined;
        patch = try patch_mod.Patch.init(gpa, .{
            .protocol_dir = args.ced.protocolDir(&protocol_dir_buf, env.home) orelse "",
            .io = io,
            .sample_rate = pl.fs,
            .channels = pl.nch,
            .current_index = c.current_index,
            .command_index = c.command_index,
            .pa_per_count = pl.layout.adc_v_per_bit * dimna.ced_config.paPerVolt(&args.ced.channels[c.current_index]).?,
            .mv_per_count = pl.layout.adc_v_per_bit * tp.command_mv_per_v,
            .adc_v_per_bit = pl.layout.adc_v_per_bit,
            .command_mv_per_v = tp.command_mv_per_v,
            .dac_limit_mv = args.ced.dac_limit_mv,
            .amplitude_mv = tp.amplitude_mv,
            .period_ms = @as(f64, @floatFromInt(c.wave_len)) / pl.fs * 1000,
            .average = tp.average,
            .edge_offset = tp.edge_offset,
            .region_samples = c.region_len,
            .current_name = tp.current.get(),
            .command_name = tp.command.get(),
            // The first row names what this run really acquires from: the 1401 as it
            // was identified, and its rate. Instruments dimna comes to talk to are
            // appended with `addInstrument`; today there is none.
            .title = format.fmt(&title_buf, "{s}{s} {s}", .{ if (c.backend == .fake) "simulated CED " else "", c.modelName(), patch_mod.fmtRate(&rate_buf, pl.fs) }),
        });
        patch.?.log_windows = init.environ_map.get("DIMNA_PATCH_LOG") != null;
        pl.patch = &patch.?;
        display.patch = &patch.?;
    };
    // The splash over the display (where `start` chose that): the icon, the version and
    // the line, for the first seconds or until a key or a click.
    var splash: display_mod.Splash = .{};
    var splash_until_ns: i128 = 0;
    var splash_runs: []splash_mod.Run = &.{};
    defer gpa.free(splash_runs);
    if (display_splash_line) |line| show: {
        const img = scheme.decode(@embedFile("dimna-icon.png")) catch break :show;
        defer img.deinit();
        splash_runs = splash_mod.iconRuns(gpa, img.rgb, img.w, img.h, display_mod.Splash.backing) catch break :show;
        splash = .{ .runs = splash_runs, .icon_w = @intCast(img.w), .icon_h = @intCast(img.h), .line = line };
        splash_until_ns = nowNs() + splash_mod.seconds * std.time.ns_per_s;
    }
    // No headstage: said over the display, with how to bring one in.
    var headstage_notice: display_mod.Notice = .{};
    if (pl.layout.num_headstages == 0 and pl.layout.source_kind == .open_ephys) {
        log.warn("no headstage is connected: showing the analogue and TTL inputs. After plugging one in, \"Look for headstages\" in the control window's Board section looks at the ports again", .{});
        headstage_notice.set(
            "No headstage is connected: these are the board's analogue and TTL inputs.",
            .{},
            "After plugging one in: \"Look for headstages\" in the control window's Board section, or start dimna again.",
            .{},
        );
    }
    // Panels of the config left out (an unplugged headstage): said over the display too,
    // or it looks as if the config had been misread. In English only, as the log is.
    var panels_notice: display_mod.Notice = .{};
    if (display.skipped_len > 0) panels_notice.set(
        "Not shown: panel {s}: no such headstage or channels in this run",
        .{display.skipped_buf[0..display.skipped_len]},
        "the config: {s}",
        .{config_path},
    );
    // The config's panels refused (a key that does not fit what is connected): the
    // default layout is what shows, and it is said here as well as on the terminal.
    if (display.refused_len > 0) panels_notice.set(
        "The config's panels are not shown: {s}",
        .{display.refused_buf[0..display.refused_len]},
        "This is the default layout. Correct or remove that table in {s}",
        .{config_path},
    );
    // What is wrong in the config: the first of it over the display, in whole, with how
    // many more there are on the terminal. (Panels refused and nothing else: the notice
    // above says it.)
    var config_notice: display_mod.Notice = .{};
    if (!(dimna.config_report.report.count == 1 and display.refused_len > 0)) config_notice = display_mod.configNotice(&dimna.config_report.report);
    if (top_cut) |cut| display.top_cut = .{ .x0 = cut[0], .x1 = cut[1], .bottom = cut[2] };
    const layout = &pl.layout;
    const acq = &pl.acq;
    const ring = &pl.ring;
    const reader = &pl.reader;
    const blk = &pl.blk;
    const feed = &pl.feed;

    var draws: [max_draws]gpu_mod.PanelDraw = undefined;
    var fills: [max_fills]gpu_mod.Fill = undefined;
    var text: Text = .{};
    text.init(gpa, &gpu, args.*);
    defer text.deinit(gpa);
    // Glyphs the display's font draws on demand go to the GPU before the frame that uses them.
    if (text.vertices.len > 0) gpu.textFont(&text.font);
    var batch = text.batch();
    var status: Status = .{};

    try pl.run();

    // The control window, on its own thread (see control.zig).
    var shared: control.Shared = .{};
    var control_cfg: control.Config = .{ .gpa = gpa, .shared = &shared, .display_gpu = &gpu, .font_px = args.controlFontPx(), .env = env };
    // Which of its sections are open: from the view file, then as the control window
    // reports them; saved with the panels by "Save view".
    var control_view = dimna.control_view.ControlView.read(args.views_doc);
    control_cfg.view = control_view;
    var control_thread: ?std.Thread = null;
    if (args.control) {
        const n = @min(args.font.len, control_cfg.font_buf.len);
        @memcpy(control_cfg.font_buf[0..n], args.font[0..n]);
        control_thread = control.spawn(&control_cfg);
    }
    defer if (control_thread) |t| {
        shared.stop.store(true, .release);
        t.join();
    };
    var snap_dirty = true;
    var snap_target: usize = 0;

    // Recording: started and stopped from the control window.
    var recording: session.Recording = .{};
    recording.setRoot(args.record_dir, env.home);
    recording.fault = env.record_test;
    // However the loop ends, a recording in progress is closed properly.
    defer recording.deinit();
    var rec_published_ns: i128 = 0;
    // What "Save view" saves: the panels, the tile window's view, the thresholds and which
    // sections of the control window are open.
    // (Pointers that stay valid; what they point to changes.)
    const view: session.ViewFile.View = .{
        .set = &display.set,
        .tiles = &tile_view,
        .thresholds = &display.thresholds,
        .layout = layout,
        .control = &control_view,
    };
    var view_file = try session.ViewFile.init(gpa, view);
    defer view_file.deinit(gpa);
    var review: session.ReviewSession = .{};
    defer review.deinit();
    // The min/max pyramids of the recording in progress (overview.zig): what review draws
    // long stretches from. Filled from the rows the display makes, and from the file.
    var overview = try dimna.overview.Overview.init(gpa, io, layout, overview_budget);
    defer overview.deinit();
    var overview_turn_ns: i128 = 0;
    var overview_first: i64 = 0;
    var overview_end: i64 = 0;
    var tiles_published_ns: i128 = 0;

    // Board settings as the control window changes them, and the question on quitting.
    var board_ctl: session.BoardControl = .init(acq.requested, config_path);
    if (ced) |*c| board_ctl.status.device = .init(c.modelName(), c.backend == .fake, c.serial(), layout);

    var newest: i64 = 0;
    var newest_acquired_ns: i128 = 0;
    // `steady_scroll`: which sample a frame's right edge shows (steady.zig).
    var steady: Steady = .{ .fs = pl.fs };
    if (args.steady_scroll) log.info("steady scroll: the right edge follows the clock, a little behind the newest sample", .{});
    // When to draw, and how the frames landed (see pacing.zig).
    var pacer: Pacer = .init(args.margin_ms, args.free_ms, fullscreen, env.frame_debug);
    // With DIMNA_FRAME_DEBUG: where a frame's time goes, for the once-a-second log.
    var parts: FrameParts = .{};
    // Diagnostics only: time the GPU per frame (it delays presenting, see gpu.zig).
    gpu.wait_render = pacer.debug;
    var script_pos: usize = 0;
    var test_record_at = env.record_at;
    const t_start = nowNs();
    var next_report: i128 = t_start + std.time.ns_per_s;
    var title_buf: [160]u8 = undefined;

    // The board going quiet: since when acquisition (re)started, whether a quiet spell is
    // under way, and how many there were.
    var acq_since_ns: i128 = nowNs();
    var quiet = false;
    var quiet_spells: u64 = 0;
    // Asking to quit while recording with no control window: the notice, and until when a
    // second request quits.
    var quit_notice: display_mod.Notice = .{};
    var quit_confirm_until_ns: i128 = 0;
    // When acquisition ends on a read error: the recording in progress is closed with the
    // reason, the board is opened again as `reopen` says, and the recording goes on in a
    // new folder of the same session (docs/plans/reopen-after-read-error.md). If it cannot
    // be, the display runs on and the alarm says so.
    var reopen: dimna.reopen.Reopen = .init(.{}, nowNs());
    // The counts of the runs before the present one (a restart makes the ring and the
    // source's counters anew): what the alarms add to the present ones.
    var carried: session.Alarms.Counts = .{};
    catchStopSignals();
    // Windows: the loop's wakes must not wait behind other programs' threads.
    dimna.os.setThreadAboveOthers();
    while (!win.closed) {
        if (builtin.os.tag == .windows) {
            if (stop_asked.load(.acquire)) {
                log.info("interrupted (Ctrl-C, or the console closed): quitting{s}", .{if (recording.active()) "; the recording is closed first" else ""});
                break;
            }
        } else if (@backingInt(stop_signal.load(.acquire)) != 0) {
            log.info("signal {t}: quitting{s}", .{ stop_signal.load(.acquire), if (recording.active()) "; the recording is closed first" else "" });
            break;
        }
        // Wake for events, for new samples (every 2 ms), or when the frame is due.
        const wait_ms = pacer.waitMs(nowNs());
        try win.pump(wait_ms);

        // New samples into the GPU's history.
        while (reader.next(blk)) {
            if (blk.len == 0) continue;
            const rows = try feed.rows(blk.first_sample, blk.samples(), blk.ttl[0..blk.len]);
            gpu.writeSamples(blk.first_sample, rows);
            overview.add(blk.first_sample, rows, blk.ttl[0..blk.len]);
            display.feedBlock(blk.first_sample, blk.samples(), pl.nch, pl.fs, blk.ttl[0..blk.len]);
            newest = blk.first_sample + @as(i64, @intCast(blk.len));
            newest_acquired_ns = blk.acquired_ns;
        }
        // When the ring was last emptied: the board's silence is judged at this moment
        // (`session.Alarms.stalledSeconds`), not after whatever this turn does next.
        const drained_ns = nowNs();

        var input = win.takeInput();
        // The splash goes at a key or a click, which then does nothing else.
        if (splash_until_ns != 0 and nowNs() < splash_until_ns and
            (input.num_keys > 0 or input.clicks > 0 or input.right_clicks > 0 or input.middle_clicks > 0))
        {
            splash_until_ns = 0;
            input.num_keys = 0;
            input.clicks = 0;
            input.right_clicks = 0;
            input.middle_clicks = 0;
        }
        if (args.script.len > 0) runScript(args.script, &script_pos, @as(f64, @floatFromInt(nowNs() - t_start)) / 1e9, &input, display);
        // Input goes to the panel under the pointer.
        display.pointAt(
            input.pointer_x / @as(f64, @floatFromInt(@max(win.width, 1))),
            input.pointer_y / @as(f64, @floatFromInt(@max(win.height, 1))),
        );
        // Notes first: while one is being typed, every key is its text. "Now" is the
        // newest sample acquired plus the time since.
        const note_stamp: i64 = newest + if (newest_acquired_ns != 0)
            @as(i64, @intFromFloat(@as(f64, @floatFromInt(nowNs() - newest_acquired_ns)) * 1e-9 * pl.fs))
        else
            0;
        // F12 stops all stimulation, whatever else is going on: before the notes, which
        // take every key while one is typed.
        if (display.patch) |pt| pt.takeStopKey(&input);
        // The amplifier as last read: for the patch display, and the log where the
        // config's scales are not its.
        if (amp_poller) |*p| {
            const fresh = p.read(&amp_snap, &amp_seen);
            const followed = amp_scales.follow(&amp_expect, &amp_snap);
            if (!followed.eql(amp_scales) and ced != null) {
                // The acquisition thread takes them between two blocks, and its lines
                // for events.tsv say from which sample each holds. Not taken (the queue
                // is full): asked again next turn, and nothing here moves before it is.
                if (pl.acq.submit(.{ .scales = followed.command(&amp_expect) })) |_| {
                    amp_scales = followed;
                } else |e| log.err("the amplifier's scales could not be given to the 1401's source: {t}; tried again", .{e});
            } else amp_scales = followed;
            if (fresh) amp_warned.checkInForce(&amp_expect, amp_scales, &amp_snap);
            if (display.patch) |pt| {
                pt.amp_gate = p;
                pt.amp_script_ok = amp_script_ok;
                pt.setAmplifier(&amp_snap, &amp_expect);
                // The current's scale is the patch display's only where the primary
                // output is the test pulse's current channel.
                var for_patch = amp_scales;
                if (amp_expect.channel != pt.o.current_index) for_patch.pa_per_v = 0;
                pt.setScales(for_patch);
                pt.takeAmpKeys(&input);
            }
        }
        // The Master-8 as last read, for its section; the answer to a read or a set asked
        // there; and Enter and Esc while a change of it is pending.
        if (stim_poller) |*p| {
            _ = p.read(&stim_snap, &stim_seen);
            if (display.patch) |pt| {
                pt.stim.config = args.master8;
                pt.stim.gate = p;
                pt.stim.script_ok = stim_script_ok;
                pt.stim.setSnapshot(&stim_snap);
                pt.stim.poll();
                pt.stim.takeKeys(&input);
            }
        }
        if (display.patch) |pt| pt.clock_ms = @intCast(@divTrunc(nowNs(), std.time.ns_per_ms));
        // A protocol's value being typed takes every other key, as a note does.
        if (display.patch) |pt| pt.takeEntryKeys(&input);
        // ? (the key summary) before the notes: it must not start a note as / does.
        display.pointer_inside = input.pointer_inside;
        if (!notes.editing) {
            display.helpKey(&input);
            display.adcKey(&input);
        }
        notes.handle(&input, note_stamp, recording.sessionPath());
        // Review keys (what is left of them after a note took its own), and Ctrl+Shift+wheel.
        // (Not with the patch display: it has no review, and the arrows and the sideways
        // wheel are its sweeps'.)
        if (display.patch == null) review.queueInput(display.reviewActions(&input, pl.fs));
        // Quitting (q or Esc here, Quit in the control window) asks first if the board
        // settings were changed; a second request quits.
        var quit = display.applyInput(input);
        // What the patch display asked for: the pulse (to the acquisition thread, which
        // logs it in the recording with its sample), and a stage button's note.
        if (display.patch) |pt| {
            if (ced) |*c| pt.applied(c.pulse_changes.load(.acquire), c.pulse_changed_sample.load(.acquire), c.phase_origin.load(.acquire));
            if (pt.takeRequest()) |cmd| pl.acq.submit(.{ .pulse = cmd }) catch |e| log.err("the test pulse could not be changed: {t}", .{e});
            // A protocol: its run and its stop go the same way; what comes of them is
            // told by the 1401's source, here and in the recording.
            if (ced) |*c| {
                _ = c.protocol_status.read(&protocol_status, &protocol_status_seen);
                pt.protocolStatus(&protocol_status);
            }
            if (pt.takeProtocol()) |cmd| pl.acq.submit(.{ .protocol = cmd }) catch |e| {
                log.err("the protocol could not be asked for: {t}", .{e});
                pt.protocolNotAsked();
            };
            if (pt.takeNote()) |note_text| notes.stamp(note_stamp, note_text, recording.sessionPath());
            // Its second row: the recording as the control window is told of it, and the
            // button that opens a note as / does.
            pt.rec = recording.statusNow(nowNs(), pl.bs, pl.fs);
            if (pt.takeNoteOpen()) notes.open(note_stamp);
        }
        // Closing the display window (its close button, the compositor's close key, Cmd-Q
        // on macOS) asks to quit like Ctrl+Q: the window stays until the answer is to quit.
        if (win.closed) {
            win.closed = false;
            quit = true;
        }
        win.setCursor(display.cursor);
        var quit_answer: ?control.QuitAnswer = null;
        // Whether there is a control window to ask in.
        const can_ask_quit = control_thread != null and !shared.closed.load(.acquire);
        // A test run's recording (DIMNA_TEST_RECORD_AT), as if Record had been clicked.
        if (test_record_at) |at| {
            if (!args.control and @as(f64, @floatFromInt(nowNs() - t_start)) / 1e9 >= at) {
                test_record_at = null;
                shared.push(.{ .record = true });
            }
        }
        // What was clicked in the control window, and in the patch display's second row
        // and notes (Record, a preset): the same edits, handled the same.
        while (nextEdit(display.patch, &shared)) |e| {
            snap_dirty = true;
            switch (e) {
                .panel => |p| display.applyPanelEdit(p.index, p.action),
                .threshold => |t| display.applyThreshold(t),
                .audio => |a| display.applyAudio(a),
                // A 1401 has none of the board's settings (its control window offers none).
                .board => |b| if (ced == null) board_ctl.edit(b, acq, pl.fs, recording.active(), io, gpa, config_path),
                .record => |on| {
                    if (on and !recording.active()) {
                        // Review of an earlier recording ends where a new one begins.
                        review.active = false;
                        alarms.seen.gaps = 0;
                        if (!recording.roomToStart(disk.reserve) or !recording.start(gpa, io, ring, recordInfo(layout, source, &display.set, &args.probes, if (amp_poller != null) &amp_snap else null, amp_scales, if (stim_poller != null) .{ .snap = stim_snap, .config = args.master8.? } else null), &acq.events, nowNs())) alarms.recording_failed = true;
                    } else if (!on) recording.requestStop();
                },
                .note_preset => |n| notes.stampPreset(n, note_stamp, recording.sessionPath()),
                .acknowledge => display.acknowledged = true,
                .control_view => |v| control_view = v,
                .open_log => openLog(),
                .save_view => if (view_file.save(io, views_path, view)) |_| {
                    board_ctl.status.say(.note_view_saved, .{ .path = views_path });
                } else |err| board_ctl.status.say(.note_cannot_save, .{ .path = views_path, .err = err }),
                .quit_answer => |answer| quit_answer = answer,
                .quit => quit = true,
            }
        }
        // The overview follows the recording: begun with it, kept while its review is open.
        if (nowNs() - overview_turn_ns > 20 * std.time.ns_per_ms) {
            overview_turn_ns = nowNs();
            if (recording.recorder) |r| {
                const first = r.first_sample_shared.load(.acquire);
                if (first != std.math.minInt(i64)) {
                    if (!overview.active() or overview_first != first) {
                        overview_first = first;
                        overview.begin(r.path, first, &display.set, feed.width) catch |err| log.warn("no overview of this recording ({t}): review is limited to short stretches", .{err});
                    }
                    overview_end = first + @as(i64, @intCast(r.stats.samples.load(.monotonic)));
                }
            } else if (overview.active() and !(review.active and review.from_file)) overview.end();
            if (overview.active()) overview.turn(&display.set, feed.width, overview_end, review.wanted(&display.set, pl.fs), (recording.behind(pl.bs, pl.fs) orelse 0) > 0.5);
            // In review of the recording the time base may be as long as the recording
            // (two hours at most); back in the live view it returns to what it was.
            const limit: f64 = if (review.active and review.from_file and overview.active())
                @min(Panel.review_span_max, @as(f64, @floatFromInt(overview_end - overview_first)) / pl.fs)
            else
                Panel.span_max;
            for (display.set.slice()) |*p| p.setSpanLimit(limit);
        }
        if (review.step(.{
            .gpa = gpa,
            .gpu = &gpu,
            .layout = layout,
            .set = &display.set,
            .target = display.target,
            .newest = newest,
            .rec = recording.recorder,
            .overview = &overview,
            .width = gpu.pixelSize().width,
            .height = gpu.pixelSize().height,
        })) snap_dirty = true;
        // Notes saved this turn go into the recording, if there is one.
        for (notes.fresh[0..notes.num_fresh]) |*note| {
            recording.note(note.sample, note.text());
        }
        notes.num_fresh = 0;
        if (notes.dirty) {
            notes.dirty = false;
            snap_dirty = true;
        }
        // What was asked for in the tile window: focus a channel, clear the focus, listen,
        // set a threshold.
        while (tiles_shared.requests.pop()) |request| display.tileRequest(request);
        // What the tile window reports: every electrode's threshold in use, and its view.
        {
            var report: tile_link.Report = undefined;
            if (tiles_shared.report.read(&report, &tile_report_seen)) {
                display.reported = report.thresholds;
                if (!report.view.eql(&tile_view)) {
                    tile_view = report.view;
                    snap_dirty = true;
                }
            }
        }
        if (display.thresholds_changed) {
            display.thresholds_changed = false;
            snap_dirty = true;
        }
        if (pl.tiles_win != null and nowNs() - tiles_published_ns > 200 * std.time.ns_per_ms) {
            tiles_published_ns = nowNs();
            tiles_shared.publish(&display.tileConfig());
        }
        display.refreshAudioCar();
        if (display.audio_dirty) {
            display.audio_dirty = false;
            audio_shared.publish(&display.audio);
            snap_dirty = true;
        }
        if (display.audio_recalibrate) {
            display.audio_recalibrate = false;
            audio_shared.recalibrate.store(true, .release);
        }
        if (quit_answer) |answer| {
            if (board_ctl.quit_prompt.active) switch (answer) {
                .save => {
                    // Whichever of the two changed.
                    const board_ok = board_ctl.saveIfChanged(io, gpa, config_path, &acq.requested);
                    var view_ok = true;
                    if (view_file.unsaved(view)) {
                        if (view_file.save(io, views_path, view)) |_| {
                            log.info("view saved to {s}", .{views_path});
                        } else |err| {
                            board_ctl.status.say(.note_cannot_save, .{ .path = views_path, .err = err });
                            view_ok = false;
                        }
                    }
                    if (board_ok and view_ok) break;
                    board_ctl.quit_prompt.active = false;
                },
                .discard => break,
                .cancel => {
                    board_ctl.quit_prompt.active = false;
                    board_ctl.quit_prompt.recording = false;
                },
                // "Stop recording and quit": the recording is closed as the loop ends
                // (recording.deinit); first the question about unsaved settings, if any.
                .stop_recording => {
                    board_ctl.quit_prompt.active = false;
                    board_ctl.quit_prompt.recording = false;
                    recording.requestStop();
                    if (!board_ctl.askBeforeQuit(&acq.requested, view_file.unsaved(view), can_ask_quit)) break;
                },
            };
            snap_dirty = true;
        }
        if (quit) {
            if (recording.active()) {
                // Never straight out of a recording. With the control window: its prompt,
                // which only its buttons answer (asking again changes nothing). Without
                // one: a notice over the display, and a second request while it is up.
                if (can_ask_quit) {
                    board_ctl.quit_prompt.active = true;
                    board_ctl.quit_prompt.recording = true;
                } else if (nowNs() < quit_confirm_until_ns) {
                    break;
                } else {
                    quit_notice = .{};
                    quit_notice.say(.notice_quit_recording, .{}, .notice_quit_recording_how, .{});
                    quit_confirm_until_ns = nowNs() + display_mod.Notice.seconds * std.time.ns_per_s;
                }
            } else if (!board_ctl.askBeforeQuit(&acq.requested, view_file.unsaved(view), can_ask_quit)) break;
            snap_dirty = true;
        }
        // Sample rate or channel set: stop, reconfigure the board, and start again with
        // everything that depends on the shape of the data made anew (pipeline.zig).
        if (board_ctl.restart_asked) {
            board_ctl.restart_asked = false;
            snap_dirty = true;
            if (recording.active()) {
                board_ctl.status.say(.note_stop_recording_first, .{});
            } else {
                // Review looks into a history that is about to be replaced.
                review.drop();
                overview.end();
                // The tile window starts again: with the view it had.
                tiles_shared.initial_view = tile_view;
                if (try pl.restart(board_ctl.pending)) |refused| {
                    board_ctl.status.say(.note_board_refused, .{ .err = refused });
                }
                // The overview is for the new shape of the data.
                overview.deinit();
                overview = try dimna.overview.Overview.init(gpa, io, layout, overview_budget);
                board_ctl.pending = acq.requested;
                newest = 0;
                newest_acquired_ns = 0;
                pacer.drawn_newest = 0;
                acq_since_ns = nowNs();
                quiet = false;
            }
        }
        // The recorder has finished (asked to, or because writing failed).
        if (recording.poll(pl.fs)) |ended| {
            snap_dirty = true;
            // Nothing left to ask about.
            if (board_ctl.quit_prompt.recording) {
                board_ctl.quit_prompt.active = false;
                board_ctl.quit_prompt.recording = false;
            }
            if (ended == .failed) alarms.recording_failed = true;
        }
        // While recording, the control window's counts move four times a second.
        if ((recording.active() or review.active) and nowNs() - rec_published_ns > 250 * std.time.ns_per_ms) {
            rec_published_ns = nowNs();
            snap_dirty = true;
        }
        // The disk: a statfs every 5 s while recording (microseconds), else forgotten. Not
        // recording, the same every 5 s where recordings go, for the line under Record.
        const disk_rate = dimna.disk.bytesPerSecond(layout.*);
        const disk_now_s = @as(f64, @floatFromInt(nowNs() - t_start)) / 1e9;
        if (recording.active()) {
            if (disk.due(disk_now_s)) {
                if (dimna.disk.freeBytes(recording.sessionPath())) |free| disk.add(disk_now_s, free, recording.written());
            }
            idle_disk_next_s = 0;
        } else {
            if (disk.len > 0) disk.reset();
            if (disk_now_s >= idle_disk_next_s) {
                idle_disk_next_s = disk_now_s + dimna.disk.DiskWatch.period_s;
                const free = dimna.disk.freeBytesNear(recording.root());
                idle_disk = if (free) |f| dimna.disk.leftAt(f, disk.reserve, disk_rate) else null;
                snap_dirty = true;
            }
        }
        recording.status.disk = if (recording.active()) disk.left(disk_rate) else idle_disk;
        recording.status.disk_reserve = disk.reserve;
        // Acquisition ended on a read error: the recording is closed at once (everything
        // acquired is in the ring), and the board opened again when `reopen` says.
        if (acq.done.load(.acquire) and reopen.state == .running) {
            const err = acq.failure orelse error.AcquisitionEnded;
            reopen.ended(err, nowNs());
            recording.closeForRestart(err);
            if (reopen.state == .gave_up) {
                log.err("acquisition stopped ({t}); no attempts left to open the board again", .{err});
            } else log.warn("acquisition stopped ({t}); opening the board again (attempt {d} of {d})", .{ err, reopen.nextAttempt().n, reopen.nextAttempt().of });
            snap_dirty = true;
        }
        // Once the recording has been closed (it reads the ring the reopen replaces). One
        // started with Record while acquisition was down is closed the same way, and goes
        // on in its session once the board is open again.
        if (reopen.due(nowNs()) and recording.recorder != null) recording.closeForRestart(reopen.read_error orelse error.AcquisitionEnded);
        if (reopen.due(nowNs()) and recording.recorder == null) {
            snap_dirty = true;
            const was = reopen.state;
            // The counts that the new ring and the source's start set back to 0.
            const before: session.Alarms.Counts = .{
                .overflow = acq.ring_overflow.load(.monotonic),
                .dropped = health.dropped_samples.load(.monotonic),
            };
            review.drop();
            overview.end();
            tiles_shared.initial_view = tile_view;
            const outcome: anyerror!void = if (pl.reopen(acq.requested)) |_| ok: {
                carried.overflow += before.overflow;
                carried.dropped += before.dropped;
                overview.deinit();
                overview = try dimna.overview.Overview.init(gpa, io, layout, overview_budget);
                board_ctl.pending = acq.requested;
                newest = 0;
                newest_acquired_ns = 0;
                pacer.drawn_newest = 0;
                quiet = false;
                // A restart after an error starts no output: the pulse is off until asked for.
                if (display.patch) |pt| pt.pulseStopped();
                // The recording goes on, attached before acquisition starts, so it has
                // the new run's first block.
                if (recording.resumeIn()) |resume_at| {
                    // Copied: `start` clears what `resumeIn` points into.
                    var prev_buf: [std.fs.max_path_bytes]u8 = undefined;
                    const prev = prev_buf[0..resume_at.continues.path.len];
                    @memcpy(prev, resume_at.continues.path);
                    var text_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
                    var info = recordInfo(layout, source, &display.set, &args.probes, if (amp_poller != null) &amp_snap else null, amp_scales, if (stim_poller != null) .{ .snap = stim_snap, .config = args.master8.? } else null);
                    info.continue_in = std.fs.path.dirname(prev) orelse prev;
                    info.continues = .{ .path = prev, .end_sample = resume_at.continues.end_sample, .last_wall_ns = resume_at.continues.last_wall_ns };
                    info.start_text = std.fmt.bufPrint(&text_buf, "after a read error ({t}); continues {s}", .{ reopen.read_error.?, prev }) catch "after a read error";
                    // Its gaps are counted from 0, as at Record.
                    alarms.seen.gaps = 0;
                    if (!recording.start(gpa, io, ring, info, &acq.events, nowNs())) alarms.recording_failed = true;
                }
                pl.run() catch |e| {
                    // As a failed attempt: nothing runs (`run` stopped what it started).
                    acq.failure = e;
                    acq.done.store(true, .release);
                    recording.closeForRestart(e);
                    break :ok e;
                };
                acq_since_ns = nowNs();
                break :ok {};
            } else |e| e;
            reopen.result(outcome, nowNs());
            if (outcome) |_| {
                log.warn("acquisition restarted after a read error ({t}), {d} time(s) so far", .{ reopen.read_error.?, reopen.restarts });
            } else |e| {
                if (e == error.BoardAbsent) {
                    if (was != .absent) log.warn("the board is gone; waiting for it", .{});
                } else if (reopen.state == .gave_up) {
                    log.err("opening the board again failed ({t}); no attempts left", .{e});
                } else log.warn("opening the board again failed ({t}); attempt {d} of {d} next", .{ e, reopen.nextAttempt().n, reopen.nextAttempt().of });
            }
        }
        // The board: how long since the newest block came in (blocks drained above), and
        // whether acquisition has ended on an error.
        const ended: ?anyerror = if (acq.done.load(.acquire)) reopen.read_error orelse (acq.failure orelse error.AcquisitionEnded) else null;
        const stalled_s: f64 = if (ended != null) 0 else session.Alarms.stalledSeconds(drained_ns, newest_acquired_ns, acq_since_ns);
        if (stalled_s >= session.Alarms.stall_s and !quiet) {
            quiet = true;
            quiet_spells += 1;
            log.err("no data from the board for {d:.1} s", .{stalled_s});
        } else if (stalled_s < session.Alarms.stall_s and quiet) {
            quiet = false;
            log.warn("the board is sending data again", .{});
        }
        // A change of settings the board refused: an alarm, and the control window goes
        // back to what the board holds.
        if (acq.takeFailure()) |f| {
            log.err("the board refused a change of settings ({t}: {t})", .{ f.what, f.err });
            alarms.setting_failed = f;
            board_ctl.refused(acq.requested);
            snap_dirty = true;
        }
        // Alarms: anything that means samples are not being kept.
        if (alarms.update(&status, .{
            .overflow = carried.overflow + acq.ring_overflow.load(.monotonic),
            .dropped = carried.dropped + health.dropped_samples.load(.monotonic),
            .gaps = recording.gaps(),
            .stalls = quiet_spells,
            .restarts = reopen.restarts,
        }, .{
            .stalled_s = stalled_s,
            .ended = ended,
            .reopening = if (ended != null) session.Alarms.Reopening.from(&reopen, nowNs()) else null,
            .restart_err = reopen.read_error,
            .down_s = @as(f64, @floatFromInt(reopen.down_ns)) / 1e9,
            .recording = recording.active() or recording.resumeIn() != null,
        }, recording.behind(pl.bs, pl.fs), if (recording.active()) disk.left(disk_rate) else null, &display.acknowledged)) snap_dirty = true;
        audio_shared.alarm.store(status.alarm_len > 0, .monotonic);
        status.recording = recording.active();
        // One banner at a time: the language's first, then the colour scheme's.
        status.splash = if (nowNs() < splash_until_ns) &splash else null;
        status.notice = if (quit_confirm_until_ns > nowNs() and quit_notice.shown(nowNs())) &quit_notice else if (language_notice.shown(nowNs())) &language_notice else if (config_notice.shown(nowNs())) &config_notice else if (headstage_notice.shown(nowNs())) &headstage_notice else if (panels_notice.shown(nowNs())) &panels_notice else if (scheme_notice.shown(nowNs())) &scheme_notice else null;
        status.rec_seconds = recording.seconds(nowNs());
        if (input.num_keys > 0 or input.scroll_x != 0 or input.scroll_y != 0 or input.pinch != 1 or
            display.target != snap_target) snap_dirty = true;
        if (snap_dirty and control_thread != null) {
            snap_dirty = false;
            snap_target = display.target;
            // The line about the source (cut to the buffer, whose rest is not read).
            var about_b: [160]u8 = undefined;
            var ced_name_buf: [48]u8 = undefined;
            const about_len = i18n.fmt(&about_b, .about_source, .{
                .source = if (ced) |*c|
                    format.fmt(&ced_name_buf, "{s}CED {s}", .{ if (c.backend == .fake) "simulated " else "", c.modelName() })
                else if (sim != null) i18n.text(.source_simulated) else i18n.text(.source_board),
                .channels = pl.nch,
                .electrodes = layout.num_electrodes,
                // A 1401's rate is seldom whole.
                .rate = @round(pl.fs * 100) / 100,
            }).len;
            shared.publish(&.{
                .set = display.set,
                .thresholds = display.thresholds,
                .reported = display.reported,
                .target = display.target,
                .status = status,
                .ring_overflow = acq.ring_overflow.load(.monotonic),
                .seconds = @as(f64, @floatFromInt(nowNs() - t_start)) / 1e9,
                .quit_prompt = board_ctl.quit_prompt,
                .review = review.status(newest, pl.fs),
                .view_unsaved = view_file.unsaved(view),
                .log_is_file = logIsFile(),
                .notes = session.notesStatus(&notes, pl.fs),
                .audio = session.audioStatus(display, &audio_shared, layout),
                .about_buf = about_b,
                .about_len = about_len,
                .board = board_ctl.statusNow(&acq.requested, layout),
                .rec = recording.statusNow(nowNs(), pl.bs, pl.fs),
            });
        }
        // A panel's corners changed: filter its recent past again.
        if (gpu.hist_cap > 0) {
            const recent = refilterSamples(&display.set, pl.fs);
            // The rows it wrote, for a copy of the history the GPU keeps (Vulkan, where
            // the history is too large for the memory it shares with the CPU).
            if (try feed.sync(gpa, &display.set, recent, gpu.hist, gpu.hist_cap)) gpu.histChanged(newest - @as(i64, @intCast(recent)), recent);
        }

        for (win.takePresented()) |p| pacer.presented(p, nowNs(), win.presentsOnNowClock(), win.presentation_clock);

        const now = nowNs();
        // Windows: nothing is drawn while its own screen is up in place of the desktop.
        const screen_away = @hasField(Window, "away") and win.away;
        if (!screen_away and pacer.due(now, win.frame_ready, newest)) {
            if (win.resized or gpu.unsized()) {
                try gpu.resize(win.width, win.height);
                win.resized = false;
                pacer.n_resize += 1;
            }
            // What the frame shows up to, and when that sample was acquired (for the
            // latency figure): the newest, or with `steady_scroll` a little before it.
            // The clock it follows is the refresh the frame is aimed at, where there is one:
            // those are evenly spaced, and the moment of drawing is not quite.
            const edge_ns = if (pacer.target_refresh_ns != 0) pacer.target_refresh_ns else now;
            steady.rate(pl.fs);
            const shown = if (args.steady_scroll) steady.at(edge_ns, newest) else newest;
            const shown_acquired_ns = newest_acquired_ns - @as(i128, @intFromFloat(@as(f64, @floatFromInt(newest - shown)) / pl.fs * 1e9));
            const fr = display.frame(.of(&gpu), layout, shown, review.view(shown, pl.fs), status, &notes, &batch, &draws, &fills);
            const framed = nowNs();
            const Ctx = struct { win: *Window, tag: u64 };
            const result = try gpu.draw(fr.draws, fr.fills, fr.text, Ctx{ .win = &win, .tag = pacer.begin(shown_acquired_ns) }, struct {
                fn f(c: Ctx) void {
                    c.win.beforePresent(c.tag);
                }
            }.f);
            pacer.end(now, nowNs(), result, newest, shown, if (gpu.wait_render) @as(f64, @floatFromInt(gpu.last_render_ns)) / 1e6 else null);
            if (gpu.wait_render and @hasField(Gpu, "stage_ns")) {
                parts.add(0, @intCast(framed - now));
                for (gpu.stage_ns, 1..) |ns, k| parts.add(k, ns);
                parts.add(6, gpu.last_render_ns);
                parts.n += 1;
            }
            switch (result) {
                // Windows: the splash window may go when its time is up.
                .presented => splash_window.ready(),
                .out_of_date => {
                    win.resized = true;
                    win.frame_ready = true;
                },
                .busy => win.frame_ready = true,
            }
        }

        if (now >= next_report) {
            const secs = @as(f64, @floatFromInt(now - t_start)) / 1e9;
            const r = pacer.second();
            if (parts.n > 0) {
                log.info("  a frame's parts, ms avg (max): laying out {d:.2} ({d:.2}), waiting for the frame before {d:.2} ({d:.2}), taking an image {d:.2} ({d:.2}), recording {d:.2} ({d:.2}), submitting {d:.2} ({d:.2}), presenting {d:.2} ({d:.2}); the card {d:.2} ({d:.2})", .{
                    parts.avg(0), parts.max(0), parts.avg(1), parts.max(1), parts.avg(2), parts.max(2), parts.avg(3), parts.max(3),
                    parts.avg(4), parts.max(4), parts.avg(5), parts.max(5), parts.avg(6), parts.max(6),
                });
                parts = .{};
            }
            const tp = &display.set.items[display.target];
            log.info("t={d:.0}s {d} fps, latency ms avg {d:.1} min {d:.1} max {d:.1}, at the refresh aimed at {d}, a refresh later {d}, recovery skips {d}, margin {d:.1} ms, refresh {d:.2} ms, display lost {d} blocks, ring overflow {d}, panel {d} span {d:.2} s scale {d:.1}, {d}x{d}", .{
                secs,                  r.frames,                           r.avg_ms,           r.min_ms,    r.max_ms,
                r.on_time,             r.late,                             r.skips,            r.margin_ms, r.refresh_ms,
                reader.lost,           acq.ring_overflow.load(.monotonic), display.target + 1, tp.span_s,   tp.scale,
                gpu.pixelSize().width, gpu.pixelSize().height,
            });
            status.valid = r.valid;
            status.latency_ms = r.avg_ms;
            status.fps = r.frames;
            status.lost = reader.lost;
            snap_dirty = true;
            if (pl.audio_dev != null) log.info("  audio: {d:.1} ms (queue {d:.1}, device {d:.1}, margin {d:.1}; longest wait for a block {d:.1}, oldest block {d:.1}), gaps {d}, dropped {d}, noise {d:.1} uV{s}", .{
                @as(f64, @floatFromInt(audio_shared.latency_us.load(.monotonic))) / 1000.0,
                @as(f64, @floatFromInt(audio_shared.queue_us.load(.monotonic))) / 1000.0,
                @as(f64, @floatFromInt(audio_shared.device_us.load(.monotonic))) / 1000.0,
                @as(f64, @floatFromInt(audio_shared.margin_us.load(.monotonic))) / 1000.0,
                @as(f64, @floatFromInt(audio_shared.max_block_gap_us.swap(0, .monotonic))) / 1000.0,
                @as(f64, @floatFromInt(audio_shared.max_block_age_us.swap(0, .monotonic))) / 1000.0,
                audio_shared.underruns.load(.monotonic),
                audio_shared.dropped.load(.monotonic),
                @as(f64, @floatFromInt(audio_shared.held_sigma_c.load(.monotonic))) / 100.0 * dimna.types.electrode_uv_per_bit,
                if (audio_shared.held_sigma_c.load(.monotonic) == 0) " (measuring)" else " held",
            });
            if (!env.no_title) {
                // Zero-terminated for the window system; the text is cut to leave room.
                const t = i18n.fmt(title_buf[0 .. title_buf.len - 1], .window_title_status, .{
                    .panel = tp.name(),
                    .span = tp.span_s,
                    .scale = tp.scale,
                    .unit = tp.unit(),
                    .ms = r.avg_ms,
                    .fps = r.frames,
                });
                title_buf[t.len] = 0;
                win.setTitle(title_buf[0..t.len :0]);
            }
            next_report += std.time.ns_per_s;
        }
        if (args.seconds > 0 and @as(f64, @floatFromInt(now - t_start)) >= args.seconds * 1e9) break;
    }
    if (acq.done.load(.acquire)) {
        log.err("acquisition ended early: {t}", .{acq.failure orelse error.Unknown});
        return 1;
    }
    return 0;
}

/// What a recording of the source as it is now says about itself (meta.toml).
fn recordInfo(layout: *const dimna.types.Layout, source: dimna.source.Source, set: *const dimna.panels.Set, probes: *const dimna.probe.Probes, amp: ?*const dimna.multiclamp_poll.Snapshot, scales: dimna.multiclamp_poll.Scales, stim: ?dimna.master8_poll.ForRecord) dimna.record.Info {
    return .{
        // The Master-8 as it was last read, with the config's port and wiring: with a
        // [master8] table.
        .master8 = stim,
        .multiclamp_scales = if (amp != null) scales else null,
        // The amplifier as it was last read (this turn): with a [multiclamp] table.
        .multiclamp = if (amp) |a| a.* else null,
        .probes = probes.*,
        .layout = layout.*,
        .settings = source.settings(),
        .gateware = switch (source) {
            .board => |b| b.fw,
            else => @splat(0),
        },
        .board_id = switch (source) {
            .board => |b| b.device_id,
            else => 0,
        },
        .cable_delay = switch (source) {
            .board => |b| b.cable_delay,
            else => @splat(0),
        },
        .board_kind = switch (source) {
            .board => "Open Ephys acquisition board (ECP5, FT600, ONI)",
            .sim => "simulated",
            .ced => |c| c.boardKind(),
        },
        .ced1401 = switch (source) {
            .ced => |c| c.recordInfo(),
            else => null,
        },
        .session = true,
        .ttl_names = names: {
            var names: [8][]const u8 = undefined;
            for (&names, 1..) |*n, line| n.* = set.ttlName(line);
            break :names names;
        },
    };
}

/// The 1401's status and error codes, into the log.
fn cedState(c: *dimna.ced_source.CedSource, when: []const u8) void {
    const st = c.ced.status() catch |e| return log.err("the 1401's status could not be read {s}: {t}", .{ when, e });
    const err = c.ced.err() catch |e| return log.err("the 1401 did not answer ERR {s}: {t}", .{ when, e });
    log.info("1401 {s}: status ({d},{d}), ERR {d},{d}", .{ when, st.state, st.err, err.code, err.detail });
    if (st.state != 0 or !err.none()) log.err("the 1401 is not idle and without error {s}", .{when});
}
