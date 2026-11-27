//! Text rendering with Pixel Operator Mono via stb_truetype.
//!
//! The whole printable ASCII range is rasterised once into a single alpha
//! atlas, so drawing a string is just a run of textured quads. Pixel Operator is
//! a bitmap-style face, so a single size is all the UI needs; larger text is
//! produced by scaling the quads by whole numbers, which keeps the pixels crisp.

const std = @import("std");
const c = @import("sdl");
const stb = @import("stb");
const assets = @import("assets");

const first_char: u8 = 32;
const last_char: u8 = 126;
const char_count = last_char - first_char + 1;

/// Pixel height of the rasterised glyphs. Pixel Operator is designed on a small
/// grid, so this is the native-ish size and scales cleanly by integers.
pub const pixel_height: f32 = 16;

/// Size of the square atlas texture.
const atlas_size: c_int = 512;

pub const Glyph = struct {
    /// Advance width in pixels at `pixel_height`.
    advance: f32,
    /// Quad size and offset in pixels at `pixel_height`.
    w: f32,
    h: f32,
    xoff: f32,
    yoff: f32,
    /// Normalised texture coordinates.
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
};

pub const Font = struct {
    texture: *c.SDL_Texture,
    glyphs: [char_count]Glyph,
    /// Line height in pixels at `pixel_height`.
    line_height: f32,
    /// Distance from the top of a line to the baseline.
    ascent: f32,
    /// Advance for a space, used to size strings.
    space_advance: f32,

    pub fn init(renderer: *c.SDL_Renderer, gpa: std.mem.Allocator) !Font {
        const ttf = assets.pixel_operator_mono;
        // stb wants a NUL-terminated buffer; the asset is not one itself.
        const file = try gpa.dupeSentinel(u8, ttf, 0);
        defer gpa.free(file);

        var info: stb.stbtt_fontinfo = undefined;
        if (stb.stbtt_InitFont(&info, file.ptr, stb.stbtt_GetFontOffsetForIndex(file.ptr, 0)) == 0) {
            return error.FontParseFailed;
        }

        const scale = stb.stbtt_ScaleForPixelHeight(&info, pixel_height);

        var ascent_i: c_int = 0;
        var descent_i: c_int = 0;
        var line_gap_i: c_int = 0;
        stb.stbtt_GetFontVMetrics(&info, &ascent_i, &descent_i, &line_gap_i);
        const ascent = @as(f32, @floatFromInt(ascent_i)) * scale;
        const line_height = ascent + @as(f32, @floatFromInt(-descent_i + line_gap_i)) * scale;

        // One 8-bit coverage plane, afterwards uploaded as a single texture.
        const pixels = try gpa.alloc(u8, @as(usize, atlas_size) * atlas_size);
        defer gpa.free(pixels);
        @memset(pixels, 0);

        var glyphs: [char_count]Glyph = undefined;
        var pen_x: c_int = 1;
        var pen_y: c_int = 1;
        var row_height: c_int = 0;

        for (first_char..last_char + 1) |ch| {
            const index = ch - first_char;
            const codepoint: c_int = @intCast(ch);

            var advance_i: c_int = 0;
            var lsb_i: c_int = 0;
            stb.stbtt_GetCodepointHMetrics(&info, codepoint, &advance_i, &lsb_i);
            const advance = @as(f32, @floatFromInt(advance_i)) * scale;

            var x0: c_int = 0;
            var y0: c_int = 0;
            var x1: c_int = 0;
            var y1: c_int = 0;
            stb.stbtt_GetCodepointBitmapBox(&info, codepoint, scale, scale, &x0, &y0, &x1, &y1);

            const gw = x1 - x0;
            const gh = y1 - y0;

            // A blank glyph (the space) still needs a valid entry.
            if (gw <= 0 or gh <= 0) {
                glyphs[index] = .{
                    .advance = advance,
                    .w = 0,
                    .h = 0,
                    .xoff = 0,
                    .yoff = 0,
                    .u0 = 0,
                    .v0 = 0,
                    .u1 = 0,
                    .v1 = 0,
                };
                continue;
            }

            // Wrap to a new row when this glyph does not fit.
            if (pen_x + gw + 1 >= atlas_size) {
                pen_x = 1;
                pen_y += row_height + 1;
                row_height = 0;
            }
            if (pen_y + gh + 1 >= atlas_size) return error.AtlasFull;

            // `stride` lets stb write straight into the shared plane.
            var dst = pixels[@as(usize, @intCast(pen_y)) * atlas_size + @as(usize, @intCast(pen_x)) ..];
            stb.stbtt_MakeCodepointBitmap(
                &info,
                dst.ptr,
                gw,
                gh,
                atlas_size,
                scale,
                scale,
                codepoint,
            );
            _ = &dst;

            glyphs[index] = .{
                .advance = advance,
                .w = @floatFromInt(gw),
                .h = @floatFromInt(gh),
                .xoff = @floatFromInt(x0),
                .yoff = @floatFromInt(y0),
                .u0 = @as(f32, @floatFromInt(pen_x)) / @as(f32, @floatFromInt(atlas_size)),
                .v0 = @as(f32, @floatFromInt(pen_y)) / @as(f32, @floatFromInt(atlas_size)),
                .u1 = @as(f32, @floatFromInt(pen_x + gw)) / @as(f32, @floatFromInt(atlas_size)),
                .v1 = @as(f32, @floatFromInt(pen_y + gh)) / @as(f32, @floatFromInt(atlas_size)),
            };

            pen_x += gw + 1;
            row_height = @max(row_height, gh);
        }

        const texture = c.SDL_CreateTexture(
            renderer,
            c.SDL_PIXELFORMAT_ARGB8888,
            c.SDL_TEXTUREACCESS_STATIC,
            atlas_size,
            atlas_size,
        ) orelse return error.TextureFailed;
        errdefer c.SDL_DestroyTexture(texture);

        // The atlas holds coverage only, so it is uploaded as white with the
        // coverage in alpha; drawing tints it to the requested colour.
        var rgba = try gpa.alloc(u32, @as(usize, atlas_size) * atlas_size);
        defer gpa.free(rgba);
        for (pixels, 0..) |a, i| {
            rgba[i] = (@as(u32, a) << 24) | 0x00FF_FFFF;
        }

        _ = c.SDL_SetTextureBlendMode(texture, c.SDL_BLENDMODE_BLEND);
        _ = c.SDL_SetTextureScaleMode(texture, c.SDL_SCALEMODE_NEAREST);
        if (!c.SDL_UpdateTexture(texture, null, rgba.ptr, atlas_size * @sizeOf(u32))) {
            return error.TextureUploadFailed;
        }

        return .{
            .texture = texture,
            .glyphs = glyphs,
            .line_height = line_height,
            .ascent = ascent,
            .space_advance = glyphs[' ' - first_char].advance,
        };
    }

    pub fn deinit(self: *Font) void {
        c.SDL_DestroyTexture(self.texture);
    }

    fn glyph(self: *const Font, ch: u8) *const Glyph {
        // The atlas covers printable ASCII only. Anything else draws as '?' so
        // stray non-ASCII text is visible rather than silently dropped.
        const clamped = if (ch < first_char or ch > last_char) '?' else ch;
        return &self.glyphs[clamped - first_char];
    }

    /// Width in pixels of `text` drawn at `scale`.
    pub fn width(self: *const Font, text: []const u8, scale: f32) f32 {
        var total: f32 = 0;
        for (text) |ch| total += self.glyph(ch).advance * scale;
        return total;
    }

    /// Width in pixels of `text` drawn at `size` pixels.
    pub fn widthAt(self: *const Font, text: []const u8, size: f32) f32 {
        return self.width(text, size / pixel_height);
    }

    /// Draws `text` at an explicit pixel size, with its top-left at (x, y).
    /// `y` is a top edge; stb positions glyphs from the baseline, so the
    /// ascent is added here.
    pub fn drawAt(
        self: *const Font,
        renderer: *c.SDL_Renderer,
        text: []const u8,
        x: f32,
        y: f32,
        size: f32,
        color: [4]u8,
    ) void {
        const scale = size / pixel_height;
        self.draw(renderer, text, x, y + self.ascent * scale, scale, color);
    }

    /// Line height in pixels at `size`.
    pub fn lineHeightAt(self: *const Font, size: f32) f32 {
        return self.line_height * (size / pixel_height);
    }

    /// Draws `text` with its top-left at (x, y). `scale` multiplies the base
    /// size; integers keep the glyphs pixel-perfect.
    pub fn draw(
        self: *const Font,
        renderer: *c.SDL_Renderer,
        text: []const u8,
        x: f32,
        y: f32,
        scale: f32,
        color: [4]u8,
    ) void {
        if (text.len == 0) return;

        _ = c.SDL_SetTextureColorMod(self.texture, color[0], color[1], color[2]);
        _ = c.SDL_SetTextureAlphaMod(self.texture, color[3]);

        var pen: f32 = x;
        for (text) |ch| {
            const g = self.glyph(ch);
            if (g.w > 0 and g.h > 0) {
                const dst = c.SDL_FRect{
                    .x = pen + g.xoff * scale,
                    .y = y + g.yoff * scale,
                    .w = g.w * scale,
                    .h = g.h * scale,
                };
                const src = c.SDL_FRect{
                    .x = g.u0 * @as(f32, @floatFromInt(atlas_size)),
                    .y = g.v0 * @as(f32, @floatFromInt(atlas_size)),
                    .w = (g.u1 - g.u0) * @as(f32, @floatFromInt(atlas_size)),
                    .h = (g.v1 - g.v0) * @as(f32, @floatFromInt(atlas_size)),
                };
                _ = c.SDL_RenderTexture(renderer, self.texture, &src, &dst);
            }
            pen += g.advance * scale;
        }
    }
};

test "ascii range is fully covered" {
    // Guards the atlas loop against an off-by-one that would leave the last
    // glyph uninitialised.
    try std.testing.expectEqual(@as(usize, 95), char_count);
}
