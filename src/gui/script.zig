//! Scripted input for tests: steps that are fed into the display's input as if the user
//! had made them. It goes in above the compositor's seat, so it tests what the program does
//! with input, not whether real input arrives.
//!
//! `--script "SECONDS:STEP;SECONDS:STEP;..."`, where STEP is one of
//!   wheel=N, hwheel=N, cwheel=N     wheel, sideways, Ctrl+wheel (axis units, 15 = one click)
//!   rwheel=N                        Ctrl+Shift+wheel (back and forth in time: review)
//!   swheel=N, awheel=N              Shift+wheel, Alt+wheel (time base)
//!   pinch=F                         a pinch by that scale factor
//!   pointer=FX,FY, panel=N          put the pointer there (fractions of the display), or on
//!                                   panel N (1-based)
//!   move=FX,FY                      move the pointer there (as pointer=; for a drag)
//!   click, cclick                   a left click, a Ctrl+left click
//!   press, release                  press the left button and hold it (from then on every
//!                                   turn has it down, as dragging does), let it go
//!   rpress, rrelease                the right button down and held, and let go
//!   rclick, crclick, mclick         a right click, a Ctrl+right click, a middle click
//!   type=TEXT                       typed text
//!   enter, esc, tab, backspace, space, left, right, pgup, pgdn, home, end, f12,
//!   kp7, kp8, kp9 (the keypad's)
//!   stage=bath, stage=seal, stage=whole_cell   the patch display's stage buttons
//!   pulse=on, pulse=off             its test pulse buttons
//!   amp=holding:-10, amp=gain:5, amp=filter:2000, amp=command:100
//!                                   one of the amplifier's settings, as Apply in the
//!                                   Amplifier section (the imitated amplifier only, or
//!                                   with DIMNA_RIG_CHECK_MULTICLAMP_SET=1 for the rig's
//!                                   check); after one that does not go as asked, none
//!   m8=1:duration:2ms, m8=1:mode:trig, m8=apply, m8=read
//!                                   a change of the Master-8 made pending as its section's
//!                                   buttons make it (CH:FIELD:VALUE, FIELD one of mode,
//!                                   duration, delay, interval, pulses), Apply (a later
//!                                   step: the fake box only, or with
//!                                   DIMNA_RIG_CHECK_MASTER8_SET=1), and "read again"
//!   protocol=run, protocol=stop     its Protocol section's Run and Stop
//!   protocol=next                   the next protocol file of the folder
//!   protocol=revert                 the chosen protocol's values as its file has them
//!   value=<name>:<number>           one of its values as typed in the window: first_mv,
//!                                   step_mv, count, step_ms, interval_ms, pre_ms, post_ms
//!   show=sealing, show=steps        which screen its panels show
//!   record=on, record=off           its Record and Stop recording buttons
//!   note=open                       its button that opens a note to be typed
//!   or keys such as "]]==" (any of [ ] - = r m f t s a n l / ` 1-9 , . ' q, A for
//!   Shift+a, and ? for Shift+/ typing "?"). ';' separates steps, so the ';' key itself
//!   cannot be scripted.

const std = @import("std");
const Input = @import("window.zig").Input;
const Display = @import("display.zig").Display;

