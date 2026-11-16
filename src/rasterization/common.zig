const std = @import("std");
pub const IPoint = struct { x: i32, y: i32 };
pub const ScaledPoint = struct { p: IPoint, on: bool };
pub const DrawOp = struct { bitmap: Bitmap8bit, paint: CoverageMaskFillSource };

pub const RasterizeColrError = parsing.Font.ParseError || RasterizeError;

const mask_gamma = @import("mask_gamma.zig");
const Rasterizer = @import("rasterizer.zig").Rasterizer;
const parsing = @import("../parsing.zig");
const rasterization = @import("../rasterization.zig");
const CoverageContrast = mask_gamma.CoverageContrast;
const Bitmap8bit = rasterization.Bitmap8bit;
const RasterizeError = rasterization.RasterizeError;
const SubpixelOffset = rasterization.SubpixelOffset;
const BitmapRgba8bit = rasterization.BitmapRgba8bit;
const GradientStop = rasterization.GradientStop;
const Rgba = rasterization.Rgba;
const CoverageMaskFillSource = rasterization.CoverageMaskFillSource;
const GradientPoint = rasterization.GradientPoint;
const GradientGeometry = rasterization.GradientGeometry;
const Affine = @import("colr.zig").Affine;

pub const pixel_bits: u5 = 8;
pub const one_pixel: i32 = 1 << pixel_bits;

pub fn trunc(x: i32) i32 {
    return x >> pixel_bits;
}

pub fn fract(x: i32) i32 {
    return x & (one_pixel - 1);
}

pub fn upscale(x: i32) i32 {
    return x * (one_pixel >> 6);
}

/// hb's HB_RASTER_MAX_BUFFER_SIZE.
const max_canvas_bytes = 1 << 30;

fn allocCanvas(allocator: std.mem.Allocator, width: u32, rows: u32) std.mem.Allocator.Error![]u8 {
    const bytes = @as(u64, width) * rows * 4;
    if (bytes > max_canvas_bytes) return error.OutOfMemory;
    return allocator.alloc(u8, @intCast(bytes));
}

/// The canvas `compositeOpsToCanvas` would allocate, without compositing;
/// null for no ops and no clip. Fails like the allocation would.
pub fn opsCanvas(ops: []const DrawOp, clip: ?PixelRect) error{OutOfMemory}!?PixelRect {
    if (ops.len == 0 and clip == null) return null;
    const canvas: PixelRect = clip orelse blk: {
        var rect: PixelRect = .{ .left = std.math.maxInt(i32), .top = std.math.minInt(i32), .right = std.math.minInt(i32), .bottom = std.math.maxInt(i32) };
        for (ops) |op| {
            const b = op.bitmap;
            rect.left = @min(rect.left, b.left);
            rect.top = @max(rect.top, b.top);
            rect.right = @max(rect.right, b.left + @as(i32, @intCast(b.width)));
            rect.bottom = @min(rect.bottom, b.top - @as(i32, @intCast(b.rows)));
        }
        break :blk rect;
    };
    const bytes = @as(u64, @intCast(canvas.right - canvas.left)) * @as(u64, @intCast(canvas.top - canvas.bottom)) * 4;
    if (bytes > max_canvas_bytes) return error.OutOfMemory;
    return canvas;
}

/// Composites a flat op list (painter's-algorithm order, src-over) into a
/// single RGBA canvas sized to the union of all layers — shared by
/// `rasterizeColr`'s top-level result and `renderSubgraph`'s
/// `PaintComposite` sub-graph rendering. A `clip` rect (y up, `top` and
/// `right` exclusive) fixes the canvas to it instead.
pub fn compositeOpsToCanvas(
    allocator: std.mem.Allocator,
    ops: []const DrawOp,
    coverage_contrast: CoverageContrast,
    clip: ?PixelRect,
) RasterizeColrError!BitmapRgba8bit {
    const coverage_lut = coverage_contrast.lut();
    const canvas = try opsCanvas(ops, clip) orelse {
        return .{ .width = 0, .rows = 0, .left = 0, .top = 0, .pixels_row_major = try allocator.alloc(u8, 0) };
    };
    const union_left = canvas.left;
    const union_top = canvas.top;

    const width: u32 = @intCast(canvas.right - canvas.left);
    const rows: u32 = @intCast(canvas.top - canvas.bottom);
    const pixels = try allocCanvas(allocator, width, rows);
    @memset(pixels, 0);

    for (ops) |op| {
        const b = op.bitmap;
        const op_right = b.left + @as(i32, @intCast(b.width));
        const op_bottom = b.top - @as(i32, @intCast(b.rows));
        if (b.left >= canvas.right or op_right <= canvas.left or b.top <= canvas.bottom or op_bottom >= canvas.top) continue;
        const col_start: usize = @intCast(@max(0, canvas.left - b.left));
        const col_end: usize = @intCast(@min(b.width, canvas.right - b.left));
        const row_start: usize = @intCast(@max(0, b.top - canvas.top));
        const row_end: usize = @intCast(@min(b.rows, b.top - canvas.bottom));
        const dst_x0: isize = b.left - union_left;
        const dst_y0: isize = union_top - b.top;
        var lut: [gradient_lut_size]ColorSample = undefined;
        const sampler: ?GradientSampler = switch (op.paint) {
            .gradient => |g| GradientSampler.init(g.geometry, g.extend, g.stops, (row_end -| row_start) * (col_end -| col_start), &lut) orelse continue,
            else => null,
        };
        const inverse = if (op.paint == .gradient) op.paint.gradient.inverse else Affine{};
        const step_x: f32 = @floatCast(inverse.xx);
        const step_y: f32 = @floatCast(inverse.yx);
        var row: usize = row_start;
        while (row < row_end) : (row += 1) {
            // Pixel-center device coords, matching `rasterizeGlyfAffine`/
            // `rasterizeCffAffine`'s bitmap convention (row 0 = top,
            // `b.top` is the y-max pixel boundary, `b.left` the x-min one).
            const row_local = inverse.apply(
                @as(f64, @floatFromInt(b.left + @as(i32, @intCast(col_start)))) + 0.5,
                @as(f64, @floatFromInt(b.top - @as(i32, @intCast(row)))) - 0.5,
            );
            var gx: f32 = @floatCast(row_local.x);
            var gy: f32 = @floatCast(row_local.y);
            var col: usize = col_start;
            while (col < col_end) : ({
                col += 1;
                gx += step_x;
                gy += step_y;
            }) {
                const coverage = coverage_lut[b.pixels_row_major[row * b.width + col]];
                if (coverage == 0) continue;

                const sample: ?ColorSample = switch (op.paint) {
                    .solid => |s| .{ .color = s.color, .alpha = s.alpha },
                    .gradient => blk: {
                        const s = &sampler.?;
                        break :blk s.colorAt(s.shape.t(gx, gy) orelse break :blk null);
                    },
                    .image => |im| blk: {
                        const px = (row * b.width + col) * 4;
                        const rgba: Rgba = .{ .r = im.rgba[px], .g = im.rgba[px + 1], .b = im.rgba[px + 2], .a = im.rgba[px + 3] };
                        break :blk .{ .color = rgba, .alpha = @as(f32, @floatFromInt(rgba.a)) / 255.0 };
                    },
                    .pattern => |p| blk: {
                        if (p.width == 0 or p.height == 0) break :blk null;
                        const device_x = @as(f64, @floatFromInt(b.left + @as(i32, @intCast(col)))) + 0.5;
                        const device_y = @as(f64, @floatFromInt(b.top - @as(i32, @intCast(row)))) - 0.5;
                        const local = p.inverse.apply(device_x, device_y);
                        const pw: f64 = @floatFromInt(p.width);
                        const ph: f64 = @floatFromInt(p.height);
                        const sx = extendPatternCoord(local.x, pw, p.extend);
                        const sy = extendPatternCoord(local.y, ph, p.extend);
                        const ix: usize = @intFromFloat(std.math.clamp(@floor(sx), 0, pw - 1));
                        const iy: usize = @intFromFloat(std.math.clamp(@floor(sy), 0, ph - 1));
                        const src_px = (iy * p.width + ix) * 4;
                        const rgba: Rgba = .{ .r = p.rgba[src_px], .g = p.rgba[src_px + 1], .b = p.rgba[src_px + 2], .a = p.rgba[src_px + 3] };
                        break :blk .{ .color = rgba, .alpha = @as(f32, @floatFromInt(rgba.a)) / 255.0 };
                    },
                };
                const resolved = sample orelse continue;
                if (resolved.alpha <= 0) continue;

                const src_alpha = resolved.alpha * (@as(f32, @floatFromInt(coverage)) / 255.0);
                const px = (@as(usize, @intCast(dst_y0 + @as(isize, @intCast(row)))) * width + @as(usize, @intCast(dst_x0 + @as(isize, @intCast(col))))) * 4;
                const dst: Rgba = .{
                    .r = pixels[px],
                    .g = pixels[px + 1],
                    .b = pixels[px + 2],
                    .a = pixels[px + 3],
                };
                const blended = srcOver(dst, resolved.color, src_alpha);
                pixels[px] = blended.r;
                pixels[px + 1] = blended.g;
                pixels[px + 2] = blended.b;
                pixels[px + 3] = blended.a;
            }
        }
    }

    return .{ .width = width, .rows = rows, .left = union_left, .top = union_top, .pixels_row_major = pixels };
}

