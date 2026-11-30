//! The text backend on DirectWrite (`text_backend.zig` says what a backend offers), for
//! Windows: fonts, glyph coverage, fallbacks, bidi and shaping all by DirectWrite, through
//! its C interface in `dwrite_shim.c`, and bidi classes from Windows' character tables
//! (`GetStringTypeW`). Nothing is installed or carried for any language: Persian and
//! Chinese draw with the fonts Windows has.
//!
//! Written and compiled on Linux for `x86_64-windows`; **not yet run on Windows**
//! (docs/plans/windows-port.md). What is assumed and not seen is marked "to check". It
//! follows `text_coretext.zig`, which answers the same questions on the Mac.
//!
//! How each pattern is answered (`findFont`, `Face.open`):
//!
//! - `sans-serif` (also `sans` and the empty name): Segoe UI, Windows' interface font
//!   (then Tahoma, Arial, where it is missing); `monospace` (also `mono`): Consolas (then
//!   Cascadia Mono, Courier New).
//! - Another name is a family: used if a family of that name (case does not matter) is
//!   installed, in its regular face. A family that is not installed is no error: `findFont`
//!   gives the interface font instead and says so in the log.
//! - `<name>:charset=<hex>`: the font DirectWrite falls back to for that character in a
//!   line of the font for the name; `error.FontNotFound` if that font lacks the character
//!   too (no installed font has it).
//!
//! What `findFont` writes, what `Face.open` takes and the log shows: the pattern as it will
//! be made (the family as Windows spells it, or `sans-serif` for one not installed), then
//! ` = ` and the name of the font it gave, e.g. `sans-serif = Segoe UI Regular`. `Face.open`
//! reads the part before ` = ` and makes the font again from it.
//!
//! Sizes are pixels: an em of `px` pixels, drawn with no scale. Metrics are rounded as
//! FreeType rounds a scalable font's (`ascent` up, the line height to the nearest pixel).
//! Glyphs are drawn in grey levels at a whole-pixel pen, fitted to the pixel grid as the
//! font asks (so stems are sharp, as with FreeType's hinting); advances are the font's own,
//! fractional, and the shared code rounds them. A glyph that has colour (an emoji) is drawn
//! from its plain outline.
//!
//! Faces of an engine (`Fonts`): the primary (0), then each font DirectWrite used in a line
//! or offered for a character, in the order first seen, the same font (by its name) being
//! one face. There are no named fallbacks and fallbacks are not scaled: DirectWrite's own
//! choice (Segoe UI's companions, Microsoft YaHei) at the primary's size. Past `max_faces`
//! a font gets no face: its glyphs are drawn as the primary's missing glyph (logged once).
//!
//! Every font made here is released; `live` counts those made and not yet released, and a
//! test checks it returns to zero.

const std = @import("std");
const c = @import("dwrite_shim");
const text_backend = @import("text_backend.zig");
const Coverage = text_backend.Coverage;
const RunGlyph = text_backend.RunGlyph;
const bidi = text_backend.bidi;
const log = std.log.scoped(.font);

/// Fonts made and not yet released.
var live: std.atomic.Value(i64) = .init(0);

fn own(font: ?*c.DimnaDwFont) ?*c.DimnaDwFont {
    if (font != null) _ = live.fetchAdd(1, .monotonic);
    return font;
}

fn release(font: *c.DimnaDwFont) void {
    _ = live.fetchSub(1, .monotonic);
    c.dimna_dw_font_release(font);
}

/// `cp` in UTF-16 (one or two units; U+FFFD for what is not a character).
fn utf16(cp: u32, units: *[2]u16) []const u16 {
    if (cp < 0x10000) {
        units[0] = if (cp >= 0xd800 and cp <= 0xdfff) 0xfffd else @intCast(cp);
        return units[0..1];
    }
    if (cp > 0x10ffff) {
        units[0] = 0xfffd;
        return units[0..1];
    }
    const v = cp - 0x10000;
    units[0] = @intCast(0xd800 + (v >> 10));
    units[1] = @intCast(0xdc00 + (v & 0x3ff));
    return units[0..2];
}

/// The name of `font` ("Segoe UI Regular") in `buf`; "?" if it has none.
fn fontName(font: *const c.DimnaDwFont, buf: *[128]u8) []const u8 {
    c.dimna_dw_font_name(font, buf, buf.len);
    return std.mem.sliceTo(buf, 0);
}

// ---- What a pattern asks for ----

/// A family (or a generic name), and a code point the font must have.
const Pattern = struct {
    family: []const u8,
    cp: ?u21 = null,
};

/// fontconfig's syntax as `fontfind.zig` describes it: a name, then `:`-separated
/// properties, of which only `charset=<hex>` is read. Null if the character set is not a
/// code point.
fn parse(text: []const u8) ?Pattern {
    var parts = std.mem.splitScalar(u8, text, ':');
    var p: Pattern = .{ .family = std.mem.trim(u8, parts.first(), " ") };
    while (parts.next()) |prop| {
        const name = "charset=";
        if (!std.mem.startsWith(u8, prop, name)) continue;
        p.cp = std.fmt.parseInt(u21, prop[name.len..], 16) catch return null;
    }
    return p;
}

const Generic = enum { sans, mono };

/// The interface font kind for a generic name, or null for a family name.
fn generic(family: []const u8) ?Generic {
    for ([_][]const u8{ "", "sans-serif", "sans" }) |n| if (std.ascii.eqlIgnoreCase(family, n)) return .sans;
    for ([_][]const u8{ "monospace", "mono" }) |n| if (std.ascii.eqlIgnoreCase(family, n)) return .mono;
    return null;
}

/// The families tried for a generic name, the first installed one being used.
fn candidates(kind: Generic) []const [:0]const u8 {
    return switch (kind) {
        .sans => &.{ "Segoe UI", "Tahoma", "Arial" },
        .mono => &.{ "Consolas", "Cascadia Mono", "Courier New" },
    };
}

