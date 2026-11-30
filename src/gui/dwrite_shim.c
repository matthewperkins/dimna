// See dwrite_shim.h. Written and compiled on Linux for x86_64-windows; not yet run on
// Windows (docs/plans/windows-port.md). What is assumed and not seen is marked "to check".
#define COBJMACROS
#define WIN32_LEAN_AND_MEAN
// Before the headers: their interface identifiers are then defined here, not only declared.
#include <initguid.h>
#include <windows.h>
#include <dwrite.h>
#include <dwrite_2.h>
#include <stdlib.h>
#include <string.h>

#include "dwrite_shim.h"

static IDWriteFactory *g_factory;
// Windows 8.1 and later: glyphs drawn in grey levels directly.
static IDWriteFactory2 *g_factory2;
static IDWriteFontCollection *g_fonts;
static INIT_ONCE g_once = INIT_ONCE_STATIC_INIT;

static BOOL CALLBACK start_once(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    (void)context;
    if (FAILED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, &IID_IDWriteFactory, (IUnknown **)&g_factory))) {
        g_factory = NULL;
        return TRUE;
    }
    if (FAILED(IDWriteFactory_QueryInterface(g_factory, &IID_IDWriteFactory2, (void **)&g_factory2))) g_factory2 = NULL;
    if (FAILED(IDWriteFactory_GetSystemFontCollection(g_factory, &g_fonts, FALSE))) g_fonts = NULL;
    return TRUE;
}

int dimna_dw_start(void) {
    InitOnceExecuteOnce(&g_once, start_once, NULL, NULL);
    return g_factory != NULL && g_fonts != NULL;
}

struct DimnaDwFont {
    IDWriteFontFace *face;
    float px;
    unsigned units_per_em;
    // What a line with this font as its primary is laid out in.
    WCHAR family[128];
    WCHAR style_name[64];
    DWRITE_FONT_WEIGHT weight;
    DWRITE_FONT_STRETCH stretch;
    DWRITE_FONT_STYLE style;
    IDWriteTextFormat *format;
    float format_px;
    // The last glyph drawn.
    unsigned char *pixels;
    size_t pixels_cap;
};

static int to_wide(const char *utf8, WCHAR *out, int out_len) {
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8, -1, out, out_len) > 0;
}

static int to_utf8(const WCHAR *wide, char *out, unsigned out_len) {
    return out_len > 0 && WideCharToMultiByte(CP_UTF8, 0, wide, -1, out, (int)out_len, NULL, NULL) > 0;
}

// The English name among `names`, else the first; "" if there is none.
static void pick_name(IDWriteLocalizedStrings *names, WCHAR *out, UINT32 out_len) {
    out[0] = 0;
    if (!names) return;
    UINT32 index = 0;
    BOOL exists = FALSE;
    if (FAILED(IDWriteLocalizedStrings_FindLocaleName(names, L"en-us", &index, &exists)) || !exists) index = 0;
    if (FAILED(IDWriteLocalizedStrings_GetString(names, index, out, out_len))) out[0] = 0;
}

// The family of the system's collection named `family`, or NULL.
static IDWriteFontFamily *find_family(const char *family) {
    if (!dimna_dw_start()) return NULL;
    WCHAR wide[128];
    if (!to_wide(family, wide, 128)) return NULL;
    UINT32 index = 0;
    BOOL exists = FALSE;
    if (FAILED(IDWriteFontCollection_FindFamilyName(g_fonts, wide, &index, &exists)) || !exists) return NULL;
    IDWriteFontFamily *found = NULL;
    if (FAILED(IDWriteFontCollection_GetFontFamily(g_fonts, index, &found))) return NULL;
    return found;
}

int dimna_dw_family(const char *family, char *out, unsigned out_len) {
    IDWriteFontFamily *found = find_family(family);
    if (!found) return 0;
    WCHAR name[128];
    IDWriteLocalizedStrings *names = NULL;
    if (FAILED(IDWriteFontFamily_GetFamilyNames(found, &names))) names = NULL;
    pick_name(names, name, 128);
    if (names) IDWriteLocalizedStrings_Release(names);
    IDWriteFontFamily_Release(found);
    return name[0] != 0 && to_utf8(name, out, out_len);
}