pub const PixelRect = struct { left: i32, top: i32, right: i32, bottom: i32 };

/// `FT_MulFix`: `round(|a * b| / 65536)`, sign of `a * b`.
pub fn ftMulFix(a: i32, b: i32) i32 {
    const product = @as(i64, a) * b;
    return @intCast((product + 0x8000 + (product >> 63)) >> 16);
}

/// `FT_DivFix`: `round(|a| * 65536 / |b|)`, sign of `a * b`.
pub fn ftDivFix(a: i32, b: i32) i32 {
    const sign: i64 = if ((a < 0) != (b < 0)) -1 else 1;
    const ua: i64 = @abs(a);
    const ub: i64 = @abs(b);
    const mag: i64 = @divFloor(ua * 0x10000 + @divFloor(ub, 2), ub);
    return @intCast(sign * mag);
}

/// `FT_PIX_ROUND`: nearest-pixel grid-fit of an F26Dot6 coordinate.
pub fn ftPixRound(x: i32) i32 {
    return (x + 32) & ~@as(i32, 63);
}
/// Coverage byte from accumulated cell area, non-zero winding fill rule
/// (`FT_FILL_RULE` with `fill = INT_MIN`). `glyf` never sets even-odd fill.
pub const identity_coverage_lut: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (&table, 0..) |*entry, i| entry.* = i;
    break :blk table;
};

pub fn fillRuleNonZero(area: i64) u8 {
    var coverage = area >> (pixel_bits * 2 + 1 - 8);
    if (coverage < 0) coverage = ~coverage;
    if (coverage > 255) coverage = 255;
    return @intCast(coverage);
}

pub const IScaledCffSegment = union(enum) {
    move_to: IPoint,
    line_to: IPoint,
    curve_to: struct { c1: IPoint, c2: IPoint, to: IPoint },
};

pub fn scaleCffPoint(p: parsing.Table.cff.Point, scale: i32, phase: SubpixelOffset) IPoint {
    return .{ .x = ftMulFix(p.x, scale) + phase.x, .y = ftMulFix(p.y, scale) + phase.y };
}

/// Whole pixels for a caller's ppem, clamped to u16 like FT_Request_Size so
/// NaN or a huge size can't reach an illegal float-to-int cast.
pub fn roundedPpem(ppem: f32) u16 {
    if (!(ppem > 0)) return 0;
    return @intFromFloat(@min(@round(ppem), std.math.maxInt(u16)));
}

/// `ft_glyphslot_preset_bitmap`: an outline wider or taller than 16 ppem is unsuitable for rendering.
pub fn maxBitmapDimension(ppem: f32) i64 {
    return @min(max_bitmap_dimension, 16 * @as(i64, roundedPpem(ppem)));
}

/// The caller's ppem as an `FT_Set_Char_Size` 26.6 request, same clamp as
/// `roundedPpem`. Unhinted scaling keeps the fraction, like FreeType's.
pub fn ppem26Dot6(ppem: f32) i32 {
    if (!(ppem > 0)) return 0;
    return @intFromFloat(@min(@round(ppem * 64), std.math.maxInt(u16) * 64));
}

/// `FT_GlyphSlot_Embolden`'s strength for `ppem`, F26Dot6. The same value
/// widens the advance and raises the top.
pub fn emboldenStrength(ppem: f32) i32 {
    const x_ppem: i64 = roundedPpem(ppem);
    return @intCast(@divTrunc(x_ppem * 0x0AAA, 1024));
}

/// `emboldenStrength` in font units, independent of size: hb's synthetic
/// bold adds it to every nonzero advance.
pub fn emboldenUnits(units_per_em: u16) i32 {
    return @intCast(@divTrunc(@as(i64, units_per_em) * 0x0AAA + 0x8000, 0x10000));
}

const Orientation = enum { truetype, postscript, none };

/// `FT_Outline_Get_Orientation`, 64-bit shoelace over the control polygon.
fn outlineOrientation(comptime P: type, points: []P, contour_ends: anytype) Orientation {
    var area: i64 = 0;
    var first: usize = 0;
    for (contour_ends) |end| {
        const last: usize = end;
        defer first = last + 1;
        if (last < first or last >= points.len) continue;
        var prev = pointRef(P, &points[last]).*;
        for (points[first .. last + 1]) |*point| {
            const cur = pointRef(P, point).*;
            area +%= (@as(i64, cur.y) - prev.y) *% (@as(i64, cur.x) + prev.x);
            prev = cur;
        }
    }
    if (area > 0) return .postscript;
    if (area < 0) return .truetype;
    return .none;
}

fn pointRef(comptime P: type, point: *P) *IPoint {
    return switch (P) {
        IPoint => point,
        ScaledPoint => &point.p,
        *IPoint => point.*,
        else => @compileError("unsupported point type"),
    };
}

/// `FT_MulFix` on `FT_Long`.
fn mulFix64(a: i64, b: i64) i64 {
    const product = @as(i128, a) * b;
    return @intCast((product + 0x8000 + (product >> 127)) >> 16);
}

