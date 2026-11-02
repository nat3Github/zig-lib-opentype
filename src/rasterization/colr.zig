const std = @import("std");
const Allocator = std.mem.Allocator;
const common = @import("common.zig");
const ScaledPoint = common.ScaledPoint;
const IPoint = common.IPoint;

const rasterization = @import("../rasterization.zig");
const parsing = @import("../parsing.zig");
const Rgba = rasterization.Rgba;
const OutlineSource = rasterization.OutlineSource;
const DrawOp = common.DrawOp;

const Rasterizer = @import("rasterizer.zig").Rasterizer;
const RasterizeError = rasterization.RasterizeError;
const RasterizeColrError = rasterization.RasterizeColrError;
const CoverageMaskFillSource = rasterization.CoverageMaskFillSource;
const Bitmap8bit = rasterization.Bitmap8bit;
const GradientGeometry = rasterization.GradientGeometry;
const GradientStop = rasterization.GradientStop;
const BitmapRgba8bit = rasterization.BitmapRgba8bit;
const freeOps = rasterization.freeOps;

pub const ColrWalker = struct {
    scratch_allocator: Allocator,
    colr_data: []const u8,
    cpal_data: []const u8,
    palette_index: u16,
    foreground_color: Rgba,
    source: OutlineSource,
    /// Drives the Var* paint formats; empty is the default instance.
    normalized_coords: []const f32 = &.{},
    coverage_contrast: rasterization.CoverageContrast = .{},
    ops: std.ArrayList(DrawOp) = .empty,
    /// Layer geometry is clamped to this many pixels around the origin, so a
    /// degenerate transform (skew near 90°, huge scale) can't ask for a
    /// screen-sized bitmap per layer. `rasterizeColr` sets it from ppem.
    max_extent_px: f64 = 1 << 14,
    /// hb's HB_MAX_GRAPH_EDGE_COUNT: the depth cap alone still lets
    /// PaintColrLayers fan out 255-wide at every level.
    edges_left: u32 = 2048,
    /// hb-raster's HB_RASTER_MAX_PAINT_WORK, charged in bytes held: width and
    /// depth caps multiply with per-layer bitmap size. Once spent, outlines are
    /// skipped; one overshoot past zero is allowed.
    work_left: i64 = 1 << 26,

    pub fn deinit(self: *ColrWalker) void {
        freeOps(self.scratch_allocator, self.ops.items);
        self.ops.deinit(self.scratch_allocator);
    }

    /// `palette_entry_index == 0xFFFF` is the spec's sentinel for "use the
    /// caller-supplied foreground/text color instead of a CPAL lookup"
    /// (`COLR`/`CPAL` spec, `LayerRecord.paletteIndex`/`PaintSolid.
    /// PaletteIndex`) — real fonts commonly use it for outline/ink layers
    /// meant to always match surrounding text color.
    pub fn resolvedColor(self: ColrWalker, palette_entry_index: u16, alpha_value: f64) parsing.Font.ParseError!struct { color: Rgba, alpha: f32 } {
        const color = if (palette_entry_index == 0xFFFF) blk: {
            break :blk self.foreground_color;
        } else blk: {
            const colors = try parsing.Table.CPAL.paletteColors(self.cpal_data, self.palette_index);
            if (palette_entry_index >= colors.len) return error.InvalidTableFormat;
            break :blk Rgba.fromCpal(colors[palette_entry_index]);
        };
        return .{ .color = color, .alpha = @floatCast(std.math.clamp(alpha_value, 0, 1)) };
    }

    fn outlineBitmap(self: ColrWalker, glyph_id: u16, matrix: Affine) RasterizeColrError!Bitmap8bit {
        switch (self.source) {
            .glyf => |g| {
                const outline = if (g.variation) |v|
                    try parsing.Table.glyf.outlineVaried(self.scratch_allocator, g.glyf_data, g.loca_data, g.index_to_loc_format, v.hmtx_data, v.number_of_h_metrics, v.gvar_header, v.gvar_data, glyph_id, v.normalized_coords)
                else
                    try parsing.Table.glyf.outline(self.scratch_allocator, g.glyf_data, g.loca_data, g.index_to_loc_format, glyph_id);
                defer self.scratch_allocator.free(outline.points);
                defer self.scratch_allocator.free(outline.end_points_of_contours);
                return rasterizeGlyfAffine(self.scratch_allocator, outline, matrix, self.max_extent_px);
            },
            .cff => |c| {
                const outline = try parsing.Table.cff.outline(self.scratch_allocator, c.cff_data, glyph_id);
                defer self.scratch_allocator.free(outline.segments);
                return rasterizeCffAffine(self.scratch_allocator, outline, matrix, self.max_extent_px);
            },
            .cff2 => |c| {
                const outline = try parsing.Table.cff2.outline(self.scratch_allocator, c.cff2_data, glyph_id, c.normalized_coords);
                defer self.scratch_allocator.free(outline.segments);
                return rasterizeCffAffine(self.scratch_allocator, outline, matrix, self.max_extent_px);
            },
        }
    }

    pub fn drawGlyph(self: *ColrWalker, glyph_id: u16, matrix: Affine, paint: CoverageMaskFillSource) RasterizeColrError!void {
        if (paint == .solid and paint.solid.alpha <= 0) return;
        if (self.work_left <= 0) {
            paint.free(self.scratch_allocator);
            return;
        }
        errdefer paint.free(self.scratch_allocator);
        const bitmap = try self.outlineBitmap(glyph_id, matrix);
        errdefer bitmap.deinit(self.scratch_allocator);
        if (bitmap.width == 0 or bitmap.rows == 0) {
            bitmap.deinit(self.scratch_allocator);
            paint.free(self.scratch_allocator);
            return;
        }
        self.work_left -= @intCast(bitmap.pixels_row_major.len);
        try self.ops.append(self.scratch_allocator, .{ .bitmap = bitmap, .paint = paint });
    }

    /// Renders `reader`'s paint sub-graph to its own offscreen RGBA canvas
    /// (`PaintComposite`'s source/backdrop children need to be composited
    /// as a unit via a blend-mode formula before joining the parent
    /// canvas, unlike every other paint which draws straight into the
    /// shared op list). Swaps `self.ops` out for a scratch list so the
    /// recursive `walkPaint` call collects into it instead of the caller's
    /// ops, same alloc/depth-cap machinery throughout.
    fn renderSubgraph(self: *ColrWalker, reader: parsing.Table.COLR.PaintReader, matrix: Affine, depth: u32) RasterizeColrError!BitmapRgba8bit {
        const saved_ops = self.ops;
        self.ops = .empty;
        defer {
            freeOps(self.scratch_allocator, self.ops.items);
            self.ops.deinit(self.scratch_allocator);
            self.ops = saved_ops;
        }
        try self.walkPaint(reader, matrix, depth);
        const canvas = try common.compositeOpsToCanvas(self.scratch_allocator, self.ops.items, self.coverage_contrast, null);
        self.work_left -= @intCast(canvas.pixels_row_major.len);
        return canvas;
    }

    fn delta(self: ColrWalker, var_index_base: u32, field: u32) f64 {
        if (var_index_base == parsing.Table.COLR.no_variation) return 0;
        return parsing.Table.COLR.variationDelta(self.colr_data, var_index_base +% field, self.normalized_coords);
    }

    /// Every gradient and transform paint keeps its numeric fields as
    /// 16-bit values from byte 4; the Var* format (base + 1) appends a
    /// varIndexBase after them whose field `i` is delta index `base + i`.
    /// Values are raw (font units or unscaled F2Dot14) with deltas added.
    fn paintFields(self: ColrWalker, reader: parsing.Table.COLR.PaintReader, format: u8) parsing.Font.ParseError![6]f64 {
        const count: u32 = switch (format & ~@as(u8, 1)) {
            4, 6 => 6,
            8, 18, 30 => 4,
            22, 26 => 3,
            14, 16, 28 => 2,
            20, 24 => 1,
            else => unreachable,
        };
        const var_index_base = if (format & 1 == 1) try reader.u32At(4 + 2 * count) else parsing.Table.COLR.no_variation;
        var values: [6]f64 = @splat(0);
        for (values[0..count], 0..) |*value, i| value.* = @as(f64, @floatFromInt(try reader.i16At(4 + 2 * @as(u32, @intCast(i))))) + self.delta(var_index_base, @intCast(i));
        return values;
    }

    /// `ColorLine` (`COLR` spec): extend mode (pad/repeat/reflect) + a
    /// `ColorStop[numColorStops]` array, `stopOffset`(F2Dot14) +
    /// `paletteIndex`(uint16) + `alpha`(F2Dot14) each, 6 bytes/stop.
    /// `null` for an invalid extend value or zero stops — spec's
    /// "ill-formed, must not be rendered" case for a gradient's color
    /// line. Caller owns the returned slice.
    /// `VarColorLine` stops are 10 bytes, a varIndexBase after `alpha`.
    fn readColorLine(self: *ColrWalker, reader: parsing.Table.COLR.PaintReader, variable: bool) RasterizeColrError!?struct { extend: u8, stops: []const GradientStop } {
        const extend = try reader.u8At(0);
        if (extend > 2) return null;
        const num_stops = try reader.u16At(1);
        if (num_stops == 0) return null;

        var stops: std.ArrayList(GradientStop) = try .initCapacity(self.scratch_allocator, num_stops);
        errdefer stops.deinit(self.scratch_allocator);
        var i: u32 = 0;
        const stop_size: u32 = if (variable) 10 else 6;
        while (i < num_stops) : (i += 1) {
            const rel = 3 + i * stop_size;
            const var_index_base = if (variable) try reader.u32At(rel + 6) else parsing.Table.COLR.no_variation;
            const stop_offset = f2dot14(@as(f64, @floatFromInt(try reader.i16At(rel))) + self.delta(var_index_base, 0));
            const palette_index = try reader.u16At(rel + 2);
            const alpha = f2dot14(@as(f64, @floatFromInt(try reader.i16At(rel + 4))) + self.delta(var_index_base, 1));
            const resolved = try self.resolvedColor(palette_index, alpha);
            stops.appendAssumeCapacity(.{ .offset = stop_offset, .color = resolved.color, .alpha = resolved.alpha });
        }
        // Variations can reorder stops, and fonts may ship them unsorted.
        std.mem.sort(GradientStop, stops.items, {}, struct {
            fn lessThan(_: void, a: GradientStop, b: GradientStop) bool {
                return a.offset < b.offset;
            }
        }.lessThan);
        return .{ .extend = extend, .stops = try stops.toOwnedSlice(self.scratch_allocator) };
    }

    /// Builds the `Paint.gradient` for a `PaintLinearGradient` (format 4),
    /// `PaintRadialGradient` (6), or `PaintSweepGradient` (8) color source
    /// under `PaintGlyph` — geometry field layout and byte offsets per
    /// `ttcolr.c`'s `tt_face_get_paint` (linear ~L724, radial ~L772,
    /// sweep ~L834). `null` if the color line is ill-formed or the
    /// accumulated transform isn't invertible (both: skip the layer).
    fn gradientPaintFor(self: *ColrWalker, format: u8, reader: parsing.Table.COLR.PaintReader, matrix: Affine) RasterizeColrError!?CoverageMaskFillSource {
        const inverse = matrix.invert() orelse return null;
        const colorline_off = (try reader.childOffsetAt(1)) orelse return null;
        const v = try self.paintFields(reader, format);
        const line = (try self.readColorLine(reader.at(colorline_off), format & 1 == 1)) orelse return null;
        errdefer self.scratch_allocator.free(line.stops);

        const geometry: GradientGeometry = switch (format & ~@as(u8, 1)) {
            4 => .{ .linear = .{ .p0 = .{ .x = v[0], .y = v[1] }, .p1 = .{ .x = v[2], .y = v[3] }, .p2 = .{ .x = v[4], .y = v[5] } } },
            6 => .{ .radial = .{ .c0 = .{ .x = v[0], .y = v[1] }, .r0 = v[2], .c1 = .{ .x = v[3], .y = v[4] }, .r1 = v[5] } },
            // Sweep angles carry a 180° bias (hb's `(angle + 1) * HB_PI`).
            8 => .{ .sweep = .{ .center = .{ .x = v[0], .y = v[1] }, .start_deg = (f2dot14(v[2]) + 1) * 180.0, .end_deg = (f2dot14(v[3]) + 1) * 180.0 } },
            else => unreachable,
        };

        return .{ .gradient = .{ .geometry = geometry, .extend = line.extend, .stops = line.stops, .inverse = inverse } };
    }

    fn localAffineFor(self: ColrWalker, format: u8, reader: parsing.Table.COLR.PaintReader) parsing.Font.ParseError!?Affine {
        switch (format) {
            12, 13 => { // PaintTransform, PaintVarTransform: Fixed fields, varIndexBase inside the Affine2x3.
                const transform_off = (try reader.childOffsetAt(4)) orelse return null;
                const t = reader.at(transform_off);
                const var_index_base = if (format == 13) try t.u32At(24) else parsing.Table.COLR.no_variation;
                var m: [6]f64 = undefined;
                for (&m, 0..) |*value, i| value.* = (@as(f64, @floatFromInt(try t.i32At(@intCast(i * 4)))) + self.delta(var_index_base, @intCast(i))) / 65536.0;
                return .{ .xx = m[0], .yx = m[1], .xy = m[2], .yy = m[3], .dx = m[4], .dy = m[5] };
            },
            14...31 => {},
            else => return null,
        }
        const v = try self.paintFields(reader, format);
        return switch (format & ~@as(u8, 1)) {
            14 => Affine.translate(v[0], v[1]), // PaintTranslate
            16 => Affine.scale(f2dot14(v[0]), f2dot14(v[1])), // PaintScale
            18 => Affine.aroundCenter(v[2], v[3], Affine.scale(f2dot14(v[0]), f2dot14(v[1]))), // PaintScaleAroundCenter
            20 => Affine.scale(f2dot14(v[0]), f2dot14(v[0])), // PaintScaleUniform
            22 => Affine.aroundCenter(v[1], v[2], Affine.scale(f2dot14(v[0]), f2dot14(v[0]))), // PaintScaleUniformAroundCenter
            24 => Affine.rotate(f2dot14Angle(v[0])), // PaintRotate
            26 => Affine.aroundCenter(v[1], v[2], Affine.rotate(f2dot14Angle(v[0]))), // PaintRotateAroundCenter
            28 => Affine.skew(f2dot14Angle(v[0]), f2dot14Angle(v[1])), // PaintSkew
            30 => Affine.aroundCenter(v[2], v[3], Affine.skew(f2dot14Angle(v[0]), f2dot14Angle(v[1]))), // PaintSkewAroundCenter
            else => unreachable,
        };
    }

    /// `PaintColrGlyph` can reference another base glyph's paint graph, which
    /// can itself reference a `PaintColrGlyph` back — CLAUDE.md flags this as
    /// the same infinite-recursion class as composite-glyf/CFF-subroutine
    /// self-reference. Every recursive edge in the walk below (`PaintColrLayers`
    /// layers, transform-wrapper children, `PaintColrGlyph`) is bounded by this
    /// depth cap. Like hb_paint_context_t::recurse, a subtree past the cap
    /// is skipped and the rest of the glyph still paints.
    const max_paint_nesting: u32 = 64;

    pub fn walkPaint(self: *ColrWalker, reader: parsing.Table.COLR.PaintReader, matrix: Affine, depth: u32) RasterizeColrError!void {
        if (depth > max_paint_nesting) return;
        if (self.edges_left == 0) return;
        self.edges_left -= 1;
        const format = try reader.format();

        switch (format) {
            1 => { // PaintColrLayers
                const num_layers = try reader.u8At(1);
                const first_layer_index = try reader.u32At(2);
                var i: u32 = 0;
                while (i < num_layers) : (i += 1) {
                    const off = try parsing.Table.COLR.layerListPaintOffset(self.colr_data, first_layer_index, i);
                    try self.walkPaint(try parsing.Table.COLR.paintAt(self.colr_data, off), matrix, depth + 1);
                }
            },
            10 => { // PaintGlyph: clip-shape glyph ID + its color-source child.
                const color_off = (try reader.childOffsetAt(1)) orelse return;
                const glyph_id = try reader.u16At(4);

                // A PaintGlyph's color source isn't necessarily a leaf
                // PaintSolid/gradient directly — real fonts nest transform
                // nodes (PaintScale etc.) around a gradient to reshape it
                // independently of the clip-shape outline (seen in this repo's
                // `colr_v1.ttf` fixture: PaintGlyph -> PaintScale ->
                // PaintRadialGradient). Transform nodes are format-agnostic
                // in the spec, so unwrap them here the same way the general
                // `else` branch below does for the outline's own matrix,
                // accumulating into a matrix that starts at the outline's
                // `matrix` (both share the same coordinate frame at this
                // paint-graph level).
                var color_reader = reader.at(color_off);
                var color_matrix = matrix;
                var color_depth: u32 = 0;
                const paint: CoverageMaskFillSource = while (true) {
                    if (color_depth > max_paint_nesting) return;
                    const color_format = try color_reader.format();
                    switch (color_format) {
                        2, 3 => { // PaintSolid, PaintVarSolid
                            const var_index_base = if (color_format == 3) try color_reader.u32At(5) else parsing.Table.COLR.no_variation;
                            const alpha = f2dot14(@as(f64, @floatFromInt(try color_reader.i16At(3))) + self.delta(var_index_base, 0));
                            const resolved = try self.resolvedColor(try color_reader.u16At(1), alpha);
                            break .{ .solid = .{ .color = resolved.color, .alpha = resolved.alpha } };
                        },
                        4...9 => break (try self.gradientPaintFor(color_format, color_reader, color_matrix)) orelse return,
                        else => {
                            const local = (try self.localAffineFor(color_format, color_reader)) orelse return; // PaintComposite/unrecognized: unsupported.
                            const child_off = (try color_reader.childOffsetAt(1)) orelse return;
                            color_matrix = color_matrix.compose(local);
                            color_reader = color_reader.at(child_off);
                            color_depth += 1;
                        },
                    }
                };
                try self.drawGlyph(glyph_id, matrix, paint);
            },
            11 => { // PaintColrGlyph: renders another base glyph's paint graph at the same transform.
                const glyph_id = try reader.u16At(1);
                const paint_offset = (try parsing.Table.COLR.baseGlyphPaintOffset(self.colr_data, glyph_id)) orelse return;
                try self.walkPaint(try parsing.Table.COLR.paintAt(self.colr_data, paint_offset), matrix, depth + 1);
            },
            32 => { // PaintComposite: Offset24 sourcePaint, uint8 compositeMode, Offset24 backdropPaint.
                const source_off = (try reader.childOffsetAt(1)) orelse return;
                const mode = try reader.u8At(4);
                const backdrop_off = (try reader.childOffsetAt(5)) orelse return;
                if (mode > 27) return;

                const source_canvas = try self.renderSubgraph(reader.at(source_off), matrix, depth + 1);
                defer self.scratch_allocator.free(source_canvas.pixels_row_major);
                const backdrop_canvas = try self.renderSubgraph(reader.at(backdrop_off), matrix, depth + 1);
                defer self.scratch_allocator.free(backdrop_canvas.pixels_row_major);

                const composited = try common.blendCanvases(self.scratch_allocator, backdrop_canvas, source_canvas, mode);
                errdefer self.scratch_allocator.free(composited.pixels_row_major);
                self.work_left -= @intCast(composited.pixels_row_major.len);
                if (composited.width == 0 or composited.rows == 0) {
                    self.scratch_allocator.free(composited.pixels_row_major);
                    return;
                }
                const mask = try self.scratch_allocator.alloc(u8, @as(usize, composited.width) * composited.rows);
                errdefer self.scratch_allocator.free(mask);
                @memset(mask, 255);
                try self.ops.append(self.scratch_allocator, .{
                    .bitmap = .{ .width = composited.width, .rows = composited.rows, .left = composited.left, .top = composited.top, .pixels_row_major = mask },
                    .paint = .{ .image = .{ .rgba = composited.pixels_row_major } },
                });
            },
            else => {
                const local = (try self.localAffineFor(format, reader)) orelse return; // unsupported format: skip layer.
                const child_off = (try reader.childOffsetAt(1)) orelse return;
                try self.walkPaint(reader.at(child_off), matrix.compose(local), depth + 1);
            },
        }
    }

    fn f2dot14(raw: f64) f64 {
        return raw / 16384.0;
    }

    /// COLR's `Angle` encoding: value is a fraction of a half-circle
    /// (`F2Dot14` raw/16384 == degrees/180), so radians = (raw/16384) * pi.
    fn f2dot14Angle(raw: f64) f64 {
        return f2dot14(raw) * std.math.pi;
    }
};