/// The size a font is made at when none is asked for (`findFont` only names it).
const any_px = 16;

/// The installed family named `family` (case does not matter), as Windows spells it, in
/// `buf`; null if there is none.
fn installedFamily(family: []const u8, buf: *[256]u8) ?[:0]const u8 {
    var name: [256:0]u8 = undefined;
    if (family.len == 0 or family.len > name.len or std.mem.indexOfScalar(u8, family, 0) != null) return null;
    @memcpy(name[0..family.len], family);
    name[family.len] = 0;
    if (c.dimna_dw_family(&name, buf, buf.len) == 0) return null;
    // The shim ends the name with a zero; the rest of `buf` is as it was.
    const n = std.mem.indexOfScalar(u8, buf, 0) orelse return null;
    return buf[0..n :0];
}

/// The font for `p` at `px` pixels, owned by the caller; null if the family is not
/// installed, or no font has the character asked for.
fn fontFor(p: Pattern, px: f32) ?*c.DimnaDwFont {
    const base = if (generic(p.family)) |kind| blk: {
        for (candidates(kind)) |name| if (own(c.dimna_dw_font(name, px))) |f| break :blk f;
        return null;
    } else blk: {
        var buf: [256]u8 = undefined;
        const installed = installedFamily(p.family, &buf) orelse return null;
        break :blk own(c.dimna_dw_font(installed, px)) orelse return null;
    };
    const cp = p.cp orelse return base;
    defer release(base);
    return fallbackFor(base, cp);
}

/// The font DirectWrite draws `cp` with in a line of `base` (a font of `base`'s face if it
/// has the character), owned by the caller; null if that font lacks it too.
fn fallbackFor(base: *c.DimnaDwFont, cp: u32) ?*c.DimnaDwFont {
    const px = c.dimna_dw_font_px(base);
    if (c.dimna_dw_glyph(base, cp) != 0) return own(c.dimna_dw_font_of_face(c.dimna_dw_font_face(base), px));
    var units: [2]u16 = undefined;
    const u = utf16(cp, &units);
    const First = struct {
        px: f32,
        font: ?*c.DimnaDwFont = null,

        fn run(context: ?*anyopaque, r: [*c]const c.DimnaDwRun) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.font == null and r.*.count > 0) self.font = own(c.dimna_dw_font_of_face(r.*.face, self.px));
        }
    };
    var first: First = .{ .px = px };
    if (c.dimna_dw_layout(base, u.ptr, @intCast(u.len), 0, &first, First.run) == 0) {
        if (first.font) |f| release(f);
        return null;
    }
    const f = first.font orelse return null;
    if (c.dimna_dw_glyph(f, cp) == 0) {
        release(f);
        return null;
    }
    return f;
}

/// Whether some installed font has every one of `cps` (`fontfind.anyFontHas` on Windows):
/// the font DirectWrite draws the first with must have the others too. False for none.
pub fn anyFontHas(cps: []const u32) bool {
    if (cps.len == 0) return false;
    const base = fontFor(.{ .family = "sans-serif" }, any_px) orelse return false;
    defer release(base);
    const f = fallbackFor(base, cps[0]) orelse return false;
    defer release(f);
    for (cps) |cp| if (c.dimna_dw_glyph(f, cp) == 0) return false;
    return true;
}

/// What separates the pattern from the font's name in what `findFont` writes.
const name_sep = " = ";

/// The font for `pattern` (see the file's header), written into `buf`: the pattern as it
/// will be made, ` = `, the font's name. `error.FontNotFound`: DirectWrite is not there, a
/// character set that is not a code point, or no font with that character.
pub fn findFont(pattern: [:0]const u8, buf: *[std.fs.max_path_bytes:0]u8) ![:0]const u8 {
    if (c.dimna_dw_start() == 0) return error.FontNotFound;
    var p = parse(pattern) orelse return error.FontNotFound;
    var family_buf: [256]u8 = undefined;
    if (generic(p.family)) |kind| {
        p.family = if (kind == .sans) "sans-serif" else "monospace";
    } else if (installedFamily(p.family, &family_buf)) |name| {
        p.family = name;
    } else {
        log.warn("font family '{s}' is not installed: the system font is used", .{p.family});
        p.family = "sans-serif";
    }
    const f = fontFor(p, any_px) orelse return error.FontNotFound;
    defer release(f);
    var name_buf: [128]u8 = undefined;
    const name = fontName(f, &name_buf);
    return (if (p.cp) |cp|
        std.fmt.bufPrintSentinel(buf, "{s}:charset={x}" ++ name_sep ++ "{s}", .{ p.family, cp, name }, 0)
    else
        std.fmt.bufPrintSentinel(buf, "{s}" ++ name_sep ++ "{s}", .{ p.family, name }, 0)) catch error.FontNotFound;
}

// ---- Faces ----

/// DirectWrite's factory is the process's, made on first use (`dwrite_shim.c`).
pub const Library = struct {
    pub fn init() !Library {
        if (c.dimna_dw_start() == 0) return error.DirectWrite;
        return .{};
    }

    pub fn deinit(self: Library) void {
        _ = self;
    }
};