/// `FT_MulDiv`: `round(a * b / c)` with the sign of `a * b * c`.
fn mulDiv64(a: i64, b: i64, c: i64) i64 {
    const negative = ((a < 0) != (b < 0)) != (c < 0);
    const ua: u128 = @abs(a);
    const ub: u128 = @abs(b);
    const uc: u128 = @abs(c);
    const d: i64 = if (uc > 0) @truncate(@as(i128, @bitCast((ua * ub + (uc >> 1)) / uc))) else 0x7FFFFFFF;
    return if (negative) -%d else d;
}

const Vector = struct { x: i32, y: i32 };

/// `FT_Vector_NormLen`: scales `v` to unit length in 16.16 and returns its
/// original length.
fn vectorNormLen(v: *Vector) u32 {
    var x: u32 = @abs(v.x);
    var y: u32 = @abs(v.y);
    const sx: i32 = if (v.x < 0) -1 else 1;
    const sy: i32 = if (v.y < 0) -1 else 1;

    if (x == 0) {
        if (y > 0) v.y = sy * 0x10000;
        return y;
    } else if (y == 0) {
        if (x > 0) v.x = sx * 0x10000;
        return x;
    }

    var l: u32 = if (x > y) x + (y >> 1) else y + (x >> 1);
    var shift: i32 = 31 - @as(i32, 31 - @clz(l));
    shift -= 15 + @as(i32, @intFromBool(l >= (@as(u32, 0xAAAAAAAA) >> @intCast(shift))));

    if (shift > 0) {
        x <<= @intCast(shift);
        y <<= @intCast(shift);
        l = if (x > y) x + (y >> 1) else y + (x >> 1);
    } else {
        x >>= @intCast(-shift);
        y >>= @intCast(-shift);
        l >>= @intCast(-shift);
    }

    var b: i32 = 0x10000 - @as(i32, @bitCast(l));
    const x_: i32 = @bitCast(x);
    const y_: i32 = @bitCast(y);
    var u: u32 = undefined;
    var w: u32 = undefined;
    while (true) {
        u = @bitCast(x_ +% ((x_ *% b) >> 16));
        w = @bitCast(y_ +% ((y_ *% b) >> 16));
        var z: i32 = @divTrunc(-%@as(i32, @bitCast(u *% u +% w *% w)), 0x200);
        z = @divTrunc(z *% ((0x10000 + b) >> 8), 0x10000);
        b += z;
        if (z <= 0) break;
    }

    v.x = if (sx < 0) -%@as(i32, @bitCast(u)) else @bitCast(u);
    v.y = if (sy < 0) -%@as(i32, @bitCast(w)) else @bitCast(w);

    l = @bitCast(0x10000 +% @divTrunc(@as(i32, @bitCast(u *% x +% w *% y)), 0x10000));
    if (shift > 0) {
        l = (l + (@as(u32, 1) << @intCast(shift - 1))) >> @intCast(shift);
    } else {
        l <<= @intCast(-shift);
    }
    return l;
}

/// `FT_Outline_EmboldenXY` over F26Dot6 `points`: each contour grows by
/// `xstrength`/`ystrength` total, left and bottom edges held in place.
pub fn emboldenOutline(comptime P: type, points: []P, contour_ends: anytype, xstrength_total: i32, ystrength_total: i32) void {
    const xstrength: i64 = @divTrunc(xstrength_total, 2);
    const ystrength: i64 = @divTrunc(ystrength_total, 2);
    if (xstrength == 0 and ystrength == 0) return;

    const orientation = outlineOrientation(P, points, contour_ends);
    if (orientation == .none) return;

    var first: usize = 0;
    for (contour_ends) |end| {
        const last: usize = end;
        defer first = last + 1;
        if (last < first or last >= points.len) continue;

        var in: Vector = .{ .x = 0, .y = 0 };
        var out: Vector = undefined;
        var anchor: Vector = .{ .x = 0, .y = 0 };
        var l_in: i64 = 0;
        var l_out: i64 = 0;
        var l_anchor: i64 = 0;

        // j cycles through the points; i advances only when points are
        // moved; anchor k marks the first moved point.
        var i: usize = last;
        var j: usize = first;
        var k: ?usize = null;
        while (j != i and (k == null or i != k.?)) : (j = if (j < last) j + 1 else first) {
            if (k == null or j != k.?) {
                const pj = pointRef(P, &points[j]).*;
                const pi = pointRef(P, &points[i]).*;
                out = .{ .x = pj.x -% pi.x, .y = pj.y -% pi.y };
                l_out = vectorNormLen(&out);
                if (l_out == 0) continue;
            } else {
                out = anchor;
                l_out = l_anchor;
            }

            if (l_in != 0) {
                if (k == null) {
                    k = i;
                    anchor = in;
                    l_anchor = l_in;
                }

                var d: i64 = mulFix64(in.x, out.x) + mulFix64(in.y, out.y);
                var shift_x: i64 = 0;
                var shift_y: i64 = 0;

                // shift only if turn is less than ~160 degrees
                if (d > -0xF000) {
                    d += 0x10000;

                    shift_x = @as(i64, in.y) + out.y;
                    shift_y = @as(i64, in.x) + out.x;
                    if (orientation == .truetype) shift_x = -shift_x else shift_y = -shift_y;

                    var q: i64 = mulFix64(out.x, in.y) - mulFix64(out.y, in.x);
                    if (orientation == .truetype) q = -q;

                    const l = @min(l_in, l_out);

                    shift_x = if (mulFix64(xstrength, q) <= mulFix64(l, d)) mulDiv64(shift_x, xstrength, d) else mulDiv64(shift_x, l, q);
                    shift_y = if (mulFix64(ystrength, q) <= mulFix64(l, d)) mulDiv64(shift_y, ystrength, d) else mulDiv64(shift_y, l, q);
                }

                while (i != j) : (i = if (i < last) i + 1 else first) {
                    const point = pointRef(P, &points[i]);
                    point.x = std.math.lossyCast(i32, @as(i64, point.x) + xstrength + shift_x);
                    point.y = std.math.lossyCast(i32, @as(i64, point.y) + ystrength + shift_y);
                }
            } else {
                i = j;
            }

            in = out;
            l_in = l_out;
        }
    }
}

/// FreeType's raster caps glyphs at 16384px per side; past that a bitmap is
/// certainly the product of a corrupt outline (or of hinting bytecode driving
/// a point near maxInt(i32)), not something anyone wants drawn.
pub const max_bitmap_dimension: i64 = 1 << 14;
/// Plus an area cap, so 16384x16384 can't ask the allocator for 256 MiB.
pub const max_bitmap_pixels: i64 = 1 << 26;

/// Grid-fits a control box to pixel bounds in i64 — post-hinting F26Dot6
/// coords can sit near maxInt(i32), where `+ 63` overflows.
pub const GridFit = struct {
    x_min_px: i32,
    y_max_px: i32,
    width: i32,
    height: i32,

    pub fn compute(min_x: i32, min_y: i32, max_x: i32, max_y: i32, max_dimension: i64) GridFit {
        const x_min_px = @as(i64, min_x) >> 6;
        const y_min_px = @as(i64, min_y) >> 6;
        const x_max_px = (@as(i64, max_x) + 63) >> 6;
        const y_max_px = (@as(i64, max_y) + 63) >> 6;
        const width = x_max_px - x_min_px;
        const height = y_max_px - y_min_px;
        const too_big = width > max_dimension or height > max_dimension or
            width * height > max_bitmap_pixels;
        return .{
            .x_min_px = @intCast(x_min_px),
            .y_max_px = @intCast(y_max_px),
            .width = if (too_big) 0 else @intCast(width),
            .height = if (too_big) 0 else @intCast(height),
        };
    }
};