/// 2x3 affine transform in `f64`, used only by the COLRv1 paint-graph
/// compositor below. Deliberately not fixed-point like the rest of this
/// file's `FT_MulFix`/`FT_DivFix` machinery: there is no FreeType bitmap
/// output for COLRv1 to bit-match against (`ttcolr.c` only decodes the
/// paint graph — compositing is spec'd as a client responsibility, see
/// `FT_Get_Paint`'s docs), so exact fixed-point rounding parity with a
/// reference is not a real constraint here, and floats keep the
/// rotate/skew matrix composition legible.
///
/// Field/formula convention (`x' = xx*x + xy*y + dx`, `y' = yx*x + yy*y +
/// dy`) and every builder below (`translate`/`scale`/`rotate`/`skew`)
/// matches the OpenType COLR spec's `Affine2x3` formula, cross-checked
/// against `fontTools.ttLib.tables.otTables.Paint.getTransform` (the
/// widely-used reference implementation of this exact conversion,
/// `fontTools/ttLib/tables/otTables.py`).
pub const Affine = struct {
    xx: f64 = 1,
    xy: f64 = 0,
    yx: f64 = 0,
    yy: f64 = 1,
    dx: f64 = 0,
    dy: f64 = 0,

    pub fn apply(self: Affine, x: f64, y: f64) struct { x: f64, y: f64 } {
        return .{ .x = self.xx * x + self.xy * y + self.dx, .y = self.yx * x + self.yy * y + self.dy };
    }

    /// `outer.compose(inner).apply(p) == outer.apply(inner.apply(p))` —
    /// i.e. `inner` (the paint node closer to the leaf) is applied first.
    fn compose(outer: Affine, inner: Affine) Affine {
        return .{
            .xx = outer.xx * inner.xx + outer.xy * inner.yx,
            .xy = outer.xx * inner.xy + outer.xy * inner.yy,
            .yx = outer.yx * inner.xx + outer.yy * inner.yx,
            .yy = outer.yx * inner.xy + outer.yy * inner.yy,
            .dx = outer.xx * inner.dx + outer.xy * inner.dy + outer.dx,
            .dy = outer.yx * inner.dx + outer.yy * inner.dy + outer.dy,
        };
    }

    fn translate(dx: f64, dy: f64) Affine {
        return .{ .dx = dx, .dy = dy };
    }

    pub fn scale(sx: f64, sy: f64) Affine {
        return .{ .xx = sx, .yy = sy };
    }

    fn rotate(radians: f64) Affine {
        const c = @cos(radians);
        const s = @sin(radians);
        return .{ .xx = c, .xy = -s, .yx = s, .yy = c };
    }

    /// `x_radians`/`y_radians` are the raw `xSkewAngle`/`ySkewAngle`
    /// values (not pre-negated) — the spec's asymmetric sign convention
    /// (x skews one way, y the other) is baked into this formula itself.
    fn skew(x_radians: f64, y_radians: f64) Affine {
        return .{ .xx = 1, .xy = -@tan(x_radians), .yx = @tan(y_radians), .yy = 1 };
    }

    fn aroundCenter(center_x: f64, center_y: f64, inner: Affine) Affine {
        return translate(center_x, center_y).compose(inner).compose(translate(-center_x, -center_y));
    }

    /// `null` for a singular (non-invertible) matrix — callers treat that
    /// as an ill-formed gradient paint and skip the layer, same as the
    /// spec's other "ill-formed, must not be rendered" gradient cases.
    pub fn invert(self: Affine) ?Affine {
        const det = self.xx * self.yy - self.xy * self.yx;
        if (@abs(det) < 1e-12) return null;
        const ixx = self.yy / det;
        const ixy = -self.xy / det;
        const iyx = -self.yx / det;
        const iyy = self.xx / det;
        return .{
            .xx = ixx,
            .xy = ixy,
            .yx = iyx,
            .yy = iyy,
            .dx = -(ixx * self.dx + ixy * self.dy),
            .dy = -(iyx * self.dx + iyy * self.dy),
        };
    }
};