// A font for `face` (kept: a reference is added), described by `font` (NULL: unknown).
static DimnaDwFont *make(IDWriteFontFace *face, IDWriteFont *font, float px) {
    DimnaDwFont *f = calloc(1, sizeof *f);
    if (!f) return NULL;
    IDWriteFontFace_AddRef(face);
    f->face = face;
    f->px = px;
    DWRITE_FONT_METRICS metrics;
    IDWriteFontFace_GetMetrics(face, &metrics);
    f->units_per_em = metrics.designUnitsPerEm ? metrics.designUnitsPerEm : 1000;
    f->weight = DWRITE_FONT_WEIGHT_NORMAL;
    f->stretch = DWRITE_FONT_STRETCH_NORMAL;
    f->style = DWRITE_FONT_STYLE_NORMAL;
    if (font) {
        f->weight = IDWriteFont_GetWeight(font);
        f->stretch = IDWriteFont_GetStretch(font);
        f->style = IDWriteFont_GetStyle(font);
        IDWriteLocalizedStrings *names = NULL;
        if (SUCCEEDED(IDWriteFont_GetFaceNames(font, &names))) {
            pick_name(names, f->style_name, 64);
            IDWriteLocalizedStrings_Release(names);
        }
        IDWriteFontFamily *family = NULL;
        if (SUCCEEDED(IDWriteFont_GetFontFamily(font, &family))) {
            names = NULL;
            if (SUCCEEDED(IDWriteFontFamily_GetFamilyNames(family, &names))) {
                pick_name(names, f->family, 128);
                IDWriteLocalizedStrings_Release(names);
            }
            IDWriteFontFamily_Release(family);
        }
    }
    return f;
}

DimnaDwFont *dimna_dw_font(const char *family, float px) {
    IDWriteFontFamily *found = find_family(family);
    if (!found) return NULL;
    DimnaDwFont *f = NULL;
    IDWriteFont *font = NULL;
    if (SUCCEEDED(IDWriteFontFamily_GetFirstMatchingFont(found, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL, &font))) {
        IDWriteFontFace *face = NULL;
        if (SUCCEEDED(IDWriteFont_CreateFontFace(font, &face))) {
            f = make(face, font, px);
            IDWriteFontFace_Release(face);
        }
        IDWriteFont_Release(font);
    }
    IDWriteFontFamily_Release(found);
    return f;
}

DimnaDwFont *dimna_dw_font_of_face(void *face_in, float px) {
    if (!face_in || !dimna_dw_start()) return NULL;
    IDWriteFontFace *face = face_in;
    IDWriteFont *font = NULL;
    if (FAILED(IDWriteFontCollection_GetFontFromFontFace(g_fonts, face, &font))) font = NULL;
    DimnaDwFont *f = make(face, font, px);
    if (font) IDWriteFont_Release(font);
    return f;
}

void dimna_dw_font_release(DimnaDwFont *f) {
    if (!f) return;
    if (f->format) IDWriteTextFormat_Release(f->format);
    IDWriteFontFace_Release(f->face);
    free(f->pixels);
    free(f);
}

void dimna_dw_font_set_px(DimnaDwFont *f, float px) {
    f->px = px;
}

float dimna_dw_font_px(const DimnaDwFont *f) {
    return f->px;
}

void *dimna_dw_font_face(const DimnaDwFont *f) {
    return f->face;
}

static void full_name(const WCHAR *family, const WCHAR *style_name, char *out, unsigned out_len) {
    WCHAR wide[200];
    wide[0] = 0;
    if (family[0]) {
        lstrcpynW(wide, family, 130);
        if (style_name[0]) {
            lstrcatW(wide, L" ");
            lstrcatW(wide, style_name);
        }
    }
    if (!wide[0] || !to_utf8(wide, out, out_len)) {
        if (out_len >= 2) {
            out[0] = '?';
            out[1] = 0;
        } else if (out_len == 1) out[0] = 0;
    }
}

void dimna_dw_font_name(const DimnaDwFont *f, char *out, unsigned out_len) {
    full_name(f->family, f->style_name, out, out_len);
}

void dimna_dw_face_name(void *face, char *out, unsigned out_len) {
    DimnaDwFont *f = dimna_dw_font_of_face(face, 0);
    if (f) {
        dimna_dw_font_name(f, out, out_len);
        dimna_dw_font_release(f);
    } else full_name(L"", L"", out, out_len);
}

void dimna_dw_metrics(const DimnaDwFont *f, DimnaDwMetrics *out) {
    DWRITE_FONT_METRICS m;
    IDWriteFontFace_GetMetrics(f->face, &m);
    const float scale = f->px / (float)f->units_per_em;
    out->ascent = (float)m.ascent * scale;
    out->descent = (float)m.descent * scale;
    out->line_gap = (float)m.lineGap * scale;
}

unsigned dimna_dw_glyph(const DimnaDwFont *f, uint32_t cp) {
    UINT32 code = cp;
    UINT16 glyph = 0;
    if (FAILED(IDWriteFontFace_GetGlyphIndices(f->face, &code, 1, &glyph))) return 0;
    return glyph;
}

