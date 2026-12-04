//! Windows: where dimna.exe's log goes, and what it says in a dialog when nobody would
//! read a log.
//!
//! dimna.exe is a windowed program (build.zig: subsystem `windows`), so that started from
//! the Start menu, a shortcut or Explorer it brings no console window with it. `setUp`,
//! first thing in `main`, then settles where the log (stderr) and `--help` (stdout) go:
//!
//! - `given`: they were handed over and work (redirected to a file or a pipe: `> log`,
//!   ssh, a script): nothing is changed;
//! - `console`: started from a terminal: that terminal's window. The shell does not wait
//!   for a windowed program, so its prompt is back at once and the log is written under
//!   it; `dimna.exe | Out-Host` in PowerShell, or `start /wait dimna.exe` in cmd, waits;
//! - `file`: no terminal (a shortcut, Explorer): `%LOCALAPPDATA%\dimna\dimna.log`, added
//!   to, and begun afresh past 5 MB with the last one kept as `dimna.log.1`. Only then are
//!   there dialogs (`alert`, `stopped`): no board found, or dimna stopped with an error;
//! - `nowhere`: none of these could be had; the log is lost.
//!
//! dimna-headless.exe stays a console program.

const std = @import("std");
const builtin = @import("builtin");

pub const Where = enum { given, console, file, nowhere };

/// Set by `setUp`.
pub var where: Where = .given;
/// The log file's path when `where` is `file`; else "".
pub var log_path: []const u8 = "";
var log_path_buf: [600]u8 = undefined;
/// A dialog has said why dimna is stopping: `stopped` then adds no second one.
var said: bool = false;

/// A log file past this size is put aside (as `.1`, over the last one) and begun afresh.
pub const log_max_bytes = 5 << 20;

/// `%LOCALAPPDATA%\dimna\dimna.log` in `buf`, and how much of it is the folder; null
/// without the variable or if it does not fit.
pub fn logPath(buf: []u8, local_app_data: ?[]const u8) ?struct { path: []const u8, dir_len: usize } {
    const base = local_app_data orelse return null;
    if (base.len == 0) return null;
    const path = std.fmt.bufPrint(buf, "{s}\\dimna\\dimna.log", .{base}) catch return null;
    return .{ .path = path, .dir_len = base.len + "\\dimna".len };
}

test "the log file is %LOCALAPPDATA%\\dimna\\dimna.log, and there is none without the variable" {
    var buf: [64]u8 = undefined;
    const p = logPath(&buf, "C:\\Users\\a\\AppData\\Local").?;
    try std.testing.expectEqualStrings("C:\\Users\\a\\AppData\\Local\\dimna\\dimna.log", p.path);
    try std.testing.expectEqualStrings("C:\\Users\\a\\AppData\\Local\\dimna", p.path[0..p.dir_len]);
    try std.testing.expectEqual(null, logPath(&buf, null));
    try std.testing.expectEqual(null, logPath(&buf, ""));
    // Too long for the buffer: none, not a cut path.
    try std.testing.expectEqual(null, logPath(&buf, "C:\\Users\\a-name-too-long-for-the-buffer-with-the-rest\\AppData\\Local"));
}

const HANDLE = *anyopaque;
const BOOL = c_int;
const DWORD = u32;

const attach_parent_process: DWORD = 0xFFFF_FFFF;
const std_output: DWORD = @bitCast(@as(i32, -11));
const std_error: DWORD = @bitCast(@as(i32, -12));
const file_type_unknown: DWORD = 0;
const generic_read: DWORD = 0x8000_0000;
const generic_write: DWORD = 0x4000_0000;
const file_append_data: DWORD = 0x0004;
const share_read_write_delete: DWORD = 0x1 | 0x2 | 0x4;
const open_existing: DWORD = 3;
const open_always: DWORD = 4;
const movefile_replace_existing: DWORD = 0x1;

const FileAttributeData = extern struct {
    attributes: DWORD,
    creation: [2]DWORD,
    access: [2]DWORD,
    write: [2]DWORD,
    size_high: DWORD,
    size_low: DWORD,
};
const SystemTime = extern struct { year: u16, month: u16, weekday: u16, day: u16, hour: u16, minute: u16, second: u16, ms: u16 };
const UserObjectFlags = extern struct { inherit: BOOL, reserved: BOOL, flags: DWORD };