/// Adds the script steps that are due at `elapsed_s` to `in`. `pos` is the script cursor.
/// `panel=N` (1-based) and `pointer=FX,FY` (fractions of the display) choose the panel that
/// input goes to, as moving the pointer would.
pub fn runScript(script: []const u8, pos: *usize, elapsed_s: f64, in: *Input, display: *Display) void {
    // A button pressed by the script stays down until it releases it.
    if (display.scripted_left) in.left_down = true;
    if (display.scripted_right) in.right_down = true;
    while (pos.* < script.len) {
        const rest = script[pos.*..];
        const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
        const step = rest[0..end];
        const colon = std.mem.indexOfScalar(u8, step, ':') orelse {
            pos.* += @min(end + 1, rest.len);
            continue;
        };
        const at = std.fmt.parseFloat(f64, step[0..colon]) catch 0;
        if (at > elapsed_s) return;
        const what = step[colon + 1 ..];
        if (std.mem.startsWith(u8, what, "cwheel=")) {
            // Ctrl+wheel.
            in.scroll_y += std.fmt.parseFloat(f64, what[7..]) catch 0;
            in.ctrl = true;
        } else if (std.mem.startsWith(u8, what, "rwheel=")) {
            // Ctrl+Shift+wheel.
            in.scroll_y += std.fmt.parseFloat(f64, what[7..]) catch 0;
            in.ctrl = true;
            in.shift = true;
        } else if (std.mem.startsWith(u8, what, "swheel=") or std.mem.startsWith(u8, what, "awheel=")) {
            // Shift+wheel, Alt+wheel.
            in.scroll_y += std.fmt.parseFloat(f64, what[7..]) catch 0;
            if (what[0] == 's') in.shift = true else in.alt = true;
        } else if (std.mem.startsWith(u8, what, "wheel=")) {
            in.scroll_y += std.fmt.parseFloat(f64, what[6..]) catch 0;
        } else if (std.mem.startsWith(u8, what, "hwheel=")) {
            in.scroll_x += std.fmt.parseFloat(f64, what[7..]) catch 0;
        } else if (std.mem.startsWith(u8, what, "pinch=")) {
            in.pinch *= std.fmt.parseFloat(f64, what[6..]) catch 1;
        } else if (std.mem.startsWith(u8, what, "panel=")) {
            const n = std.fmt.parseInt(usize, what[6..], 10) catch 1;
            display.scripted_target = std.math.clamp(n, 1, @max(display.set.len, 1)) - 1;
        } else if (std.mem.startsWith(u8, what, "type=")) {
            // Text as typed (for notes).
            const t = what[5..];
            const n = @min(t.len, in.text.len - in.text_len);
            @memcpy(in.text[in.text_len..][0..n], t[0..n]);
            in.text_len += n;
        } else if (std.mem.eql(u8, what, "enter") or std.mem.eql(u8, what, "esc") or
            std.mem.eql(u8, what, "tab") or std.mem.eql(u8, what, "backspace"))
        {
            if (in.num_keys < in.keys.len) {
                in.keys[in.num_keys] = .{ .named = if (what[0] == 'e' and what[1] == 'n')
                    .enter
                else if (what[0] == 'e')
                    .escape
                else if (what[0] == 't')
                    .tab
                else
                    .backspace };
                in.num_keys += 1;
            }
        } else if (std.mem.startsWith(u8, what, "stage=")) {
            // The patch display's stage buttons, as a press on one.
            const patch = @import("patch.zig");
            if (display.patch) |pt| {
                if (std.meta.stringToEnum(patch.Stage, what[6..])) |stage| pt.setStage(stage);
            }
        } else if (std.mem.eql(u8, what, "pulse=on") or std.mem.eql(u8, what, "pulse=off")) {
            if (display.patch) |pt| pt.setOn(what[7] == 'n');
        } else if (std.mem.startsWith(u8, what, "amp=")) {
            // One of the amplifier's four settings, pended and applied as the Amplifier
            // section's buttons do: amp=holding:-10 (mV), amp=gain:5, amp=filter:2000
            // (Hz), amp=command:100 (mV/V; 0 is off). Only with the imitated amplifier,
            // or in a run for the rig's check (Patch.ampScript).
            const mc = @import("dimna").multiclamp;
            if (display.patch) |pt| {
                var parts = std.mem.splitScalar(u8, what[4..], ':');
                const name = parts.first();
                const v = std.fmt.parseFloat(f64, parts.rest()) catch std.math.nan(f64);
                const setting: ?mc.Setting = if (std.mem.eql(u8, name, "holding"))
                    .{ .holding_mv = v }
                else if (std.mem.eql(u8, name, "gain"))
                    .{ .primary_gain = v }
                else if (std.mem.eql(u8, name, "filter"))
                    .{ .primary_filter_hz = v }
                else if (std.mem.eql(u8, name, "command"))
                    (if (v == 0) mc.Setting{ .command_index = 0 } else if (v == 20) mc.Setting{ .command_index = 1 } else if (v == 100) mc.Setting{ .command_index = 2 } else null)
                else
                    null;
                if (setting) |st| pt.ampScript(st) else std.log.scoped(.script).err("script: '{s}' is not a setting of the amplifier that can be set", .{what});
            }
        } else if (std.mem.startsWith(u8, what, "m8=")) {
            // The Master-8 section: m8=1:duration:2ms (pending, as its buttons make it),
            // m8=apply (Apply, in a later frame; the fake box only, or with
            // DIMNA_RIG_CHECK_MASTER8_SET=1 for the rig's check), m8=read (read again).
            if (display.patch) |pt| pt.stim.script(what[3..]);
        } else if (std.mem.eql(u8, what, "protocol=run")) {
            if (display.patch) |pt| pt.runProtocol();
        } else if (std.mem.eql(u8, what, "protocol=stop")) {
            if (display.patch) |pt| pt.stopProtocol();
        } else if (std.mem.eql(u8, what, "protocol=next")) {
            if (display.patch) |pt| pt.chooseProtocol(1);
        } else if (std.mem.eql(u8, what, "protocol=revert")) {
            if (display.patch) |pt| pt.revertProtocol();
        } else if (std.mem.startsWith(u8, what, "value=")) {
            // One of the protocol's values, as typed into it: value=count:5.
            const protocol = @import("dimna").protocol;
            if (display.patch) |pt| {
                var parts = std.mem.splitScalar(u8, what[6..], ':');
                const field = std.meta.stringToEnum(protocol.Field, parts.first());
                const number = std.fmt.parseFloat(f64, parts.rest()) catch null;
                if (field != null and number != null) pt.setField(field.?, number.?);
            }
        } else if (std.mem.eql(u8, what, "show=sealing") or std.mem.eql(u8, what, "show=steps")) {
            if (display.patch) |pt| pt.setView(if (what[5] == 't') .steps else .sealing);
        } else if (std.mem.eql(u8, what, "record=on") or std.mem.eql(u8, what, "record=off")) {
            if (display.patch) |pt| pt.record_ask = what[8] == 'n';
        } else if (std.mem.eql(u8, what, "note=open")) {
            if (display.patch) |pt| pt.note_open_ask = true;
        } else if (std.mem.eql(u8, what, "f12") or std.mem.eql(u8, what, "kp7") or std.mem.eql(u8, what, "kp8") or std.mem.eql(u8, what, "kp9")) {
            if (in.num_keys < in.keys.len) {
                in.keys[in.num_keys] = .{ .named = std.meta.stringToEnum(@import("window.zig").Key.Named, what).? };
                in.num_keys += 1;
            }
        } else if (std.mem.eql(u8, what, "space") or std.mem.eql(u8, what, "home") or std.mem.eql(u8, what, "end") or
            std.mem.eql(u8, what, "pgup") or std.mem.eql(u8, what, "pgdn") or
            std.mem.eql(u8, what, "left") or std.mem.eql(u8, what, "right"))
        {
            if (in.num_keys < in.keys.len) {
                in.keys[in.num_keys] = switch (what[0]) {
                    's' => .{ .char = ' ' },
                    'h' => .{ .named = .home },
                    'e' => .{ .named = .end },
                    'l' => .{ .named = .left },
                    'r' => .{ .named = .right },
                    else => .{ .named = if (what[2] == 'u') .page_up else .page_down },
                };
                in.num_keys += 1;
            }
        } else if (std.mem.eql(u8, what, "click")) {
            in.clicks += 1;
        } else if (std.mem.eql(u8, what, "cclick")) {
            // Ctrl+click.
            in.clicks += 1;
            in.ctrl = true;
        } else if (std.mem.eql(u8, what, "rclick")) {
            in.right_clicks += 1;
        } else if (std.mem.eql(u8, what, "crclick")) {
            // Ctrl+right click.
            in.right_clicks += 1;
            in.ctrl = true;
        } else if (std.mem.eql(u8, what, "mclick")) {
            in.middle_clicks += 1;
        } else if (std.mem.eql(u8, what, "press")) {
            in.clicks += 1;
            in.left_down = true;
            display.scripted_left = true;
        } else if (std.mem.eql(u8, what, "rpress")) {
            in.right_clicks += 1;
            in.right_down = true;
            display.scripted_right = true;
        } else if (std.mem.eql(u8, what, "rrelease")) {
            in.right_down = false;
            display.scripted_right = false;
        } else if (std.mem.eql(u8, what, "release")) {
            in.left_down = false;
            display.scripted_left = false;
        } else if (std.mem.startsWith(u8, what, "pointer=") or std.mem.startsWith(u8, what, "move=")) {
            pointerStep(what[std.mem.indexOfScalar(u8, what, '=').? + 1 ..], display);
        } else keySteps(what, in);
        pos.* += @min(end + 1, rest.len);
    }
}

