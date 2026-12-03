//! Vulkan for the trace window: instance and device on the window's surface (Wayland on
//! Linux, Win32 on Windows), the swapchain, a ring of sample history that the GPU reads
//! directly, and the pipeline that draws traces from it (`shaders/traces.vert`). The Linux
//! and Windows backend of `gpu.zig`, which declares the types used here and says what a
//! backend must offer.
//!
//! What is Windows's own here (the surface, its instance extension, how the Vulkan library
//! is found, a window with no size) was written and compiled on Linux and has **not yet
//! run on Windows** (docs/plans/windows-port.md).
//!
//! Only new samples cross to the GPU: each block is written once into the history ring
//! (mapped memory, device-local when the driver offers it). Everything per pixel (min/max
//! per column, scaling, layout) happens in the vertex shader.

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");
const font = @import("font.zig");
const theme = @import("theme.zig");
const decimate = @import("dimna").decimate;
const os = @import("dimna").os;
const log = std.log.scoped(.gpu);

// What every backend and its callers agree on, declared once in gpu.zig.
const gpu = @import("gpu.zig");
const PresentMode = gpu.PresentMode;
const TraceParams = gpu.TraceParams;
const PixelRect = gpu.PixelRect;
const PanelDraw = gpu.PanelDraw;
const Fill = gpu.Fill;
const DrawResult = gpu.DrawResult;
const Size = gpu.Size;
const column_region = gpu.column_region;
const max_rows = gpu.max_rows;
const max_gain_panels = gpu.max_gain_panels;

const windows = builtin.os.tag == .windows;
const PresentLog = @import("present_log.zig").PresentLog;
const Atomic = std.atomic.Value;

/// Windows, for frames shown at once (present mode `immediate`): a thread that waits for
/// each frame handed over to be shown (`vkWaitForPresentKHR`, where the driver has
/// `VK_KHR_present_id` and `VK_KHR_present_wait`) and puts the time in the window's
/// `PresentLog`. Windows itself tells a Vulkan swapchain nothing of when a frame reached
/// the screen; this is the driver's word for it. The time is when the wait returned, so it
/// is late by however long the thread took to wake. On the heap: the thread holds its
/// address.
///
/// The swapchain may be used by the drawing thread while this one waits on it (the
/// extension says so), but not destroyed: `pause` is called before that, and `resumeWith`
/// after there is a new one.
const PresentWatch = struct {
    dev: vk.DeviceProxy,
    log: *PresentLog,
    /// The swapchain's handle, 0 while there is none to wait on.
    swapchain: Atomic(u64) = .init(0),
    /// Frames handed over, for the thread: one thread puts (the drawing one), one takes.
    frames: [capacity]Frame = undefined,
    put_count: Atomic(u64) = .init(0),
    taken_count: Atomic(u64) = .init(0),
    /// The number given to the last frame handed over; each is greater than the one before.
    last_id: u64 = 0,
    /// The swapchain's age: frames of an older swapchain are not waited for.
    generation: Atomic(u32) = .init(0),
    stop: Atomic(bool) = .init(false),
    paused: Atomic(bool) = .init(true),
    /// The thread is inside `vkWaitForPresentKHR`.
    waiting: Atomic(bool) = .init(false),
    thread: ?std.Thread = null,

    const capacity = 64;
    const Frame = struct { id: u64, tag: u64, generation: u32 };
    /// One wait's length: how long `pause` may have to wait for the thread.
    const wait_ns = 20 * std.time.ns_per_ms;
    /// A frame not shown after this many waits is given up (a window that is covered or
    /// minimised shows none).
    const max_waits = 10;

    fn create(gpa: std.mem.Allocator, dev: vk.DeviceProxy, log_out: *PresentLog) ?*PresentWatch {
        const self = gpa.create(PresentWatch) catch return null;
        self.* = .{ .dev = dev, .log = log_out };
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch {
            gpa.destroy(self);
            return null;
        };
        log_out.reporting.store(true, .release);
        return self;
    }

    fn destroy(self: *PresentWatch, gpa: std.mem.Allocator) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        gpa.destroy(self);
    }

    /// Before the swapchain is destroyed: returns when the thread is not using it.
    fn pause(self: *PresentWatch) void {
        self.paused.store(true, .seq_cst);
        while (self.waiting.load(.seq_cst)) os.sleepNs(200 * std.time.ns_per_us);
        _ = self.generation.fetchAdd(1, .release);
        self.swapchain.store(0, .release);
    }

    fn resumeWith(self: *PresentWatch, swapchain: vk.SwapchainKHR) void {
        self.swapchain.store(@backingInt(swapchain), .release);
        self.paused.store(false, .seq_cst);
    }

    /// The number for the frame about to be handed over.
    fn nextId(self: *PresentWatch) u64 {
        self.last_id += 1;
        return self.last_id;
    }

    /// The frame numbered `id` was handed over, with the window's tag `tag`.
    fn handedOver(self: *PresentWatch, id: u64, tag: u64) void {
        const n = self.put_count.load(.monotonic);
        if (n - self.taken_count.load(.acquire) >= capacity) return;
        self.frames[n % capacity] = .{ .id = id, .tag = tag, .generation = self.generation.load(.monotonic) };
        self.put_count.store(n + 1, .release);
    }

    fn run(self: *PresentWatch) void {
        var waits: u32 = 0;
        while (!self.stop.load(.acquire)) {
            const n = self.taken_count.load(.monotonic);
            if (n == self.put_count.load(.acquire)) {
                os.sleepNs(250 * std.time.ns_per_us);
                continue;
            }
            const frame = self.frames[n % capacity];
            if (frame.generation != self.generation.load(.acquire)) {
                // Of a swapchain that is gone.
                self.taken_count.store(n + 1, .release);
                waits = 0;
                continue;
            }
            self.waiting.store(true, .seq_cst);
            if (self.paused.load(.seq_cst)) {
                self.waiting.store(false, .seq_cst);
                os.sleepNs(250 * std.time.ns_per_us);
                continue;
            }
            const swapchain: vk.SwapchainKHR = @fromBackingInt(@intCast(self.swapchain.load(.acquire)));
            const result = self.dev.waitForPresentKHR(swapchain, frame.id, wait_ns);
            const now = os.nowNs();
            self.waiting.store(false, .seq_cst);
            const shown = if (result) |r| r == .success or r == .suboptimal_khr else |_| false;
            const failed = if (result) |_| false else |_| true;
            if (shown) self.log.put(frame.tag, now);
            waits += 1;
            if (shown or failed or waits >= max_waits) {
                self.taken_count.store(n + 1, .release);
                waits = 0;
            }
        }
    }
};

/// Linux: the system's libvulkan, linked.
extern fn vkGetInstanceProcAddr(instance: ?vk.Instance, name: [*:0]const u8) vk.PfnVoidFunction;

/// Windows: `vulkan-1.dll`, which the graphics driver's installer puts in the system's
/// folder, loaded when the first renderer is made and kept for the life of the process.
/// Nothing is linked, so the program starts (and can say why it cannot draw) on a machine
/// without Vulkan.
const vulkan_dll = struct {
    const GetInstanceProcAddr = vk.PfnGetInstanceProcAddr;

    extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

    var loaded: std.atomic.Value(?GetInstanceProcAddr) = .init(null);

    fn getInstanceProcAddr() !GetInstanceProcAddr {
        if (loaded.load(.acquire)) |f| return f;
        // A second thread here loads the same library again, which only counts it twice.
        const dll = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("vulkan-1.dll")) orelse {
            log.err("vulkan-1.dll was not found: the graphics driver's Vulkan support is not installed", .{});
            return error.NoVulkan;
        };
        const f: GetInstanceProcAddr = @ptrCast(GetProcAddress(dll, "vkGetInstanceProcAddr") orelse return error.NoVulkan);
        loaded.store(f, .release);
        return f;
    }
};

/// Where frames go: the window's surface. Linux: a Wayland surface on its connection, which
/// the compositor shows. Windows: a window of this program.
/// Windows also: where the window takes the frames the driver reports as shown.
pub const Target = if (windows)
    struct { hinstance: *anyopaque, hwnd: *anyopaque, presents: *PresentLog }
else
    struct { display: *anyopaque, surface: *anyopaque };

/// The trace colours (`theme.trace`) follow `TraceParams` in the push constants, a word
/// each (red in the low byte, then green, then blue): as floats the eight would not fit
/// in the 128 bytes every Vulkan device allows.
const Palette = extern struct {
    trace: [8]u32,

    fn now() Palette {
        var p: Palette = undefined;
        for (theme.trace, 0..) |c, i| p.trace[i] = packRgb(c);
        return p;
    }
};

fn packRgb(c: [3]f32) u32 {
    var v: u32 = 0;
    for (c, 0..) |x, k| v |= @as(u32, @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255))) << @intCast(8 * k);
    return v;
}

/// The rows of a history ring (by sample number) written since they were last copied to
/// the card: one stretch, which takes in whatever lies between two that were added.
const Stale = struct {
    first: i64 = 0,
    end: i64 = 0,
    all: bool = false,

    fn add(self: *Stale, first: i64, count: usize) void {
        if (count == 0) return;
        const end = first + @as(i64, @intCast(count));
        if (self.end == self.first) {
            self.first = first;
            self.end = end;
        } else {
            self.first = @min(self.first, first);
            self.end = @max(self.end, end);
        }
    }

    /// What to copy for a ring of `cap` rows (a power of two) of `row_bytes` each: no
    /// region, one, or two where the stretch passes the ring's end; the whole ring when
    /// the stretch is as long as it.
    fn regions(self: Stale, cap: usize, row_bytes: usize) struct { n: usize, r: [2]vk.BufferCopy } {
        const none: vk.BufferCopy = .{ .src_offset = 0, .dst_offset = 0, .size = 0 };
        const count: usize = @intCast(self.end - self.first);
        if (cap == 0 or (count == 0 and !self.all)) return .{ .n = 0, .r = .{ none, none } };
        if (self.all or count >= cap) {
            const whole = cap * row_bytes;
            return .{ .n = 1, .r = .{ .{ .src_offset = 0, .dst_offset = 0, .size = whole }, none } };
        }
        const pos: usize = @intCast(@mod(self.first, @as(i64, @intCast(cap))));
        const n = @min(count, cap - pos);
        const a: vk.BufferCopy = .{ .src_offset = pos * row_bytes, .dst_offset = pos * row_bytes, .size = n * row_bytes };
        if (n == count) return .{ .n = 1, .r = .{ a, none } };
        return .{ .n = 2, .r = .{ a, .{ .src_offset = 0, .dst_offset = 0, .size = (count - n) * row_bytes } } };
    }
};

