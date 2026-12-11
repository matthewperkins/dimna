//! One Win32 window, with the input and timing the trace display needs. The Windows backend
//! of `window.zig`, which declares the types used here and says what a backend must keep.
//! The system's declarations are its headers', translated by the build (`win32.h`).
//!
//! Written and compiled on Linux for `x86_64-windows`; **not yet run on Windows**
//! (docs/plans/windows-port.md). What is assumed and not seen is marked "to check".
//!
//! A window belongs to the thread that made it: `init`, `pump` and `deinit` are called on
//! one thread, and the window's messages are handled inside its `pump`. Three windows on
//! three threads need nothing shared but the window class.
//!
//! What differs from the Wayland backend, and what the callers see of it:
//!
//! - **Sizes are pixels.** The process declares itself aware of each monitor's scale, so
//!   `width`, `height` and the pointer are in the pixels Vulkan draws; the first size is
//!   1280 x 800 at 100 % and grows with the system's scale.
//! - **`frame_ready` and the presentation times are worked out, not reported.** Windows
//!   has no frame callback and tells a Vulkan swapchain nothing about when a frame reached
//!   the screen. What is known is when the monitor refreshes: a thread of this file waits
//!   on each refresh of the monitor the first window is on (DXGI's `WaitForVBlank`,
//!   through `vblank_shim.c`) and keeps its time and period, on the clock `nowNs` reads.
//!   A frame handed over is taken as shown at the first refresh after that, and
//!   `frame_ready` is set then. That is right for a frame the screen takes directly at a
//!   refresh, and a refresh early for one the compositor puts together first (a window
//!   that is not fullscreen). Where DXGI gives no monitor, the compositor's own timing
//!   (`DwmGetCompositionTimingInfo`) is used instead; frames aimed at that hitched on the
//!   tower (2026-11-30). One monitor's refresh serves all windows: with monitors of
//!   different rates, a window on another is paced to the wrong one.
//! - **Frames shown at once (the present mode `immediate`, Windows' default) are another
//!   case**: the graphics driver can say when each was handed to the screen
//!   (`VK_KHR_present_wait`; gpu_vulkan.zig), and `pump` reports those times from
//!   `presents` (present_log.zig) instead. On the tower's driver that word comes when the
//!   frame is handed over, not at a refresh (seen 2026-11-30: 57 to 89 a second on a
//!   60 Hz screen), which is the truth for a frame shown mid-scan and useless for aiming
//!   at a refresh: so it is used for that mode only.
//! - **While the user drags the window's edge or title bar** (or has its menu open),
//!   Windows runs a loop of its own inside the handling of a message and does not come
//!   back until the button is let go. So that `pump` returns all the same and the display
//!   goes on drawing, messages are handled on a second stack of the same thread (a fiber):
//!   `pump` switches to it, and it switches back when the messages waiting are done or,
//!   inside Windows' loop, on a timer set for the length of the drag. The timer is
//!   Windows' ordinary one, 10 to 16 ms apart, so during a drag `pump` returns about 60
//!   times a second and no oftener.
//! - **Pinch** is not read: `Input.pinch` stays 1. A precision touchpad's two-finger scroll
//!   arrives as wheel messages and works.
//! - **Monitors** are named as Windows names them, without the `\\.\` in front:
//!   `DISPLAY1`, `DISPLAY2`. Fullscreen is a window without a frame that covers the
//!   monitor, which is what lets the graphics driver hand its frames to the screen
//!   directly.
//! - **A logoff or a shutdown** sets `closed`, as the user closing the window does, and
//!   asks Windows to wait until the program has ended. To check: that Windows does go on
//!   by itself once it has.
//! - `app_id` has no meaning here (a program may place its own windows).

const std = @import("std");
const w = @import("win32");
const os = @import("dimna").os;
const log = std.log.scoped(.window);

// What every backend and its callers agree on, declared once in window.zig.
const window = @import("window.zig");
const Key = window.Key;
const Cursor = window.Cursor;
const Input = window.Input;
const Presented = window.Presented;
const Target = @import("gpu.zig").Target;
const PresentLog = @import("present_log.zig").PresentLog;
const vb = @import("vblank_shim");