/// A face's own state, on the heap so that copies of a `Face` share it.
const State = struct {
    font: *c.DimnaDwFont,
    /// The font's name (`Fonts.faceOf` tells fonts apart by it).
    name_buf: [128]u8 = undefined,
    name_len: usize = 0,

    fn name(self: *const State) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const Face = struct {
    s: *State,

    /// What `findFont` wrote (the part before ` = ` is read); `index` must be 0.
    /// `error.FontNotLoaded`: a pattern that cannot be read, a family that is not installed,
    /// no font with the character asked for.
    pub fn open(lib: Library, name: [:0]const u8, index: c_int) !Face {
        _ = lib;
        if (index != 0) return error.FontNotLoaded;
        const request = name[0 .. std.mem.indexOf(u8, name, name_sep) orelse name.len];
        const p = parse(request) orelse return error.FontNotLoaded;
        const f = fontFor(p, any_px) orelse return error.FontNotLoaded;
        return ofFont(f) catch |e| {
            release(f);
            return e;
        };
    }

    /// A face for `f`, which it takes.
    fn ofFont(f: *c.DimnaDwFont) !Face {
        const s = std.heap.c_allocator.create(State) catch return error.FontNotLoaded;
        s.* = .{ .font = f };
        var buf: [128]u8 = undefined;
        const n = fontName(f, &buf);
        @memcpy(s.name_buf[0..n.len], n);
        s.name_len = n.len;
        return .{ .s = s };
    }

    pub fn deinit(self: Face) void {
        release(self.s.font);
        std.heap.c_allocator.destroy(self.s);
    }

    /// An em of `px` pixels. A face is the same at every size, so nothing can fail; the
    /// error is the contract's.
    pub fn setPixelSize(self: Face, px: u32) error{DirectWrite}!void {
        c.dimna_dw_font_set_px(self.s.font, @floatFromInt(px));
    }

    fn metrics(self: Face) c.DimnaDwMetrics {
        var m: c.DimnaDwMetrics = undefined;
        c.dimna_dw_metrics(self.s.font, &m);
        return m;
    }

    /// Rounded up, as FreeType rounds a scalable font's ascender.
    pub fn ascent(self: Face) f32 {
        return @ceil(self.metrics().ascent);
    }

    /// Ascent, descent and the gap between lines, to the nearest pixel, as FreeType rounds
    /// a scalable font's height.
    pub fn lineHeight(self: Face) f32 {
        const m = self.metrics();
        return @round(m.ascent + m.descent + m.line_gap);
    }

    pub fn glyphIndex(self: Face, cp: u32) u32 {
        return c.dimna_dw_glyph(self.s.font, cp);
    }

    /// Coverage drawn by DirectWrite (see the file's header). Null: not a glyph of this
    /// face, or it could not be drawn.
    pub fn render(self: Face, gid: u32) ?Coverage {
        var b: c.DimnaDwBitmap = undefined;
        if (c.dimna_dw_render(self.s.font, gid, &b) == 0) return null;
        return coverageOf(&b);
    }

    /// The height of the face's capital H, or of its alef where it has no H, in pixels at
    /// its size (the rows of its bitmap); null if it has neither.
    fn capHeight(self: Face) ?f32 {
        for ([_]u32{ 'H', 0x0627 }) |cp| {
            const gid = self.glyphIndex(cp);
            if (gid == 0) continue;
            const cov = self.render(gid) orelse continue;
            if (cov.rows > 0) return @floatFromInt(cov.rows);
        }
        return null;
    }
};

/// The shim's bitmap as the shared code's `Coverage`; one without ink has no pixels.
fn coverageOf(b: *const c.DimnaDwBitmap) Coverage {
    if (b.width == 0 or b.rows == 0) return .{ .width = 0, .rows = 0, .pitch = 0, .pixels = null, .left = 0, .top = 0, .advance = b.advance, .gray = true };
    return .{
        .width = b.width,
        .rows = b.rows,
        .pitch = @intCast(b.pitch),
        .pixels = b.pixels,
        .left = b.left,
        .top = b.top,
        .advance = b.advance,
        .gray = true,
    };
}

// ---- Shaping and bidi: always there ----

/// Nothing to load: DirectWrite shapes and lays out, Windows' tables give bidi classes.
pub const Shaping = struct { always: bool = true };
const shaping_value: Shaping = .{};

pub fn shaping() ?*const Shaping {
    return &shaping_value;
}

extern "kernel32" fn GetStringTypeW(info_type: u32, text: [*]const u16, len: c_int, types: [*]u16) callconv(.winapi) c_int;
const ct_ctype2 = 2;
const ct_ctype3 = 4;
/// CT_CTYPE3: a mark that takes no room of its own.
const c3_nonspacing = 0x1;

/// Windows' class of each code point, as the values of `text_backend.bidi`; a class the
/// shared code does not look at is given as FriBidi's value for it, or its ON (0x40). To
/// check: against what the Mac's ICU and Linux's FriBidi give for the program's languages.
pub fn bidiTypes(l: *const Shaping, cps: []const u32, types: []u32) void {
    _ = l;
    for (cps, types) |cp, *t| {
        if (cp >= 0x10000) {
            t.* = bidiType(cp, 0, 0);
            continue;
        }
        const unit: u16 = @intCast(cp);
        var layout_class: u16 = 0;
        var kind: u16 = 0;
        if (GetStringTypeW(ct_ctype2, @ptrCast(&unit), 1, @ptrCast(&layout_class)) == 0) layout_class = 0;
        if (GetStringTypeW(ct_ctype3, @ptrCast(&unit), 1, @ptrCast(&kind)) == 0) kind = 0;
        t.* = bidiType(cp, layout_class, kind);
    }
}

/// From Windows' layout class (CT_CTYPE2) and kind (CT_CTYPE3) of a character to
/// `text_backend.bidi`. Windows has one class for all right-to-left letters; those of the
/// Arabic script's blocks are AL here, as Unicode has them. Above U+FFFF, where Windows'
/// call does not reach, the class is the block's.
fn bidiType(cp: u32, layout_class: u16, kind: u16) u32 {
    if (cp >= 0x10000) {
        // Scripts written right to left: Phoenician to Old Hungarian, Adlam and others.
        if ((cp >= 0x10800 and cp <= 0x10FFF) or (cp >= 0x1E800 and cp <= 0x1EFFF)) return bidi.R;
        // Symbols, playing cards, emoji.
        if (cp >= 0x1F000 and cp <= 0x1FAFF) return 0x40;
        return bidi.L;
    }
    if (kind & c3_nonspacing != 0 and layout_class != 1) return bidi.NSM;
    return switch (layout_class) {
        1 => bidi.L,
        2 => if (isArabicLetterBlock(cp)) bidi.AL else bidi.R,
        3 => bidi.EN,
        4 => bidi.ES,
        5 => bidi.ET,
        6 => 0x222, // AN
        7 => 0x80420, // CS
        8 => bidi.BS,
        9 => 0x402840, // SS
        10 => 0x800, // WS
        else => 0x40, // ON
    };
}

/// Arabic, Syriac, Thaana and their extensions and presentation forms: the blocks whose
/// right-to-left letters Unicode classes as AL.
fn isArabicLetterBlock(cp: u32) bool {
    return (cp >= 0x0600 and cp <= 0x07BF) or (cp >= 0x0860 and cp <= 0x08FF) or
        (cp >= 0xFB50 and cp <= 0xFDFF) or (cp >= 0xFE70 and cp <= 0xFEFF);
}

// ---- An engine's fonts, fallbacks and layout ----

/// Fonts one engine may hold: the primary and those DirectWrite used for other characters.
pub const max_faces = 16;
const no_face: u8 = 0xff;

/// Marks, joiners and controls: drawn with the font of the character before them (as
/// `text_freetype.zig` decides, for `mapSimple`).
fn isMark(cp: u32) bool {
    return (cp >= 0x0300 and cp <= 0x036F) or (cp >= 0x0483 and cp <= 0x0489) or
        (cp >= 0x0591 and cp <= 0x05C7) or (cp >= 0x0610 and cp <= 0x061A) or
        (cp >= 0x064B and cp <= 0x065F) or cp == 0x0670 or (cp >= 0x06D6 and cp <= 0x06ED) or
        (cp >= 0x200B and cp <= 0x200F) or (cp >= 0x202A and cp <= 0x202E) or
        (cp >= 0x2060 and cp <= 0x206F) or (cp >= 0xFE00 and cp <= 0xFE0F) or
        (cp >= 0xFE20 and cp <= 0xFE2F) or cp == 0xFEFF;
}

/// Spaces and punctuation: drawn with the font of the text around them if it has them.
fn isNeutral(cp: u32) bool {
    if (cp < 0x80) return !std.ascii.isAlphanumeric(@intCast(cp));
    return (cp >= 0xA0 and cp <= 0xBF) or (cp >= 0x2000 and cp <= 0x206F) or
        cp == 0x060C or cp == 0x061B or cp == 0x061F or (cp >= 0x066A and cp <= 0x066D) or
        cp == 0x06D4 or (cp >= 0x3000 and cp <= 0x303F) or (cp >= 0xFF00 and cp <= 0xFF0F);
}

/// A glyph of a run as DirectWrite placed it: its left end on the line, and the rest of
/// what a `RunGlyph` needs.
const Placed = struct {
    face: ?u8,
    gid: u32,
    x: f32,
    y: f32,
    advance: f32,
};

/// A run's glyphs in `Fonts.placed`, left to right, and where the run begins on the line.
const PlacedRun = struct {
    left: f32,
    first: usize,
    count: usize,

    fn leftOf(_: void, a: PlacedRun, b: PlacedRun) bool {
        return a.left < b.left;
    }
};

/// Where each glyph of a run lies, left to right: `out[k]` is the left end of the `k`th
/// glyph from the left, and `order[k]` which glyph of the run that is. A run read left to
/// right starts at `origin` and each glyph follows the one before; one read right to left
/// starts at `origin` too, its right end, and each glyph lies to the left of the one
/// before. `offsets` (two a glyph, or none) shifts a glyph along the way it is read.
/// Returns the run's left end. To check on Windows: the right-to-left case, which is as
/// DirectWrite's documentation describes a glyph run.
fn placeRun(origin: f32, rtl: bool, advances: []const f32, offsets: ?[*]const f32, out: []f32, order: []usize) f32 {
    const n = advances.len;
    var pen = origin;
    for (advances, 0..) |advance, i| {
        const shift = if (offsets) |o| o[2 * i] else 0;
        if (rtl) {
            pen -= advance;
            out[n - 1 - i] = pen - shift;
            order[n - 1 - i] = i;
        } else {
            out[i] = pen + shift;
            order[i] = i;
            pen += advance;
        }
    }
    return if (rtl) pen else origin;
}

/// The fonts of one engine: the primary (0), then every font DirectWrite drew a run with or
/// offered for a character, the same font once.
pub const Fonts = struct {
    gpa: std.mem.Allocator,
    faces: [max_faces]FontFace = undefined,
    nfaces: u8 = 0,
    /// The faces there were before any fallback: the primary alone (DirectWrite has no
    /// named fallbacks).
    named: u8 = 1,
    /// Faces it may hold (`max_faces`; lowered by a test).
    limit: u8 = max_faces,
    /// The primary's line height.
    line_height: f32,
    /// The height of the primary's capital H in pixels (`capPx(0)`), for the tests.
    cap_px: ?f32 = null,
    /// Characters the primary lacks: the face DirectWrite offered for each (`no_face`: none).
    best: std.AutoHashMapUnmanaged(u21, u8) = .empty,
    /// A font past `limit` was met (logged once).
    full: bool = false,
    // Scratch, reused from string to string.
    units: std.ArrayList(u16) = .empty,
    cp_of: std.ArrayList(u32) = .empty,
    placed: std.ArrayList(Placed) = .empty,
    runs: std.ArrayList(PlacedRun) = .empty,
    xs: std.ArrayList(f32) = .empty,
    order: std.ArrayList(usize) = .empty,
    skip: std.ArrayList(bool) = .empty,
    /// What the layout in progress leaves out (the isolates the shared code put in), and
    /// whether collecting its runs ran out of memory.
    marks: []const bool = &.{},
    failed: bool = false,

    pub const FontFace = struct {
        face: Face,
        /// Pixels from the top of one line to the next (`Face.lineHeight`).
        line_height: f32,
    };

    /// Takes `primary`, set to `px` pixels with line height `line_height`.
    pub fn init(gpa: std.mem.Allocator, lib: Library, primary: Face, px: u32, line_height: f32) Fonts {
        _ = lib;
        _ = px;
        var self: Fonts = .{ .gpa = gpa, .line_height = line_height };
        self.faces[0] = .{ .face = primary, .line_height = line_height };
        self.nfaces = 1;
        self.cap_px = primary.capHeight();
        return self;
    }

    pub fn deinit(self: *Fonts) void {
        const gpa = self.gpa;
        for (self.faces[0..self.nfaces]) |face| face.face.deinit();
        self.best.deinit(gpa);
        inline for (.{ "units", "cp_of", "placed", "runs", "xs", "order", "skip" }) |name| {
            @field(self, name).deinit(gpa);
        }
    }

    pub fn glyphIndex(self: *const Fonts, face: u8, cp: u32) u32 {
        return self.faces[face].face.glyphIndex(cp);
    }

    pub fn covers(self: *const Fonts, face: u8, cp: u32) bool {
        return self.glyphIndex(face, cp) != 0;
    }

    pub fn render(self: *const Fonts, face: u8, gid: u32) ?Coverage {
        return self.faces[face].face.render(gid);
    }

    /// The height of face `k`'s capital H (or alef) in pixels at its size; null if it has
    /// none (for tests).
    pub fn capPx(self: *const Fonts, k: u8) ?f32 {
        return self.faces[k].face.capHeight();
    }

    /// The face of the font face `dw_face` (DirectWrite's own object, not taken); null if it
    /// is new and there is no room.
    fn faceOf(self: *Fonts, dw_face: ?*anyopaque) ?u8 {
        // The object itself first (a line's run in the primary font is often the primary's).
        for (self.faces[0..self.nfaces], 0..) |face, k| {
            if (c.dimna_dw_font_face(face.face.s.font) == dw_face) return @intCast(k);
        }
        var buf: [128]u8 = undefined;
        c.dimna_dw_face_name(dw_face, &buf, buf.len);
        const name = std.mem.sliceTo(&buf, 0);
        for (self.faces[0..self.nfaces], 0..) |face, k| {
            if (std.mem.eql(u8, face.face.s.name(), name)) return @intCast(k);
        }
        if (self.nfaces >= self.limit) {
            if (!self.full) log.warn("{d} fonts in use: text in another ({s}) draws as the missing glyph", .{ self.limit, name });
            self.full = true;
            return null;
        }
        const font = own(c.dimna_dw_font_of_face(dw_face, c.dimna_dw_font_px(self.faces[0].face.s.font))) orelse return null;
        const face = Face.ofFont(font) catch {
            release(font);
            return null;
        };
        const at = self.nfaces;
        self.faces[at] = .{ .face = face, .line_height = face.lineHeight() };
        self.nfaces += 1;
        log.info("face {d}: {s} at {d:.1} px line height", .{ at, name, self.faces[at].line_height });
        return at;
    }

    /// Which face draws `cp`, after a character drawn with `current`.
    fn faceFor(self: *Fonts, cp: u32, current: ?u8) u8 {
        if (current) |f| {
            if (isMark(cp)) return f;
            if (isNeutral(cp) and self.covers(f, cp)) return f;
        }
        if (self.covers(0, cp)) return 0;
        const cp21: u21 = std.math.cast(u21, cp) orelse return 0;
        const found = self.best.get(cp21) orelse blk: {
            const f: u8 = if (fallbackFor(self.faces[0].face.s.font, cp)) |font| inner: {
                defer release(font);
                break :inner self.faceOf(c.dimna_dw_font_face(font)) orelse no_face;
            } else no_face;
            self.best.put(self.gpa, cp21, f) catch {};
            break :blk f;
        };
        return if (found == no_face) 0 else found;
    }

    /// One glyph per code point, from the face DirectWrite offers for it, in logical order.
    pub fn mapSimple(self: *Fonts, cps: []const u32, out: *std.ArrayList(text_backend.FaceGlyph)) !void {
        var current: ?u8 = null;
        for (cps) |cp| {
            const f = self.faceFor(cp, current);
            current = f;
            try out.append(self.gpa, .{ .face = f, .gid = self.glyphIndex(f, cp) });
        }
    }

    /// One run of the line being laid out, from DirectWrite: its glyphs into `placed`, left
    /// to right, without those of the isolate marks.
    fn onRun(context: ?*anyopaque, run: [*c]const c.DimnaDwRun) callconv(.c) void {
        const self: *Fonts = @ptrCast(@alignCast(context.?));
        self.addRun(run) catch {
            self.failed = true;
        };
    }

    fn addRun(self: *Fonts, run: *const c.DimnaDwRun) !void {
        const gpa = self.gpa;
        const n: usize = run.count;
        if (n == 0 or self.failed) return;
        try self.xs.resize(gpa, n);
        try self.order.resize(gpa, n);
        try self.skip.resize(gpa, n);
        @memset(self.skip.items, false);
        // The glyph of each isolate mark, by the run's map from its text to its glyphs.
        if (run.cluster_map != null) for (0..run.text_len) |k| {
            const unit = run.text_pos + k;
            if (unit >= self.cp_of.items.len) break;
            const g = run.cluster_map[k];
            if (g < n and self.marks[self.cp_of.items[unit]]) self.skip.items[g] = true;
        };
        const rtl = run.bidi_level & 1 != 0;
        const left = placeRun(run.origin_x, rtl, run.advances[0..n], run.offsets, self.xs.items, self.order.items);
        // The run's font as a face; one past the limit draws as the missing glyph.
        const face = self.faceOf(run.face);
        const first = self.placed.items.len;
        for (self.xs.items, self.order.items) |x, i| {
            if (self.skip.items[i]) continue;
            try self.placed.append(gpa, .{
                .face = face,
                .gid = if (face != null) run.glyphs[i] else 0,
                .x = x,
                .y = if (run.offsets != null) run.offsets[2 * i + 1] else 0,
                .advance = run.advances[i],
            });
        }
        try self.runs.append(gpa, .{ .left = left, .first = first, .count = self.placed.items.len - first });
    }

    /// A DirectWrite line of `text` in the primary font with base direction `base`; its
    /// runs' glyphs (visual order, left to right) with their positions as offsets from the
    /// pen and advances. The isolate marks' glyphs are left out.
    pub fn layout(self: *Fonts, l: *const Shaping, text: []const u32, marks: []const bool, base: u32, out: *std.ArrayList(RunGlyph)) !void {
        const gpa = self.gpa;
        self.units.clearRetainingCapacity();
        self.cp_of.clearRetainingCapacity();
        for (text, 0..) |cp, k| {
            var buf: [2]u16 = undefined;
            for (utf16(cp, &buf)) |u| {
                try self.units.append(gpa, u);
                try self.cp_of.append(gpa, @intCast(k));
            }
        }
        if (self.units.items.len == 0) return;
        // DirectWrite is told the direction; "from the first strong letter" is worked out here.
        const rtl = if (base == bidi.par_rtl) true else if (base == bidi.par_ltr) false else firstStrongIsRtl(l, text);
        self.placed.clearRetainingCapacity();
        self.runs.clearRetainingCapacity();
        self.marks = marks;
        self.failed = false;
        const ok = c.dimna_dw_layout(self.faces[0].face.s.font, self.units.items.ptr, @intCast(self.units.items.len), @intFromBool(rtl), self, onRun);
        self.marks = &.{};
        if (self.failed) return error.OutOfMemory;
        if (ok == 0) return error.DirectWrite;
        if (self.runs.items.len == 0) return;

        // The runs from the line's left end, whichever way the line was read and whatever
        // order DirectWrite gave them in.
        std.mem.sort(PlacedRun, self.runs.items, {}, PlacedRun.leftOf);
        const line_left = self.runs.items[0].left;
        var pen: f32 = 0;
        for (self.runs.items) |run| {
            for (self.placed.items[run.first..][0..run.count]) |g| {
                try out.append(gpa, .{
                    .face = g.face orelse 0,
                    .gid = g.gid,
                    .x_offset = g.x - line_left - pen,
                    .y_offset = g.y,
                    .x_advance = g.advance,
                });
                pen += g.advance;
            }
        }
    }
};

/// Whether the first letter of `text` with a direction of its own is a right-to-left one.
fn firstStrongIsRtl(l: *const Shaping, text: []const u32) bool {
    for (text) |cp| {
        var t: [1]u32 = undefined;
        bidiTypes(l, &.{cp}, &t);
        if (t[0] == bidi.L) return false;
        if (t[0] == bidi.R or t[0] == bidi.AL) return true;
    }
    return false;
}

// ---- Tests ----
//
// Those under "Windows:" call DirectWrite and run only there (this file is compiled only
// for Windows). The first three are plain arithmetic.

const testing = std.testing;

test "patterns: a family, a generic name, a character" {
    try testing.expectEqualStrings("Lato", parse("Lato").?.family);
    try testing.expectEqual(null, parse("Lato").?.cp);
    const p = parse("sans-serif:charset=266a").?;
    try testing.expectEqualStrings("sans-serif", p.family);
    try testing.expectEqual(0x266a, p.cp.?);
    try testing.expectEqual(null, parse("sans-serif:charset=xyz"));
    try testing.expectEqual(Generic.sans, generic("Sans-Serif").?);
    try testing.expectEqual(Generic.sans, generic("").?);
    try testing.expectEqual(Generic.mono, generic("MONO").?);
    try testing.expectEqual(null, generic("Consolas"));
}

test "a run's glyphs from the left: read left to right, and right to left" {
    var xs: [3]f32 = undefined;
    var order: [3]usize = undefined;
    // Left to right from 10: each glyph after the one before.
    try testing.expectEqual(10, placeRun(10, false, &.{ 4, 5, 6 }, null, &xs, &order));
    try testing.expectEqualSlices(f32, &.{ 10, 14, 19 }, &xs);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, &order);
    // Right to left from 25, its right end: the first glyph of the text is the rightmost.
    try testing.expectEqual(10, placeRun(25, true, &.{ 4, 5, 6 }, null, &xs, &order));
    try testing.expectEqualSlices(f32, &.{ 10, 16, 21 }, &xs);
    try testing.expectEqualSlices(usize, &.{ 2, 1, 0 }, &order);
    // A shift is along the way the run is read; the run's own ends do not move.
    const offsets = [_]f32{ 1, 0, 0, 2, -1, 0 };
    try testing.expectEqual(10, placeRun(10, false, &.{ 4, 5, 6 }, &offsets, &xs, &order));
    try testing.expectEqualSlices(f32, &.{ 11, 14, 18 }, &xs);
    try testing.expectEqual(10, placeRun(25, true, &.{ 4, 5, 6 }, &offsets, &xs, &order));
    try testing.expectEqualSlices(f32, &.{ 11, 16, 20 }, &xs);
}