/// Grid-fits the control box of already-scaled (F26Dot6) `points` and
/// sweeps them into an AA coverage bitmap — the common tail of
/// `rasterizeGlyf`/`rasterizeGlyfAffine`/`rasterizeGlyfHinted` once each has
/// produced its own scaled point set.
pub fn renderScaledPoints(
    scratch_allocator: std.mem.Allocator,
    output_allocator: std.mem.Allocator,
    points: []ScaledPoint,
    end_points_of_contours: []const u16,
    embolden: i32,
    want_pixels: bool,
    coverage_lut: ?*const [256]u8,
    max_dimension: i64,
) RasterizeError!Bitmap8bit {
    emboldenOutline(ScaledPoint, points, end_points_of_contours, embolden, embolden);

    var cbox_min_x: i32 = std.math.maxInt(i32);
    var cbox_min_y: i32 = std.math.maxInt(i32);
    var cbox_max_x: i32 = std.math.minInt(i32);
    var cbox_max_y: i32 = std.math.minInt(i32);
    for (points) |sp| {
        cbox_min_x = @min(cbox_min_x, sp.p.x);
        cbox_min_y = @min(cbox_min_y, sp.p.y);
        cbox_max_x = @max(cbox_max_x, sp.p.x);
        cbox_max_y = @max(cbox_max_y, sp.p.y);
    }

    const fit = GridFit.compute(cbox_min_x, cbox_min_y, cbox_max_x, cbox_max_y, max_dimension);
    const x_min_px = fit.x_min_px;
    const y_min_px = cbox_min_y >> 6;
    const y_max_px = fit.y_max_px;
    const width = fit.width;
    const height = fit.height;
    if (width <= 0 or height <= 0) {
        return .{ .width = 0, .rows = 0, .left = x_min_px, .top = y_max_px, .pixels_row_major = try output_allocator.alloc(u8, 0) };
    }

    // Grid fit above is the whole answer for a metrics-only caller; the
    // returned `width`/`rows` are the real dimensions, but `pixels_row_major`
    // is empty rather than `width * rows` bytes.
    if (!want_pixels) {
        return .{ .width = @intCast(width), .rows = @intCast(height), .left = x_min_px, .top = y_max_px, .pixels_row_major = try output_allocator.alloc(u8, 0) };
    }

    for (points) |*sp| {
        sp.p.x -= 64 * x_min_px;
        sp.p.y -= 64 * y_min_px;
    }

    const pixels = try output_allocator.alloc(u8, @as(usize, @intCast(width)) * @as(usize, @intCast(height)));
    errdefer output_allocator.free(pixels);
    @memset(pixels, 0);
    try Rasterizer.render(scratch_allocator, pixels, width, height, GlyfContours{ .points = points, .end_points_of_contours = end_points_of_contours }, coverage_lut orelse &identity_coverage_lut);

    return .{
        .width = @intCast(width),
        .rows = @intCast(height),
        .left = x_min_px,
        .top = y_max_px,
        .pixels_row_major = pixels,
    };
}

/// Grid-fits the control box of already-scaled (F26Dot6) cubic `segments`
/// and sweeps them into an AA coverage bitmap — the CFF/cubic analogue of
/// `renderScaledPoints`, shared by `rasterizeCff` and `rasterizeCffHinted`
/// once each has produced its own scaled segment list.
pub fn renderScaledCffSegments(scratch_allocator: std.mem.Allocator, output_allocator: std.mem.Allocator, segments: []IScaledCffSegment, embolden: i32, want_pixels: bool, coverage_lut: ?*const [256]u8, max_dimension: i64) RasterizeError!Bitmap8bit {
    if (embolden != 0) try emboldenCffSegments(scratch_allocator, segments, embolden);

    var cbox_min_x: i32 = std.math.maxInt(i32);
    var cbox_min_y: i32 = std.math.maxInt(i32);
    var cbox_max_x: i32 = std.math.minInt(i32);
    var cbox_max_y: i32 = std.math.minInt(i32);
    for (segments) |segment| {
        switch (segment) {
            .move_to => |p| trackBox(p, &cbox_min_x, &cbox_min_y, &cbox_max_x, &cbox_max_y),
            .line_to => |p| trackBox(p, &cbox_min_x, &cbox_min_y, &cbox_max_x, &cbox_max_y),
            .curve_to => |c| {
                trackBox(c.c1, &cbox_min_x, &cbox_min_y, &cbox_max_x, &cbox_max_y);
                trackBox(c.c2, &cbox_min_x, &cbox_min_y, &cbox_max_x, &cbox_max_y);
                trackBox(c.to, &cbox_min_x, &cbox_min_y, &cbox_max_x, &cbox_max_y);
            },
        }
    }

    const fit = GridFit.compute(cbox_min_x, cbox_min_y, cbox_max_x, cbox_max_y, max_dimension);
    const x_min_px = fit.x_min_px;
    const y_min_px = cbox_min_y >> 6;
    const y_max_px = fit.y_max_px;
    const width = fit.width;
    const height = fit.height;
    if (width <= 0 or height <= 0) {
        return .{ .width = 0, .rows = 0, .left = x_min_px, .top = y_max_px, .pixels_row_major = try output_allocator.alloc(u8, 0) };
    }

    // See `renderScaledPoints`: metrics-only callers stop at the grid fit.
    if (!want_pixels) {
        return .{ .width = @intCast(width), .rows = @intCast(height), .left = x_min_px, .top = y_max_px, .pixels_row_major = try output_allocator.alloc(u8, 0) };
    }

    for (segments) |*segment| {
        switch (segment.*) {
            .move_to => |*p| translateBox(p, x_min_px, y_min_px),
            .line_to => |*p| translateBox(p, x_min_px, y_min_px),
            .curve_to => |*c| {
                translateBox(&c.c1, x_min_px, y_min_px);
                translateBox(&c.c2, x_min_px, y_min_px);
                translateBox(&c.to, x_min_px, y_min_px);
            },
        }
    }

    const pixels = try output_allocator.alloc(u8, @as(usize, @intCast(width)) * @as(usize, @intCast(height)));
    errdefer output_allocator.free(pixels);
    @memset(pixels, 0);
    try Rasterizer.render(scratch_allocator, pixels, width, height, CffSegments{ .segments = segments }, coverage_lut orelse &identity_coverage_lut);

    return .{
        .width = @intCast(width),
        .rows = @intCast(height),
        .left = x_min_px,
        .top = y_max_px,
        .pixels_row_major = pixels,
    };
}