// The system's cursors are named by small numbers passed where a string goes; an odd one
// is not a valid address of 16-bit characters, so the name is declared as a number here.
extern "user32" fn LoadCursorW(instance: ?*anyopaque, name: usize) callconv(.winapi) w.HCURSOR;
extern "user32" fn DisableProcessWindowsGhosting() callconv(.winapi) void;
extern "user32" fn OpenInputDesktop(flags: u32, inherit: c_int, access: u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn CloseDesktop(desktop: *anyopaque) callconv(.winapi) c_int;

/// How often a window looks whether the user's screen is the one showing.
const away_check_ns = 200 * std.time.ns_per_ms;

/// Whether Windows' own screen is up in place of the user's: the lock screen, the
/// Ctrl+Alt+Del screen, a consent prompt. Those are on a desktop of their own, which a
/// program of the user's may not open; its own desktop it may.
fn screenAway() bool {
    const desktop_switchdesktop = 0x0100;
    const desktop = OpenInputDesktop(0, 0, desktop_switchdesktop) orelse return true;
    _ = CloseDesktop(desktop);
    return false;
}

/// How long the loop took to come back to its window (from `pumped_ns`, when `pump` last
/// returned, to `now_ns`), in seconds, if that was a second or more; null before the
/// first `pump` and for less. Past 5 s Windows takes a window for hung.
pub fn slowTurn(pumped_ns: i128, now_ns: i128) ?f64 {
    if (pumped_ns == 0 or now_ns - pumped_ns < std.time.ns_per_s) return null;
    return @as(f64, @floatFromInt(now_ns - pumped_ns)) / 1e9;
}

test "a loop that takes a second or more to come back to its window is said, with how long" {
    try std.testing.expectEqual(null, slowTurn(0, 9 * std.time.ns_per_s));
    try std.testing.expectEqual(null, slowTurn(1000, 1000 + 999 * std.time.ns_per_ms));
    try std.testing.expectEqual(1.0, slowTurn(1000, 1000 + std.time.ns_per_s).?);
    try std.testing.expectEqual(2.2, slowTurn(5 * std.time.ns_per_s, 7200 * std.time.ns_per_ms).?);
}
extern "user32" fn LoadIconW(instance: ?*anyopaque, name: usize) callconv(.winapi) w.HICON;
/// dimna's icon among the program's resources (packaging/windows/dimna.rc).
const icon_resource: usize = 1;
const idc_arrow = 32512;
const idc_hand = 32649;
const idc_size_all = 32646;

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("dimna");
/// The timer that runs while Windows is in a loop of its own (see the file's header).
const modal_timer = 0x64696D;

/// `window.run` on Windows: nothing to set up; `body` runs on the calling thread, inlined
/// into it.
pub inline fn run(comptime body: anytype, args: anytype) @TypeOf(@call(.auto, body, args)) {
    return @call(.always_inline, body, args);
}

const Monitor = struct {
    name_buf: [32]u8 = undefined,
    name_len: usize = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    fn name(self: *const Monitor) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

/// The monitor's refreshes as a steady clock, from the times a thread woke at each: a
/// refresh's time (`phase_ns`) and the period between two, both smoothed, since a wake is
/// late by a little and by a different little each time.
const RefreshFilter = struct {
    phase_ns: f64 = 0,
    period_ns: f64 = 0,
    last_ns: f64 = 0,
    /// A gap that did not fit the period: taken as the new period if the next one agrees
    /// with it (the monitor's rate changed), forgotten if not (one late wake).
    odd_gap_ns: f64 = 0,

    /// A refresh was seen at `t_ns`.
    fn add(self: *RefreshFilter, t_ns: f64) void {
        defer self.last_ns = t_ns;
        if (self.last_ns == 0) {
            self.phase_ns = t_ns;
            return;
        }
        const gap = t_ns - self.last_ns;
        // Between 1 and 1000 Hz, or the monitor slept or the thread was held up.
        if (gap < 1e6 or gap > 1e9) {
            self.phase_ns = t_ns;
            self.odd_gap_ns = 0;
            return;
        }
        if (self.period_ns != 0) {
            // The gap may span several refreshes (the thread missed some).
            const spanned = @max(1, @round(gap / self.period_ns));
            const one = gap / spanned;
            if (@abs(one - self.period_ns) < 0.1 * self.period_ns) {
                self.odd_gap_ns = 0;
                self.period_ns += 0.02 * (one - self.period_ns);
                const predicted = self.phase_ns + spanned * self.period_ns;
                const off = t_ns - predicted;
                // A quarter period off: not jitter, the refreshes have moved.
                self.phase_ns = if (@abs(off) > 0.25 * self.period_ns) t_ns else predicted + 0.1 * off;
                return;
            }
        }
        // No period yet, or a gap that does not fit it: two alike in a row make one.
        self.phase_ns = t_ns;
        if (self.odd_gap_ns != 0 and @abs(gap - self.odd_gap_ns) < 0.1 * self.odd_gap_ns) {
            self.period_ns = gap;
            self.odd_gap_ns = 0;
        } else self.odd_gap_ns = gap;
    }
};

/// The thread that times the monitor's refreshes, one for the process, started by the
/// first window, for the monitor that window is on. What it knows is read by every window.
const refresh_clock = struct {
    var started: std.atomic.Value(bool) = .init(false);
    /// A recent refresh on the clock `nowNs` reads, in ns (0: none yet), and the period.
    var phase_ns: std.atomic.Value(i64) = .init(0);
    var period_ns: std.atomic.Value(u32) = .init(0);

    fn start(hwnd: w.HWND) void {
        if (started.swap(true, .acq_rel)) return;
        const monitor = vb.dimna_vblank_open(hwnd) orelse {
            log.warn("DXGI has no monitor for the window: refresh times are the compositor's", .{});
            return;
        };
        const thread = std.Thread.spawn(.{}, timeRefreshes, .{monitor}) catch {
            vb.dimna_vblank_close(monitor);
            return;
        };
        thread.detach();
    }

    /// Never ends: the process's end ends it.
    fn timeRefreshes(monitor: *vb.DimnaVblank) void {
        _ = os.setThreadRealtime(0);
        var filter: RefreshFilter = .{};
        var seen: u64 = 0;
        while (true) {
            if (vb.dimna_vblank_wait(monitor) == 0) {
                // The monitor is asleep or gone: nothing to time.
                os.sleepNs(100 * std.time.ns_per_ms);
                continue;
            }
            filter.add(@floatFromInt(os.nowNs()));
            if (filter.period_ns == 0) continue;
            period_ns.store(@intFromFloat(filter.period_ns), .release);
            phase_ns.store(@intFromFloat(filter.phase_ns), .release);
            seen += 1;
            if (seen == 240) sayCompositorOffset(filter);
        }
    }

    /// Once, after four seconds: how far the compositor's timing is from the monitor's.
    fn sayCompositorOffset(filter: RefreshFilter) void {
        var info: w.DWM_TIMING_INFO = std.mem.zeroes(w.DWM_TIMING_INFO);
        info.cbSize = @sizeOf(w.DWM_TIMING_INFO);
        var per_s: w.LARGE_INTEGER = undefined;
        if (w.DwmGetCompositionTimingInfo(null, &info) != 0 or w.QueryPerformanceFrequency(&per_s) == 0 or per_s.QuadPart <= 0) return;
        const dwm_ns: f64 = @as(f64, @floatFromInt(info.qpcVBlank)) * 1e9 / @as(f64, @floatFromInt(per_s.QuadPart));
        const off = phaseOffset(dwm_ns, filter.phase_ns, filter.period_ns);
        log.info("the monitor refreshes every {d:.3} ms; the compositor's timing is {d:.2} ms off the monitor's", .{ filter.period_ns / 1e6, off / 1e6 });
    }
};

/// How far `a` is from the nearest of the times `b + k * period`, between minus and plus
/// half a period.
fn phaseOffset(a: f64, b: f64, period: f64) f64 {
    const m = @mod(a - b, period);
    return if (m > period / 2) m - period else m;
}

/// A frame handed over, and the refresh it is taken as shown at.
const Pending = struct { tag: u64, shown_ns: i128 };

var estimate_said: std.atomic.Value(bool) = .init(false);

pub const Window = struct {
    hwnd: w.HWND = null,
    /// A high-resolution timer for `pump`'s wait (an ordinary wait is 1 to 15 ms long,
    /// whatever is asked for); null where Windows refuses one.
    timer: w.HANDLE = null,
    /// DIMNA_KEY_DEBUG=1 logs keyboard focus and every key.
    key_debug: bool = false,

    /// The client area in pixels.
    width: u32 = 1280,
    height: u32 = 800,
    /// Set when the size changed; the renderer clears it after rebuilding the swapchain.
    resized: bool = true,
    closed: bool = false,
    /// True when a refresh has passed since the last frame was handed over.
    frame_ready: bool = true,
    /// The user's screen is not the one showing: Windows' own is (the lock screen, the
    /// Ctrl+Alt+Del screen, a prompt for an administrator's consent). Nothing is drawn
    /// meanwhile: the callers look at this before drawing, and `pump` keeps the windows
    /// answering Windows. Looked at every `away_check_ns` (`screenAway`).
    away: bool = false,
    away_checked_ns: i128 = 0,
    /// When `pump` last returned; and the window's name, for the message about a loop that
    /// was slow to come back to it (`slowTurn`).
    pumped_ns: i128 = 0,
    name_buf: [24]u8 = undefined,
    name_len: usize = 0,
    /// For a message only: 1, the number Linux gives its monotonic clock, since
    /// presentation times here are on the clock `nowNs` reads (the performance counter).
    presentation_clock: i64 = 1,

    input: Input = .{},
    cursor: Cursor = .default,
    cursors: [3]w.HCURSOR = @splat(null),
    /// Windows has been asked to say when the pointer leaves.
    tracking_leave: bool = false,
    /// The first half of a character sent as two 16-bit units.
    high_surrogate: u16 = 0,

    monitors: [8]Monitor = undefined,
    num_monitors: usize = 0,

    /// The performance counter's ticks per second.
    qpc_per_s: i64 = 0,
    /// A refresh's time and the refresh period, as last read from the compositor (0: not
    /// known, and then nothing is reported as presented).
    vblank_ns: i128 = 0,
    refresh_ns: u32 = 0,
    timing_read_ns: i128 = 0,
    /// When the frame last handed over is taken as shown.
    frame_at_ns: i128 = 0,
    pending: [32]Pending = undefined,
    num_pending: usize = 0,
    presented: [64]Presented = undefined,
    num_presented: usize = 0,
    /// Frames the renderer saw shown (see the file's header), and the event its thread
    /// sets for each, which `pump` waits on with the window's messages.
    presents: PresentLog = .{},
    shown_event: w.HANDLE = null,
    /// The tag of the frame last handed over, while the driver's word for it is awaited.
    awaited_tag: u64 = 0,

    /// The thread's own stack as a fiber, and the fiber that handles messages (see the
    /// file's header); null where Windows gave none, and then messages are handled on the
    /// thread's stack and a drag stops the display.
    main_fiber: ?*anyopaque = null,
    pump_fiber: ?*anyopaque = null,
    /// This `init` made the thread a fiber (and `deinit` makes it a thread again).
    converted: bool = false,
    /// The message fiber is running.
    in_pump_fiber: bool = false,
    /// Windows is in a loop of its own (a drag, a menu), with the timer set.
    in_modal: bool = false,

    /// Creates the window on the calling thread, which must be the one that calls `pump`.
    /// `self` must stay at a fixed address.
    pub fn init(self: *Window, title: [:0]const u8, app_id: [:0]const u8, key_debug: bool) !void {
        _ = app_id;
        self.* = .{ .key_debug = key_debug };
        self.name_len = @min(title.len, self.name_buf.len);
        @memcpy(self.name_buf[0..self.name_len], title[0..self.name_len]);
        // No "not responding" ghost in place of a window that is slow to answer: the ghost
        // offers to close the program, which here would end a recording. A window that
        // does not answer for a while is said in the log instead (`slowTurn`).
        DisableProcessWindowsGhosting();
        // Sizes in pixels on every monitor. It fails when already set, by an earlier
        // window of this process: that is the state wanted.
        _ = w.SetProcessDpiAwarenessContext(w.DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        var per_s: w.LARGE_INTEGER = undefined;
        _ = w.QueryPerformanceFrequency(&per_s);
        self.qpc_per_s = per_s.QuadPart;

        const instance = w.GetModuleHandleW(null);
        var class: w.WNDCLASSEXW = std.mem.zeroes(w.WNDCLASSEXW);
        class.cbSize = @sizeOf(w.WNDCLASSEXW);
        class.lpfnWndProc = wndProc;
        class.hInstance = instance;
        class.lpszClassName = class_name;
        // dimna's icon, for the title bar, the taskbar and Alt-Tab. Windows takes the small
        // one from the same resource. Null where the program has none (the tests'): the
        // system's icon then.
        class.hIcon = LoadIconW(instance, icon_resource);
        // The class is the process's: the second window's thread finds it there.
        if (w.RegisterClassExW(&class) == 0 and w.GetLastError() != w.ERROR_CLASS_ALREADY_EXISTS) return error.Win32WindowClass;

        // Before the window: its first messages come during `CreateWindowExW`, on this stack.
        if (w.IsThreadAFiber() == 0) {
            self.main_fiber = w.ConvertThreadToFiber(null);
            self.converted = self.main_fiber != null;
            if (self.main_fiber != null) self.pump_fiber = w.CreateFiber(256 * 1024, pumpFiber, self);
        }
        if (self.pump_fiber == null) log.info("no second stack for the window's messages: the display stands still while the window is dragged", .{});
        errdefer self.freeFibers();

        self.cursors = .{ LoadCursorW(null, idc_arrow), LoadCursorW(null, idc_hand), LoadCursorW(null, idc_size_all) };
        self.listMonitors();

        const style: w.DWORD = w.WS_OVERLAPPEDWINDOW;
        const dpi = w.GetDpiForSystem();
        var rect: w.RECT = .{
            .left = 0,
            .top = 0,
            .right = @intCast(@as(u64, self.width) * dpi / 96),
            .bottom = @intCast(@as(u64, self.height) * dpi / 96),
        };
        _ = w.AdjustWindowRectExForDpi(&rect, style, 0, 0, dpi);
        var title_buf: [256:0]u16 = undefined;
        self.hwnd = w.CreateWindowExW(
            0,
            class_name,
            wide(&title_buf, title),
            style,
            w.CW_USEDEFAULT,
            w.CW_USEDEFAULT,
            rect.right - rect.left,
            rect.bottom - rect.top,
            null,
            null,
            instance,
            self,
        );
        if (self.hwnd == null) return error.Win32Window;
        errdefer _ = w.DestroyWindow(self.hwnd);
        var client: w.RECT = undefined;
        if (w.GetClientRect(self.hwnd, &client) != 0 and client.right > 0 and client.bottom > 0) {
            self.width = @intCast(client.right);
            self.height = @intCast(client.bottom);
        }
        self.resized = true;
        self.shown_event = w.CreateEventW(null, 0, 0, null);
        if (self.shown_event != null) {
            self.presents.wake = onShown;
            self.presents.wake_context = self.shown_event;
        }
        self.timer = w.CreateWaitableTimerExW(null, null, w.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, w.TIMER_ALL_ACCESS);
        if (self.timer == null) log.info("no high-resolution timer: the window's waits are a millisecond or more longer than asked", .{});
        _ = w.ShowWindow(self.hwnd, w.SW_SHOWNORMAL);
        refresh_clock.start(self.hwnd);

        self.readTiming(os.nowNs());
        if (!estimate_said.swap(true, .acq_rel)) {
            if (self.refresh_ns == 0)
                log.warn("the compositor gives no refresh timing: display latency cannot be estimated", .{})
            else
                log.info("refresh {d:.2} ms; a frame aimed at a refresh is taken as shown at the first one after it is handed over (Windows does not report it): its latency figures are estimates", .{@as(f64, @floatFromInt(self.refresh_ns)) / 1e6});
        }
    }

    pub fn deinit(self: *Window) void {
        if (self.hwnd != null) _ = w.DestroyWindow(self.hwnd);
        self.hwnd = null;
        if (self.timer != null) _ = w.CloseHandle(self.timer);
        self.timer = null;
        // The renderer, whose thread sets it, is gone before its window.
        if (self.shown_event != null) _ = w.CloseHandle(self.shown_event);
        self.shown_event = null;
        self.freeFibers();
    }

    /// From the renderer's waiting thread: a frame was shown.
    fn onShown(context: ?*anyopaque) void {
        _ = w.SetEvent(context);
    }

    fn freeFibers(self: *Window) void {
        if (self.pump_fiber) |f| w.DeleteFiber(f);
        self.pump_fiber = null;
        if (self.converted) _ = w.ConvertFiberToThread();
        self.converted = false;
        self.main_fiber = null;
    }

    /// The message fiber: handles what is waiting, then gives the thread back to `pump`,
    /// for ever. It never returns (a fiber's return would end the thread).
    fn pumpFiber(param: ?*anyopaque) callconv(.c) void {
        const self: *Window = @ptrCast(@alignCast(param.?));
        while (true) {
            drainMessages();
            self.in_pump_fiber = false;
            w.SwitchToFiber(self.main_fiber);
        }
    }

    fn drainMessages() void {
        var msg: w.MSG = undefined;
        while (w.PeekMessageW(&msg, null, 0, 0, w.PM_REMOVE) != 0) {
            _ = w.TranslateMessage(&msg);
            _ = w.DispatchMessageW(&msg);
        }
    }

    /// Makes the window fullscreen on the monitor with this name (`DISPLAY1`): no frame,
    /// covering the monitor. Returns false if there is no such monitor.
    pub fn fullscreenOn(self: *Window, monitor: []const u8) bool {
        for (self.monitors[0..self.num_monitors]) |*m| {
            if (!std.ascii.eqlIgnoreCase(m.name(), monitor)) continue;
            const style: w.DWORD = w.WS_POPUP | w.WS_VISIBLE;
            _ = w.SetWindowLongPtrW(self.hwnd, w.GWL_STYLE, style);
            _ = w.SetWindowPos(self.hwnd, null, m.x, m.y, m.width, m.height, w.SWP_FRAMECHANGED | w.SWP_NOZORDER | w.SWP_NOOWNERZORDER);
            return true;
        }
        return false;
    }

    /// Nothing to declare on Windows.
    pub fn declareLowLatency(self: *Window) bool {
        _ = self;
        return false;
    }

    /// Nothing to ask on Windows: tearing is the GPU's present mode (`immediate`), and
    /// whether a window that is not fullscreen may tear is the compositor's and the
    /// graphics driver's decision.
    pub fn preferTearing(self: *Window) bool {
        _ = self;
        return true;
    }

    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        var buf: [256:0]u16 = undefined;
        _ = w.SetWindowTextW(self.hwnd, wide(&buf, title));
    }

    /// What the GPU draws into: this window, of this program.
    pub fn gpuTarget(self: *Window) Target {
        return .{ .hinstance = @ptrCast(w.GetModuleHandleW(null)), .hwnd = @ptrCast(self.hwnd), .presents = &self.presents };
    }

    /// The name (`DISPLAY1`, ...) of monitor `i`, or null past the last one.
    pub fn monitorName(self: *const Window, i: usize) ?[]const u8 {
        return if (i < self.num_monitors) self.monitors[i].name() else null;
    }

    /// The times given are refreshes on the performance counter, which `clock.nowNs` reads.
    pub fn presentsOnNowClock(self: *const Window) bool {
        _ = self;
        return true;
    }

    /// Handles the window's messages, waiting up to `timeout_ms` (negative: no limit) for
    /// some to arrive, and no longer than until the frame last handed over is shown.
    pub fn pump(self: *Window, timeout_ms: i32) !void {
        var wait_ns: i128 = if (timeout_ms < 0) std.math.maxInt(i64) else @as(i128, timeout_ms) * std.time.ns_per_ms;
        const before = os.nowNs();
        // The loop was away from this window for long: Windows had no answer from it
        // meanwhile, and past 5 s takes a window for hung.
        if (slowTurn(self.pumped_ns, before)) |s| log.warn("window \"{s}\": its loop took {d:.1} s to come back to it; Windows had no answer from it meanwhile", .{ self.name_buf[0..self.name_len], s });
        if (before - self.away_checked_ns >= away_check_ns) {
            self.away_checked_ns = before;
            const away = screenAway();
            if (away != self.away) {
                self.away = away;
                if (away) {
                    log.info("window \"{s}\": Windows' own screen is up (locked, Ctrl+Alt+Del, a consent prompt): not drawing until the desktop is back", .{self.name_buf[0..self.name_len]});
                } else {
                    log.info("window \"{s}\": the desktop is back: drawing again", .{self.name_buf[0..self.name_len]});
                    // The screen's mode may have changed meanwhile: the swapchain is made anew.
                    self.resized = true;
                    self.frame_ready = true;
                }
            }
        }
        if (!self.frame_ready or self.num_pending > 0) wait_ns = @min(wait_ns, @max(self.frame_at_ns - before, 0));
        if (wait_ns > 0) self.wait(wait_ns, timeout_ms < 0 and self.frame_ready and self.num_pending == 0);

        if (self.pump_fiber) |fiber| {
            // It comes back when the messages are done, or from inside a drag on its timer.
            self.in_pump_fiber = true;
            w.SwitchToFiber(fiber);
        } else drainMessages();

        const now = os.nowNs();
        if (now - self.timing_read_ns > 100 * std.time.ns_per_ms) self.readTiming(now);
        // What the driver reported as shown.
        while (self.presents.take()) |shown| {
            if (self.num_presented < self.presented.len) {
                self.presented[self.num_presented] = .{ .tag = shown.tag, .time_ns = shown.time_ns, .refresh_ns = self.refresh_ns };
                self.num_presented += 1;
            }
            if (shown.tag >= self.awaited_tag) self.frame_ready = true;
        }
        if (!self.frame_ready and now >= self.frame_at_ns) self.frame_ready = true;
        self.pumped_ns = now;
        var kept: usize = 0;
        for (self.pending[0..self.num_pending]) |p| {
            if (p.shown_ns > now) {
                self.pending[kept] = p;
                kept += 1;
            } else if (self.num_presented < self.presented.len) {
                self.presented[self.num_presented] = .{ .tag = p.tag, .time_ns = p.shown_ns, .refresh_ns = self.refresh_ns };
                self.num_presented += 1;
            }
        }
        self.num_pending = kept;
    }

    /// Waits for a message or for `ns` to pass (`forever`: for a message only).
    fn wait(self: *Window, ns: i128, forever: bool) void {
        const flags: w.DWORD = w.MWMO_INPUTAVAILABLE;
        if (forever) {
            const count: w.DWORD = if (self.shown_event != null) 1 else 0;
            _ = w.MsgWaitForMultipleObjectsEx(count, &self.shown_event, w.INFINITE, w.QS_ALLINPUT, flags);
            return;
        }
        const ms: w.DWORD = @intCast(@min(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms), 60_000));
        // Besides messages: the timer, and a frame reported as shown.
        var handles: [2]w.HANDLE = undefined;
        var n: w.DWORD = 0;
        if (self.shown_event != null) {
            handles[n] = self.shown_event;
            n += 1;
        }
        if (self.timer != null) {
            // Negative: from now, in units of 100 ns.
            var due: w.LARGE_INTEGER = undefined;
            due.QuadPart = -@as(i64, @intCast(@max(@divFloor(@min(ns, 60 * std.time.ns_per_s), 100), 1)));
            if (w.SetWaitableTimer(self.timer, &due, 0, null, null, 0) != 0) {
                handles[n] = self.timer;
                // The limit in milliseconds is a second net under the timer.
                _ = w.MsgWaitForMultipleObjectsEx(n + 1, &handles, ms + 20, w.QS_ALLINPUT, flags);
                return;
            }
        }
        _ = w.MsgWaitForMultipleObjectsEx(n, &handles, ms, w.QS_ALLINPUT, flags);
    }

    /// Returns what the user did since the last call and starts collecting anew.
    pub fn takeInput(self: *Window) Input {
        const in = self.input;
        self.input.scroll_x = 0;
        self.input.scroll_y = 0;
        self.input.pinch = 1;
        self.input.num_keys = 0;
        self.input.clicks = 0;
        self.input.right_clicks = 0;
        self.input.middle_clicks = 0;
        self.input.text_len = 0;
        return in;
    }

    /// Returns the frames taken as presented since the last call (valid until the next
    /// `pump`).
    pub fn takePresented(self: *Window) []const Presented {
        const n = self.num_presented;
        self.num_presented = 0;
        return self.presented[0..n];
    }

    /// Call right before a frame is handed over (vkQueuePresentKHR): the next frame is
    /// wanted, and this one taken as shown, at the first refresh after now.
    pub fn beforePresent(self: *Window, tag: u64) void {
        const now = os.nowNs();
        self.frame_ready = false;
        self.presents.next_tag = tag;
        if (self.presents.reporting.load(.acquire)) {
            // The driver will say; if it has not after two refreshes (a covered window),
            // the next frame is wanted anyway.
            self.awaited_tag = tag;
            const refresh: i128 = if (self.refresh_ns != 0) self.refresh_ns else 17 * std.time.ns_per_ms;
            self.frame_at_ns = now + 2 * refresh;
            return;
        }
        if (refreshAfter(self.vblank_ns, self.refresh_ns, now)) |shown| {
            self.frame_at_ns = shown;
            if (self.num_pending < self.pending.len) {
                self.pending[self.num_pending] = .{ .tag = tag, .shown_ns = shown };
                self.num_pending += 1;
            }
        } else {
            // No timing: the next `pump` says the next frame is wanted.
            self.frame_at_ns = now;
        }
    }

    /// The pointer's shape over this window: the arrow, a hand over something that can be
    /// dragged, or the four arrows while it is dragged.
    pub fn setCursor(self: *Window, cursor: Cursor) void {
        if (cursor == self.cursor) return;
        self.cursor = cursor;
        if (self.input.pointer_inside) _ = w.SetCursor(self.cursors[@backingInt(cursor)]);
    }

    // ------------------------------------------------------------------ timing

    fn qpcNs(self: *const Window, count: u64) i128 {
        return @divFloor(@as(i128, count) * std.time.ns_per_s, @max(self.qpc_per_s, 1));
    }

    /// The compositor's last refresh and its period.
    fn readTiming(self: *Window, now: i128) void {
        self.timing_read_ns = now;
        // The monitor's own, where the thread that times it has it.
        const period_ns = refresh_clock.period_ns.load(.acquire);
        if (period_ns != 0) {
            self.vblank_ns = refresh_clock.phase_ns.load(.acquire);
            self.refresh_ns = period_ns;
            return;
        }
        var info: w.DWM_TIMING_INFO = std.mem.zeroes(w.DWM_TIMING_INFO);
        info.cbSize = @sizeOf(w.DWM_TIMING_INFO);
        if (w.DwmGetCompositionTimingInfo(null, &info) != 0) return;
        const period = self.qpcNs(info.qpcRefreshPeriod);
        // Between 1 and 1000 Hz, or it is not a monitor's.
        if (period < std.time.ns_per_ms or period > std.time.ns_per_s) return;
        self.vblank_ns = self.qpcNs(info.qpcVBlank);
        self.refresh_ns = @intCast(period);
    }

    // ------------------------------------------------------------------ monitors

    fn listMonitors(self: *Window) void {
        self.num_monitors = 0;
        _ = w.EnumDisplayMonitors(null, null, onMonitor, @bitCast(@intFromPtr(self)));
    }

    fn onMonitor(monitor: w.HMONITOR, _: w.HDC, _: w.LPRECT, param: w.LPARAM) callconv(.c) w.WINBOOL {
        const self: *Window = @ptrFromInt(@as(usize, @bitCast(param)));
        if (self.num_monitors == self.monitors.len) return 0;
        var info: w.MONITORINFOEXW = std.mem.zeroes(w.MONITORINFOEXW);
        // The longer structure begins with the shorter one, whose size field says which.
        const base: *w.MONITORINFO = @ptrCast(&info);
        base.cbSize = @sizeOf(w.MONITORINFOEXW);
        if (w.GetMonitorInfoW(monitor, base) == 0) return 1;
        const m = &self.monitors[self.num_monitors];
        m.* = .{
            .x = base.rcMonitor.left,
            .y = base.rcMonitor.top,
            .width = base.rcMonitor.right - base.rcMonitor.left,
            .height = base.rcMonitor.bottom - base.rcMonitor.top,
        };
        m.name_len = monitorNameOf(&m.name_buf, std.mem.sliceTo(&info.szDevice, 0));
        if (m.name_len > 0) self.num_monitors += 1;
        return 1;
    }

    // ------------------------------------------------------------------ messages

    fn wndProc(hwnd: w.HWND, msg: w.UINT, wp: w.WPARAM, lp: w.LPARAM) callconv(.c) w.LRESULT {
        if (msg == w.WM_NCCREATE) {
            // The window's first message: keep the `Window` it was created for.
            const created: *const w.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lp)));
            _ = w.SetWindowLongPtrW(hwnd, w.GWLP_USERDATA, @bitCast(@intFromPtr(created.lpCreateParams)));
            return w.DefWindowProcW(hwnd, msg, wp, lp);
        }
        const user: usize = @bitCast(w.GetWindowLongPtrW(hwnd, w.GWLP_USERDATA));
        if (user == 0) return w.DefWindowProcW(hwnd, msg, wp, lp);
        const self: *Window = @ptrFromInt(user);
        return self.handle(hwnd, msg, wp, lp) orelse w.DefWindowProcW(hwnd, msg, wp, lp);
    }

    /// Handles one message; null: Windows does what it does by itself.
    fn handle(self: *Window, hwnd: w.HWND, msg: w.UINT, wp: w.WPARAM, lp: w.LPARAM) ?w.LRESULT {
        const in = &self.input;
        const lparam: usize = @bitCast(lp);
        switch (msg) {
            w.WM_CLOSE => {
                self.closed = true;
                return 0;
            },
            // A logoff or a shutdown: taken as the window being closed, so the program ends
            // as it does then, closing a recording in progress first. Windows is told to
            // wait for that (it shows the reason to the user); it goes on when the process
            // has ended. Without this Windows may end the process before the recording's
            // last blocks and its index are written.
            w.WM_QUERYENDSESSION => {
                self.closed = true;
                _ = w.ShutdownBlockReasonCreate(hwnd, std.unicode.utf8ToUtf16LeStringLiteral("dimna is closing its recording"));
                return 0;
            },
            w.WM_SIZE => {
                // A minimised window has no size; the last one is kept.
                const width: u32 = @intCast(lparam & 0xFFFF);
                const height: u32 = @intCast((lparam >> 16) & 0xFFFF);
                if (wp != w.SIZE_MINIMIZED and width > 0 and height > 0 and (width != self.width or height != self.height)) {
                    self.width = width;
                    self.height = height;
                    self.resized = true;
                }
                return 0;
            },
            // Windows begins a loop of its own (a drag of the frame, the window's menu) and
            // will not come back until it is over: a timer brings `pump` back meanwhile.
            w.WM_ENTERSIZEMOVE, w.WM_ENTERMENULOOP => {
                if (self.pump_fiber != null and !self.in_modal) {
                    self.in_modal = w.SetTimer(hwnd, modal_timer, 1, null) != 0;
                }
                return null;
            },
            w.WM_EXITSIZEMOVE, w.WM_EXITMENULOOP => {
                if (self.in_modal) _ = w.KillTimer(hwnd, modal_timer);
                self.in_modal = false;
                return null;
            },
            w.WM_TIMER => {
                if (wp != modal_timer) return null;
                // Back to `pump`'s caller; the next `pump` comes back to here, and Windows'
                // loop goes on from where it was.
                if (self.in_modal and self.in_pump_fiber) {
                    self.in_pump_fiber = false;
                    w.SwitchToFiber(self.main_fiber);
                }
                return 0;
            },
            // Vulkan draws all of it.
            w.WM_ERASEBKGND => return 1,
            w.WM_PAINT => {
                _ = w.ValidateRect(hwnd, null);
                return 0;
            },
            w.WM_SETCURSOR => {
                if ((lparam & 0xFFFF) != w.HTCLIENT) return null;
                _ = w.SetCursor(self.cursors[@backingInt(self.cursor)]);
                return 1;
            },
            w.WM_MOUSEMOVE => {
                in.pointer_x = @floatFromInt(signed16(lparam));
                in.pointer_y = @floatFromInt(signed16(lparam >> 16));
                in.pointer_inside = true;
                if (!self.tracking_leave) {
                    var track: w.TRACKMOUSEEVENT = std.mem.zeroes(w.TRACKMOUSEEVENT);
                    track.cbSize = @sizeOf(w.TRACKMOUSEEVENT);
                    track.dwFlags = w.TME_LEAVE;
                    track.hwndTrack = hwnd;
                    self.tracking_leave = w.TrackMouseEvent(&track) != 0;
                }
                self.readModifiers();
                return 0;
            },
            w.WM_MOUSELEAVE => {
                self.tracking_leave = false;
                in.pointer_inside = false;
                return 0;
            },
            w.WM_LBUTTONDOWN => {
                in.clicks += 1;
                in.left_down = true;
                // The drag goes on when the pointer leaves the window.
                _ = w.SetCapture(hwnd);
                self.readModifiers();
                return 0;
            },
            w.WM_LBUTTONUP => {
                in.left_down = false;
                _ = w.ReleaseCapture();
                return 0;
            },
            w.WM_CAPTURECHANGED => {
                in.left_down = false;
                in.middle_down = false;
                in.right_down = false;
                return 0;
            },
            w.WM_RBUTTONDOWN => {
                in.right_clicks += 1;
                in.right_down = true;
                // The drag goes on when the pointer leaves the window.
                _ = w.SetCapture(hwnd);
                self.readModifiers();
                return 0;
            },
            w.WM_RBUTTONUP => {
                in.right_down = false;
                _ = w.ReleaseCapture();
                return 0;
            },
            w.WM_MBUTTONDOWN => {
                in.middle_clicks += 1;
                in.middle_down = true;
                // The drag goes on when the pointer leaves the window.
                _ = w.SetCapture(hwnd);
                self.readModifiers();
                return 0;
            },
            w.WM_MBUTTONUP => {
                in.middle_down = false;
                _ = w.ReleaseCapture();
                return 0;
            },
            w.WM_MOUSEWHEEL => {
                self.readModifiers();
                in.scroll_y += wheelUnits(signed16(wp >> 16), .vertical);
                return 0;
            },
            w.WM_MOUSEHWHEEL => {
                self.readModifiers();
                in.scroll_x += wheelUnits(signed16(wp >> 16), .horizontal);
                return 0;
            },
            w.WM_KEYDOWN, w.WM_SYSKEYDOWN => {
                self.readModifiers();
                // Bit 30: the key was already down, so this is the keyboard's repeat.
                const repeat = (lparam & (1 << 30)) != 0;
                const key = keyOf(@intCast(wp & 0xFFFF_FFFF));
                if (self.key_debug) log.info("key 0x{x} pressed{s}: {?}", .{ wp, if (repeat) " (repeat)" else "", key });
                if (!repeat and in.num_keys < in.keys.len) if (key) |k| {
                    in.keys[in.num_keys] = k;
                    in.num_keys += 1;
                };
                // With Alt, Windows goes on to its own keys (Alt+F4).
                return if (msg == w.WM_KEYDOWN) 0 else null;
            },
            w.WM_KEYUP, w.WM_SYSKEYUP => {
                self.readModifiers();
                if (self.key_debug) log.info("key 0x{x} released", .{wp});
                return if (msg == w.WM_KEYUP) 0 else null;
            },
            w.WM_CHAR => {
                if ((lparam & (1 << 30)) == 0) self.typed(@intCast(wp & 0xFFFF));
                return 0;
            },
            // Alt with a character: nothing typed, and no beep for a menu that is not there.
            // Alt+Space stays the window's own menu.
            w.WM_SYSCHAR => return if (wp == ' ') null else 0,
            w.WM_SYSCOMMAND => {
                // Alt or F10 alone would put the keyboard in the (absent) menu until the next key.
                if ((wp & 0xFFF0) == w.SC_KEYMENU and lparam != ' ') return 0;
                return null;
            },
            w.WM_SETFOCUS => {
                if (self.key_debug) log.info("keyboard focus: gained", .{});
                self.readModifiers();
                return 0;
            },
            w.WM_KILLFOCUS => {
                if (self.key_debug) log.info("keyboard focus: lost", .{});
                in.shift = false;
                in.ctrl = false;
                in.alt = false;
                self.high_surrogate = 0;
                return 0;
            },
            w.WM_DISPLAYCHANGE => {
                self.listMonitors();
                return null;
            },
            else => return null,
        }
    }

    /// The modifiers as they were when the message being handled was sent.
    fn readModifiers(self: *Window) void {
        self.input.shift = w.GetKeyState(w.VK_SHIFT) < 0;
        self.input.ctrl = w.GetKeyState(w.VK_CONTROL) < 0;
        self.input.alt = w.GetKeyState(w.VK_MENU) < 0;
    }

    /// One 16-bit unit of what a key press typed.
    fn typed(self: *Window, unit: u16) void {
        const cp = codePoint(&self.high_surrogate, unit) orelse return;
        appendText(&self.input, cp);
    }
};

