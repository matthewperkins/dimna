// The monitor's refresh, from DXGI, for src/gui/window_win32.zig: the part that is COM, in
// C (vblank_shim.c). One call blocks until the monitor a window is on begins its next
// refresh. Used from one thread.
#ifndef DIMNA_VBLANK_SHIM_H
#define DIMNA_VBLANK_SHIM_H

typedef struct DimnaVblank DimnaVblank;

// The output (monitor) the window `hwnd` is mostly on; NULL if DXGI has none for it.
DimnaVblank *dimna_vblank_open(void *hwnd);
// Blocks until that monitor's next refresh begins. 1, or 0 if the wait failed (the
// monitor is gone or asleep).
int dimna_vblank_wait(DimnaVblank *v);
void dimna_vblank_close(DimnaVblank *v);

#endif