/// Views the segments as FreeType's outline (every on- and off-curve point,
/// one contour per `move_to`) so `emboldenOutline` moves them in place.
fn emboldenCffSegments(scratch_allocator: std.mem.Allocator, segments: []IScaledCffSegment, embolden: i32) RasterizeError!void {
    var point_count: usize = 0;
    var contour_count: usize = 0;
    for (segments) |segment| switch (segment) {
        .move_to => {
            point_count += 1;
            contour_count += 1;
        },
        .line_to => point_count += 1,
        .curve_to => point_count += 3,
    };
    if (contour_count == 0 or segments[0] != .move_to) return;

    const points = try scratch_allocator.alloc(*IPoint, point_count);
    defer scratch_allocator.free(points);
    const contour_ends = try scratch_allocator.alloc(u32, contour_count);
    defer scratch_allocator.free(contour_ends);

    var n: usize = 0;
    var c: usize = 0;
    for (segments) |*segment| switch (segment.*) {
        .move_to => |*p| {
            if (n > 0) {
                contour_ends[c] = @intCast(n - 1);
                c += 1;
            }
            points[n] = p;
            n += 1;
        },
        .line_to => |*p| {
            points[n] = p;
            n += 1;
        },
        .curve_to => |*curve| {
            points[n] = &curve.c1;
            points[n + 1] = &curve.c2;
            points[n + 2] = &curve.to;
            n += 3;
        },
    };
    contour_ends[c] = @intCast(n - 1);

    emboldenOutline(*IPoint, points, contour_ends, embolden, embolden);
}

fn trackBox(p: IPoint, min_x: *i32, min_y: *i32, max_x: *i32, max_y: *i32) void {
    min_x.* = @min(min_x.*, p.x);
    min_y.* = @min(min_y.*, p.y);
    max_x.* = @max(max_x.*, p.x);
    max_y.* = @max(max_y.*, p.y);
}

fn translateBox(p: *IPoint, x_min_px: i32, y_min_px: i32) void {
    p.x -= 64 * x_min_px;
    p.y -= 64 * y_min_px;
}

const ColorSample = struct { color: Rgba, alpha: f32 };

/// Color line at `t` within `[first.offset, last.offset]`, stops sorted by
/// `offset` ascending (the COLR walker sorts them, as hb does). Past the
/// last stop it wins, so coincident end stops resolve like cairo's pad.
inline fn colorLineAt(stops: []const GradientStop, t: f64) ColorSample {
    const last = stops[stops.len - 1];
    if (t >= last.offset) return .{ .color = last.color, .alpha = last.alpha };

    var i: usize = 1;
    while (stops[i].offset < t) : (i += 1) {}

    const a = stops[i - 1];
    const b = stops[i];
    if (b.offset == a.offset) return .{ .color = b.color, .alpha = b.alpha };
    // Clamped so caller-built unsorted stops can't push the lerp out of u8.
    const f = std.math.clamp((t - a.offset) / (b.offset - a.offset), 0, 1);
    const lerpU8 = struct {
        fn lerpU8(x: u8, y: u8, w: f64) u8 {
            return @intFromFloat(@round(@as(f64, @floatFromInt(x)) + (@as(f64, @floatFromInt(y)) - @as(f64, @floatFromInt(x))) * w));
        }
    }.lerpU8;
    return .{
        .color = .{
            .r = lerpU8(a.color.r, b.color.r, f),
            .g = lerpU8(a.color.g, b.color.g, f),
            .b = lerpU8(a.color.b, b.color.b, f),
            .a = lerpU8(a.color.a, b.color.a, f),
        },
        .alpha = lerp(a.alpha, b.alpha, f),
    };
}

/// Same pad(0)/repeat(1)/reflect(2) family as `GradientSampler.colorAt`'s extend
/// handling, but over a `[0, size)` pixel-index range instead of a
/// `[lo, hi]` stop-offset range. Nearest-neighbor sampling only (NOTE:
/// no bilinear — add if tiled-pattern aliasing at small ppem shows up).
fn extendPatternCoord(v: f64, size: f64, extend: u8) f64 {
    return switch (extend) {
        1 => @mod(v, size), // repeat
        2 => blk: { // reflect
            const period = 2.0 * size;
            const m = @mod(v, period);
            break :blk if (m < size) m else period - m;
        },
        else => std.math.clamp(v, 0, size - 1e-6), // pad (also the fallback for an invalid extend value)
    };
}

pub fn lerp(a: f32, b: f32, f: f64) f32 {
    return @floatCast(@as(f64, a) + (@as(f64, b) - @as(f64, a)) * f);
}

pub const CffSegments = struct {
    segments: []const IScaledCffSegment,

    pub fn decompose(self: CffSegments, raster: *Rasterizer) Rasterizer.OverflowError!void {
        try raster.decomposeCffSegments(self.segments);
    }
};

const GlyfContours = struct {
    points: []const ScaledPoint,
    end_points_of_contours: []const u16,

    pub fn decompose(self: GlyfContours, raster: *Rasterizer) Rasterizer.OverflowError!void {
        // parsing.zig rejects non-monotonic end points, but composite glyphs
        // assemble their own list here, so skip rather than slice-panic.
        var contour_start: usize = 0;
        for (self.end_points_of_contours) |end_index| {
            defer contour_start = @as(usize, end_index) + 1;
            if (end_index < contour_start or end_index >= self.points.len) continue;
            try decomposeContour(raster, self.points[contour_start .. @as(usize, end_index) + 1]);
        }
    }
};

/// TrueType on/off-curve contour decoding (implied on-curve midpoints
/// between consecutive off-curve points), matching `FT_Outline_Decompose`'s
/// conic handling specialized to `glyf`'s quadratic-only outlines.
fn decomposeContour(raster: *Rasterizer, points: []const ScaledPoint) Rasterizer.OverflowError!void {
    const n = points.len;
    if (n == 0) return;

    var walk_start: usize = 0;
    const start: IPoint = blk: {
        if (points[n - 1].on) {
            break :blk points[n - 1].p;
        } else if (points[0].on) {
            walk_start = 1;
            break :blk points[0].p;
        } else {
            const a = points[0].p;
            const b = points[n - 1].p;
            break :blk .{ .x = @divTrunc(a.x + b.x, 2), .y = @divTrunc(a.y + b.y, 2) };
        }
    };

    try raster.moveTo(start);

    var pending_control: ?IPoint = null;
    var i: usize = walk_start;
    while (i < n) : (i += 1) {
        const pt = points[i];
        if (pt.on) {
            if (pending_control) |ctrl| {
                try raster.conicTo(ctrl, pt.p);
                pending_control = null;
            } else {
                try raster.lineTo(pt.p);
            }
        } else {
            if (pending_control) |ctrl| {
                const mid = IPoint{ .x = @divTrunc(ctrl.x + pt.p.x, 2), .y = @divTrunc(ctrl.y + pt.p.y, 2) };
                try raster.conicTo(ctrl, mid);
            }
            pending_control = pt.p;
        }
    }

    if (pending_control) |ctrl| {
        try raster.conicTo(ctrl, start);
    } else {
        try raster.lineTo(start);
    }
}

const gradient_lut_size = 256;
// hb-raster's GRADIENT_LUT_MIN_PIXELS: smaller ops evaluate the color line per pixel.
const gradient_lut_min_pixels = 64 * 64;