/// The key a virtual-key code stands for: a named key, or the character the key types
/// without modifiers in the layout in use; null for a key dimna has no use for.
fn keyOf(vk: u32) ?Key {
    return switch (vk) {
        w.VK_ESCAPE => .{ .named = .escape },
        w.VK_RETURN => .{ .named = .enter },
        w.VK_BACK => .{ .named = .backspace },
        w.VK_TAB => .{ .named = .tab },
        w.VK_HOME => .{ .named = .home },
        w.VK_END => .{ .named = .end },
        w.VK_PRIOR => .{ .named = .page_up },
        w.VK_NEXT => .{ .named = .page_down },
        w.VK_LEFT => .{ .named = .left },
        w.VK_UP => .{ .named = .up },
        w.VK_RIGHT => .{ .named = .right },
        w.VK_DOWN => .{ .named = .down },
        // VK_F12.
        0x7B => .{ .named = .f12 },
        // VK_NUMPAD7 to 9: with NumLock on only. Off, Windows gives Home, Up and PgUp,
        // which are those keys here too.
        0x67 => .{ .named = .kp7 },
        0x68 => .{ .named = .kp8 },
        0x69 => .{ .named = .kp9 },
        else => charKey(w.MapVirtualKeyW(vk, w.MAPVK_VK_TO_CHAR)),
    };
}

