//! What can change this program's behaviour from outside, besides the command line and the
//! config file: every environment variable the GUI reads. They are read once, at start-up,
//! into an `Env` that is handed to the parts that use them.
//!
//!   DIMNA_APP_ID            the windows' class ("dimna", "dimna-control", "dimna-tiles" by default).
//!                           Test runs give their own, so compositor rules for the real
//!                           windows do not apply to them.
//!   DIMNA_KEY_DEBUG         log every key event (window.zig).
//!   DIMNA_FRAME_DEBUG       1: explain frames that land late, and time the GPU per frame;
//!                           2: also one line per frame (pacing.zig).
//!   DIMNA_NO_TITLE          do not put the latency in the window's title.
//!   DIMNA_CONTROL_CLICKS    scripted clicks in the control window, "SECONDS:X,Y;..." (control.zig).
//!   DIMNA_TILE_CLICKS       scripted input in the tile window, "SECONDS:X,Y[,ACTION];..." (tiles.zig): clicks, wheel, keys, drags.
//!   DIMNA_TEST_RING_SECONDS the acquisition ring's length in seconds instead of 30, for
//!                           testing what happens when it fills.
//!   DIMNA_TEST_RECORD_AT    start a recording this many seconds after launch, for test runs
//!                           without a control window (use with --no-control).
//!   DIMNA_TEST_RECORD_FAIL_AFTER   make the recorder fail after this many samples.
//!   DIMNA_TEST_RECORD_STALL        "SAMPLES,MS": make it stall once, for testing the alarms.
//!   HOME, XDG_STATE_HOME    where "~/" in record_dir points, and where notes.log goes
//!                           ($XDG_STATE_HOME/dimna, default ~/.local/state/dimna).
//!                           Windows: USERPROFILE for "~/", and LOCALAPPDATA for the notes
//!                           (%LOCALAPPDATA%\dimna\notes.log).
//!
//! Read elsewhere, because they belong to something else: XDG_CONFIG_HOME and HOME for the
//! config file's place, on Windows APPDATA (main.zig, from the process's environment map,
//! through `configPath` below); DIMNA_USB_TRACE and
//! DIMNA_USB_PACE in the board driver (src/ft600.zig, src/oni_usb.zig), which the headless
//! tool uses too; WAYLAND_DISPLAY and the rest that the libraries read themselves.
//! DIMNA_CONTROL_LAYOUT_OUT, DIMNA_DISPLAY_FRAME_OUT and DIMNA_TILES_DRAW_OUT are read only by
//! tests (each writes that test's present output to the path, for regenerating its stored file).

const std = @import("std");
const builtin = @import("builtin");

pub const Env = struct {
    app_id: []const u8 = "dimna",
    key_debug: bool = false,
    /// 0: off; 1: late frames and GPU times; 2: also one line per frame.
    frame_debug: u8 = 0,
    no_title: bool = false,
    control_clicks: []const u8 = "",
    tile_clicks: []const u8 = "",
    ring_seconds: f64 = 30,
    record_at: ?f64 = null,
    /// The simulator stalls (`DIMNA_TEST_SIM_STALL=<at s>,<for s>`) or fails with a read
    /// error (`DIMNA_TEST_SIM_FAIL_AT=<s>[,<times>]`: that many seconds into a run, for
    /// the first `times` runs, 1 by default), for testing the alarms and the reopen.
    sim_stall_at: ?f64 = null,
    sim_stall_s: f64 = 0,
    sim_fail_at: ?f64 = null,
    sim_fail_times: u32 = 1,
    /// Free space on the recording's disk that counts as none, in GB (testing the disk alarm).
    disk_reserve_gb: ?f64 = null,
    record_test: RecordTest = .{},
    home: []const u8 = ".",
    /// "" when not set.
    state_home: []const u8 = "",

    /// Faults to make in the recorder, for testing the alarms.
    pub const RecordTest = struct {
        fail_after: ?u64 = null,
        stall_after: ?u64 = null,
        stall_ms: u32 = 0,
    };

    /// Reads the environment. A value that does not parse leaves its default.
    pub fn read() Env {
        var e: Env = .{};
        if (get("DIMNA_APP_ID")) |v| e.app_id = v;
        e.key_debug = get("DIMNA_KEY_DEBUG") != null;
        if (get("DIMNA_FRAME_DEBUG")) |v| e.frame_debug = if (v.len > 0 and v[0] == '2') 2 else 1;
        e.no_title = get("DIMNA_NO_TITLE") != null;
        if (get("DIMNA_CONTROL_CLICKS")) |v| e.control_clicks = v;
        if (get("DIMNA_TILE_CLICKS")) |v| e.tile_clicks = v;
        if (get("DIMNA_TEST_RING_SECONDS")) |v| e.ring_seconds = std.fmt.parseFloat(f64, v) catch 30.0;
        if (get("DIMNA_TEST_RECORD_AT")) |v| e.record_at = std.fmt.parseFloat(f64, v) catch null;
        if (get("DIMNA_TEST_SIM_STALL")) |v| {
            var it = std.mem.splitScalar(u8, v, ',');
            e.sim_stall_at = std.fmt.parseFloat(f64, it.first()) catch null;
            e.sim_stall_s = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0;
        }
        if (get("DIMNA_TEST_SIM_FAIL_AT")) |v| {
            var it = std.mem.splitScalar(u8, v, ',');
            e.sim_fail_at = std.fmt.parseFloat(f64, it.first()) catch null;
            e.sim_fail_times = std.fmt.parseInt(u32, it.next() orelse "1", 10) catch 1;
        }
        if (get("DIMNA_TEST_DISK_RESERVE_GB")) |v| e.disk_reserve_gb = std.fmt.parseFloat(f64, v) catch null;
        if (get("DIMNA_TEST_RECORD_FAIL_AFTER")) |v| e.record_test.fail_after = std.fmt.parseInt(u64, v, 10) catch null;
        if (get("DIMNA_TEST_RECORD_STALL")) |v| {
            var it = std.mem.tokenizeScalar(u8, v, ',');
            e.record_test.stall_after = std.fmt.parseInt(u64, it.next() orelse "", 10) catch null;
            e.record_test.stall_ms = std.fmt.parseInt(u32, it.next() orelse "", 10) catch 0;
        }
        if (get(homeName(builtin.os.tag))) |v| e.home = v;
        if (get(stateHomeName(builtin.os.tag))) |v| e.state_home = v;
        return e;
    }

    fn get(name: [*:0]const u8) ?[]const u8 {
        return if (std.c.getenv(name)) |v| std.mem.span(v) else null;
    }
};