test "bidi classes from Windows' layout classes" {
    try testing.expectEqual(bidi.L, bidiType('a', 1, 0));
    try testing.expectEqual(bidi.R, bidiType(0x05D0, 2, 0));
    try testing.expectEqual(bidi.AL, bidiType(0x0633, 2, 0));
    try testing.expectEqual(bidi.AL, bidiType(0xFB56, 2, 0));
    try testing.expectEqual(bidi.EN, bidiType('7', 3, 0));
    try testing.expectEqual(bidi.ES, bidiType('+', 4, 0));
    try testing.expectEqual(bidi.ET, bidiType('%', 5, 0));
    try testing.expectEqual(bidi.BS, bidiType(0x2029, 8, 0));
    // A mark over an Arabic letter, whatever layout class Windows gives it.
    try testing.expectEqual(bidi.NSM, bidiType(0x064E, 2, c3_nonspacing));
    try testing.expectEqual(bidi.NSM, bidiType(0x0301, 0, c3_nonspacing));
    // Not one the shared code looks at: none of its values.
    for ([_]u16{ 0, 6, 7, 9, 10, 11 }) |class| {
        const t = bidiType(' ', class, 0);
        for ([_]u32{ bidi.L, bidi.R, bidi.AL, bidi.EN, bidi.ES, bidi.ET, bidi.NSM, bidi.BS }) |looked_at| try testing.expect(t != looked_at);
    }
    // Above U+FFFF: by block.
    try testing.expectEqual(bidi.R, bidiType(0x10900, 0, 0));
    try testing.expectEqual(bidi.R, bidiType(0x1E900, 0, 0));
    try testing.expectEqual(bidi.L, bidiType(0x20000, 0, 0));
    try testing.expectEqual(0x40, bidiType(0x1F600, 0, 0));
    var units: [2]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{ 0xD83D, 0xDE00 }, utf16(0x1F600, &units));
    try testing.expectEqualSlices(u16, &.{0xFFFD}, utf16(0xD800, &units));
}