int dimna_dw_render(DimnaDwFont *f, unsigned gid, DimnaDwBitmap *out) {
    memset(out, 0, sizeof *out);
    if (gid > 0xFFFF || !dimna_dw_start()) return 0;
    UINT16 glyph = (UINT16)gid;
    DWRITE_GLYPH_METRICS gm;
    if (FAILED(IDWriteFontFace_GetDesignGlyphMetrics(f->face, &glyph, 1, &gm, FALSE))) return 0;
    out->advance = (float)gm.advanceWidth * f->px / (float)f->units_per_em;

    FLOAT advance = 0;
    DWRITE_GLYPH_OFFSET offset = {0, 0};
    DWRITE_GLYPH_RUN run;
    memset(&run, 0, sizeof run);
    run.fontFace = f->face;
    run.fontEmSize = f->px;
    run.glyphCount = 1;
    run.glyphIndices = &glyph;
    run.glyphAdvances = &advance;
    run.glyphOffsets = &offset;
    // Grey levels, one byte a pixel, where Windows has them (to check: that this texture
    // then holds levels and not only 0 and 255); else three bytes a pixel, for the red,
    // green and blue stripes of a screen, which are averaged below.
    IDWriteGlyphRunAnalysis *analysis = NULL;
    DWRITE_TEXTURE_TYPE type = DWRITE_TEXTURE_ALIASED_1x1;
    if (!g_factory2 || FAILED(IDWriteFactory2_CreateGlyphRunAnalysis(g_factory2, &run, NULL, DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC, DWRITE_MEASURING_MODE_NATURAL, DWRITE_GRID_FIT_MODE_DEFAULT, DWRITE_TEXT_ANTIALIAS_MODE_GRAYSCALE, 0.0f, 0.0f, &analysis))) {
        type = DWRITE_TEXTURE_CLEARTYPE_3x1;
        if (FAILED(IDWriteFactory_CreateGlyphRunAnalysis(g_factory, &run, 1.0f, NULL, DWRITE_RENDERING_MODE_NATURAL_SYMMETRIC, DWRITE_MEASURING_MODE_NATURAL, 0.0f, 0.0f, &analysis))) return 0;
    }
    RECT box;
    HRESULT hr = IDWriteGlyphRunAnalysis_GetAlphaTextureBounds(analysis, type, &box);
    if (FAILED(hr) || box.right <= box.left || box.bottom <= box.top) {
        IDWriteGlyphRunAnalysis_Release(analysis);
        return SUCCEEDED(hr);
    }
    const size_t width = (size_t)(box.right - box.left);
    const size_t rows = (size_t)(box.bottom - box.top);
    const size_t bytes_per_pixel = type == DWRITE_TEXTURE_CLEARTYPE_3x1 ? 3 : 1;
    const size_t size = width * rows * bytes_per_pixel;
    if (width > 4096 || rows > 4096) {
        IDWriteGlyphRunAnalysis_Release(analysis);
        return 0;
    }
    if (size > f->pixels_cap) {
        unsigned char *bigger = realloc(f->pixels, size);
        if (!bigger) {
            IDWriteGlyphRunAnalysis_Release(analysis);
            return 0;
        }
        f->pixels = bigger;
        f->pixels_cap = size;
    }
    hr = IDWriteGlyphRunAnalysis_CreateAlphaTexture(analysis, type, &box, f->pixels, (UINT32)size);
    IDWriteGlyphRunAnalysis_Release(analysis);
    if (FAILED(hr)) return 0;
    if (bytes_per_pixel == 3) {
        for (size_t i = 0; i < width * rows; i++)
            f->pixels[i] = (unsigned char)((f->pixels[3 * i] + f->pixels[3 * i + 1] + f->pixels[3 * i + 2] + 1) / 3);
    }
    out->left = box.left;
    // The box is in screen coordinates about the pen: y down, so its top is negative above.
    out->top = -box.top;
    out->width = (unsigned)width;
    out->rows = (unsigned)rows;
    out->pitch = (unsigned)width;
    out->pixels = f->pixels;
    return 1;
}

// ---- A line laid out: DirectWrite draws it into a renderer of ours, which hands on the runs.

typedef struct {
    IDWriteTextRenderer iface;
    void *context;
    DimnaDwRunFn fn;
} Renderer;