/// Same pipeline as `rasterizeGlyf`, but under an arbitrary `Affine`
/// (COLRv1 paint-graph transform composed with the ppem/upm pixel scale)
/// instead of `rasterizeGlyf`'s isotropic fixed-point `ppem` scale —
/// COLRv1 layers can be rotated/skewed/non-uniformly scaled per glyph.
fn rasterizeGlyfAffine(alloc: Allocator, outline: parsing.Table.glyf.Outline, matrix: Affine, max_extent_px: f64) RasterizeError!Bitmap8bit {
    const empty = Bitmap8bit{ .width = 0, .rows = 0, .left = 0, .top = 0, .pixels_row_major = try alloc.alloc(u8, 0) };
    if (outline.points.len == 0 or outline.end_points_of_contours.len == 0) return empty;

    const scaled_points = try alloc.alloc(ScaledPoint, outline.points.len);
    defer alloc.free(scaled_points);

    for (outline.points, 0..) |pt, i| {
        const sp = transformToScaledPoint(matrix, pt.x, pt.y, max_extent_px);
        scaled_points[i] = .{ .p = sp, .on = pt.on_curve };
    }

    return common.renderScaledPoints(alloc, alloc, scaled_points, outline.end_points_of_contours, 0, true, null, common.max_bitmap_dimension);
}