/// `findFont`'s answer for `pattern`, opened at `px`.
fn openAt(pattern: [:0]const u8, px: u32, buf: *[std.fs.max_path_bytes:0]u8) !Face {
    const name = try findFont(pattern, buf);
    const face = try Face.open(.{}, name, 0);
    errdefer face.deinit();
    try face.setPixelSize(px);
    return face;
}

test "Windows: the font for each pattern: the interface fonts, an installed family, a character's fallback" {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const Case = struct { pattern: [:0]const u8, name: []const u8 };
    for ([_]Case{
        .{ .pattern = "sans-serif", .name = "sans-serif = Segoe UI" },
        .{ .pattern = "Sans", .name = "sans-serif = Segoe UI" },
        .{ .pattern = "monospace", .name = "monospace = Consolas" },
        .{ .pattern = "arial", .name = "Arial = Arial" },
        // One Segoe UI has: Segoe UI itself.
        .{ .pattern = "sans-serif:charset=3c3", .name = "sans-serif:charset=3c3 = Segoe UI" },
    }) |case| {
        const name = try findFont(case.pattern, &buf);
        testing.expect(std.mem.startsWith(u8, name, case.name)) catch |e| {
            std.debug.print("{s}: {s}\n", .{ case.pattern, name });
            return e;
        };
        const face = try openAt(case.pattern, 14, &buf);
        defer face.deinit();
        try testing.expectEqual(14, c.dimna_dw_font_px(face.s.font));
        try testing.expect(face.glyphIndex('A') != 0);
    }
    // The note the display marks a channel with, and a Chinese and a Persian letter: each in
    // the face made for it, whatever font Windows has for it.
    for ([_][:0]const u8{ "sans-serif:charset=266a", "sans-serif:charset=4e2d", "sans-serif:charset=67e" }) |pattern| {
        const face = try openAt(pattern, 20, &buf);
        defer face.deinit();
        std.debug.print("{s}\n", .{try findFont(pattern, &buf)});
        try testing.expect(face.glyphIndex(parse(pattern).?.cp.?) != 0);
    }
    // The fixed-pitch face is fixed-pitch.
    const mono = try openAt("monospace", 14, &buf);
    defer mono.deinit();
    const wi = mono.render(mono.glyphIndex('i')).?.advance;
    try testing.expectEqual(wi, mono.render(mono.glyphIndex('W')).?.advance);
    // A character no font has, and a character set that is not a code point.
    try testing.expectError(error.FontNotFound, findFont("sans-serif:charset=10fffd", &buf));
    try testing.expectError(error.FontNotFound, findFont("sans-serif:charset=xyz", &buf));
    try testing.expect(anyFontHas(&.{ 'A', 'z' }));
    try testing.expect(!anyFontHas(&.{0x10FFFD}));
}