/// From what `MapVirtualKeyW` gives for a key: its character without modifiers, a letter in
/// upper case, with the top bit set for a key that only adds an accent to the next one.
fn charKey(mapped: u32) ?Key {
    const c = mapped & 0x7FFF_FFFF;
    if (c < 0x20 or c > 0x7e) return null;
    return .{ .char = std.ascii.toLower(@intCast(c)) };
}

/// A wheel message's amount in the callers' unit: about 15 for one click of a wheel (which
/// Windows counts as 120), positive down or to the right. Windows counts a turn away from
/// the user (up) and a tilt to the right as positive.
fn wheelUnits(delta: i16, axis: enum { vertical, horizontal }) f64 {
    const units = @as(f64, @floatFromInt(delta)) * 15.0 / 120.0;
    return if (axis == .vertical) -units else units;
}

fn signed16(bits: usize) i16 {
    return @bitCast(@as(u16, @truncate(bits)));
}

/// The first refresh after `t`, counted on from a known one; null while none is known.
fn refreshAfter(vblank_ns: i128, refresh_ns: u32, t: i128) ?i128 {
    if (refresh_ns == 0) return null;
    const period: i128 = refresh_ns;
    return vblank_ns + (@divFloor(t - vblank_ns, period) + 1) * period;
}