/// hb-raster's gradient fill (hb_raster_paint_{linear,radial,sweep}_gradient):
/// geometry reduced once per op, t in f32 at incrementally stepped local
/// coordinates, colors from a table over the stop range on large ops.
const GradientSampler = struct {
    shape: Shape,
    stops: []const GradientStop,
    extend: u8,
    lo: f32,
    span: f32,
    inv_span: f32,
    lut: ?*const [gradient_lut_size]ColorSample,

    /// `null` when the geometry is ill-formed and the op paints nothing.
    fn init(geometry: GradientGeometry, extend: u8, stops: []const GradientStop, pixel_count: usize, lut: *[gradient_lut_size]ColorSample) ?GradientSampler {
        std.debug.assert(stops.len > 0);
        const shape = Shape.init(geometry) orelse return null;
        const lo = stops[0].offset;
        const hi = stops[stops.len - 1].offset;
        var sampler: GradientSampler = .{
            .shape = shape,
            .stops = stops,
            .extend = extend,
            .lo = @floatCast(lo),
            .span = @floatCast(hi - lo),
            .inv_span = if (hi > lo) @floatCast(1.0 / (hi - lo)) else 0,
            .lut = null,
        };
        if (stops.len > 1 and hi > lo and pixel_count >= gradient_lut_min_pixels) {
            for (lut, 0..) |*entry, i| {
                const u = @as(f64, @floatFromInt(i)) / (gradient_lut_size - 1);
                entry.* = colorLineAt(stops, lo + u * (hi - lo));
            }
            sampler.lut = lut;
        }
        return sampler;
    }

    /// `COLR` spec, "Extend" modes, as hb's normalize_gradient_t over the
    /// stop range; an invalid extend value pads.
    fn colorAt(self: *const GradientSampler, t: f32) ColorSample {
        const first = self.stops[0];
        const last = self.stops[self.stops.len - 1];
        // Degenerate geometry yields a non-finite t.
        if (!std.math.isFinite(t)) return .{ .color = first.color, .alpha = first.alpha };
        if (self.inv_span == 0) return if (t < self.lo) .{ .color = first.color, .alpha = first.alpha } else .{ .color = last.color, .alpha = last.alpha };
        var u = (t - self.lo) * self.inv_span;
        if (!std.math.isFinite(u)) u = 0;
        u = switch (self.extend) {
            1 => u - @floor(u),
            2 => blk: {
                const m = @abs(u) - 2 * @floor(@abs(u) / 2);
                break :blk if (m > 1) 2 - m else m;
            },
            else => u,
        };
        u = std.math.clamp(u, 0, 1);
        if (self.lut) |lut| return lut[@intFromFloat(u * (gradient_lut_size - 1) + 0.5)];
        return colorLineAt(self.stops, @as(f64, self.lo) + @as(f64, u) * self.span);
    }

    const Shape = union(enum) {
        linear: struct { x0: f32, y0: f32, dx: f32, dy: f32 },
        radial: struct { x0: f32, y0: f32, r0: f32, dx: f32, dy: f32, dr: f32, a: f32 },
        sweep: struct { cx: f32, cy: f32, start: f32, inv_range: f32 },

        fn init(geometry: GradientGeometry) ?Shape {
            return switch (geometry) {
                .linear => |g| fromLinear(g.p0, g.p1, g.p2),
                .radial => |g| fromRadial(g.c0, g.r0, g.c1, g.r1),
                .sweep => |g| fromSweep(g.center, g.start_deg, g.end_deg),
            };
        }

        /// `COLR` spec, "Linear gradients": color-line offset 0 aligns to `p0`,
        /// offset 1.0 aligns to the projection of `p1` onto the line through `p0`
        /// perpendicular to `p0`-`p2` (`p2` only ever matters via that
        /// perpendicular direction — "neither the magnitude ... nor the
        /// direction ... has significance").
        fn fromLinear(p0: GradientPoint, p1: GradientPoint, p2: GradientPoint) ?Shape {
            const d1 = GradientPoint{ .x = p1.x - p0.x, .y = p1.y - p0.y };
            const d2 = GradientPoint{ .x = p2.x - p0.x, .y = p2.y - p0.y };
            if ((d1.x == 0 and d1.y == 0) or (d2.x == 0 and d2.y == 0)) return null; // p1 or p2 == p0: ill-formed
            const cross = d1.x * d2.y - d1.y * d2.x;
            if (@abs(cross) < 1e-9) return null; // p0p2 parallel to p0p1: ill-formed

            const perp = GradientPoint{ .x = -d2.y, .y = d2.x };
            const perp_len2 = perp.x * perp.x + perp.y * perp.y;
            const comp = (d1.x * perp.x + d1.y * perp.y) / perp_len2;
            const d3 = GradientPoint{ .x = perp.x * comp, .y = perp.y * comp };
            const denom = d3.x * d3.x + d3.y * d3.y;
            if (denom == 0) return null;
            return .{ .linear = .{ .x0 = @floatCast(p0.x), .y0 = @floatCast(p0.y), .dx = @floatCast(d3.x / denom), .dy = @floatCast(d3.y / denom) } };
        }

        /// `COLR` spec, "Radial gradients": the two circles sweep a cone in
        /// (x, y, r) as omega goes from 0 to 1; for a given pixel, the visible
        /// color is the one at the omega nearest +infinity with r(omega) >= 0
        /// (later omegas paint over earlier ones per the spec's algorithm).
        fn fromRadial(c0: GradientPoint, r0: f64, c1: GradientPoint, r1: f64) ?Shape {
            const dx = c1.x - c0.x;
            const dy = c1.y - c0.y;
            const dr = r1 - r0;
            if (dx == 0 and dy == 0 and dr == 0) return null; // identical circles: paint nothing
            return .{ .radial = .{
                .x0 = @floatCast(c0.x),
                .y0 = @floatCast(c0.y),
                .r0 = @floatCast(r0),
                .dx = @floatCast(dx),
                .dy = @floatCast(dy),
                .dr = @floatCast(dr),
                .a = @floatCast(dx * dx + dy * dy - dr * dr),
            } };
        }

        /// `COLR` spec, "Sweep gradients": counter-clockwise from the positive
        /// x-axis, offset 0 aligned to `start_deg` and offset 1 to `end_deg`.
        /// `t` outside `[0, 1]` (the physical angle wraps every turn) goes
        /// through the extend mode like linear/radial.
        fn fromSweep(center: GradientPoint, start_deg: f64, end_deg: f64) ?Shape {
            if (start_deg == end_deg) return null;
            return .{ .sweep = .{
                .cx = @floatCast(center.x),
                .cy = @floatCast(center.y),
                .start = @floatCast(std.math.degreesToRadians(start_deg)),
                .inv_range = @floatCast(1.0 / std.math.degreesToRadians(end_deg - start_deg)),
            } };
        }

        fn t(self: Shape, x: f32, y: f32) ?f32 {
            switch (self) {
                .linear => |g| return (x - g.x0) * g.dx + (y - g.y0) * g.dy,
                .radial => |g| {
                    const px = x - g.x0;
                    const py = y - g.y0;
                    const b = -2.0 * (px * g.dx + py * g.dy + g.r0 * g.dr);
                    const c = px * px + py * py - g.r0 * g.r0;
                    if (@abs(g.a) < 1e-9) {
                        if (@abs(b) < 1e-9) return null;
                        const root = -c / b;
                        return if (g.r0 + root * g.dr >= 0) root else null;
                    }
                    const disc = b * b - 4.0 * g.a * c;
                    if (disc < 0) return null;
                    const sq = @sqrt(disc);
                    const t1 = (-b + sq) / (2.0 * g.a);
                    const t2 = (-b - sq) / (2.0 * g.a);
                    const hi = @max(t1, t2);
                    const lo = @min(t1, t2);
                    if (g.r0 + hi * g.dr >= 0) return hi;
                    if (g.r0 + lo * g.dr >= 0) return lo;
                    return null;
                },
                .sweep => |g| {
                    const dx = x - g.cx;
                    const dy = y - g.cy;
                    if (dx == 0 and dy == 0) return 0.5; // angle undefined at the exact center
                    var angle = std.math.atan2(dy, dx);
                    if (angle < 0) angle += 2.0 * std.math.pi;
                    return (angle - g.start) * g.inv_range;
                },
            }
        }
    };
};