test "Windows: a family that is not installed: the interface font" {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    var fam: [256]u8 = undefined;
    const bogus = "Zqxj Nonexistent Dimna Family 7731";
    try testing.expectEqual(null, installedFamily(bogus, &fam));
    try testing.expect(std.mem.startsWith(u8, try findFont(bogus, &buf), "sans-serif = Segoe UI"));
    // Face.open of the name itself is refused (nothing made of it).
    try testing.expectError(error.FontNotLoaded, Face.open(.{}, bogus, 0));
    try testing.expectError(error.FontNotLoaded, Face.open(.{}, "sans-serif", 1));
    try testing.expectEqualStrings("Segoe UI", installedFamily("segoe ui", &fam).?);
}

test "Windows: metrics are whole pixels, and a glyph's coverage lies about its pen" {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    for ([_]u32{ 14, 20, 24 }) |px| {
        const face = try openAt("sans-serif", px, &buf);
        defer face.deinit();
        const m = face.metrics();
        std.debug.print("sans-serif at {d} px: ascent {d:.3} -> {d}, line {d:.3} -> {d}\n", .{ px, m.ascent, face.ascent(), m.ascent + m.descent + m.line_gap, face.lineHeight() });
        try testing.expectEqual(@ceil(m.ascent), face.ascent());
        try testing.expect(face.lineHeight() >= face.ascent() and face.lineHeight() < 2 * @as(f32, @floatFromInt(px)));
        // A capital stands on the baseline and is about 0.7 em high; its ink has grey
        // levels, not only none and full.
        const cov = face.render(face.glyphIndex('O')).?;
        try testing.expect(cov.gray and cov.pixels != null);
        const top: f32 = @floatFromInt(cov.top);
        const em: f32 = @floatFromInt(px);
        try testing.expect(top > 0.55 * em and top < 0.85 * em);
        try testing.expect(@abs(@as(i64, @intCast(cov.rows)) - cov.top) <= 1);
        try testing.expect(cov.left >= 0 and cov.advance > @as(f32, @floatFromInt(cov.width)) * 0.8);
        var levels: usize = 0;
        var ink: usize = 0;
        for (0..cov.rows) |row| for (cov.pixels.?[row * @as(usize, @intCast(cov.pitch)) ..][0..cov.width]) |v| {
            if (v != 0) ink += 1;
            if (v != 0 and v != 255) levels += 1;
        };
        try testing.expect(ink > 0 and levels > 0);
        // A space: an advance and no ink.
        const space = face.render(face.glyphIndex(' ')).?;
        try testing.expect(space.width == 0 and space.pixels == null and space.advance > 0);
    }
}

