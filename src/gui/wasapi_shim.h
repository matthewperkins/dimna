// The default sound output device through WASAPI, for src/gui/audio_wasapi.zig: the part
// that is COM, in C (wasapi_shim.c). Shared mode, so other programs keep their sound;
// driven by the device's event, one request at a time. Nothing here is called from more
// than one thread at a time.
#ifndef DIMNA_WASAPI_SHIM_H
#define DIMNA_WASAPI_SHIM_H

typedef struct DimnaWasapi DimnaWasapi;

// What the device is, from `dimna_wasapi_probe`, and what it took, from `dimna_wasapi_start`.
typedef struct {
    // Which step failed (0: none; see `dimna_wasapi_step_name`) and the system's code for it.
    int failed_step;
    long hresult;
    // The mixer's format: frames per second, channels (stereo goes to the first two).
    unsigned rate;
    unsigned channels;
    // The periods the mixer can run this stream at, in frames: the usual one, what every
    // period must be a multiple of, the least and the most. All 0 where Windows does not
    // offer the choice (before Windows 10); the period is then the mixer's usual one.
    unsigned period_default;
    unsigned period_fundamental;
    unsigned period_min;
    unsigned period_max;
    // After `dimna_wasapi_start`: the period in use and the device's buffer, in frames.
    unsigned period;
    unsigned buffer;
} DimnaWasapiInfo;

// Opens the default output device and reads its format. 0, or -1 with `info->failed_step`.
int dimna_wasapi_probe(DimnaWasapi **out, DimnaWasapiInfo *info);
// Starts the stream with periods of `period` frames (0, or where there is no choice: the
// mixer's usual period), with one period of silence in the buffer. 0, or -1 as above.
int dimna_wasapi_start(DimnaWasapi *w, unsigned period, DimnaWasapiInfo *info);
// For the thread that writes: joins it to COM and asks for the scheduling Windows gives
// sound threads ("Pro Audio"). Returns 1 if it got that scheduling.
int dimna_wasapi_thread(void);
// Waits up to `timeout_ms` for the device to want sound. Returns how many frames to write
// now so that two periods are waiting (0: none, or the time ran out), or -1: the device
// is gone (`*hresult` says why).
int dimna_wasapi_room(DimnaWasapi *w, unsigned timeout_ms, long *hresult);
// Writes `frames` frames of interleaved stereo. Returns the frames then waiting in the
// device's buffer, or -1.
int dimna_wasapi_write(DimnaWasapi *w, const float *stereo, unsigned frames, long *hresult);
void dimna_wasapi_close(DimnaWasapi *w);
const char *dimna_wasapi_step_name(int step);

#endif