pub fn srcOver(dst: Rgba, src_rgb: Rgba, src_alpha: f32) Rgba {
    // Exact shortcuts of the general formula below: the mix reduces to the
    // source color when nothing is underneath or the source is opaque.
    if (src_alpha == 1.0) return .{ .r = src_rgb.r, .g = src_rgb.g, .b = src_rgb.b, .a = 255 };
    if (dst.a == 0 and src_alpha > 0) {
        return .{ .r = src_rgb.r, .g = src_rgb.g, .b = src_rgb.b, .a = @intFromFloat(@round(std.math.clamp(src_alpha * 255.0, 0, 255))) };
    }
    const dst_a: f32 = @as(f32, @floatFromInt(dst.a)) / 255.0;
    const out_a = src_alpha + dst_a * (1.0 - src_alpha);
    if (out_a <= 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    const mix = struct {
        fn f(s: u8, d: u8, sa: f32, da: f32, oa: f32) f32 {
            return (@as(f32, @floatFromInt(s)) * sa + @as(f32, @floatFromInt(d)) * da * (1.0 - sa)) / oa;
        }
    }.f;

    return .{
        .r = @intFromFloat(@round(std.math.clamp(mix(src_rgb.r, dst.r, src_alpha, dst_a, out_a), 0, 255))),
        .g = @intFromFloat(@round(std.math.clamp(mix(src_rgb.g, dst.g, src_alpha, dst_a, out_a), 0, 255))),
        .b = @intFromFloat(@round(std.math.clamp(mix(src_rgb.b, dst.b, src_alpha, dst_a, out_a), 0, 255))),
        .a = @intFromFloat(@round(std.math.clamp(out_a * 255.0, 0, 255))),
    };
}

/// `PaintComposite`: blends `source` over `backdrop` per `mode`
/// (`porterDuffBlend`) across the union of both canvases' bounding boxes,
/// treating out-of-bounds pixels as fully transparent. Caller owns the
/// returned canvas's `pixels`.
pub fn blendCanvases(allocator: std.mem.Allocator, backdrop: BitmapRgba8bit, source: BitmapRgba8bit, mode: u8) RasterizeColrError!BitmapRgba8bit {
    if (backdrop.width == 0 and source.width == 0) {
        return .{ .width = 0, .rows = 0, .left = 0, .top = 0, .pixels_row_major = try allocator.alloc(u8, 0) };
    }

    var left: i32 = std.math.maxInt(i32);
    var top: i32 = std.math.minInt(i32);
    var right: i32 = std.math.minInt(i32);
    var bottom: i32 = std.math.maxInt(i32);
    for ([_]BitmapRgba8bit{ backdrop, source }) |c| {
        if (c.width == 0 or c.rows == 0) continue;
        left = @min(left, c.left);
        top = @max(top, c.top);
        right = @max(right, c.left + @as(i32, @intCast(c.width)));
        bottom = @min(bottom, c.top - @as(i32, @intCast(c.rows)));
    }

    const width: u32 = @intCast(right - left);
    const rows: u32 = @intCast(top - bottom);
    const pixels = try allocCanvas(allocator, width, rows);

    var row: u32 = 0;
    while (row < rows) : (row += 1) {
        var col: u32 = 0;
        while (col < width) : (col += 1) {
            const device_x = left + @as(i32, @intCast(col));
            const device_y = top - @as(i32, @intCast(row));
            const blended = porterDuffBlend(rgbaAt(backdrop, device_x, device_y), rgbaAt(source, device_x, device_y), mode);
            const px = (@as(usize, row) * width + col) * 4;
            pixels[px] = blended.r;
            pixels[px + 1] = blended.g;
            pixels[px + 2] = blended.b;
            pixels[px + 3] = blended.a;
        }
    }

    return .{ .width = width, .rows = rows, .left = left, .top = top, .pixels_row_major = pixels };
}

fn rgbaAt(canvas: BitmapRgba8bit, device_x: i32, device_y: i32) Rgba {
    if (canvas.width == 0 or canvas.rows == 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const col = device_x - canvas.left;
    const row = canvas.top - device_y;
    if (col < 0 or row < 0 or col >= canvas.width or row >= canvas.rows) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const px = (@as(usize, @intCast(row)) * canvas.width + @as(usize, @intCast(col))) * 4;
    return .{ .r = canvas.pixels_row_major[px], .g = canvas.pixels_row_major[px + 1], .b = canvas.pixels_row_major[px + 2], .a = canvas.pixels_row_major[px + 3] };
}
/// `PaintComposite`'s Porter-Duff coefficients (`CompositeMode` 0-12 of
/// the `COLR` spec's 28-value enum; modes 13-27 are the separable/HSL
/// blend modes, handled by `separableOrHslBlend`). `as`/`ab` are the
/// source/backdrop straight alphas in `[0, 1]`.
fn porterDuffCoeffs(mode: u8, as: f32, ab: f32) struct { fa: f32, fb: f32 } {
    return switch (mode) {
        0 => .{ .fa = 0, .fb = 0 }, // Clear
        1 => .{ .fa = 1, .fb = 0 }, // Src
        2 => .{ .fa = 0, .fb = 1 }, // Dest
        3 => .{ .fa = 1, .fb = 1 - as }, // SrcOver
        4 => .{ .fa = 1 - ab, .fb = 1 }, // DestOver
        5 => .{ .fa = ab, .fb = 0 }, // SrcIn
        6 => .{ .fa = 0, .fb = as }, // DestIn
        7 => .{ .fa = 1 - ab, .fb = 0 }, // SrcOut
        8 => .{ .fa = 0, .fb = 1 - as }, // DestOut
        9 => .{ .fa = ab, .fb = 1 - as }, // SrcAtop
        10 => .{ .fa = 1 - ab, .fb = as }, // DestAtop
        11 => .{ .fa = 1 - ab, .fb = 1 - as }, // Xor
        12 => .{ .fa = 1, .fb = 1 }, // Plus
        else => .{ .fa = 0, .fb = 0 },
    };
}

/// CSS Compositing/Blending separable blend functions, operating on
/// straight (non-premultiplied) channel values in `[0, 1]`.
fn blendChannel(mode: u8, cb: f32, cs: f32) f32 {
    return switch (mode) {
        13 => cb + cs - cb * cs, // Screen
        14 => if (cb <= 0.5) 2 * cb * cs else 1 - 2 * (1 - cb) * (1 - cs), // Overlay = HardLight(cs, cb)
        15 => @min(cb, cs), // Darken
        16 => @max(cb, cs), // Lighten
        17 => if (cb == 0) 0 else if (cs == 1) 1 else @min(1, cb / (1 - cs)), // ColorDodge
        18 => if (cb == 1) 1 else if (cs == 0) 0 else 1 - @min(1, (1 - cb) / cs), // ColorBurn
        19 => if (cs <= 0.5) cb * (2 * cs) else cb + (2 * cs - 1) - cb * (2 * cs - 1), // HardLight
        20 => softLight(cb, cs), // SoftLight
        21 => @abs(cb - cs), // Difference
        22 => cb + cs - 2 * cb * cs, // Exclusion
        23 => cb * cs, // Multiply
        else => unreachable,
    };
}

fn softLight(cb: f32, cs: f32) f32 {
    if (cs <= 0.5) return cb - (1 - 2 * cs) * cb * (1 - cb);
    const d: f32 = if (cb <= 0.25) ((16 * cb - 12) * cb + 4) * cb else @sqrt(cb);
    return cb + (2 * cs - 1) * (d - cb);
}

const Rgb3 = struct { r: f32, g: f32, b: f32 };

fn lum(c: Rgb3) f32 {
    return 0.3 * c.r + 0.59 * c.g + 0.11 * c.b;
}

fn clipColor(c: Rgb3) Rgb3 {
    const l = lum(c);
    const n = @min(c.r, @min(c.g, c.b));
    const x = @max(c.r, @max(c.g, c.b));
    var out = c;
    if (n < 0) {
        out = .{
            .r = l + (out.r - l) * l / (l - n),
            .g = l + (out.g - l) * l / (l - n),
            .b = l + (out.b - l) * l / (l - n),
        };
    }
    if (x > 1) {
        out = .{
            .r = l + (out.r - l) * (1 - l) / (x - l),
            .g = l + (out.g - l) * (1 - l) / (x - l),
            .b = l + (out.b - l) * (1 - l) / (x - l),
        };
    }
    return out;
}

fn setLum(c: Rgb3, l: f32) Rgb3 {
    const d = l - lum(c);
    return clipColor(.{ .r = c.r + d, .g = c.g + d, .b = c.b + d });
}

fn sat(c: Rgb3) f32 {
    return @max(c.r, @max(c.g, c.b)) - @min(c.r, @min(c.g, c.b));
}

fn setSat(c: Rgb3, s: f32) Rgb3 {
    var arr = [3]f32{ c.r, c.g, c.b };
    var order = [3]usize{ 0, 1, 2 };
    if (arr[order[0]] > arr[order[1]]) std.mem.swap(usize, &order[0], &order[1]);
    if (arr[order[1]] > arr[order[2]]) std.mem.swap(usize, &order[1], &order[2]);
    if (arr[order[0]] > arr[order[1]]) std.mem.swap(usize, &order[0], &order[1]);
    const min_i = order[0];
    const mid_i = order[1];
    const max_i = order[2];
    if (arr[max_i] > arr[min_i]) {
        arr[mid_i] = (arr[mid_i] - arr[min_i]) * s / (arr[max_i] - arr[min_i]);
        arr[max_i] = s;
    } else {
        arr[mid_i] = 0;
        arr[max_i] = 0;
    }
    arr[min_i] = 0;
    return .{ .r = arr[0], .g = arr[1], .b = arr[2] };
}

/// `CompositeMode` 13-27: the separable (screen/multiply/darken/lighten/
/// color-dodge/color-burn/hard-light/soft-light/difference/exclusion) and
/// non-separable HSL (hue/saturation/color/luminosity) blend modes from
/// the CSS Compositing and Blending spec. Per that spec, the blended
/// color replaces the source color in an otherwise-ordinary SrcOver
/// composite, so this returns straight-alpha `Cs'` for `porterDuffBlend`
/// (mode 3, SrcOver) to composite as usual.
fn separableOrHslBlend(backdrop: Rgba, source: Rgba, mode: u8) Rgb3 {
    const cb = Rgb3{
        .r = @as(f32, @floatFromInt(backdrop.r)) / 255.0,
        .g = @as(f32, @floatFromInt(backdrop.g)) / 255.0,
        .b = @as(f32, @floatFromInt(backdrop.b)) / 255.0,
    };
    const cs = Rgb3{
        .r = @as(f32, @floatFromInt(source.r)) / 255.0,
        .g = @as(f32, @floatFromInt(source.g)) / 255.0,
        .b = @as(f32, @floatFromInt(source.b)) / 255.0,
    };
    return switch (mode) {
        13...23 => .{
            .r = blendChannel(mode, cb.r, cs.r),
            .g = blendChannel(mode, cb.g, cs.g),
            .b = blendChannel(mode, cb.b, cs.b),
        },
        24 => setLum(setSat(cs, sat(cb)), lum(cb)), // HslHue
        25 => setLum(setSat(cb, sat(cs)), lum(cb)), // HslSaturation
        26 => setLum(cs, lum(cb)), // HslColor
        27 => setLum(cb, lum(cs)), // HslLuminosity
        else => unreachable,
    };
}

fn porterDuffBlend(backdrop: Rgba, source: Rgba, mode: u8) Rgba {
    const as: f32 = @as(f32, @floatFromInt(source.a)) / 255.0;
    const ab: f32 = @as(f32, @floatFromInt(backdrop.a)) / 255.0;

    if (mode >= 13 and mode <= 27) {
        const ab_backdrop = ab;
        const blended = separableOrHslBlend(backdrop, source, mode);
        const mixed = Rgba{
            .r = @intFromFloat(@round(std.math.clamp(((1 - ab_backdrop) * @as(f32, @floatFromInt(source.r)) / 255.0 + ab_backdrop * blended.r) * 255.0, 0, 255))),
            .g = @intFromFloat(@round(std.math.clamp(((1 - ab_backdrop) * @as(f32, @floatFromInt(source.g)) / 255.0 + ab_backdrop * blended.g) * 255.0, 0, 255))),
            .b = @intFromFloat(@round(std.math.clamp(((1 - ab_backdrop) * @as(f32, @floatFromInt(source.b)) / 255.0 + ab_backdrop * blended.b) * 255.0, 0, 255))),
            .a = source.a,
        };
        return porterDuffBlend(backdrop, mixed, 3);
    }

    const c = porterDuffCoeffs(mode, as, ab);
    const out_a = std.math.clamp(as * c.fa + ab * c.fb, 0, 1);
    if (out_a <= 0) return .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    const mix = struct {
        fn f(s: u8, d: u8, sa: f32, fa: f32, da: f32, fb: f32, oa: f32) f32 {
            return (@as(f32, @floatFromInt(s)) * sa * fa + @as(f32, @floatFromInt(d)) * da * fb) / oa;
        }
    }.f;

    return .{
        .r = @intFromFloat(@round(std.math.clamp(mix(source.r, backdrop.r, as, c.fa, ab, c.fb, out_a), 0, 255))),
        .g = @intFromFloat(@round(std.math.clamp(mix(source.g, backdrop.g, as, c.fa, ab, c.fb, out_a), 0, 255))),
        .b = @intFromFloat(@round(std.math.clamp(mix(source.b, backdrop.b, as, c.fa, ab, c.fb, out_a), 0, 255))),
        .a = @intFromFloat(@round(out_a * 255.0)),
    };
}