/// The character a 16-bit unit completes: itself, or with the first half kept in `high`
/// from the unit before. Null for a first half (kept) and for a half without its other.
fn codePoint(high: *u16, unit: u16) ?u21 {
    if (unit >= 0xD800 and unit <= 0xDBFF) {
        high.* = unit;
        return null;
    }
    defer high.* = 0;
    if (unit >= 0xDC00 and unit <= 0xDFFF) {
        if (high.* == 0) return null;
        return 0x10000 + ((@as(u21, high.* - 0xD800) << 10) | (unit - 0xDC00));
    }
    return unit;
}

/// Adds a typed character to `in.text` as UTF-8, if it is one that shows (not a control
/// character, which is what Ctrl with a letter sends) and there is room for all of it.
fn appendText(in: *Input, cp: u21) void {
    if (cp < 0x20 or cp == 0x7f) return;
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &utf8) catch return;
    if (in.text_len + n > in.text.len) return;
    @memcpy(in.text[in.text_len..][0..n], utf8[0..n]);
    in.text_len += n;
}

/// A monitor's name from the system's device name (`\\.\DISPLAY1`): what follows the last
/// backslash, as ASCII. Returns its length (0: no usable name).
fn monitorNameOf(buf: *[32]u8, device: []const u16) usize {
    var start: usize = 0;
    for (device, 0..) |unit, i| {
        if (unit == '\\') start = i + 1;
    }
    var n: usize = 0;
    for (device[start..]) |unit| {
        if (unit < 0x21 or unit > 0x7e or n == buf.len) return 0;
        buf[n] = @intCast(unit);
        n += 1;
    }
    return n;
}