/// `pointer=FX,FY` or `move=FX,FY` (`args` the part after `=`): the pointer there, and
/// input to the panel under it.
fn pointerStep(args: []const u8, display: *Display) void {
    var it = std.mem.tokenizeScalar(u8, args, ',');
    const fx = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0;
    const fy = std.fmt.parseFloat(f64, it.next() orelse "0") catch 0;
    if (display.set.at(fx, fy)) |i| display.scripted_target = i;
    display.pointer_fy = fy;
    display.pointer_fx = fx;
    display.scripted_pointer = true;
}

/// A step of keys ("]]=="): each that is a shortcut somewhere, as `window.zig` reports it.
fn keySteps(what: []const u8, in: *Input) void {
    for (what) |ch| {
        if (in.num_keys == in.keys.len) break;
        // The keys that are shortcuts somewhere; anything else is not a key step.
        if (std.mem.indexOfScalar(u8, "[]-=rmftsanlowuUA?/`\\123456789,.'q", ch) == null) continue;
        // A is Shift+a, ? Shift+/: the key's character without modifiers, with Shift
        // held (as `window.zig` reports keys), and ? typed as text (as xkbcommon does).
        // (U: Shift+u.)
        if (ch == 'A' or ch == 'U' or ch == '?') in.shift = true;
        if (ch == '?' and in.text_len < in.text.len) {
            in.text[in.text_len] = '?';
            in.text_len += 1;
        }
        in.keys[in.num_keys] = .{ .char = if (ch == 'A') 'a' else if (ch == 'U') 'u' else if (ch == '?') '/' else ch };
        in.num_keys += 1;
    }
}