test "Windows: layout: Latin left to right, Persian right to left and joined, the isolates draw nothing" {
    const gpa = testing.allocator;
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const primary = try openAt("sans-serif", 16, &buf);
    var fonts = Fonts.init(gpa, .{}, primary, 16, primary.lineHeight());
    defer fonts.deinit();
    var out: std.ArrayList(RunGlyph) = .empty;
    defer out.deinit(gpa);
    const l = shaping().?;

    // "ab": two glyphs of the primary, each at the pen.
    try fonts.layout(l, &.{ 'a', 'b' }, &.{ false, false }, bidi.par_ltr, &out);
    try testing.expectEqual(2, out.items.len);
    try testing.expectEqual(fonts.glyphIndex(0, 'a'), out.items[0].gid);
    try testing.expectEqual(fonts.glyphIndex(0, 'b'), out.items[1].gid);
    for (out.items) |g| try testing.expect(g.face == 0 and @abs(g.x_offset) < 0.01 and g.x_advance > 0);

    // The same with isolates around it, which draw nothing.
    out.clearRetainingCapacity();
    try fonts.layout(l, &.{ 0x2066, 'a', 'b', 0x2069 }, &.{ true, false, false, true }, bidi.par_ltr, &out);
    try testing.expectEqual(2, out.items.len);

    // Persian "سلام" (seen, lam, alef, mim): in visual order the last letter comes first,
    // the letters are joined forms (not the glyphs of the letters alone), and each glyph
    // is at the pen.
    out.clearRetainingCapacity();
    const salam = [_]u32{ 0x0633, 0x0644, 0x0627, 0x0645 };
    try fonts.layout(l, &salam, &.{ false, false, false, false }, bidi.par_on, &out);
    try testing.expect(out.items.len >= 3 and out.items.len <= 4);
    const face = out.items[0].face;
    try testing.expect(out.items[out.items.len - 1].gid != fonts.glyphIndex(face, 0x0633));
    for (out.items) |g| try testing.expect(@abs(g.x_offset) < 1.5 and g.x_advance >= 0);
    std.debug.print("Persian drawn with face {d} of {d}\n", .{ face, fonts.nfaces });

    // Mixed: Latin then Persian in a left-to-right line; the widths add up to the two parts'.
    out.clearRetainingCapacity();
    try fonts.layout(l, &.{ 'a', 'b', ' ', 0x0633, 0x0644 }, &.{ false, false, false, false, false }, bidi.par_ltr, &out);
    try testing.expectEqual(fonts.glyphIndex(0, 'a'), out.items[0].gid);
    for (out.items) |g| try testing.expect(@abs(g.x_offset) < 1.5);

    // One glyph a character without shaping, each from a face that has it.
    var mapped: std.ArrayList(text_backend.FaceGlyph) = .empty;
    defer mapped.deinit(gpa);
    try fonts.mapSimple(&.{ 'a', 0x4e2d, 0x0633 }, &mapped);
    try testing.expectEqual(3, mapped.items.len);
    for (mapped.items) |g| try testing.expect(g.gid != 0);
    try testing.expectEqual(0, mapped.items[0].face);
    try testing.expect(mapped.items[1].face != 0);
}

