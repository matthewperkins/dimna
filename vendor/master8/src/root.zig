//! master8: drive an A.M.P.I. Master-8-cp pulse stimulator over its serial line.
//!
//! The library has no GUI or dimna dependencies, so dimna can import it as a module.
//! - serial, ports: the port and finding it
//! - protocol: typed commands -> keystrokes, limit checks (pure)
//! - readback: parse CHECK replies (pure)
//! - sim: a fake Master-8
//! - device: a Master-8 on a port: pacing, CHECKs parsed, changes validated and read back

pub const version = "0.1.0";

pub const serial = @import("serial.zig");
pub const ports = @import("ports.zig");
pub const protocol = @import("protocol.zig");
pub const readback = @import("readback.zig");
pub const sim = @import("sim.zig");
pub const device = @import("device.zig");

test {
    _ = serial;
    _ = ports;
    _ = protocol;
    _ = readback;
    _ = sim;
    _ = device;
    if (@import("builtin").os.tag == .windows) _ = @import("serial_windows.zig");
}