test "stale rows of the history: what is copied to the card" {
    const t = std.testing;
    // Nothing written, nothing copied.
    try t.expectEqual(0, (Stale{}).regions(1024, 8).n);
    // A new history: all of it.
    var s: Stale = .{ .all = true };
    var r = s.regions(1024, 8);
    try t.expectEqual(1, r.n);
    try t.expectEqual(1024 * 8, r.r[0].size);
    // Two blocks one after the other: one stretch, at its place in the ring.
    s = .{};
    s.add(5200, 100);
    s.add(5300, 50);
    r = s.regions(1024, 8);
    try t.expectEqual(1, r.n);
    try t.expectEqual((5200 % 1024) * 8, r.r[0].src_offset);
    try t.expectEqual(r.r[0].src_offset, r.r[0].dst_offset);
    try t.expectEqual(150 * 8, r.r[0].size);
    // Past the ring's end: the rest from its start.
    s = .{};
    s.add(2040, 20);
    r = s.regions(1024, 8);
    try t.expectEqual(2, r.n);
    try t.expectEqual(1016 * 8, r.r[0].src_offset);
    try t.expectEqual(8 * 8, r.r[0].size);
    try t.expectEqual(0, r.r[1].dst_offset);
    try t.expectEqual(12 * 8, r.r[1].size);
    // An older stretch filtered again and the newest block: everything between goes too.
    s = .{};
    s.add(3000, 10);
    s.add(2900, 20);
    r = s.regions(1024, 8);
    try t.expectEqual(1, r.n);
    try t.expectEqual((2900 % 1024) * 8, r.r[0].src_offset);
    try t.expectEqual(110 * 8, r.r[0].size);
    // As long as the ring, or longer: the whole ring once.
    s = .{};
    s.add(100, 5000);
    r = s.regions(1024, 8);
    try t.expectEqual(1, r.n);
    try t.expectEqual(0, r.r[0].src_offset);
    try t.expectEqual(1024 * 8, r.r[0].size);
    // Before sample 0 (the feed starts there): still inside the ring.
    s = .{};
    s.add(-10, 4);
    r = s.regions(1024, 8);
    try t.expectEqual(1014 * 8, r.r[0].src_offset);
    // An empty block changes nothing.
    s = .{};
    s.add(77, 0);
    try t.expectEqual(0, s.regions(1024, 8).n);
}

test "packRgb: red in the low byte, each channel rounded to a byte" {
    try std.testing.expectEqual(0x00ff8000, packRgb(.{ 0, 0.5, 1 }));
    try std.testing.expectEqual(0x000000ff, packRgb(.{ 1.2, -1, 0 }));
}
const palette_bytes = @sizeOf(Palette);
comptime {
    std.debug.assert(@sizeOf(TraceParams) + palette_bytes <= 128);
}