test "Windows: bidi types of the program's scripts" {
    const l = shaping().?;
    const cps = [_]u32{ 'a', 0x05D0, 0x0633, '7', ' ', 0x064E, 0x4e2d };
    var types: [cps.len]u32 = undefined;
    bidiTypes(l, &cps, &types);
    try testing.expectEqual(bidi.L, types[0]);
    try testing.expectEqual(bidi.R, types[1]);
    try testing.expectEqual(bidi.AL, types[2]);
    try testing.expectEqual(bidi.EN, types[3]);
    try testing.expect(types[4] != bidi.L and types[4] != bidi.R and types[4] != bidi.AL);
    try testing.expectEqual(bidi.NSM, types[5]);
    try testing.expectEqual(bidi.L, types[6]);
    try testing.expect(firstStrongIsRtl(l, &.{ '1', ' ', 0x0633, 'a' }));
    try testing.expect(!firstStrongIsRtl(l, &.{ '1', ' ', 'a', 0x0633 }));
}

test "Windows: everything made is released: a font's faces and lines" {
    const gpa = testing.allocator;
    const before = live.load(.monotonic);
    {
        var buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const primary = try openAt("sans-serif", 16, &buf);
        var fonts = Fonts.init(gpa, .{}, primary, 16, primary.lineHeight());
        defer fonts.deinit();
        var out: std.ArrayList(RunGlyph) = .empty;
        defer out.deinit(gpa);
        try fonts.layout(shaping().?, &.{ 'a', 0x4e2d, 0x0633, 0x266a }, &.{ false, false, false, false }, bidi.par_ltr, &out);
        _ = anyFontHas(&.{0x4e2d});
        _ = findFont("sans-serif:charset=4e2d", &buf) catch {};
    }
    try testing.expectEqual(before, live.load(.monotonic));
}
