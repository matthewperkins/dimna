// See vblank_shim.h. Written and compiled on Linux for x86_64-windows.
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
// Before the headers: their interface identifiers are then defined here.
#include <initguid.h>
#include <windows.h>
#include <dxgi.h>
#include <stdlib.h>

#include "vblank_shim.h"

struct DimnaVblank {
    IDXGIOutput *output;
};

DimnaVblank *dimna_vblank_open(void *hwnd) {
    const HMONITOR monitor = MonitorFromWindow((HWND)hwnd, MONITOR_DEFAULTTONEAREST);
    IDXGIFactory1 *factory = NULL;
    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory))) return NULL;
    IDXGIOutput *found = NULL;
    IDXGIAdapter1 *adapter = NULL;
    for (UINT a = 0; !found && IDXGIFactory1_EnumAdapters1(factory, a, &adapter) == S_OK; a++) {
        IDXGIOutput *output = NULL;
        for (UINT o = 0; !found && IDXGIAdapter1_EnumOutputs(adapter, o, &output) == S_OK; o++) {
            DXGI_OUTPUT_DESC desc;
            if (SUCCEEDED(IDXGIOutput_GetDesc(output, &desc)) && desc.Monitor == monitor)
                found = output;
            else
                IDXGIOutput_Release(output);
        }
        IDXGIAdapter1_Release(adapter);
    }
    IDXGIFactory1_Release(factory);
    if (!found) return NULL;
    DimnaVblank *v = calloc(1, sizeof *v);
    if (!v) {
        IDXGIOutput_Release(found);
        return NULL;
    }
    v->output = found;
    return v;
}

int dimna_vblank_wait(DimnaVblank *v) {
    return SUCCEEDED(IDXGIOutput_WaitForVBlank(v->output));
}

void dimna_vblank_close(DimnaVblank *v) {
    if (!v) return;
    IDXGIOutput_Release(v->output);
    free(v);
}