pub const Gpu = struct {
    gpa: std.mem.Allocator,
    vki: *vk.InstanceWrapper,
    vkd: *vk.DeviceWrapper,
    instance: vk.InstanceProxy,
    dev: vk.DeviceProxy,
    pdev: vk.PhysicalDevice,
    surface: vk.SurfaceKHR,
    queue: vk.Queue,
    queue_family: u32,
    mem_props: vk.PhysicalDeviceMemoryProperties,
    /// Windows, where the driver can say when a frame was shown: the thread that asks it.
    watch: ?*PresentWatch = null,
    /// False when the instance belongs to another Gpu (`init`'s `share`).
    owns_instance: bool = true,

    surface_format: vk.SurfaceFormatKHR = undefined,
    present_mode: vk.PresentModeKHR = .fifo_khr,
    swapchain: vk.SwapchainKHR = .null,
    extent: vk.Extent2D = .{ .width = 0, .height = 0 },
    images: []vk.Image = &.{},
    views: []vk.ImageView = &.{},
    framebuffers: []vk.Framebuffer = &.{},
    render_pass: vk.RenderPass = .null,
    cmd_pool: vk.CommandPool = .null,
    cmd: vk.CommandBuffer = undefined,
    image_available: vk.Semaphore = .null,
    /// Signalled when a frame's commands are done; the present waits for it. One per
    /// swapchain image: a present may still hold the semaphore of the image it showed after
    /// the next frame, into another image, is submitted (see the Vulkan guide,
    /// "swapchain semaphore reuse").
    render_done: []vk.Semaphore = &.{},
    in_flight: vk.Fence = .null,

    set_layout: vk.DescriptorSetLayout = .null,
    pipeline_layout: vk.PipelineLayout = .null,
    pipeline: vk.Pipeline = .null,
    desc_pool: vk.DescriptorPool = .null,
    desc_set: vk.DescriptorSet = .null,
    /// The same, with the review history in place of the live one.
    rev_set: vk.DescriptorSet = .null,
    /// The review history: the same shape as the live one, made when review is first
    /// used (`createReview`), filled by `review.zig`.
    rev_buf: vk.Buffer = .null,
    rev_mem: vk.DeviceMemory = .null,
    rev: []i16 = &.{},

    // Text and solid rectangles (`shaders/text.vert`): the glyph atlas, and a vertex buffer
    // that each frame's quads are copied into.
    text_set_layout: vk.DescriptorSetLayout = .null,
    text_layout: vk.PipelineLayout = .null,
    text_pipeline: vk.Pipeline = .null,
    text_pool: vk.DescriptorPool = .null,
    text_set: vk.DescriptorSet = .null,
    atlas_image: vk.Image = .null,
    atlas_mem: vk.DeviceMemory = .null,
    atlas_view: vk.ImageView = .null,
    sampler: vk.Sampler = .null,
    text_buf: vk.Buffer = .null,
    text_mem: vk.DeviceMemory = .null,
    text_vertices: []font.Vertex = &.{},
    /// The font whose atlas this is (`textFont`): glyphs it draws on demand are copied to
    /// the atlas image before the frame that uses them, only the rows that changed, through
    /// a staging buffer made the first time.
    text_font: ?*const font.Font = null,
    atlas_size: u32 = 0,
    /// Rows of the atlas not yet copied: [first, end).
    atlas_pending: ?[2]u32 = null,
    atlas_staging: vk.Buffer = .null,
    atlas_staging_mem: vk.DeviceMemory = .null,
    atlas_staging_ptr: [*]u8 = undefined,
    atlas_staging_failed: bool = false,

    /// A factor on the vertical scale for every row of every panel (1 = the panel's own
    /// scale): panel `i`'s rows start at `i * max_rows`. Mapped; the shader reads it.
    gain_buf: vk.Buffer = .null,
    gain_mem: vk.DeviceMemory = .null,
    row_gains: []f32 = &.{},

    /// Sample history: `hist_cap` samples of `nch` interleaved int16, a ring indexed by
    /// absolute sample number.
    hist_buf: vk.Buffer = .null,
    hist_mem: vk.DeviceMemory = .null,
    hist: []i16 = &.{},
    hist_cap: usize = 0,
    nch: usize = 0,
    hist_device_local: bool = false,
    /// Where the card's memory that the CPU can write is too small for the history (it is
    /// 246 MB on the rig's card): the copy of it in the card's other memory, which the
    /// shader reads, and `hist` is then host memory. `draw` copies up the samples written
    /// since the last frame (`stale`). Null: the shader reads `hist_buf` itself.
    mirror_buf: vk.Buffer = .null,
    mirror_mem: vk.DeviceMemory = .null,
    stale: Stale = .{},
    /// The decimated history beside it (`decimate.zig`): the minimum and maximum of every
    /// 16 samples, reaching further back than the samples. `writeSamples` fills both.
    dec_buf: vk.Buffer = .null,
    dec_mem: vk.DeviceMemory = .null,
    dec: decimate.Ring = .{},
    /// Samples the review history holds (the time bases' need; the live sample ring may be
    /// shorter when the card's memory is short).
    rev_cap: usize = 0,
    /// Review of long stretches: for each panel `column_region` pixel columns of `nch`
    /// words (a minimum and maximum as in the buckets), which the review session fills
    /// from the overview. Panel `i`'s pixel column `c`, history column `h`:
    /// `rev_cols[(i * column_region + c) * nch + h]`. Made with the review history.
    revc_buf: vk.Buffer = .null,
    revc_mem: vk.DeviceMemory = .null,
    rev_cols: []u32 = &.{},

    /// With `wait_render`, `draw` waits for the GPU to finish the frame before presenting it,
    /// and records how long that took. For diagnostics only: under a compositor it costs
    /// latency, since the compositor shows the frame a refresh later whenever it was
    /// finished. (How long the GPU takes is not constant: at this light load the card drops
    /// to a low power state after a few seconds; measured, 450 MHz of 3105 MHz, the time
    /// per frame rose from 0.37 ms to 1.5 ms, peaks 3.8 ms.)
    wait_render: bool = false,
    last_render_ns: u64 = 0,
    /// With `wait_render`: how long the parts of the last `draw` took, in ns: waiting for
    /// the frame before, taking the next image, recording the commands (with the text
    /// vertices' copy), handing them to the card, and presenting.
    stage_ns: [5]u64 = @splat(0),

    /// `share`: another Gpu whose Vulkan instance this one uses instead of creating its
    /// own (it must outlive this one). A second window needs this: with two instances in
    /// one process, NVIDIA's driver crashed in the first once the second was destroyed.
    pub fn init(gpa: std.mem.Allocator, target: Target, mode: PresentMode, share: ?*const Gpu) !Gpu {
        const vkb = if (windows) vk.BaseWrapper.load(try vulkan_dll.getInstanceProcAddr()) else vk.BaseWrapper.load(vkGetInstanceProcAddr);
        const instance_handle = if (share) |s| s.instance.handle else try createInstance(vkb);
        const vki = if (share) |s| s.vki else try gpa.create(vk.InstanceWrapper);
        errdefer if (share == null) gpa.destroy(vki);
        if (share == null) vki.* = vk.InstanceWrapper.load(instance_handle, vkb.dispatch.vkGetInstanceProcAddr.?);
        const instance = vk.InstanceProxy.init(instance_handle, vki);
        errdefer if (share == null) instance.destroyInstance(null);

        const pdevs = try instance.enumeratePhysicalDevicesAlloc(gpa);
        defer gpa.free(pdevs);

        const surface = if (windows)
            try instance.createWin32SurfaceKHR(&.{ .hinstance = @ptrCast(target.hinstance), .hwnd = @ptrCast(target.hwnd) }, null)
        else
            try instance.createWaylandSurfaceKHR(&.{ .display = @ptrCast(target.display), .surface = @ptrCast(target.surface) }, null);
        errdefer instance.destroySurfaceKHR(surface, null);

        const pdev, const chosen_family = try pickDevice(gpa, instance, pdevs, surface);
        const props = instance.getPhysicalDeviceProperties(pdev);
        log.info("Vulkan device: {s}", .{std.mem.sliceTo(&props.device_name, 0)});

        const present_wait = windows and canWaitForPresent(gpa, instance, pdev);
        const device_handle = try createDevice(instance, pdev, chosen_family, present_wait);
        const vkd = try gpa.create(vk.DeviceWrapper);
        errdefer gpa.destroy(vkd);
        vkd.* = vk.DeviceWrapper.load(device_handle, vki.dispatch.vkGetDeviceProcAddr.?);
        const dev = vk.DeviceProxy.init(device_handle, vkd);
        errdefer dev.destroyDevice(null);

        var self: Gpu = .{
            .gpa = gpa,
            .vki = vki,
            .vkd = vkd,
            .instance = instance,
            .dev = dev,
            .pdev = pdev,
            .surface = surface,
            .queue = dev.getDeviceQueue(chosen_family, 0),
            .queue_family = chosen_family,
            .mem_props = instance.getPhysicalDeviceMemoryProperties(pdev),
            .owns_instance = share == null,
        };

        self.surface_format = try chooseSurfaceFormat(gpa, instance, pdev, surface);
        self.present_mode = try choosePresentMode(gpa, instance, pdev, surface, mode);
        log.info("surface format {t}, present mode {t}", .{ self.surface_format.format, self.present_mode });
        // Only for frames shown at once. For frames that wait for a refresh the driver's
        // word came when the frame was handed over, not when it was shown (the tower's
        // NVIDIA 551.61, 2026-11-30), and the window works their times out instead.
        if (windows and present_wait and self.present_mode == .immediate_khr) {
            self.watch = PresentWatch.create(gpa, dev, target.presents);
            if (self.watch != null) log.info("frames are shown at once; the driver says when each was handed to the screen (VK_KHR_present_wait)", .{});
        }
        errdefer if (self.watch) |watch| watch.destroy(gpa);

        try self.createRenderPass();
        try self.createCommandBuffer();
        try self.createSyncObjects();
        try self.createPipeline();
        return self;
    }

    fn createInstance(vkb: vk.BaseWrapper) !vk.Instance {
        const instance_exts = [_][*:0]const u8{ "VK_KHR_surface", if (windows) "VK_KHR_win32_surface" else "VK_KHR_wayland_surface" };
        return vkb.createInstance(&.{
            .p_application_info = &.{
                .p_application_name = "dimna",
                .application_version = 0,
                .p_engine_name = "dimna",
                .engine_version = 0,
                .api_version = @bitCast(vk.API_VERSION_1_2),
            },
            .enabled_extension_count = @intCast(instance_exts.len),
            .pp_enabled_extension_names = &instance_exts,
        }, null);
    }

    /// A device with a queue family that does graphics and can present to this surface;
    /// a discrete GPU if there is one. Returns the device and that queue family.
    fn pickDevice(
        gpa: std.mem.Allocator,
        instance: vk.InstanceProxy,
        pdevs: []const vk.PhysicalDevice,
        surface: vk.SurfaceKHR,
    ) !struct { vk.PhysicalDevice, u32 } {
        var chosen: ?vk.PhysicalDevice = null;
        var chosen_family: u32 = 0;
        var chosen_discrete = false;
        for (pdevs) |pd| {
            const families = try instance.getPhysicalDeviceQueueFamilyPropertiesAlloc(pd, gpa);
            defer gpa.free(families);
            for (families, 0..) |f, i| {
                if (!f.queue_flags.graphics) continue;
                if (try instance.getPhysicalDeviceSurfaceSupportKHR(pd, @intCast(i), surface) != .true) continue;
                const props = instance.getPhysicalDeviceProperties(pd);
                const discrete = props.device_type == .discrete_gpu;
                if (chosen == null or (discrete and !chosen_discrete)) {
                    chosen = pd;
                    chosen_family = @intCast(i);
                    chosen_discrete = discrete;
                }
                break;
            }
        }
        const pdev = chosen orelse return error.NoSuitableGpu;
        return .{ pdev, chosen_family };
    }

    /// Whether the device has the two extensions by which a frame's showing can be waited
    /// for, and says it supports what they are for.
    fn canWaitForPresent(gpa: std.mem.Allocator, instance: vk.InstanceProxy, pdev: vk.PhysicalDevice) bool {
        const exts = instance.enumerateDeviceExtensionPropertiesAlloc(pdev, null, gpa) catch return false;
        defer gpa.free(exts);
        var has_id = false;
        var has_wait = false;
        for (exts) |e| {
            const name = std.mem.sliceTo(&e.extension_name, 0);
            if (std.mem.eql(u8, name, "VK_KHR_present_id")) has_id = true;
            if (std.mem.eql(u8, name, "VK_KHR_present_wait")) has_wait = true;
        }
        if (!has_id or !has_wait) return false;
        var wait_feature: vk.PhysicalDevicePresentWaitFeaturesKHR = .{};
        var id_feature: vk.PhysicalDevicePresentIdFeaturesKHR = .{ .p_next = &wait_feature };
        var features: vk.PhysicalDeviceFeatures2 = .{ .p_next = &id_feature, .features = .{} };
        instance.getPhysicalDeviceFeatures2(pdev, &features);
        return id_feature.present_id == .true and wait_feature.present_wait == .true;
    }

    fn createDevice(instance: vk.InstanceProxy, pdev: vk.PhysicalDevice, queue_family: u32, present_wait: bool) !vk.Device {
        const priority = [_]f32{1.0};
        const plain_exts = [_][*:0]const u8{"VK_KHR_swapchain"};
        const wait_exts = [_][*:0]const u8{ "VK_KHR_swapchain", "VK_KHR_present_id", "VK_KHR_present_wait" };
        const device_exts: []const [*:0]const u8 = if (present_wait) &wait_exts else &plain_exts;
        var wait_feature: vk.PhysicalDevicePresentWaitFeaturesKHR = .{ .present_wait = .true };
        const id_feature: vk.PhysicalDevicePresentIdFeaturesKHR = .{ .present_id = .true, .p_next = &wait_feature };
        return instance.createDevice(pdev, &.{
            .p_next = if (present_wait) &id_feature else null,
            .queue_create_info_count = 1,
            .p_queue_create_infos = &[_]vk.DeviceQueueCreateInfo{
                .{ .queue_family_index = queue_family, .queue_count = 1, .p_queue_priorities = &priority },
            },
            .enabled_extension_count = @intCast(device_exts.len),
            .pp_enabled_extension_names = device_exts.ptr,
        }, null);
    }

    /// Surface format: 8-bit BGRA or RGBA, not sRGB-encoded (colours are written as is).
    fn chooseSurfaceFormat(
        gpa: std.mem.Allocator,
        instance: vk.InstanceProxy,
        pdev: vk.PhysicalDevice,
        surface: vk.SurfaceKHR,
    ) !vk.SurfaceFormatKHR {
        const formats = try instance.getPhysicalDeviceSurfaceFormatsAllocKHR(pdev, surface, gpa);
        defer gpa.free(formats);
        var surface_format = formats[0];
        for (formats) |f| {
            if (f.format == .b8g8r8a8_unorm or f.format == .r8g8b8a8_unorm) {
                surface_format = f;
                break;
            }
        }
        return surface_format;
    }

    /// Drawing is paced by the compositor's frame callbacks, so presenting must never
    /// block: mailbox or immediate if offered, FIFO as the fallback.
    fn choosePresentMode(
        gpa: std.mem.Allocator,
        instance: vk.InstanceProxy,
        pdev: vk.PhysicalDevice,
        surface: vk.SurfaceKHR,
        mode: PresentMode,
    ) !vk.PresentModeKHR {
        const modes = try instance.getPhysicalDeviceSurfacePresentModesAllocKHR(pdev, surface, gpa);
        defer gpa.free(modes);
        const has = struct {
            fn f(list: []const vk.PresentModeKHR, m: vk.PresentModeKHR) bool {
                return std.mem.indexOfScalar(vk.PresentModeKHR, list, m) != null;
            }
        }.f;
        // Said once when what was asked for is not there, with what is: FIFO then stands in.
        const wanted: ?vk.PresentModeKHR = switch (mode) {
            .mailbox => .mailbox_khr,
            .immediate => .immediate_khr,
            .auto, .fifo => null,
        };
        if (wanted) |w| if (!has(modes, w)) {
            log.warn("present mode {t} was asked for and the surface does not offer it; fifo_khr instead. It offers:", .{w});
            for (modes) |m| log.warn("  {t}", .{m});
        };
        return switch (mode) {
            .auto => if (has(modes, .mailbox_khr)) .mailbox_khr else if (has(modes, .immediate_khr)) .immediate_khr else .fifo_khr,
            .mailbox => if (has(modes, .mailbox_khr)) .mailbox_khr else .fifo_khr,
            .immediate => if (has(modes, .immediate_khr)) .immediate_khr else .fifo_khr,
            .fifo => .fifo_khr,
        };
    }

    fn createRenderPass(self: *Gpu) !void {
        const dev = self.dev;
        self.render_pass = try dev.createRenderPass(&.{
            .attachment_count = 1,
            .p_attachments = &[_]vk.AttachmentDescription{.{
                .format = self.surface_format.format,
                .samples = .{ .@"1" = true },
                .load_op = .clear,
                .store_op = .store,
                .stencil_load_op = .dont_care,
                .stencil_store_op = .dont_care,
                .initial_layout = .undefined,
                .final_layout = .present_src_khr,
            }},
            .subpass_count = 1,
            .p_subpasses = &[_]vk.SubpassDescription{.{
                .pipeline_bind_point = .graphics,
                .color_attachment_count = 1,
                .p_color_attachments = &[_]vk.AttachmentReference{.{ .attachment = 0, .layout = .color_attachment_optimal }},
            }},
        }, null);
    }

    /// The command pool and the one command buffer that every frame is recorded into.
    fn createCommandBuffer(self: *Gpu) !void {
        const dev = self.dev;
        self.cmd_pool = try dev.createCommandPool(
            &.{ .flags = .{ .reset_command_buffer = true }, .queue_family_index = self.queue_family },
            null,
        );
        var cmds: [1]vk.CommandBuffer = undefined;
        try dev.allocateCommandBuffers(&.{ .command_pool = self.cmd_pool, .level = .primary, .command_buffer_count = 1 }, &cmds);
        self.cmd = cmds[0];
    }

    fn createSyncObjects(self: *Gpu) !void {
        const dev = self.dev;
        self.image_available = try dev.createSemaphore(&.{}, null);
        self.in_flight = try dev.createFence(&.{ .flags = .{ .signaled = true } }, null);
    }

    pub fn deinit(self: *Gpu) void {
        const dev = self.dev;
        if (self.watch) |watch| {
            watch.pause();
            watch.destroy(self.gpa);
            self.watch = null;
        }
        dev.deviceWaitIdle() catch {};
        self.destroySwapchainViews();
        if (self.swapchain != .null) dev.destroySwapchainKHR(self.swapchain, null);
        if (self.hist_buf != .null) {
            dev.unmapMemory(self.hist_mem);
            dev.destroyBuffer(self.hist_buf, null);
            dev.freeMemory(self.hist_mem, null);
        }
        self.destroyMirror();
        self.destroyDecimated();
        self.destroyReview();
        if (self.gain_buf != .null) {
            dev.unmapMemory(self.gain_mem);
            dev.destroyBuffer(self.gain_buf, null);
            dev.freeMemory(self.gain_mem, null);
        }
        if (self.text_buf != .null) {
            dev.unmapMemory(self.text_mem);
            dev.destroyBuffer(self.text_buf, null);
            dev.freeMemory(self.text_mem, null);
            dev.destroySampler(self.sampler, null);
            dev.destroyImageView(self.atlas_view, null);
            dev.destroyImage(self.atlas_image, null);
            dev.freeMemory(self.atlas_mem, null);
            dev.destroyPipeline(self.text_pipeline, null);
            dev.destroyPipelineLayout(self.text_layout, null);
            dev.destroyDescriptorPool(self.text_pool, null);
            dev.destroyDescriptorSetLayout(self.text_set_layout, null);
        }
        if (self.atlas_staging != .null) {
            dev.unmapMemory(self.atlas_staging_mem);
            dev.destroyBuffer(self.atlas_staging, null);
            dev.freeMemory(self.atlas_staging_mem, null);
        }
        dev.destroyPipeline(self.pipeline, null);
        dev.destroyPipelineLayout(self.pipeline_layout, null);
        dev.destroyDescriptorPool(self.desc_pool, null);
        dev.destroyDescriptorSetLayout(self.set_layout, null);
        dev.destroyFence(self.in_flight, null);
        dev.destroySemaphore(self.image_available, null);
        dev.destroyCommandPool(self.cmd_pool, null);
        dev.destroyRenderPass(self.render_pass, null);
        dev.destroyDevice(null);
        self.instance.destroySurfaceKHR(self.surface, null);
        self.gpa.destroy(self.vkd);
        if (self.owns_instance) {
            self.instance.destroyInstance(null);
            self.gpa.destroy(self.vki);
        }
    }

    fn createPipeline(self: *Gpu) !void {
        const dev = self.dev;
        self.set_layout = try dev.createDescriptorSetLayout(&.{
            .binding_count = 3,
            .p_bindings = &[_]vk.DescriptorSetLayoutBinding{
                .{ .binding = 0, .descriptor_type = .storage_buffer, .descriptor_count = 1, .stage_flags = .{ .vertex = true } },
                .{ .binding = 1, .descriptor_type = .storage_buffer, .descriptor_count = 1, .stage_flags = .{ .vertex = true } },
                .{ .binding = 2, .descriptor_type = .storage_buffer, .descriptor_count = 1, .stage_flags = .{ .vertex = true } },
            },
        }, null);
        self.pipeline_layout = try dev.createPipelineLayout(&.{
            .set_layout_count = 1,
            .p_set_layouts = &[_]vk.DescriptorSetLayout{self.set_layout},
            .push_constant_range_count = 1,
            .p_push_constant_ranges = &[_]vk.PushConstantRange{
                .{ .stage_flags = .{ .vertex = true }, .offset = 0, .size = @sizeOf(TraceParams) + palette_bytes },
            },
        }, null);
        self.desc_pool = try dev.createDescriptorPool(&.{
            .max_sets = 2,
            .pool_size_count = 1,
            .p_pool_sizes = &[_]vk.DescriptorPoolSize{.{ .type = .storage_buffer, .descriptor_count = 6 }},
        }, null);
        var sets: [2]vk.DescriptorSet = undefined;
        try dev.allocateDescriptorSets(&.{
            .descriptor_pool = self.desc_pool,
            .descriptor_set_count = 2,
            .p_set_layouts = &[_]vk.DescriptorSetLayout{ self.set_layout, self.set_layout },
        }, &sets);
        self.desc_set = sets[0];
        self.rev_set = sets[1];

        // The row factors: small, mapped for good, all 1 to start with.
        const gain_count = max_rows * max_gain_panels;
        self.gain_buf = try dev.createBuffer(&.{
            .size = gain_count * @sizeOf(f32),
            .usage = .{ .storage_buffer = true },
            .sharing_mode = .exclusive,
        }, null);
        const greq = dev.getBufferMemoryRequirements(self.gain_buf);
        self.gain_mem = try dev.allocateMemory(&.{
            .allocation_size = greq.size,
            .memory_type_index = self.findMemoryType(greq.memory_type_bits, .{ .host_visible = true, .host_coherent = true }) orelse
                return error.NoHostVisibleMemory,
        }, null);
        try dev.bindBufferMemory(self.gain_buf, self.gain_mem, 0);
        const gptr: [*]f32 = @ptrCast(@alignCast((try dev.mapMemory(self.gain_mem, 0, vk.WHOLE_SIZE, .{})) orelse return error.MapFailed));
        self.row_gains = gptr[0..gain_count];
        @memset(self.row_gains, 1.0);
        dev.updateDescriptorSets(&[_]vk.WriteDescriptorSet{.{
            .dst_set = self.desc_set,
            .dst_binding = 1,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = .storage_buffer,
            .p_image_info = undefined,
            .p_buffer_info = &[_]vk.DescriptorBufferInfo{.{ .buffer = self.gain_buf, .offset = 0, .range = vk.WHOLE_SIZE }},
            .p_texel_buffer_view = undefined,
        }}, null);

        self.pipeline = try self.createGraphicsPipeline("traces.vert.spv", "traces.frag.spv", &.{}, .triangle_strip, .{
            .blend_enable = .false,
            .src_color_blend_factor = .one,
            .dst_color_blend_factor = .zero,
            .color_blend_op = .add,
            .src_alpha_blend_factor = .one,
            .dst_alpha_blend_factor = .zero,
            .alpha_blend_op = .add,
            .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
        }, self.pipeline_layout);
    }

    /// A graphics pipeline for `render_pass`, with what the trace and text pipelines share:
    /// shader entry points "main", viewport and scissor dynamic (one each), filled polygons
    /// without culling, depth bias or multisampling, one colour attachment without a logic
    /// op. The caller gives what differs: shaders, vertex input, topology, blending, layout.
    fn createGraphicsPipeline(
        self: *const Gpu,
        comptime vert_spv: []const u8,
        comptime frag_spv: []const u8,
        vertex_input: *const vk.PipelineVertexInputStateCreateInfo,
        topology: vk.PrimitiveTopology,
        blend: vk.PipelineColorBlendAttachmentState,
        layout: vk.PipelineLayout,
    ) !vk.Pipeline {
        const dev = self.dev;
        const vert_code align(4) = @embedFile(vert_spv).*;
        const frag_code align(4) = @embedFile(frag_spv).*;
        const vert = try dev.createShaderModule(&.{ .code_size = vert_code.len, .p_code = @ptrCast(&vert_code) }, null);
        defer dev.destroyShaderModule(vert, null);
        const frag = try dev.createShaderModule(&.{ .code_size = frag_code.len, .p_code = @ptrCast(&frag_code) }, null);
        defer dev.destroyShaderModule(frag, null);

        const stages = [_]vk.PipelineShaderStageCreateInfo{
            .{ .stage = .{ .vertex = true }, .module = vert, .p_name = "main" },
            .{ .stage = .{ .fragment = true }, .module = frag, .p_name = "main" },
        };
        const dynamic = [_]vk.DynamicState{ .viewport, .scissor };
        const blend_attachment = [_]vk.PipelineColorBlendAttachmentState{blend};
        const info = [_]vk.GraphicsPipelineCreateInfo{.{
            .stage_count = stages.len,
            .p_stages = &stages,
            .p_vertex_input_state = vertex_input,
            .p_input_assembly_state = &.{ .topology = topology, .primitive_restart_enable = .false },
            .p_viewport_state = &.{ .viewport_count = 1, .scissor_count = 1 },
            .p_rasterization_state = &.{
                .depth_clamp_enable = .false,
                .rasterizer_discard_enable = .false,
                .polygon_mode = .fill,
                .cull_mode = .{},
                .front_face = .counter_clockwise,
                .depth_bias_enable = .false,
                .depth_bias_constant_factor = 0,
                .depth_bias_clamp = 0,
                .depth_bias_slope_factor = 0,
                .line_width = 1,
            },
            .p_multisample_state = &.{
                .rasterization_samples = .{ .@"1" = true },
                .sample_shading_enable = .false,
                .min_sample_shading = 1,
                .alpha_to_coverage_enable = .false,
                .alpha_to_one_enable = .false,
            },
            .p_color_blend_state = &.{
                .logic_op_enable = .false,
                .logic_op = .copy,
                .attachment_count = 1,
                .p_attachments = &blend_attachment,
                .blend_constants = .{ 0, 0, 0, 0 },
            },
            .p_dynamic_state = &.{ .dynamic_state_count = dynamic.len, .p_dynamic_states = &dynamic },
            .layout = layout,
            .render_pass = self.render_pass,
            .subpass = 0,
            .base_pipeline_index = -1,
        }};
        var pipelines: [1]vk.Pipeline = undefined;
        _ = try dev.createGraphicsPipelines(.null, &info, null, &pipelines);
        return pipelines[0];
    }

    /// Sets up text drawing: uploads the glyph atlas (`size` x `size` coverage bytes) and
    /// makes room for `max_vertices` vertices per frame. Call once before drawing text.
    pub fn createText(self: *Gpu, atlas: []const u8, size: u32, max_vertices: usize) !void {
        const dev = self.dev;
        const host: vk.MemoryPropertyFlags = .{ .host_visible = true, .host_coherent = true };

        try self.createAtlas(atlas, size);
        self.atlas_size = size;
        try self.createSampler();

        // The vertex buffer, mapped for good.
        const vbytes: vk.DeviceSize = max_vertices * @sizeOf(font.Vertex);
        self.text_buf = try dev.createBuffer(&.{ .size = vbytes, .usage = .{ .vertex_buffer = true }, .sharing_mode = .exclusive }, null);
        const vreq = dev.getBufferMemoryRequirements(self.text_buf);
        self.text_mem = try dev.allocateMemory(&.{
            .allocation_size = vreq.size,
            .memory_type_index = self.findMemoryType(vreq.memory_type_bits, host) orelse return error.NoHostVisibleMemory,
        }, null);
        try dev.bindBufferMemory(self.text_buf, self.text_mem, 0);
        const vptr: [*]font.Vertex = @ptrCast(@alignCast(
            (try dev.mapMemory(self.text_mem, 0, vk.WHOLE_SIZE, .{})) orelse return error.MapFailed,
        ));
        self.text_vertices = vptr[0..max_vertices];

        self.text_set_layout = try dev.createDescriptorSetLayout(&.{
            .binding_count = 1,
            .p_bindings = &[_]vk.DescriptorSetLayoutBinding{.{
                .binding = 0,
                .descriptor_type = .combined_image_sampler,
                .descriptor_count = 1,
                .stage_flags = .{ .fragment = true },
            }},
        }, null);
        self.text_layout = try dev.createPipelineLayout(&.{
            .set_layout_count = 1,
            .p_set_layouts = &[_]vk.DescriptorSetLayout{self.text_set_layout},
            .push_constant_range_count = 1,
            .p_push_constant_ranges = &[_]vk.PushConstantRange{.{ .stage_flags = .{ .vertex = true }, .offset = 0, .size = 8 }},
        }, null);
        self.text_pool = try dev.createDescriptorPool(&.{
            .max_sets = 1,
            .pool_size_count = 1,
            .p_pool_sizes = &[_]vk.DescriptorPoolSize{.{ .type = .combined_image_sampler, .descriptor_count = 1 }},
        }, null);
        var sets: [1]vk.DescriptorSet = undefined;
        try dev.allocateDescriptorSets(&.{
            .descriptor_pool = self.text_pool,
            .descriptor_set_count = 1,
            .p_set_layouts = &[_]vk.DescriptorSetLayout{self.text_set_layout},
        }, &sets);
        self.text_set = sets[0];
        dev.updateDescriptorSets(&[_]vk.WriteDescriptorSet{.{
            .dst_set = self.text_set,
            .dst_binding = 0,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = .combined_image_sampler,
            .p_image_info = &[_]vk.DescriptorImageInfo{
                .{ .sampler = self.sampler, .image_view = self.atlas_view, .image_layout = .shader_read_only_optimal },
            },
            .p_buffer_info = undefined,
            .p_texel_buffer_view = undefined,
        }}, null);

        const bindings = [_]vk.VertexInputBindingDescription{
            .{ .binding = 0, .stride = @sizeOf(font.Vertex), .input_rate = .vertex },
        };
        const attributes = [_]vk.VertexInputAttributeDescription{
            .{ .location = 0, .binding = 0, .format = .r32g32_sfloat, .offset = @offsetOf(font.Vertex, "pos") },
            .{ .location = 1, .binding = 0, .format = .r32g32_sfloat, .offset = @offsetOf(font.Vertex, "uv") },
            .{ .location = 2, .binding = 0, .format = .r8g8b8a8_unorm, .offset = @offsetOf(font.Vertex, "colour") },
        };
        self.text_pipeline = try self.createGraphicsPipeline("text.vert.spv", "text.frag.spv", &.{
            .vertex_binding_description_count = bindings.len,
            .p_vertex_binding_descriptions = &bindings,
            .vertex_attribute_description_count = attributes.len,
            .p_vertex_attribute_descriptions = &attributes,
        }, .triangle_list, .{
            .blend_enable = .true,
            .src_color_blend_factor = .src_alpha,
            .dst_color_blend_factor = .one_minus_src_alpha,
            .color_blend_op = .add,
            .src_alpha_blend_factor = .one,
            .dst_alpha_blend_factor = .one,
            .alpha_blend_op = .add,
            .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true },
        }, self.text_layout);
    }

    /// The font whose atlas `createText` uploaded (it must outlive the drawing): glyphs it
    /// rasterizes later are copied to the GPU by `draw`.
    pub fn textFont(self: *Gpu, f: *const font.Font) void {
        self.text_font = f;
    }

    /// Records the copy of atlas rows [rows[0], rows[1]) from the font's atlas into the
    /// image (outside a render pass; the previous frame is finished, so the staging buffer
    /// is free). The image goes from sampled to transfer and back.
    fn recordAtlasRows(self: *Gpu, cmd: vk.CommandBuffer, atlas: []const u8, rows: [2]u32) !void {
        const dev = self.dev;
        const size = self.atlas_size;
        if (self.atlas_staging == .null) {
            const host: vk.MemoryPropertyFlags = .{ .host_visible = true, .host_coherent = true };
            const bytes: vk.DeviceSize = @as(vk.DeviceSize, size) * size;
            const staging = try dev.createBuffer(&.{ .size = bytes, .usage = .{ .transfer_src = true }, .sharing_mode = .exclusive }, null);
            errdefer dev.destroyBuffer(staging, null);
            const sreq = dev.getBufferMemoryRequirements(staging);
            const smem = try dev.allocateMemory(&.{
                .allocation_size = sreq.size,
                .memory_type_index = self.findMemoryType(sreq.memory_type_bits, host) orelse return error.NoHostVisibleMemory,
            }, null);
            errdefer dev.freeMemory(smem, null);
            try dev.bindBufferMemory(staging, smem, 0);
            self.atlas_staging_ptr = @ptrCast((try dev.mapMemory(smem, 0, vk.WHOLE_SIZE, .{})) orelse return error.MapFailed);
            self.atlas_staging = staging;
            self.atlas_staging_mem = smem;
        }
        const first = @min(rows[0], size);
        const end = @min(rows[1], size);
        if (end <= first or atlas.len < @as(usize, size) * size) return;
        const from = @as(usize, first) * size;
        const to = @as(usize, end) * size;
        @memcpy(self.atlas_staging_ptr[from..to], atlas[from..to]);
        const range: vk.ImageSubresourceRange = .{
            .aspect_mask = .{ .color = true },
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        };
        dev.cmdPipelineBarrier(cmd, .{ .fragment_shader = true }, .{ .transfer = true }, .{}, null, null, &[_]vk.ImageMemoryBarrier{.{
            .src_access_mask = .{ .shader_read = true },
            .dst_access_mask = .{ .transfer_write = true },
            .old_layout = .shader_read_only_optimal,
            .new_layout = .transfer_dst_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.atlas_image,
            .subresource_range = range,
        }});
        dev.cmdCopyBufferToImage(cmd, self.atlas_staging, self.atlas_image, .transfer_dst_optimal, &[_]vk.BufferImageCopy{.{
            .buffer_offset = from,
            .buffer_row_length = 0,
            .buffer_image_height = 0,
            .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
            .image_offset = .{ .x = 0, .y = @intCast(first), .z = 0 },
            .image_extent = .{ .width = size, .height = end - first, .depth = 1 },
        }});
        dev.cmdPipelineBarrier(cmd, .{ .transfer = true }, .{ .fragment_shader = true }, .{}, null, null, &[_]vk.ImageMemoryBarrier{.{
            .src_access_mask = .{ .transfer_write = true },
            .dst_access_mask = .{ .shader_read = true },
            .old_layout = .transfer_dst_optimal,
            .new_layout = .shader_read_only_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.atlas_image,
            .subresource_range = range,
        }});
    }

    /// The glyph atlas (`size` x `size` coverage bytes): image, filled through a staging
    /// buffer and left ready for sampling, and its view.
    fn createAtlas(self: *Gpu, atlas: []const u8, size: u32) !void {
        const dev = self.dev;
        const host: vk.MemoryPropertyFlags = .{ .host_visible = true, .host_coherent = true };

        // The atlas image, filled through a staging buffer.
        self.atlas_image = try dev.createImage(&.{
            .image_type = .@"2d",
            .format = .r8_unorm,
            .extent = .{ .width = size, .height = size, .depth = 1 },
            .mip_levels = 1,
            .array_layers = 1,
            .samples = .{ .@"1" = true },
            .tiling = .optimal,
            .usage = .{ .sampled = true, .transfer_dst = true },
            .sharing_mode = .exclusive,
            .initial_layout = .undefined,
        }, null);
        const ireq = dev.getImageMemoryRequirements(self.atlas_image);
        self.atlas_mem = try dev.allocateMemory(&.{
            .allocation_size = ireq.size,
            .memory_type_index = self.findMemoryType(ireq.memory_type_bits, .{ .device_local = true }) orelse return error.NoImageMemory,
        }, null);
        try dev.bindImageMemory(self.atlas_image, self.atlas_mem, 0);

        const staging = try dev.createBuffer(&.{ .size = atlas.len, .usage = .{ .transfer_src = true }, .sharing_mode = .exclusive }, null);
        defer dev.destroyBuffer(staging, null);
        const sreq = dev.getBufferMemoryRequirements(staging);
        const smem = try dev.allocateMemory(&.{
            .allocation_size = sreq.size,
            .memory_type_index = self.findMemoryType(sreq.memory_type_bits, host) orelse return error.NoHostVisibleMemory,
        }, null);
        defer dev.freeMemory(smem, null);
        try dev.bindBufferMemory(staging, smem, 0);
        const sptr: [*]u8 = @ptrCast((try dev.mapMemory(smem, 0, vk.WHOLE_SIZE, .{})) orelse return error.MapFailed);
        @memcpy(sptr[0..atlas.len], atlas);
        dev.unmapMemory(smem);

        const range: vk.ImageSubresourceRange = .{
            .aspect_mask = .{ .color = true },
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        };
        const cmd = self.cmd;
        try dev.resetCommandBuffer(cmd, .{});
        try dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true } });
        dev.cmdPipelineBarrier(cmd, .{ .top_of_pipe = true }, .{ .transfer = true }, .{}, null, null, &[_]vk.ImageMemoryBarrier{.{
            .src_access_mask = .{},
            .dst_access_mask = .{ .transfer_write = true },
            .old_layout = .undefined,
            .new_layout = .transfer_dst_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.atlas_image,
            .subresource_range = range,
        }});
        dev.cmdCopyBufferToImage(cmd, staging, self.atlas_image, .transfer_dst_optimal, &[_]vk.BufferImageCopy{.{
            .buffer_offset = 0,
            .buffer_row_length = 0,
            .buffer_image_height = 0,
            .image_subresource = .{ .aspect_mask = .{ .color = true }, .mip_level = 0, .base_array_layer = 0, .layer_count = 1 },
            .image_offset = .{ .x = 0, .y = 0, .z = 0 },
            .image_extent = .{ .width = size, .height = size, .depth = 1 },
        }});
        dev.cmdPipelineBarrier(cmd, .{ .transfer = true }, .{ .fragment_shader = true }, .{}, null, null, &[_]vk.ImageMemoryBarrier{.{
            .src_access_mask = .{ .transfer_write = true },
            .dst_access_mask = .{ .shader_read = true },
            .old_layout = .transfer_dst_optimal,
            .new_layout = .shader_read_only_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.atlas_image,
            .subresource_range = range,
        }});
        try dev.endCommandBuffer(cmd);
        try dev.queueSubmit(
            self.queue,
            &[_]vk.SubmitInfo{.{ .command_buffer_count = 1, .p_command_buffers = &[_]vk.CommandBuffer{cmd} }},
            .null,
        );
        try dev.queueWaitIdle(self.queue);

        self.atlas_view = try dev.createImageView(&.{
            .image = self.atlas_image,
            .view_type = .@"2d",
            .format = .r8_unorm,
            .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
            .subresource_range = range,
        }, null);
    }

    fn createSampler(self: *Gpu) !void {
        const dev = self.dev;
        // Glyph quads sit on whole pixels, so texels map one to one.
        self.sampler = try dev.createSampler(&.{
            .mag_filter = .nearest,
            .min_filter = .nearest,
            .mipmap_mode = .nearest,
            .address_mode_u = .clamp_to_edge,
            .address_mode_v = .clamp_to_edge,
            .address_mode_w = .clamp_to_edge,
            .mip_lod_bias = 0,
            .anisotropy_enable = .false,
            .max_anisotropy = 1,
            .compare_enable = .false,
            .compare_op = .always,
            .min_lod = 0,
            .max_lod = 0,
            .border_color = .float_transparent_black,
            .unnormalized_coordinates = .false,
        }, null);
    }

    fn findMemoryType(self: *const Gpu, type_bits: u32, flags: vk.MemoryPropertyFlags) ?u32 {
        for (self.mem_props.memory_types[0..self.mem_props.memory_type_count], 0..) |t, i| {
            if (type_bits & (@as(u32, 1) << @intCast(i)) != 0 and t.property_flags.contains(flags)) return @intCast(i);
        }
        return null;
    }

    /// Creates the history: a ring of samples and a ring of buckets (`decimate.zig`), of
    /// `nch` history columns. The buckets cover at least `bucket_samples` samples. The
    /// sample ring holds `want_samples` (rounded up to a power of two) if that fits in the
    /// memory on the card that the CPU can write, else the largest power of two that does,
    /// down to `least_samples`; if not even that fits, `want_samples` in host memory.
    /// Call before drawing, and again when the number of channels or the sample rate
    /// changes (the old history is dropped).
    pub fn createHistory(self: *Gpu, nch: usize, want_samples: usize, least_samples: usize, bucket_samples: usize) !void {
        const dev = self.dev;
        if (self.hist_buf != .null) {
            try dev.deviceWaitIdle();
            // The review history has the live one's shape: it goes too.
            self.destroyReview();
            self.destroyDecimated();
            dev.unmapMemory(self.hist_mem);
            dev.destroyBuffer(self.hist_buf, null);
            dev.freeMemory(self.hist_mem, null);
            self.destroyMirror();
            self.hist_buf = .null;
            self.hist = &.{};
            self.hist_cap = 0;
        }
        // The buckets first: long time bases are drawn from them, so they are what should
        // be on the card if only one of the two can be.
        const dec_cap = try std.math.ceilPowerOfTwo(usize, bucket_samples / decimate.bucket);
        const dec_bytes: vk.DeviceSize = dec_cap * nch * 4;
        const d = try self.createHistoryBuffer(dec_bytes, dec_cap * nch * 2, .anywhere);
        self.dec_buf = d.buf;
        self.dec_mem = d.mem;
        errdefer self.destroyDecimated();
        const words: [*]u32 = @ptrCast(@alignCast(d.samples.ptr));
        self.dec = try decimate.Ring.init(self.gpa, words[0 .. dec_cap * nch], dec_cap, nch);

        const full = try std.math.ceilPowerOfTwo(usize, want_samples);
        const least = @min(full, try std.math.ceilPowerOfTwo(usize, least_samples));
        var cap = full;
        const h = while (true) : (cap /= 2) {
            const bytes: vk.DeviceSize = std.mem.alignForward(u64, cap * nch * 2, 4);
            if (self.createHistoryBuffer(bytes, cap * nch, .card)) |on_card| break on_card else |err| {
                if (err != error.NotOnTheCard) return err;
                // All of it does not fit where the CPU can write: all of it in host
                // memory, with a copy in the card's other memory, rather than less of it.
                if (cap == full) {
                    if (self.createMirrored(bytes, cap * nch)) |mirrored| break mirrored else |e| {
                        log.warn("no copy of the sample history on the card ({t})", .{e});
                    }
                }
                if (cap > least) continue;
                cap = full;
                break try self.createHistoryBuffer(std.mem.alignForward(u64, cap * nch * 2, 4), cap * nch, .anywhere);
            }
        };
        self.hist_buf = h.buf;
        self.hist_mem = h.mem;
        self.hist_device_local = h.device_local;
        self.hist = h.samples;
        self.hist_cap = cap;
        self.rev_cap = full;
        self.nch = nch;
        dev.updateDescriptorSets(&[_]vk.WriteDescriptorSet{
            storageWrite(self.desc_set, 0, &.{ .buffer = if (self.mirror_buf != .null) self.mirror_buf else self.hist_buf, .offset = 0, .range = vk.WHOLE_SIZE }),
            storageWrite(self.desc_set, 2, &.{ .buffer = self.dec_buf, .offset = 0, .range = vk.WHOLE_SIZE }),
        }, null);
        log.info("sample history: {d} samples x {d} channels ({d:.1} MB, {s}); buckets of {d}: {d} ({d:.1} MB, {s})", .{
            cap,
            nch,
            @as(f64, @floatFromInt(cap * nch * 2)) / 1e6,
            if (self.mirror_buf != .null) "host memory, copied to the card as it is written" else if (self.hist_device_local) "on the card" else "host memory",
            decimate.bucket,
            dec_cap,
            @as(f64, @floatFromInt(dec_bytes)) / 1e6,
            if (d.device_local) "on the card" else "host memory",
        });
        if (cap < full) log.warn("the card has room for {d} samples of history, not {d}: overlaid triggered sweeps and a freeze reach back that far", .{ cap, full });
    }

    fn storageWrite(set: vk.DescriptorSet, binding: u32, info: *const vk.DescriptorBufferInfo) vk.WriteDescriptorSet {
        return .{
            .dst_set = set,
            .dst_binding = binding,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = .storage_buffer,
            .p_image_info = undefined,
            .p_buffer_info = @ptrCast(info),
            .p_texel_buffer_view = undefined,
        };
    }

    /// The history in host memory and a buffer for its copy on the card (`mirror_buf`),
    /// all of it stale. On failure nothing is left.
    fn createMirrored(self: *Gpu, bytes: vk.DeviceSize, len: usize) !HistoryBuffer {
        const dev = self.dev;
        const buf = try dev.createBuffer(&.{ .size = bytes, .usage = .{ .storage_buffer = true, .transfer_dst = true }, .sharing_mode = .exclusive }, null);
        errdefer dev.destroyBuffer(buf, null);
        const req = dev.getBufferMemoryRequirements(buf);
        // Memory on the card that the CPU need not see: the first such type is the card's
        // main memory.
        const mem = try dev.allocateMemory(&.{
            .allocation_size = req.size,
            .memory_type_index = self.findMemoryType(req.memory_type_bits, .{ .device_local = true }) orelse return error.NoMemoryOnTheCard,
        }, null);
        errdefer dev.freeMemory(mem, null);
        try dev.bindBufferMemory(buf, mem, 0);
        const h = try self.createHistoryBuffer(bytes, len, .host);
        self.mirror_buf = buf;
        self.mirror_mem = mem;
        self.stale = .{ .all = true };
        return h;
    }

    fn destroyMirror(self: *Gpu) void {
        if (self.mirror_buf == .null) return;
        self.dev.destroyBuffer(self.mirror_buf, null);
        self.dev.freeMemory(self.mirror_mem, null);
        self.mirror_buf = .null;
        self.mirror_mem = .null;
        self.stale = .{};
    }

    /// The history's rows `first` .. `first + count` (sample numbers) were written into
    /// `hist` by the caller (the feed, filtering a panel's past again): the card's copy,
    /// if there is one, takes them at the next frame. `writeSamples` says so itself.
    pub fn histChanged(self: *Gpu, first: i64, count: usize) void {
        if (self.mirror_buf != .null) self.stale.add(first, count);
    }

    /// Records the copy of the stale rows to the card's buffer, before the render pass.
    fn recordMirror(self: *Gpu, cmd: vk.CommandBuffer) void {
        if (self.mirror_buf == .null) return;
        const regions = self.stale.regions(self.hist_cap, self.nch * 2);
        self.stale = .{};
        if (regions.n == 0) return;
        const dev = self.dev;
        const barrier: vk.BufferMemoryBarrier = .{
            .src_access_mask = .{ .shader_read = true },
            .dst_access_mask = .{ .transfer_write = true },
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .buffer = self.mirror_buf,
            .offset = 0,
            .size = vk.WHOLE_SIZE,
        };
        // After the last frame's vertex shader read it; and before this frame's does.
        dev.cmdPipelineBarrier(cmd, .{ .vertex_shader = true }, .{ .transfer = true }, .{}, null, &[_]vk.BufferMemoryBarrier{barrier}, null);
        dev.cmdCopyBuffer(cmd, self.hist_buf, self.mirror_buf, regions.r[0..regions.n]);
        var after = barrier;
        after.src_access_mask = .{ .transfer_write = true };
        after.dst_access_mask = .{ .shader_read = true };
        dev.cmdPipelineBarrier(cmd, .{ .transfer = true }, .{ .vertex_shader = true }, .{}, null, &[_]vk.BufferMemoryBarrier{after}, null);
    }

    fn destroyDecimated(self: *Gpu) void {
        if (self.dec_buf == .null) return;
        self.dev.deviceWaitIdle() catch {};
        self.dec.deinit(self.gpa);
        self.dev.unmapMemory(self.dec_mem);
        self.dev.destroyBuffer(self.dec_buf, null);
        self.dev.freeMemory(self.dec_mem, null);
        self.dec_buf = .null;
    }

    /// Makes the review history (once): `rev_cap` samples of the live one's columns.
    pub fn createReview(self: *Gpu) !void {
        if (self.rev_buf != .null or self.hist_cap == 0) return;
        const bytes: vk.DeviceSize = std.mem.alignForward(u64, self.rev_cap * self.nch * 2, 4);
        const h = try self.createHistoryBuffer(bytes, self.rev_cap * self.nch, .anywhere);
        errdefer {
            self.dev.unmapMemory(h.mem);
            self.dev.destroyBuffer(h.buf, null);
            self.dev.freeMemory(h.mem, null);
        }
        // In place of the buckets, review has the pixel columns of long stretches.
        const words = max_gain_panels * column_region * self.nch;
        const c = try self.createHistoryBuffer(words * 4, words * 2, .anywhere);
        self.rev = h.samples;
        self.rev_buf = h.buf;
        self.rev_mem = h.mem;
        self.revc_buf = c.buf;
        self.revc_mem = c.mem;
        self.rev_cols = @as([*]u32, @ptrCast(@alignCast(c.samples.ptr)))[0..words];
        self.dev.updateDescriptorSets(&[_]vk.WriteDescriptorSet{
            storageWrite(self.rev_set, 0, &.{ .buffer = h.buf, .offset = 0, .range = vk.WHOLE_SIZE }),
            storageWrite(self.rev_set, 1, &.{ .buffer = self.gain_buf, .offset = 0, .range = vk.WHOLE_SIZE }),
            storageWrite(self.rev_set, 2, &.{ .buffer = c.buf, .offset = 0, .range = vk.WHOLE_SIZE }),
        }, null);
        log.info("review history: {d:.1} MB, {s}", .{ @as(f64, @floatFromInt(bytes)) / 1e6, if (h.device_local) "on the card" else "host memory" });
    }

    const HistoryBuffer = struct {
        buf: vk.Buffer,
        mem: vk.DeviceMemory,
        /// The mapped memory, zeroed.
        samples: []i16,
        /// The memory is on the card.
        device_local: bool,
    };

    /// A storage buffer of `bytes` for a sample history (live or review), bound to memory
    /// that stays mapped, with its first `len` int16 zeroed. On failure nothing is left.
    /// `.card`: only in memory on the card (else `error.NotOnTheCard`); `.host`: in host
    /// memory, for a history that is copied to the card (`createMirrored`).
    fn createHistoryBuffer(self: *const Gpu, bytes: vk.DeviceSize, len: usize, where: enum { card, anywhere, host }) !HistoryBuffer {
        const dev = self.dev;
        const buf = try dev.createBuffer(&.{ .size = bytes, .usage = .{ .storage_buffer = true, .transfer_src = true }, .sharing_mode = .exclusive }, null);
        errdefer dev.destroyBuffer(buf, null);
        const req = dev.getBufferMemoryRequirements(buf);
        // Prefer memory on the card that the CPU can also write (the GPU then reads it
        // locally); else ordinary host memory, which the GPU reads over the bus.
        const host: vk.MemoryPropertyFlags = .{ .host_visible = true, .host_coherent = true };
        var mem_type = if (where == .host) null else self.findMemoryType(req.memory_type_bits, host.merge(.{ .device_local = true }));
        // More than that memory's whole heap is not asked for: it cannot be had, and the
        // validation layer calls the asking an error.
        if (mem_type) |t| {
            if (req.size > self.mem_props.memory_heaps[self.mem_props.memory_types[t].heap_index].size) mem_type = null;
        }
        var device_local = mem_type != null;
        if (mem_type == null) {
            if (where == .card) return error.NotOnTheCard;
            mem_type = self.findMemoryType(req.memory_type_bits, host);
        }
        const mem = dev.allocateMemory(&.{
            .allocation_size = req.size,
            .memory_type_index = mem_type orelse return error.NoHostVisibleMemory,
        }, null) catch |e| blk: {
            // The device-local, host-visible heap can be small: fall back to host memory.
            if (!device_local) return e;
            if (where == .card) return error.NotOnTheCard;
            device_local = false;
            break :blk try dev.allocateMemory(&.{
                .allocation_size = req.size,
                .memory_type_index = self.findMemoryType(req.memory_type_bits, host) orelse return error.NoHostVisibleMemory,
            }, null);
        };
        errdefer dev.freeMemory(mem, null);
        try dev.bindBufferMemory(buf, mem, 0);
        const ptr = (try dev.mapMemory(mem, 0, vk.WHOLE_SIZE, .{})) orelse return error.MapFailed;
        const p: [*]i16 = @ptrCast(@alignCast(ptr));
        const samples = p[0..len];
        @memset(samples, 0);
        return .{ .buf = buf, .mem = mem, .samples = samples, .device_local = device_local };
    }

    pub fn destroyReview(self: *Gpu) void {
        if (self.rev_buf == .null) return;
        self.dev.deviceWaitIdle() catch {};
        self.dev.unmapMemory(self.rev_mem);
        self.dev.destroyBuffer(self.rev_buf, null);
        self.dev.freeMemory(self.rev_mem, null);
        self.rev_buf = .null;
        self.rev = &.{};
        self.dev.unmapMemory(self.revc_mem);
        self.dev.destroyBuffer(self.revc_buf, null);
        self.dev.freeMemory(self.revc_mem, null);
        self.revc_buf = .null;
        self.rev_cols = &.{};
    }

    /// Writes `count` samples (interleaved, `nch` each) at absolute sample number `first`,
    /// into the sample ring and the buckets.
    pub fn writeSamples(self: *Gpu, first: i64, samples: []const i16) void {
        const nch = self.nch;
        const count = samples.len / nch;
        var done: usize = 0;
        while (done < count) {
            const pos: usize = @intCast(@mod(first + @as(i64, @intCast(done)), @as(i64, @intCast(self.hist_cap))));
            const n = @min(count - done, self.hist_cap - pos);
            @memcpy(self.hist[pos * nch ..][0 .. n * nch], samples[done * nch ..][0 .. n * nch]);
            done += n;
        }
        self.histChanged(first, count);
        self.dec.add(first, samples);
    }

    fn destroySwapchainViews(self: *Gpu) void {
        for (self.framebuffers) |f| self.dev.destroyFramebuffer(f, null);
        for (self.views) |v| self.dev.destroyImageView(v, null);
        for (self.render_done) |sem| self.dev.destroySemaphore(sem, null);
        self.gpa.free(self.render_done);
        self.render_done = &.{};
        self.gpa.free(self.framebuffers);
        self.gpa.free(self.views);
        self.gpa.free(self.images);
        self.framebuffers = &.{};
        self.views = &.{};
        self.images = &.{};
    }

    /// (Re)creates the swapchain for a window of `width` x `height` pixels.
    pub fn resize(self: *Gpu, width: u32, height: u32) !void {
        const dev = self.dev;
        try dev.deviceWaitIdle();
        // The swapchain is about to be replaced: nothing may be waiting on it.
        if (self.watch) |watch| watch.pause();
        self.destroySwapchainViews();
        const caps = try self.instance.getPhysicalDeviceSurfaceCapabilitiesKHR(self.pdev, self.surface);
        // On Wayland the surface has no size of its own: the swapchain defines it. On
        // Windows it is the window's, and nothing while the window is minimised.
        const extent: vk.Extent2D = if (caps.current_extent.width != 0xFFFF_FFFF) caps.current_extent else .{
            .width = std.math.clamp(width, caps.min_image_extent.width, caps.max_image_extent.width),
            .height = std.math.clamp(height, caps.min_image_extent.height, caps.max_image_extent.height),
        };
        if (extent.width == 0 or extent.height == 0) {
            // No swapchain can be made for it: there is none (`unsized`) until a `resize`
            // finds a size again, and `draw` says `.busy` meanwhile. `pixelSize` stays the
            // last one, so what is laid out to it meanwhile has a size to work with.
            if (self.swapchain != .null) dev.destroySwapchainKHR(self.swapchain, null);
            self.swapchain = .null;
            return;
        }
        self.extent = extent;
        var count = @max(caps.min_image_count + 1, 3);
        if (caps.max_image_count > 0) count = @min(count, caps.max_image_count);
        const old = self.swapchain;
        self.swapchain = try dev.createSwapchainKHR(&.{
            .surface = self.surface,
            .min_image_count = count,
            .image_format = self.surface_format.format,
            .image_color_space = self.surface_format.color_space,
            .image_extent = self.extent,
            .image_array_layers = 1,
            .image_usage = .{ .color_attachment = true },
            .image_sharing_mode = .exclusive,
            .pre_transform = caps.current_transform,
            .composite_alpha = .{ .opaque_khr = true },
            .present_mode = self.present_mode,
            .clipped = .true,
            .old_swapchain = old,
        }, null);
        if (old != .null) dev.destroySwapchainKHR(old, null);
        if (self.watch) |watch| watch.resumeWith(self.swapchain);
        self.images = try dev.getSwapchainImagesAllocKHR(self.swapchain, self.gpa);
        self.views = try self.gpa.alloc(vk.ImageView, self.images.len);
        self.framebuffers = try self.gpa.alloc(vk.Framebuffer, self.images.len);
        self.render_done = try self.gpa.alloc(vk.Semaphore, self.images.len);
        @memset(self.render_done, .null);
        for (self.render_done) |*sem| sem.* = try dev.createSemaphore(&.{}, null);
        for (self.images, 0..) |img, i| {
            self.views[i] = try dev.createImageView(&.{
                .image = img,
                .view_type = .@"2d",
                .format = self.surface_format.format,
                .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
                .subresource_range = .{
                    .aspect_mask = .{ .color = true },
                    .base_mip_level = 0,
                    .level_count = 1,
                    .base_array_layer = 0,
                    .layer_count = 1,
                },
            }, null);
            self.framebuffers[i] = try dev.createFramebuffer(&.{
                .render_pass = self.render_pass,
                .attachment_count = 1,
                .p_attachments = &[_]vk.ImageView{self.views[i]},
                .width = self.extent.width,
                .height = self.extent.height,
                .layers = 1,
            }, null);
        }
    }

    /// No swapchain: `resize` has not been called, or found a window with no size
    /// (nothing can be drawn).
    pub fn unsized(self: *const Gpu) bool {
        return self.swapchain == .null;
    }

    /// The swapchain's images in pixels (0 x 0 before the first `resize`).
    pub fn pixelSize(self: *const Gpu) Size {
        return .{ .width = self.extent.width, .height = self.extent.height };
    }

    /// `r` limited to the swapchain image, or null if nothing of it is on screen.
    fn clip(self: *const Gpu, r: PixelRect) ?vk.Rect2D {
        if (r.x >= self.extent.width or r.y >= self.extent.height or r.w == 0 or r.h == 0) return null;
        return .{
            .offset = .{ .x = @intCast(r.x), .y = @intCast(r.y) },
            .extent = .{ .width = @min(r.w, self.extent.width - r.x), .height = @min(r.h, self.extent.height - r.y) },
        };
    }

    /// Draws one frame (each panel in its own viewport, then the fills, then `text`: quads
    /// from a `font.Batch`, over everything) and presents it.
    /// `before_present` runs right before the frame is handed to the compositor (frame
    /// callback and presentation feedback requests must be made then, so they attach to
    /// this frame's commit).
    /// With `wait_render`: the time since `mark` is part `i`'s, and `mark` is now.
    fn stage(self: *Gpu, i: usize, mark: *i128) void {
        if (!self.wait_render) return;
        const t = os.nowNs();
        self.stage_ns[i] = @intCast(t - mark.*);
        mark.* = t;
    }

    pub fn draw(
        self: *Gpu,
        panels: []const PanelDraw,
        fills: []const Fill,
        text: []const font.Vertex,
        context: anytype,
        comptime before_present: fn (@TypeOf(context)) void,
    ) !DrawResult {
        const dev = self.dev;
        if (self.swapchain == .null) return .busy;
        var mark = if (self.wait_render) os.nowNs() else 0;
        _ = try dev.waitForFences(&[_]vk.Fence{self.in_flight}, .true, std.math.maxInt(u64));
        self.stage(0, &mark);
        // Glyphs drawn on demand since the last frame: their rows, kept until copied.
        if (self.text_font) |f| if (f.takeDirty()) |d| {
            self.atlas_pending = if (self.atlas_pending) |p| .{ @min(p[0], d[0]), @max(p[1], d[1]) } else d;
        };
        const acquired = dev.acquireNextImageKHR(self.swapchain, 0, self.image_available, .null) catch |e| switch (e) {
            error.OutOfDateKHR => return .out_of_date,
            else => return e,
        };
        if (acquired.result == .not_ready or acquired.result == .timeout) return .busy;
        try dev.resetFences(&[_]vk.Fence{self.in_flight});
        self.stage(1, &mark);

        const cmd = self.cmd;
        try dev.resetCommandBuffer(cmd, .{});
        try dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true } });
        if (self.atlas_pending) |rows| if (self.text_font) |f| if (self.atlas_image != .null and !self.atlas_staging_failed) {
            self.recordAtlasRows(cmd, f.atlas, rows) catch |e| {
                // Without it, glyphs drawn from now on show as blanks; text already there stays.
                log.warn("cannot update the glyph atlas ({t}): new glyphs will not show", .{e});
                self.atlas_staging_failed = true;
            };
        };
        self.atlas_pending = null;
        self.recordMirror(cmd);
        const area: vk.Rect2D = .{ .offset = .{ .x = 0, .y = 0 }, .extent = self.extent };
        dev.cmdBeginRenderPass(cmd, &.{
            .render_pass = self.render_pass,
            .framebuffer = self.framebuffers[acquired.image_index],
            .render_area = area,
            .clear_value_count = 1,
            .p_clear_values = &[_]vk.ClearValue{.{ .color = .{ .float_32 = theme.background } }},
        }, .@"inline");
        if (self.hist_cap > 0 and panels.len > 0) {
            const palette = Palette.now();
            dev.cmdBindPipeline(cmd, .graphics, self.pipeline);
            var bound_review: ?bool = null;
            for (panels) |pd| {
                const r = self.clip(pd.rect) orelse continue;
                if (pd.params.rows == 0 or pd.params.cols == 0) continue;
                // The live history, or the review one for a panel in review.
                const from_review = pd.review and self.rev_buf != .null;
                if (bound_review != from_review) {
                    dev.cmdBindDescriptorSets(
                        cmd,
                        .graphics,
                        self.pipeline_layout,
                        0,
                        &[_]vk.DescriptorSet{if (from_review) self.rev_set else self.desc_set},
                        null,
                    );
                    bound_review = from_review;
                }
                dev.cmdSetViewport(cmd, 0, &[_]vk.Viewport{.{
                    .x = @floatFromInt(r.offset.x),
                    .y = @floatFromInt(r.offset.y),
                    .width = @floatFromInt(r.extent.width),
                    .height = @floatFromInt(r.extent.height),
                    .min_depth = 0,
                    .max_depth = 1,
                }});
                dev.cmdSetScissor(cmd, 0, &[_]vk.Rect2D{r});
                dev.cmdPushConstants(cmd, self.pipeline_layout, .{ .vertex = true }, 0, @sizeOf(TraceParams), @ptrCast(&pd.params));
                dev.cmdPushConstants(cmd, self.pipeline_layout, .{ .vertex = true }, @sizeOf(TraceParams), palette_bytes, @ptrCast(&palette));
                dev.cmdDraw(cmd, 2 * pd.params.cols, pd.params.rows, 0, 0);
            }
        }
        for (fills) |f| {
            const r = self.clip(f.rect) orelse continue;
            dev.cmdClearAttachments(
                cmd,
                &[_]vk.ClearAttachment{
                    .{ .aspect_mask = .{ .color = true }, .color_attachment = 0, .clear_value = .{ .color = .{ .float_32 = f.colour } } },
                },
                &[_]vk.ClearRect{.{ .rect = r, .base_array_layer = 0, .layer_count = 1 }},
            );
        }
        // The previous frame is finished (the fence above), so the vertex buffer is free.
        const ntext = @min(text.len, self.text_vertices.len);
        if (ntext > 0) {
            @memcpy(self.text_vertices[0..ntext], text[0..ntext]);
            dev.cmdBindPipeline(cmd, .graphics, self.text_pipeline);
            dev.cmdBindDescriptorSets(cmd, .graphics, self.text_layout, 0, &[_]vk.DescriptorSet{self.text_set}, null);
            dev.cmdSetViewport(cmd, 0, &[_]vk.Viewport{.{
                .x = 0,
                .y = 0,
                .width = @floatFromInt(self.extent.width),
                .height = @floatFromInt(self.extent.height),
                .min_depth = 0,
                .max_depth = 1,
            }});
            dev.cmdSetScissor(cmd, 0, &[_]vk.Rect2D{area});
            const size = [2]f32{ @floatFromInt(self.extent.width), @floatFromInt(self.extent.height) };
            dev.cmdPushConstants(cmd, self.text_layout, .{ .vertex = true }, 0, 8, @ptrCast(&size));
            dev.cmdBindVertexBuffers(cmd, 0, &[_]vk.Buffer{self.text_buf}, &[_]vk.DeviceSize{0});
            dev.cmdDraw(cmd, @intCast(ntext), 1, 0, 0);
        }
        dev.cmdEndRenderPass(cmd);
        try dev.endCommandBuffer(cmd);
        self.stage(2, &mark);

        try dev.queueSubmit(self.queue, &[_]vk.SubmitInfo{.{
            .wait_semaphore_count = 1,
            .p_wait_semaphores = &[_]vk.Semaphore{self.image_available},
            .p_wait_dst_stage_mask = &[_]vk.PipelineStageFlags{.{ .color_attachment_output = true }},
            .command_buffer_count = 1,
            .p_command_buffers = &[_]vk.CommandBuffer{cmd},
            .signal_semaphore_count = 1,
            .p_signal_semaphores = &[_]vk.Semaphore{self.render_done[acquired.image_index]},
        }}, self.in_flight);
        self.stage(3, &mark);

        if (self.wait_render) {
            const t0 = os.nowNs();
            _ = try dev.waitForFences(&[_]vk.Fence{self.in_flight}, .true, std.math.maxInt(u64));
            self.last_render_ns = @intCast(os.nowNs() - t0);
        }
        if (self.wait_render) mark = os.nowNs();
        before_present(context);
        // Numbered, where the driver can be asked when it was shown (Windows).
        const present_id: u64 = if (self.watch) |watch| watch.nextId() else 0;
        const id_info: vk.PresentIdKHR = .{ .swapchain_count = 1, .p_present_ids = @ptrCast(&present_id) };
        const result = dev.queuePresentKHR(self.queue, &.{
            .p_next = if (self.watch != null) &id_info else null,
            .wait_semaphore_count = 1,
            .p_wait_semaphores = &[_]vk.Semaphore{self.render_done[acquired.image_index]},
            .swapchain_count = 1,
            .p_swapchains = &[_]vk.SwapchainKHR{self.swapchain},
            .p_image_indices = &[_]u32{acquired.image_index},
        }) catch |e| switch (e) {
            error.OutOfDateKHR => return .out_of_date,
            else => return e,
        };
        self.stage(4, &mark);
        // `before_present` left the window's tag for this frame in its mailbox.
        if (self.watch) |watch| watch.handedOver(present_id, watch.log.next_tag);
        return if (result == .suboptimal_khr) .out_of_date else .presented;
    }
};