extern "kernel32" fn AttachConsole(pid: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetStdHandle(which: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetStdHandle(which: DWORD, handle: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn GetFileType(handle: HANDLE) callconv(.winapi) DWORD;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, security: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) ?HANDLE;
extern "kernel32" fn CreateDirectoryW(name: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetFileAttributesExW(name: [*:0]const u16, level: c_int, data: *FileAttributeData) callconv(.winapi) BOOL;
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn WriteFile(handle: HANDLE, bytes: [*]const u8, len: DWORD, written: ?*DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GetLocalTime(time: *SystemTime) callconv(.winapi) void;
extern "user32" fn GetProcessWindowStation() callconv(.winapi) ?HANDLE;
extern "user32" fn GetUserObjectInformationW(object: HANDLE, index: c_int, info: *anyopaque, len: DWORD, needed: ?*DWORD) callconv(.winapi) BOOL;
extern "user32" fn MessageBoxW(owner: ?HANDLE, text: [*:0]const u16, caption: [*:0]const u16, kind: c_uint) callconv(.winapi) c_int;

fn usable(handle: ?HANDLE) bool {
    const h = handle orelse return false;
    if (@intFromPtr(h) == std.math.maxInt(usize)) return false;
    return GetFileType(h) != file_type_unknown;
}

/// stderr, and stdout where it does not work either, to `h`: for Windows' own calls and
/// for Zig's, which read the process's parameters.
fn direct(h: HANDLE) void {
    const params = std.os.windows.peb().ProcessParameters;
    const out_works = usable(GetStdHandle(std_output));
    _ = SetStdHandle(std_error, h);
    params.hStdError = h;
    if (!out_works) {
        _ = SetStdHandle(std_output, h);
        params.hStdOutput = h;
    }
}

fn wide(buf: []u16, text: []const u8) ?[*:0]const u16 {
    if (text.len + 1 > buf.len) return null;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], text) catch return null;
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

/// Settles where the log goes (the top of this file). `local_app_data`: `%LOCALAPPDATA%`.
/// Does nothing elsewhere than on Windows.
pub fn setUp(local_app_data: ?[]const u8) void {
    if (builtin.os.tag != .windows) return;
    if (usable(GetStdHandle(std_error))) return;
    if (AttachConsole(attach_parent_process) != 0) {
        const conout = std.unicode.utf8ToUtf16LeStringLiteral("CONOUT$");
        if (CreateFileW(conout, generic_read | generic_write, share_read_write_delete, null, open_existing, 0, null)) |h| if (usable(h)) {
            direct(h);
            where = .console;
            // The shell's prompt is on this line already.
            _ = WriteFile(h, "\r\n", 2, null, null);
            return;
        };
    }
    where = .nowhere;
    const p = logPath(&log_path_buf, local_app_data) orelse return;
    var dir16: [600]u16 = undefined;
    var path16: [600]u16 = undefined;
    var old16: [600]u16 = undefined;
    var old_buf: [610]u8 = undefined;
    const dir = wide(&dir16, p.path[0..p.dir_len]) orelse return;
    const path = wide(&path16, p.path) orelse return;
    _ = CreateDirectoryW(dir, null);
    var data: FileAttributeData = undefined;
    if (GetFileAttributesExW(path, 0, &data) != 0 and (data.size_high != 0 or data.size_low > log_max_bytes)) {
        const old_text = std.fmt.bufPrint(&old_buf, "{s}.1", .{p.path}) catch "";
        if (wide(&old16, old_text)) |old| _ = MoveFileExW(path, old, movefile_replace_existing);
    }
    const h = CreateFileW(path, file_append_data, share_read_write_delete, null, open_always, 0x80, null) orelse return;
    if (!usable(h)) return;
    direct(h);
    where = .file;
    log_path = p.path;
    var t: SystemTime = undefined;
    GetLocalTime(&t);
    var line_buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "---- {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} dimna\r\n", .{ t.year, t.month, t.day, t.hour, t.minute, t.second }) catch return;
    _ = WriteFile(h, line.ptr, @intCast(line.len), null, null);
}

/// A dialog, if the log goes to a file (nobody is reading it) and there is a screen to
/// show one on: not from a service or an ssh session, where it would wait for ever unseen.
/// `ask`: Yes and No, true for Yes; otherwise OK alone. False where no dialog was shown.
pub fn alert(title: []const u8, text: []const u8, ask: bool) bool {
    if (builtin.os.tag != .windows or where != .file) return false;
    const station = GetProcessWindowStation() orelse return false;
    var flags: UserObjectFlags = undefined;
    const uoi_flags = 1;
    const wsf_visible = 1;
    if (GetUserObjectInformationW(station, uoi_flags, &flags, @sizeOf(UserObjectFlags), null) == 0 or flags.flags & wsf_visible == 0) return false;
    var title16: [128]u16 = undefined;
    var text16: [1600]u16 = undefined;
    const t = wide(&title16, title) orelse return false;
    const x = wide(&text16, text) orelse return false;
    const yes_no = 0x4;
    const icon_warning = 0x30;
    const task_modal = 0x2000;
    const set_foreground = 0x10000;
    const id_yes = 6;
    said = true;
    const buttons: c_uint = if (ask) yes_no else 0;
    const kind: c_uint = buttons | icon_warning | task_modal | set_foreground;
    return MessageBoxW(null, x, t, kind) == id_yes;
}

extern "shell32" fn ShellExecuteW(owner: ?HANDLE, verb: ?[*:0]const u16, file: [*:0]const u16, params: ?[*:0]const u16, dir: ?[*:0]const u16, show: c_int) callconv(.winapi) ?HANDLE;

/// Opens the log file in whatever Windows opens .log files with (Notepad, unless changed).
/// It can be read while dimna writes it.
pub fn openLog() void {
    if (builtin.os.tag != .windows or where != .file) return;
    var path16: [600]u16 = undefined;
    const path = wide(&path16, log_path) orelse return;
    const sw_shownormal = 1;
    _ = ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), path, null, null, sw_shownormal);
}

/// dimna is ending with an error and no dialog has said why: one that names the log.
pub fn stopped() void {
    if (builtin.os.tag != .windows or where != .file or said) return;
    var buf: [800]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "dimna stopped with an error. Its log says why:\n\n{s}", .{log_path}) catch return;
    _ = alert("dimna", text, false);
}