/// `text` as zero-terminated UTF-16 in `buf`, cut where it does not fit; empty if it is
/// not UTF-8.
fn wide(buf: *[256:0]u16, text: []const u8) [*:0]const u16 {
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(text) catch std.unicode.Utf8View.initComptime("")).iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp >= 0x10000) {
            if (n + 2 > buf.len) break;
            const v = cp - 0x10000;
            buf[n] = @intCast(0xD800 + (v >> 10));
            buf[n + 1] = @intCast(0xDC00 + (v & 0x3FF));
            n += 2;
        } else {
            if (n + 1 > buf.len) break;
            buf[n] = @intCast(cp);
            n += 1;
        }
    }
    buf[n] = 0;
    return buf[0..n :0];
}

const testing = std.testing;

test "the first refresh after a time, from a refresh before or after it" {
    // 60 Hz from a refresh at 1 s.
    const period = 16_666_667;
    const base = 1_000_000_000;
    try testing.expectEqual(base + period, refreshAfter(base, period, base + 1).?);
    try testing.expectEqual(base + 3 * period, refreshAfter(base, period, base + 2 * period + 5).?);
    // On a refresh exactly: the next one (that one has begun).
    try testing.expectEqual(base + period, refreshAfter(base, period, base).?);
    // The known refresh is slightly ahead of the time asked about.
    try testing.expectEqual(base, refreshAfter(base, period, base - 1).?);
    try testing.expectEqual(base - period, refreshAfter(base, period, base - period - 1).?);
    try testing.expectEqual(null, refreshAfter(base, 0, base));
}

