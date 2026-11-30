// The Windows API as the window backend uses it (src/gui/window_win32.zig), translated by
// the build from Zig's own copy of the headers: nothing is installed for it.
#define WIN32_LEAN_AND_MEAN
#define UNICODE
#include <windows.h>
#include <dwmapi.h>
