// DirectWrite for src/gui/text_dwrite.zig: the part that is COM, in C (dwrite_shim.c).
// Fonts, glyphs, their bitmaps, and a line laid out (bidi, shaping and the system's
// fallback fonts) handed back run by run. Names are UTF-8 here, text UTF-16.
//
// The factory and the system's font collection are the process's, made on first use and
// safe from any thread. A `DimnaDwFont` belongs to one thread at a time.
#ifndef DIMNA_DWRITE_SHIM_H
#define DIMNA_DWRITE_SHIM_H

#include <stdint.h>

// A font face at a size in pixels.
typedef struct DimnaDwFont DimnaDwFont;

// 1 if DirectWrite and the system's fonts are there.
int dimna_dw_start(void);

// The installed family named `family` (case does not matter), as the system spells it, in
// `out` (zero-terminated). 1 if there is one and its name fits.
int dimna_dw_family(const char *family, char *out, unsigned out_len);
// The regular face of an installed family, at `px`; NULL if there is none.
DimnaDwFont *dimna_dw_font(const char *family, float px);
// A font for a face that a laid-out run names (`DimnaDwRun.face`), at `px`; NULL if it
// cannot be made. The face is kept until the font is released.
DimnaDwFont *dimna_dw_font_of_face(void *face, float px);
void dimna_dw_font_release(DimnaDwFont *font);
void dimna_dw_font_set_px(DimnaDwFont *font, float px);
float dimna_dw_font_px(const DimnaDwFont *font);
// The face, to compare with a run's.
void *dimna_dw_font_face(const DimnaDwFont *font);
// "Family Style" ("Segoe UI Regular") of a font, or of a face, in `out`; "?" if unknown.
void dimna_dw_font_name(const DimnaDwFont *font, char *out, unsigned out_len);
void dimna_dw_face_name(void *face, char *out, unsigned out_len);

// In pixels at the font's size, not rounded: above and below the baseline, and the extra
// between lines.
typedef struct {
    float ascent;
    float descent;
    float line_gap;
} DimnaDwMetrics;
void dimna_dw_metrics(const DimnaDwFont *font, DimnaDwMetrics *out);
// The glyph for a code point; 0 if the face has none.
unsigned dimna_dw_glyph(const DimnaDwFont *font, uint32_t cp);

// A glyph's coverage: `rows` rows of `width` bytes (0 none, 255 full) `pitch` apart,
// `left` pixels right of the pen and `top` pixels above the baseline (to the top row);
// `advance` in pixels, not rounded. `pixels` is the font's own and holds until its next
// render. `width` 0: a glyph without ink.
typedef struct {
    int left;
    int top;
    unsigned width;
    unsigned rows;
    unsigned pitch;
    const unsigned char *pixels;
    float advance;
} DimnaDwBitmap;
// 1, or 0 if it cannot be drawn.
int dimna_dw_render(DimnaDwFont *font, unsigned gid, DimnaDwBitmap *out);

// One run of a laid-out line: glyphs of one face in one direction, in the order of the
// text. `origin_x` is where the run starts on the baseline: its left end, or for a run
// that reads right to left (`bidi_level` odd) its right end. `offsets` (NULL: none) holds
// two numbers a glyph: its shift along the reading direction, and upwards.
// `cluster_map[k]` is the glyph of the run for its `k`th UTF-16 unit, of `text_len`
// units starting at `text_pos` in the line.
typedef struct {
    void *face;
    float em;
    float origin_x;
    float origin_y;
    int bidi_level;
    unsigned count;
    const uint16_t *glyphs;
    const float *advances;
    const float *offsets;
    unsigned text_pos;
    unsigned text_len;
    const uint16_t *cluster_map;
} DimnaDwRun;
typedef void (*DimnaDwRunFn)(void *context, const DimnaDwRun *run);

// Lays `text` out as one line in `primary`'s family at its size, read left to right or
// (`rtl`) right to left, starting at x = 0 and going the way it is read; `fn` is called
// for each run, in no promised order. 1, or 0 if DirectWrite failed.
int dimna_dw_layout(DimnaDwFont *primary, const uint16_t *text, unsigned len, int rtl, void *context, DimnaDwRunFn fn);

#endif