test "wheel: 15 per click, positive down and right" {
    try testing.expectEqual(-15, wheelUnits(120, .vertical));
    try testing.expectEqual(15, wheelUnits(-120, .vertical));
    try testing.expectEqual(15, wheelUnits(120, .horizontal));
    try testing.expectEqual(-3.75, wheelUnits(30, .vertical));
    try testing.expectEqual(-5, signed16(0xFFFB));
    try testing.expectEqual(120, signed16(0x1234_0078));
}

test "keys from what the layout maps: letters in lower case, accents' top bit dropped" {
    try testing.expectEqual(Key{ .char = 'r' }, charKey('R').?);
    try testing.expectEqual(Key{ .char = '/' }, charKey('/').?);
    try testing.expectEqual(Key{ .char = ' ' }, charKey(' ').?);
    try testing.expectEqual(Key{ .char = '`' }, charKey(0x8000_0000 | '`').?);
    // No character (Shift, F5), and a letter outside ASCII: not ours.
    try testing.expectEqual(null, charKey(0));
    try testing.expectEqual(null, charKey(0xE9));
}

test "typed text: UTF-8 from 16-bit units, pairs joined, control characters left out" {
    var in: Input = .{};
    var high: u16 = 0;
    for ([_]u16{ 'a', 0x03, 0xE9, 0xD83D, 0xDE00, 0x7f, 0xDC00, 0x0633 }) |unit| {
        if (codePoint(&high, unit)) |cp| appendText(&in, cp);
    }
    try testing.expectEqualStrings("a\u{e9}\u{1F600}\u{633}", in.text[0..in.text_len]);
    // What does not fit whole is left out.
    in.text_len = in.text.len - 1;
    appendText(&in, 0xE9);
    try testing.expectEqual(in.text.len - 1, in.text_len);
}

