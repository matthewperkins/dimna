//! dimna: acquisition for the Open Ephys acquisition board (ECP5 gateware, FT600 USB 3, ONI).

pub const types = @import("types.zig");
pub const registers = @import("registers.zig");
pub const parser = @import("parser.zig");
pub const oni = @import("oni.zig");
pub const board = @import("board.zig");
pub const ring = @import("ring.zig");
pub const acquisition = @import("acquisition.zig");
pub const reopen = @import("reopen.zig");
pub const sim = @import("sim.zig");
pub const source = @import("source.zig");
pub const record = @import("record.zig");
/// dimna's version, from build.zig.zon.
pub const version: []const u8 = @import("build_info").version;
pub const disk = @import("disk.zig");
pub const probe = @import("probe.zig");
pub const events = @import("events.zig");
pub const toml = @import("toml.zig");
pub const config_report = @import("config_report.zig");
pub const panels = @import("panels.zig");
pub const dsp = @import("dsp.zig");
pub const feed = @import("feed.zig");
pub const decimate = @import("decimate.zig");
pub const sweeps = @import("sweeps.zig");
pub const slope = @import("slope.zig");
pub const audio = @import("audio.zig");
pub const review = @import("review.zig");
pub const pyramid = @import("pyramid.zig");
pub const overview = @import("overview.zig");
pub const spikes = @import("spikes.zig");
pub const board_config = @import("board_config.zig");
pub const usb = @import("usb.zig");
pub const ft600 = @import("ft600.zig");
pub const oni_usb = @import("oni_usb.zig");
pub const ced1401 = @import("ced1401.zig");
pub const ced1401_fake = @import("ced1401_fake.zig");
pub const ced_config = @import("ced_config.zig");
pub const ced_source = @import("ced_source.zig");
pub const testpulse = @import("testpulse.zig");
pub const protocol = @import("protocol.zig");
pub const tile_view = @import("tile_view.zig");
pub const tile_scale = @import("tile_scale.zig");
pub const thresholds = @import("thresholds.zig");
pub const control_view = @import("control_view.zig");
pub const independence_test = @import("independence_test.zig");
pub const published = @import("published.zig");
pub const clock = @import("clock.zig");
pub const os = @import("os.zig");
pub const multiclamp = @import("multiclamp.zig");
pub const multiclamp_fake = @import("multiclamp_fake.zig");
pub const multiclamp_config = @import("multiclamp_config.zig");
pub const multiclamp_poll = @import("multiclamp_poll.zig");
pub const master8 = @import("master8.zig");
pub const master8_fake = @import("master8_fake.zig");
pub const master8_config = @import("master8_config.zig");
pub const master8_poll = @import("master8_poll.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("record_test.zig");
    _ = @import("reopen_test.zig");
    _ = @import("ced_source_test.zig");
    _ = @import("ced1401_test.zig");
    _ = @import("multiclamp_test.zig");
}
