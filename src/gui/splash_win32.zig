//! Windows: the splash as a window of its own, up the moment dimna starts.
//!
//! Started from the Start menu, dimna has nothing to show until the graphics are set up
//! and the board has answered, which takes seconds. This window needs none of that: it is
//! made first thing (`show`), on its own thread, drawn by Windows itself (the icon from
//! the program's resource, the text with the system's font), and stays above every other
//! window until dimna's display has drawn a frame and the splash's time is up, or until
//! it is clicked. `close` takes it away at once: before a dialog, which it would cover,
//! and when dimna ends.
//!
//! Elsewhere the splash is drawn over the display (display.zig, `splashBox`).

const std = @import("std");
const w = @import("win32");
const splash = @import("splash.zig");

const log = std.log.scoped(.dimna);

extern "user32" fn LoadImageW(instance: ?*anyopaque, name: usize, kind: c_uint, cx: c_int, cy: c_int, flags: c_uint) callconv(.winapi) ?*anyopaque;
extern "user32" fn DrawIconEx(dc: ?*anyopaque, x: c_int, y: c_int, icon: ?*anyopaque, cx: c_int, cy: c_int, step: c_uint, brush: ?*anyopaque, flags: c_uint) callconv(.winapi) c_int;
extern "user32" fn LoadCursorW(instance: ?*anyopaque, name: usize) callconv(.winapi) w.HCURSOR;
/// A brush is a handle, not an address: it is never cast (a cast checks alignment, and a
/// handle has none to speak of).
extern "gdi32" fn CreateSolidBrush(colour: u32) callconv(.winapi) w.HBRUSH;
extern "gdi32" fn CreateFontW(height: c_int, width: c_int, escapement: c_int, orientation: c_int, weight: c_int, italic: u32, underline: u32, strike: u32, charset: u32, out_precision: u32, clip_precision: u32, quality: u32, pitch: u32, face: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn SelectObject(dc: ?*anyopaque, object: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn SetBkMode(dc: ?*anyopaque, mode: c_int) callconv(.winapi) c_int;
extern "gdi32" fn SetTextColor(dc: ?*anyopaque, colour: u32) callconv(.winapi) u32;
extern "gdi32" fn GetTextExtentPoint32W(dc: ?*anyopaque, text: [*]const u16, len: c_int, size: *w.SIZE) callconv(.winapi) c_int;
extern "gdi32" fn TextOutW(dc: ?*anyopaque, x: c_int, y: c_int, text: [*]const u16, len: c_int) callconv(.winapi) c_int;
extern "gdi32" fn DeleteObject(object: ?*anyopaque) callconv(.winapi) c_int;
fn deleteBrush(brush: w.HBRUSH) c_int {
    return DeleteObject(@ptrFromInt(@intFromPtr(brush)));
}

/// The program's icon (packaging/windows/dimna.rc).
const icon_resource: usize = 1;
const icon_px = 256;
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("dimna-splash");

fn rgb(c: [3]u8) u32 {
    return @as(u32, c[0]) | (@as(u32, c[1]) << 8) | (@as(u32, c[2]) << 16);
}
const backing = splash.backing;
const title_colour: [3]u8 = .{ 40, 34, 28 };
const line_colour: [3]u8 = .{ 70, 60, 50 };
const edge_colour: [3]u8 = .{ 40, 34, 28 };

var thread: ?std.Thread = null;
/// The display has drawn a frame: the splash may go when its time is up.
var display_ready: std.atomic.Value(bool) = .init(false);
var close_asked: std.atomic.Value(bool) = .init(false);
var title16: [64]u16 = undefined;
var title_len: usize = 0;
var line16: [160]u16 = undefined;
var line_len: usize = 0;

// The window thread's own.
var icon: ?*anyopaque = null;
var title_font: ?*anyopaque = null;
var line_font: ?*anyopaque = null;
var shown_ms: u64 = 0;
var pad: c_int = 28;
var title_h: c_int = 0;
var line_h: c_int = 0;

/// Shows the splash with `line` under "dimna `version`". Returns at once; the window is
/// its own thread's. Without a thread or a window there is none, and nothing else changes.
pub fn show(version: []const u8, line: []const u8) void {
    var buf: [64]u8 = undefined;
    const title = std.fmt.bufPrint(&buf, "dimna {s}", .{version}) catch "dimna";
    title_len = std.unicode.utf8ToUtf16Le(&title16, title) catch 0;
    line_len = std.unicode.utf8ToUtf16Le(&line16, line[0..@min(line.len, line16.len)]) catch 0;
    thread = std.Thread.spawn(.{}, run, .{}) catch |e| {
        log.info("no splash window: {t}", .{e});
        return;
    };
}

/// The display has drawn its first frame.
pub fn ready() void {
    display_ready.store(true, .release);
}

/// Takes the splash away now and waits until it is gone.
pub fn close() void {
    close_asked.store(true, .release);
    if (thread) |t| {
        t.join();
        thread = null;
    }
}

fn run() void {
    // Sizes in pixels, as the other windows have them (it fails when set already).
    _ = w.SetProcessDpiAwarenessContext(w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    const instance = w.GetModuleHandleW(null);
    const brush = CreateSolidBrush(rgb(backing));
    defer _ = deleteBrush(brush);
    var class: w.WNDCLASSEXW = std.mem.zeroes(w.WNDCLASSEXW);
    class.cbSize = @sizeOf(w.WNDCLASSEXW);
    class.lpfnWndProc = wndProc;
    class.hInstance = instance;
    class.lpszClassName = class_name;
    class.hbrBackground = brush;
    const idc_arrow: usize = 32512;
    class.hCursor = LoadCursorW(null, idc_arrow);
    if (w.RegisterClassExW(&class) == 0) return;

    // The monitor the pointer is on: where the user is looking, having just clicked.
    var at: w.POINT = .{ .x = 0, .y = 0 };
    _ = w.GetCursorPos(&at);
    const monitor = w.MonitorFromPoint(at, w.MONITOR_DEFAULTTOPRIMARY);
    var mi: w.MONITORINFO = std.mem.zeroes(w.MONITORINFO);
    mi.cbSize = @sizeOf(w.MONITORINFO);
    _ = w.GetMonitorInfoW(monitor, &mi);
    const dpi: c_int = @intCast(@max(w.GetDpiForSystem(), 96));
    const scaled = struct {
        fn f(px: c_int, d: c_int) c_int {
            return @divTrunc(px * d + 48, 96);
        }
    }.f;

    const image_icon = 1;
    icon = LoadImageW(instance, icon_resource, image_icon, icon_px, icon_px, 0);
    const face = std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI");
    const cleartype = 5;
    title_font = CreateFontW(-scaled(20, dpi), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, cleartype, 0, face);
    line_font = CreateFontW(-scaled(15, dpi), 0, 0, 0, 400, 1, 0, 0, 1, 0, 0, cleartype, 0, face);
    defer _ = DeleteObject(title_font);
    defer _ = DeleteObject(line_font);
    pad = scaled(28, dpi);

    // The box: as wide as the icon or the longer text, with the same margin all round.
    var title_size: w.SIZE = .{ .cx = 0, .cy = scaled(26, dpi) };
    var line_size: w.SIZE = .{ .cx = 0, .cy = scaled(20, dpi) };
    const screen = w.GetDC(null);
    if (screen != null) {
        const before = SelectObject(screen, title_font);
        _ = GetTextExtentPoint32W(screen, &title16, @intCast(title_len), &title_size);
        _ = SelectObject(screen, line_font);
        _ = GetTextExtentPoint32W(screen, &line16, @intCast(line_len), &line_size);
        _ = SelectObject(screen, before);
        _ = w.ReleaseDC(null, screen);
    }
    title_h = title_size.cy;
    line_h = line_size.cy;
    const width: c_int = @max(icon_px, @max(title_size.cx, line_size.cx)) + 2 * pad;
    const height: c_int = pad + icon_px + scaled(16, dpi) + title_h + scaled(8, dpi) + line_h + pad;
    const x = mi.rcWork.left + @divTrunc(mi.rcWork.right - mi.rcWork.left - width, 2);
    const y = mi.rcWork.top + @divTrunc(mi.rcWork.bottom - mi.rcWork.top - height, 2);

    // Above every window, in no taskbar, and never taking the keyboard from anything.
    const ex_style: w.DWORD = w.WS_EX_TOPMOST | w.WS_EX_TOOLWINDOW | w.WS_EX_NOACTIVATE;
    const hwnd = w.CreateWindowExW(ex_style, class_name, class_name, w.WS_POPUP, x, y, width, height, null, null, instance, null);
    if (hwnd == null) return;
    shown_ms = w.GetTickCount64();
    _ = w.ShowWindow(hwnd, w.SW_SHOWNOACTIVATE);
    _ = w.UpdateWindow(hwnd);
    _ = w.SetTimer(hwnd, 1, 50, null);
    var msg: w.MSG = undefined;
    while (w.GetMessageW(&msg, null, 0, 0) > 0) {
        _ = w.TranslateMessage(&msg);
        _ = w.DispatchMessageW(&msg);
    }
}

fn wndProc(hwnd: w.HWND, msg: w.UINT, wp: w.WPARAM, lp: w.LPARAM) callconv(.c) w.LRESULT {
    switch (msg) {
        w.WM_PAINT => {
            var ps: w.PAINTSTRUCT = undefined;
            const dc = w.BeginPaint(hwnd, &ps);
            var rect: w.RECT = undefined;
            _ = w.GetClientRect(hwnd, &rect);
            const edge = CreateSolidBrush(rgb(edge_colour));
            _ = w.FrameRect(dc, &rect, edge);
            _ = deleteBrush(edge);
            const width = rect.right - rect.left;
            const di_normal = 3;
            if (icon != null) _ = DrawIconEx(dc, @divTrunc(width - icon_px, 2), pad, icon, icon_px, icon_px, 0, null, di_normal);
            const transparent = 1;
            _ = SetBkMode(dc, transparent);
            var size: w.SIZE = .{ .cx = 0, .cy = 0 };
            const before = SelectObject(dc, title_font);
            _ = SetTextColor(dc, rgb(title_colour));
            _ = GetTextExtentPoint32W(dc, &title16, @intCast(title_len), &size);
            const title_y = pad + icon_px + @divTrunc(pad * 16, 28);
            _ = TextOutW(dc, @divTrunc(width - size.cx, 2), title_y, &title16, @intCast(title_len));
            _ = SelectObject(dc, line_font);
            _ = SetTextColor(dc, rgb(line_colour));
            _ = GetTextExtentPoint32W(dc, &line16, @intCast(line_len), &size);
            _ = TextOutW(dc, @divTrunc(width - size.cx, 2), title_y + title_h + @divTrunc(pad * 8, 28), &line16, @intCast(line_len));
            _ = SelectObject(dc, before);
            _ = w.EndPaint(hwnd, &ps);
            return 0;
        },
        w.WM_TIMER => {
            if (splash.windowOver(w.GetTickCount64() - shown_ms, display_ready.load(.acquire), close_asked.load(.acquire))) _ = w.DestroyWindow(hwnd);
            return 0;
        },
        // A click anywhere on it sends it away.
        w.WM_LBUTTONDOWN, w.WM_RBUTTONDOWN, w.WM_MBUTTONDOWN => {
            _ = w.DestroyWindow(hwnd);
            return 0;
        },
        w.WM_DESTROY => {
            w.PostQuitMessage(0);
            return 0;
        },
        else => return w.DefWindowProcW(hwnd, msg, wp, lp),
    }
}