test "monitor names and titles" {
    var buf: [32]u8 = undefined;
    const device = std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\DISPLAY2");
    try testing.expectEqualStrings("DISPLAY2", buf[0..monitorNameOf(&buf, device)]);
    try testing.expectEqual(0, monitorNameOf(&buf, std.unicode.utf8ToUtf16LeStringLiteral("\\\\.\\")));
    var title: [256:0]u16 = undefined;
    const t = wide(&title, "dimna \u{2014} \u{1F600}");
    try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("dimna \u{2014} \u{1F600}"), std.mem.span(t));
}

test "the refresh clock: a steady period from jittery wakes, and a phase that follows it" {
    var f: RefreshFilter = .{};
    const period = 16_683_000.0;
    // Wakes late by 0 to 300 us, in a fixed pattern.
    const late = [_]f64{ 50_000, 300_000, 0, 120_000, 250_000, 30_000, 180_000 };
    var t: f64 = 5e9;
    for (0..600) |k| {
        f.add(t + late[k % late.len]);
        t += period;
    }
    try testing.expectApproxEqAbs(period, f.period_ns, 20_000);
    // The phase is a refresh's time, within the jitter, not somewhere between two.
    const off = phaseOffset(f.phase_ns, 5e9, period);
    try testing.expect(off >= 0 and off < 300_000);
    // Three refreshes missed: the period is not taken as four times as long.
    t += 3 * period;
    f.add(t);
    try testing.expectApproxEqAbs(period, f.period_ns, 20_000);
    try testing.expect(@abs(phaseOffset(f.phase_ns, 5e9, period)) < 300_000);
    // The monitor changes to 120 Hz and its refreshes fall elsewhere: followed.
    const fast = 8_333_000.0;
    t += 4_000_000;
    for (0..600) |_| {
        f.add(t);
        t += fast;
    }
    try testing.expectApproxEqAbs(fast, f.period_ns, 20_000);
    try testing.expect(@abs(phaseOffset(f.phase_ns, t, fast)) < 100_000);
    // A pause of two seconds: no period is made of it.
    f.add(t + 2e9);
    try testing.expectApproxEqAbs(fast, f.period_ns, 20_000);
}

test "how far one time is from another's refreshes" {
    try testing.expectEqual(0, phaseOffset(100, 100, 16));
    try testing.expectEqual(3, phaseOffset(103, 100, 16));
    try testing.expectEqual(-3, phaseOffset(97, 100, 16));
    try testing.expectEqual(-3, phaseOffset(100 + 5 * 16 - 3, 100, 16));
    try testing.expectEqual(8, phaseOffset(108, 100, 16));
    try testing.expectEqual(-7, phaseOffset(109, 100, 16));
}
