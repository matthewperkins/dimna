// See wasapi_shim.h. Written and compiled on Linux for x86_64-windows; not yet run on
// Windows (docs/plans/windows-port.md).
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <objbase.h>
#include <mmreg.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <avrt.h>
#include <stdlib.h>

#include "wasapi_shim.h"

// The interfaces' identifiers, written out so that no library has to supply them.
static const GUID clsid_device_enumerator = {0xBCDE0395, 0xE52F, 0x467C, {0x8E, 0x3D, 0xC4, 0x57, 0x92, 0x91, 0x69, 0x2E}};
static const GUID iid_device_enumerator = {0xA95664D2, 0x9614, 0x4F35, {0xA7, 0x46, 0xDE, 0x8D, 0xB6, 0x36, 0x17, 0xE6}};
static const GUID iid_audio_client = {0x1CB9AD4C, 0xDBFA, 0x4C32, {0xB1, 0x78, 0xC2, 0xF5, 0x68, 0xA7, 0x03, 0xB2}};
static const GUID iid_audio_client3 = {0x7ED4EE07, 0x8E67, 0x4CD4, {0x8C, 0x1A, 0x2B, 0x7A, 0x59, 0x87, 0xAD, 0x42}};
static const GUID iid_audio_render_client = {0xF294ACFC, 0x3146, 0x4483, {0xA7, 0xBF, 0xAD, 0xDC, 0xA7, 0xC2, 0x60, 0xE2}};
static const GUID subtype_ieee_float = {0x00000003, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71}};

struct DimnaWasapi {
    IMMDevice *device;
    IAudioClient *client;
    IAudioClient3 *client3;
    IAudioRenderClient *render;
    WAVEFORMATEX *mix;
    HANDLE event;
    unsigned channels;
    unsigned period;
    unsigned buffer;
    int started;
};

enum {
    step_none,
    step_enumerator,
    step_default_device,
    step_activate,
    step_mix_format,
    step_not_float,
    step_initialize,
    step_event,
    step_buffer_size,
    step_render_client,
    step_first_buffer,
    step_start,
    step_memory,
};

const char *dimna_wasapi_step_name(int step) {
    switch (step) {
    case step_none: return "nothing";
    case step_enumerator: return "listing the sound devices";
    case step_default_device: return "finding the default output device";
    case step_activate: return "opening the device";
    case step_mix_format: return "reading the mixer's format";
    case step_not_float: return "the mixer's format (it is not 32-bit float)";
    case step_initialize: return "setting up the stream";
    case step_event: return "setting the device's event";
    case step_buffer_size: return "reading the buffer's size";
    case step_render_client: return "getting the buffer";
    case step_first_buffer: return "writing the first period";
    case step_start: return "starting the stream";
    case step_memory: return "memory";
    default: return "an unknown step";
    }
}

static int failed(DimnaWasapiInfo *info, int step, HRESULT hr) {
    info->failed_step = step;
    info->hresult = (long)hr;
    return -1;
}

int dimna_wasapi_probe(DimnaWasapi **out, DimnaWasapiInfo *info) {
    *out = NULL;
    ZeroMemory(info, sizeof *info);
    // Already joined, or joined in the other way by something else on this thread: both do.
    CoInitializeEx(NULL, COINIT_MULTITHREADED);

    DimnaWasapi *w = calloc(1, sizeof *w);
    if (!w) return failed(info, step_memory, E_OUTOFMEMORY);
    IMMDeviceEnumerator *enumerator = NULL;
    HRESULT hr = CoCreateInstance(&clsid_device_enumerator, NULL, CLSCTX_ALL, &iid_device_enumerator, (void **)&enumerator);
    int step = step_enumerator;
    if (SUCCEEDED(hr)) {
        step = step_default_device;
        hr = IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, eRender, eConsole, &w->device);
        IMMDeviceEnumerator_Release(enumerator);
    }
    if (SUCCEEDED(hr)) {
        step = step_activate;
        hr = IMMDevice_Activate(w->device, &iid_audio_client, CLSCTX_ALL, NULL, (void **)&w->client);
    }
    if (SUCCEEDED(hr)) {
        step = step_mix_format;
        hr = IAudioClient_GetMixFormat(w->client, &w->mix);
    }
    if (FAILED(hr)) {
        dimna_wasapi_close(w);
        return failed(info, step, hr);
    }
    const WAVEFORMATEX *mix = w->mix;
    int is_float = mix->wFormatTag == WAVE_FORMAT_IEEE_FLOAT;
    if (mix->wFormatTag == WAVE_FORMAT_EXTENSIBLE && mix->cbSize >= sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX))
        is_float = IsEqualGUID(&((const WAVEFORMATEXTENSIBLE *)mix)->SubFormat, &subtype_ieee_float);
    if (!is_float || mix->wBitsPerSample != 32 || mix->nChannels == 0) {
        dimna_wasapi_close(w);
        return failed(info, step_not_float, S_OK);
    }
    w->channels = mix->nChannels;
    info->rate = mix->nSamplesPerSec;
    info->channels = mix->nChannels;
    // Windows 10 and later: the mixer can run a stream at a shorter period than its usual 10 ms.
    if (SUCCEEDED(IAudioClient_QueryInterface(w->client, &iid_audio_client3, (void **)&w->client3))) {
        UINT32 def = 0, fundamental = 0, min = 0, max = 0;
        if (SUCCEEDED(IAudioClient3_GetSharedModeEnginePeriod(w->client3, mix, &def, &fundamental, &min, &max))) {
            info->period_default = def;
            info->period_fundamental = fundamental;
            info->period_min = min;
            info->period_max = max;
        }
    }
    *out = w;
    return 0;
}