/// The variable that holds the user's own folder, which "~/" stands for.
fn homeName(os_tag: std.Target.Os.Tag) [*:0]const u8 {
    return if (os_tag == .windows) "USERPROFILE" else "HOME";
}

/// The variable that holds the folder under which dimna keeps its notes log, in `dimna`.
fn stateHomeName(os_tag: std.Target.Os.Tag) [*:0]const u8 {
    return if (os_tag == .windows) "LOCALAPPDATA" else "XDG_STATE_HOME";
}

/// The config file's path, in `buf`: `$XDG_CONFIG_HOME/dimna/config.toml`, without that
/// variable `$HOME/.config/dimna/config.toml`; on Windows `%APPDATA%/dimna/config.toml`
/// (the folder that follows the user from machine to machine, where programs keep
/// settings). `xdg_config`, `home`, `appdata`: those variables, null when unset. Folders
/// are joined with `/`, which Windows takes beside its own separator. "" when the path
/// does not fit `buf`, and on Windows without APPDATA: the run then starts without a config.
pub fn configPath(buf: []u8, os_tag: std.Target.Os.Tag, xdg_config: ?[]const u8, home: ?[]const u8, appdata: ?[]const u8) []const u8 {
    if (os_tag == .windows) {
        const roaming = appdata orelse return "";
        if (roaming.len == 0) return "";
        return std.fmt.bufPrint(buf, "{s}/dimna/config.toml", .{roaming}) catch "";
    }
    if (xdg_config) |x| return std.fmt.bufPrint(buf, "{s}/dimna/config.toml", .{x}) catch "";
    return std.fmt.bufPrint(buf, "{s}/.config/dimna/config.toml", .{home orelse ""}) catch "";
}

test "the config file's place: XDG's, the home folder's, and on Windows the roaming folder's" {
    var buf: [64]u8 = undefined;
    const expect = std.testing.expectEqualStrings;
    try expect("/x/dimna/config.toml", configPath(&buf, .linux, "/x", "/home/m", null));
    try expect("/home/m/.config/dimna/config.toml", configPath(&buf, .linux, null, "/home/m", null));
    try expect("/Users/m/.config/dimna/config.toml", configPath(&buf, .macos, null, "/Users/m", "ignored"));
    // As it has been: no home at all gives a path from the root.
    try expect("/.config/dimna/config.toml", configPath(&buf, .linux, null, null, null));
    try expect("C:\\Users\\m\\AppData\\Roaming/dimna/config.toml", configPath(&buf, .windows, "/x", "/home/m", "C:\\Users\\m\\AppData\\Roaming"));
    try expect("", configPath(&buf, .windows, "/x", "/home/m", null));
    try expect("", configPath(&buf, .windows, null, null, ""));
    // Too long for the buffer: none, never a cut path.
    try expect("", configPath(&buf, .linux, "/a-folder-name-that-is-much-too-long-for-the-buffer-given-to-it-here", null, null));
    try std.testing.expectEqualStrings("HOME", std.mem.span(homeName(.linux)));
    try std.testing.expectEqualStrings("USERPROFILE", std.mem.span(homeName(.windows)));
    try std.testing.expectEqualStrings("XDG_STATE_HOME", std.mem.span(stateHomeName(.macos)));
    try std.testing.expectEqualStrings("LOCALAPPDATA", std.mem.span(stateHomeName(.windows)));
}