/// Same pipeline as `rasterizeCff`, under an arbitrary `Affine` — see
/// `rasterizeGlyfAffine`.
fn rasterizeCffAffine(alloc: Allocator, outline: parsing.Table.cff.Outline, matrix: Affine, max_extent_px: f64) RasterizeError!Bitmap8bit {
    const empty = Bitmap8bit{ .width = 0, .rows = 0, .left = 0, .top = 0, .pixels_row_major = try alloc.alloc(u8, 0) };
    if (outline.segments.len == 0) return empty;

    var cbox_min_x: i32 = std.math.maxInt(i32);
    var cbox_min_y: i32 = std.math.maxInt(i32);
    var cbox_max_x: i32 = std.math.minInt(i32);
    var cbox_max_y: i32 = std.math.minInt(i32);

    const scaled = try alloc.alloc(common.IScaledCffSegment, outline.segments.len);
    defer alloc.free(scaled);

    for (outline.segments, 0..) |segment, i| {
        switch (segment) {
            .move_to => |p| {
                const sp = transformToScaledPoint(matrix, p.x, p.y, max_extent_px);
                cbox_min_x = @min(cbox_min_x, sp.x);
                cbox_min_y = @min(cbox_min_y, sp.y);
                cbox_max_x = @max(cbox_max_x, sp.x);
                cbox_max_y = @max(cbox_max_y, sp.y);
                scaled[i] = .{ .move_to = sp };
            },
            .line_to => |p| {
                const sp = transformToScaledPoint(matrix, p.x, p.y, max_extent_px);
                cbox_min_x = @min(cbox_min_x, sp.x);
                cbox_min_y = @min(cbox_min_y, sp.y);
                cbox_max_x = @max(cbox_max_x, sp.x);
                cbox_max_y = @max(cbox_max_y, sp.y);
                scaled[i] = .{ .line_to = sp };
            },
            .curve_to => |c| {
                const c1 = transformToScaledPoint(matrix, c.c1.x, c.c1.y, max_extent_px);
                const c2 = transformToScaledPoint(matrix, c.c2.x, c.c2.y, max_extent_px);
                const to = transformToScaledPoint(matrix, c.to.x, c.to.y, max_extent_px);
                for ([_]IPoint{ c1, c2, to }) |sp| {
                    cbox_min_x = @min(cbox_min_x, sp.x);
                    cbox_min_y = @min(cbox_min_y, sp.y);
                    cbox_max_x = @max(cbox_max_x, sp.x);
                    cbox_max_y = @max(cbox_max_y, sp.y);
                }
                scaled[i] = .{ .curve_to = .{ .c1 = c1, .c2 = c2, .to = to } };
            },
        }
    }

    const fit = common.GridFit.compute(cbox_min_x, cbox_min_y, cbox_max_x, cbox_max_y, common.max_bitmap_dimension);
    const x_min_px = fit.x_min_px;
    const y_min_px = cbox_min_y >> 6;
    const y_max_px = fit.y_max_px;
    const width = fit.width;
    const height = fit.height;
    if (width <= 0 or height <= 0) {
        return .{ .width = 0, .rows = 0, .left = x_min_px, .top = y_max_px, .pixels_row_major = try alloc.alloc(u8, 0) };
    }

    for (scaled) |*segment| {
        switch (segment.*) {
            .move_to => |*p| {
                p.x -= 64 * x_min_px;
                p.y -= 64 * y_min_px;
            },
            .line_to => |*p| {
                p.x -= 64 * x_min_px;
                p.y -= 64 * y_min_px;
            },
            .curve_to => |*c| {
                c.c1.x -= 64 * x_min_px;
                c.c1.y -= 64 * y_min_px;
                c.c2.x -= 64 * x_min_px;
                c.c2.y -= 64 * y_min_px;
                c.to.x -= 64 * x_min_px;
                c.to.y -= 64 * y_min_px;
            },
        }
    }

    const pixels = try alloc.alloc(u8, @as(usize, @intCast(width)) * @as(usize, @intCast(height)));
    errdefer alloc.free(pixels);
    @memset(pixels, 0);
    try Rasterizer.render(alloc, pixels, width, height, common.CffSegments{ .segments = scaled }, &common.identity_coverage_lut);

    return .{ .width = @intCast(width), .rows = @intCast(height), .left = x_min_px, .top = y_max_px, .pixels_row_major = pixels };
}

/// ponytail: clamping moves out-of-window vertices, so geometry past
/// `max_extent_px` draws wrong; a real fix clips edges to the window.
fn transformToScaledPoint(m: Affine, x: i32, y: i32, max_extent_px: f64) IPoint {
    const t = m.apply(@floatFromInt(x), @floatFromInt(y));
    return .{ .x = clampedF26Dot6(t.x, max_extent_px), .y = clampedF26Dot6(t.y, max_extent_px) };
}

fn clampedF26Dot6(value: f64, max_extent_px: f64) i32 {
    if (std.math.isNan(value)) return 0;
    return @intFromFloat(@round(std.math.clamp(value, -max_extent_px, max_extent_px) * 64.0));
}
