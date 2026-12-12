//! Root of the GUI's unit tests (`zig build test`). A test in a file of this module runs
//! only if the file is referenced from a `test` block here, so each file with tests is
//! listed below. None of these tests opens a window, connects to Wayland, creates a Vulkan
//! instance or opens a sound device: they are the GUI's pure logic. (On macOS the one test
//! that opens the sound device, in audio_coreaudio.zig, is off unless DIMNA_TEST_AUDIO=1,
//! and then plays silence.)

test {
    _ = @import("args.zig");
    _ = @import("audio_alsa.zig");
    _ = @import("audio_out.zig");
    _ = @import("config_template.zig");
    _ = @import("control.zig");
    _ = @import("display.zig");
    _ = @import("font.zig");
    _ = @import("fontfind.zig");
    _ = @import("format.zig");
    _ = @import("i18n.zig");
    _ = @import("notes.zig");
    _ = @import("pacing.zig");
    _ = @import("patch.zig");
    _ = @import("master8_panel.zig");
    _ = @import("timezoom.zig");
    _ = @import("view_history.zig");
    _ = @import("present_log.zig");
    _ = @import("scheme.zig");
    _ = @import("shape.zig");
    _ = @import("splash.zig");
    _ = @import("start_win32.zig");
    _ = @import("steady.zig");
    _ = @import("text_backend.zig");
    _ = @import("theme.zig");
    _ = @import("tiles.zig");
    _ = @import("ui.zig");
    _ = @import("window.zig");
    // Windows' and the Mac's backends with tests of their own (Linux's are reached through
    // the files above, or have none).
    if (@import("builtin").os.tag == .windows) {
        _ = @import("audio_wasapi.zig");
        _ = @import("text_dwrite.zig");
        _ = @import("window_win32.zig");
        _ = @import("splash_win32.zig");
    }
    if (@import("builtin").os.tag == .macos) {
        _ = @import("audio_coreaudio.zig");
    }
}