int dimna_wasapi_start(DimnaWasapi *w, unsigned period, DimnaWasapiInfo *info) {
    info->failed_step = 0;
    info->hresult = 0;
    HRESULT hr = E_FAIL;
    if (w->client3 && period > 0 && info->period_fundamental > 0) {
        hr = IAudioClient3_InitializeSharedAudioStream(w->client3, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, period, w->mix, NULL);
        if (SUCCEEDED(hr)) w->period = period;
    }
    if (FAILED(hr)) {
        // The mixer's usual period, and the smallest buffer it gives for it.
        REFERENCE_TIME usual = 0, least = 0;
        hr = IAudioClient_Initialize(w->client, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_EVENTCALLBACK, 0, 0, w->mix, NULL);
        if (FAILED(hr)) return failed(info, step_initialize, hr);
        if (SUCCEEDED(IAudioClient_GetDevicePeriod(w->client, &usual, &least)) && usual > 0)
            w->period = (unsigned)((usual * (REFERENCE_TIME)w->mix->nSamplesPerSec + 5000000) / 10000000);
    }
    w->event = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (!w->event) return failed(info, step_event, HRESULT_FROM_WIN32(GetLastError()));
    hr = IAudioClient_SetEventHandle(w->client, w->event);
    if (FAILED(hr)) return failed(info, step_event, hr);
    UINT32 buffer = 0;
    hr = IAudioClient_GetBufferSize(w->client, &buffer);
    if (FAILED(hr) || buffer == 0) return failed(info, step_buffer_size, hr);
    w->buffer = buffer;
    if (w->period == 0 || w->period > buffer) w->period = buffer;
    hr = IAudioClient_GetService(w->client, &iid_audio_render_client, (void **)&w->render);
    if (FAILED(hr)) return failed(info, step_render_client, hr);
    // One period of silence, so that the mixer's first period has something to take.
    BYTE *data = NULL;
    hr = IAudioRenderClient_GetBuffer(w->render, w->period, &data);
    if (SUCCEEDED(hr)) hr = IAudioRenderClient_ReleaseBuffer(w->render, w->period, AUDCLNT_BUFFERFLAGS_SILENT);
    if (FAILED(hr)) return failed(info, step_first_buffer, hr);
    hr = IAudioClient_Start(w->client);
    if (FAILED(hr)) return failed(info, step_start, hr);
    w->started = 1;
    info->period = w->period;
    info->buffer = w->buffer;
    return 0;
}

int dimna_wasapi_thread(void) {
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    DWORD task = 0;
    return AvSetMmThreadCharacteristicsW(L"Pro Audio", &task) != NULL;
}

int dimna_wasapi_room(DimnaWasapi *w, unsigned timeout_ms, long *hresult) {
    *hresult = 0;
    if (WaitForSingleObject(w->event, timeout_ms) != WAIT_OBJECT_0) return 0;
    UINT32 waiting = 0;
    HRESULT hr = IAudioClient_GetCurrentPadding(w->client, &waiting);
    if (FAILED(hr)) {
        *hresult = (long)hr;
        return -1;
    }
    // Two periods waiting after the write, as far as the buffer has room.
    unsigned target = 2 * w->period;
    if (target > w->buffer) target = w->buffer;
    return waiting >= target ? 0 : (int)(target - waiting);
}

int dimna_wasapi_write(DimnaWasapi *w, const float *stereo, unsigned frames, long *hresult) {
    *hresult = 0;
    BYTE *data = NULL;
    HRESULT hr = IAudioRenderClient_GetBuffer(w->render, frames, &data);
    if (SUCCEEDED(hr)) {
        float *out = (float *)data;
        const unsigned channels = w->channels;
        if (channels == 1) {
            for (unsigned i = 0; i < frames; i++) out[i] = 0.5f * (stereo[2 * i] + stereo[2 * i + 1]);
        } else {
            // Left and right to the first two channels; the others (a surround device) silent.
            for (unsigned i = 0; i < frames; i++) {
                out[i * channels] = stereo[2 * i];
                out[i * channels + 1] = stereo[2 * i + 1];
                for (unsigned c = 2; c < channels; c++) out[i * channels + c] = 0.0f;
            }
        }
        hr = IAudioRenderClient_ReleaseBuffer(w->render, frames, 0);
    }
    UINT32 waiting = 0;
    if (SUCCEEDED(hr)) hr = IAudioClient_GetCurrentPadding(w->client, &waiting);
    if (FAILED(hr)) {
        *hresult = (long)hr;
        return -1;
    }
    return (int)waiting;
}

void dimna_wasapi_close(DimnaWasapi *w) {
    if (!w) return;
    if (w->started) IAudioClient_Stop(w->client);
    if (w->render) IAudioRenderClient_Release(w->render);
    if (w->client3) IAudioClient3_Release(w->client3);
    if (w->client) IAudioClient_Release(w->client);
    if (w->device) IMMDevice_Release(w->device);
    if (w->mix) CoTaskMemFree(w->mix);
    if (w->event) CloseHandle(w->event);
    free(w);
}