static HRESULT STDMETHODCALLTYPE renderer_query(IDWriteTextRenderer *self, REFIID iid, void **out) {
    if (IsEqualGUID(iid, &IID_IUnknown) || IsEqualGUID(iid, &IID_IDWritePixelSnapping) || IsEqualGUID(iid, &IID_IDWriteTextRenderer)) {
        *out = self;
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}

// It lives on the caller's stack for the length of one `Draw`: nothing is counted.
static ULONG STDMETHODCALLTYPE renderer_addref(IDWriteTextRenderer *self) {
    (void)self;
    return 1;
}

static ULONG STDMETHODCALLTYPE renderer_release(IDWriteTextRenderer *self) {
    (void)self;
    return 1;
}

// Positions as DirectWrite worked them out, not rounded to pixels: the caller rounds.
static HRESULT STDMETHODCALLTYPE renderer_snapping(IDWriteTextRenderer *self, void *context, WINBOOL *disabled) {
    (void)self;
    (void)context;
    *disabled = TRUE;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE renderer_transform(IDWriteTextRenderer *self, void *context, DWRITE_MATRIX *transform) {
    (void)self;
    (void)context;
    const DWRITE_MATRIX identity = {1, 0, 0, 1, 0, 0};
    *transform = identity;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE renderer_pixels_per_dip(IDWriteTextRenderer *self, void *context, FLOAT *pixels_per_dip) {
    (void)self;
    (void)context;
    *pixels_per_dip = 1.0f;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE renderer_glyph_run(IDWriteTextRenderer *self, void *context, FLOAT x, FLOAT y, DWRITE_MEASURING_MODE mode, const DWRITE_GLYPH_RUN *run, const DWRITE_GLYPH_RUN_DESCRIPTION *description, IUnknown *effect) {
    (void)context;
    (void)mode;
    (void)effect;
    const Renderer *r = (const Renderer *)self;
    DimnaDwRun out;
    memset(&out, 0, sizeof out);
    out.face = run->fontFace;
    out.em = run->fontEmSize;
    out.origin_x = x;
    out.origin_y = y;
    out.bidi_level = (int)run->bidiLevel;
    out.count = run->glyphCount;
    out.glyphs = run->glyphIndices;
    out.advances = run->glyphAdvances;
    // Two floats a glyph: along the reading direction, and up.
    out.offsets = (const float *)run->glyphOffsets;
    if (description) {
        out.text_pos = description->textPosition;
        out.text_len = description->stringLength;
        out.cluster_map = description->clusterMap;
    }
    r->fn(r->context, &out);
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE renderer_underline(IDWriteTextRenderer *self, void *context, FLOAT x, FLOAT y, const DWRITE_UNDERLINE *underline, IUnknown *effect) {
    (void)self;
    (void)context;
    (void)x;
    (void)y;
    (void)underline;
    (void)effect;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE renderer_strikethrough(IDWriteTextRenderer *self, void *context, FLOAT x, FLOAT y, const DWRITE_STRIKETHROUGH *strikethrough, IUnknown *effect) {
    (void)self;
    (void)context;
    (void)x;
    (void)y;
    (void)strikethrough;
    (void)effect;
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE renderer_inline_object(IDWriteTextRenderer *self, void *context, FLOAT x, FLOAT y, IDWriteInlineObject *object, WINBOOL sideways, WINBOOL rtl, IUnknown *effect) {
    (void)self;
    (void)context;
    (void)x;
    (void)y;
    (void)object;
    (void)sideways;
    (void)rtl;
    (void)effect;
    return S_OK;
}

static IDWriteTextRendererVtbl renderer_vtbl = {
    renderer_query,
    renderer_addref,
    renderer_release,
    renderer_snapping,
    renderer_transform,
    renderer_pixels_per_dip,
    renderer_glyph_run,
    renderer_underline,
    renderer_strikethrough,
    renderer_inline_object,
};

int dimna_dw_layout(DimnaDwFont *primary, const uint16_t *text, unsigned len, int rtl, void *context, DimnaDwRunFn fn) {
    if (!dimna_dw_start() || !primary->family[0]) return 0;
    if (!primary->format || primary->format_px != primary->px) {
        if (primary->format) IDWriteTextFormat_Release(primary->format);
        primary->format = NULL;
        if (FAILED(IDWriteFactory_CreateTextFormat(g_factory, primary->family, NULL, primary->weight, primary->style, primary->stretch, primary->px, L"", &primary->format))) {
            primary->format = NULL;
            return 0;
        }
        primary->format_px = primary->px;
    }
    // No width: the line is not wrapped, and starts at x = 0 whichever way it is read.
    IDWriteTextLayout *layout = NULL;
    if (FAILED(IDWriteFactory_CreateTextLayout(g_factory, (const WCHAR *)text, len, primary->format, 0.0f, 0.0f, &layout))) return 0;
    IDWriteTextLayout_SetWordWrapping(layout, DWRITE_WORD_WRAPPING_NO_WRAP);
    IDWriteTextLayout_SetReadingDirection(layout, rtl ? DWRITE_READING_DIRECTION_RIGHT_TO_LEFT : DWRITE_READING_DIRECTION_LEFT_TO_RIGHT);
    Renderer renderer = {{&renderer_vtbl}, context, fn};
    const HRESULT hr = IDWriteTextLayout_Draw(layout, NULL, &renderer.iface, 0.0f, 0.0f);
    IDWriteTextLayout_Release(layout);
    return SUCCEEDED(hr);
}
