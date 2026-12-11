//! What the acquisition thread reads from: the real board, its simulator, or a CED 1401
//! (`ced_source.zig`: the device or its fake).

const std = @import("std");
const types = @import("types.zig");
const Board = @import("board.zig").Board;
const Sim = @import("sim.zig").Sim;
const CedSource = @import("ced_source.zig").CedSource;

pub const Source = union(enum) {
    board: *Board,
    sim: *Sim,
    ced: *CedSource,

    pub fn start(self: Source, health: *types.Health) !void {
        switch (self) {
            .board => |b| try b.start(health),
            .sim => |s| s.start(health),
            .ced => |c| try c.start(health),
        }
    }
    pub fn stop(self: Source) !void {
        switch (self) {
            .board => |b| try b.stop(),
            .sim => |s| s.stop(),
            .ced => |c| try c.stop(),
        }
    }
    /// After acquisition ended on a read error and the source was stopped: opened again as
    /// at launch, with `new` settings, ready to `start` (see `Board.reopen`).
    /// `error.BoardAbsent`: no board on the bus; it can only be waited for.
    pub fn reopen(self: Source, new: types.Settings) !void {
        switch (self) {
            .board => |b| try b.reopen(new),
            .sim => |s| try s.reopen(new),
            // A 1401 has no settings to be given again: its config is what it was opened with.
            .ced => |c| try c.reopen(),
        }
    }
    pub fn readBlock(self: Source, blk: *types.Block) !void {
        switch (self) {
            .board => |b| try b.readBlock(blk),
            .sim => |s| try s.readBlock(blk),
            .ced => |c| try c.readBlock(blk),
        }
    }
    pub fn live(self: Source, cmd: types.LiveCommand) !void {
        switch (self) {
            .board => |b| try b.live(cmd),
            .sim => |s| try s.live(cmd),
            // The commands are the board's outputs and indicators; a 1401's outputs are not driven.
            .ced => return error.Unsupported,
        }
    }
    /// A 1401's test pulse, off or on (see `CedSource.setPulse`).
    pub fn pulse(self: Source, cmd: types.PulseCommand) !types.PulseApplied {
        return switch (self) {
            .ced => |c| try c.setPulse(cmd),
            else => error.Unsupported,
        };
    }
    /// A 1401's scales, as the amplifier has them now (see `CedSource.setScales`).
    pub fn setScales(self: Source, cmd: types.ScaleCommand) !void {
        switch (self) {
            .ced => |c| try c.setScales(cmd),
            else => return error.Unsupported,
        }
    }
    /// A 1401's protocol, run or stopped (see `CedSource.runProtocol`).
    pub fn protocol(self: Source, cmd: types.ProtocolCommand) !void {
        switch (self) {
            .ced => |c| switch (cmd) {
                .run => |*req| try c.runProtocol(req),
                .stop => c.stopProtocol(),
            },
            else => return error.Unsupported,
        }
    }
    /// A line for events.tsv the source itself has made (a 1401's protocol: its start,
    /// each sweep, its end), if there is one. For the acquisition thread.
    pub fn takeEvent(self: Source) ?@import("events.zig").Event {
        return switch (self) {
            .ced => |c| c.takeEvent(),
            else => null,
        };
    }
    /// Gap-free amplifier change. The simulator keeps it in its settings, as the board does,
    /// and reports what was asked for.
    pub fn setAmpLive(self: Source, a: Board.AmpSettings, now_ns: i96) !Board.AmpActual {
        return switch (self) {
            .board => |b| try b.setAmpLive(a),
            .sim => |s| sim: {
                try s.setAmpLive(a);
                break :sim .{
                    .lower = a.lower_bandwidth,
                    .upper = a.upper_bandwidth,
                    .dsp_cutoff = a.dsp_cutoff,
                    .switched_ns = now_ns,
                    .writes_before_switch = 0,
                };
            },
            .ced => error.Unsupported,
        };
    }
    pub fn settings(self: Source) types.Settings {
        return switch (self) {
            .board => |b| b.settings,
            .sim => |s| s.settings,
            .ced => |c| c.settings(),
        };
    }
    pub fn sampleRate(self: Source) f64 {
        return switch (self) {
            .board => |b| b.sample_rate,
            .sim => |s| s.sample_rate,
            .ced => |c| c.sampleRate(),
        };
    }
    pub fn layout(self: Source) types.Layout {
        return switch (self) {
            .board => |b| b.layout(),
            .sim => |s| s.layout(),
            .ced => |c| c.layout(),
        };
    }
    /// Only the real board's thread asks for real-time priority. (A 1401 keeps seconds of
    /// data in its own memory; its thread fetches every 20 ms or so.)
    pub fn wantsRealtime(self: Source) bool {
        return self == .board;
    }
};
