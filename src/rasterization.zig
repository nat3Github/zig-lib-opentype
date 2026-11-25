// Derived from FreeType (FTL); see THIRD_PARTY_LICENSES.
//! AA scanline rasterizer for OpenType outlines. Port of FreeType's
//! `smooth` module (`vendor/freetype/src/smooth/ftgrays.c`): exact-coverage
//! cell accumulation along edges, swept into a per-scanline gray bitmap.
//!
//! Ports the `FT_INT64` line/conic path (real FreeType builds take this
//! one, not the bisection/DDA-free fallback also in ftgrays.c, since
//! 64-bit ints are available on essentially every target) — matching it
//! exactly, including `FT_UDIV`'s deliberately-approximate reciprocal
//! division, was necessary to bit-match FreeType's actual coverage output
//! (verified against `test/fixtures/rasterization/manifest.json`).
//!
//! Deviation from ftgrays.c: FreeType uses a fixed-size cell pool with
//! band-splitting on overflow (`gray_convert_glyph`'s bisection loop),
//! because it targets a bounded render pool. We have a real alloc, so
//! cells are stored in a growable, sorted-by-x list per scanline row
//! instead — same accumulation math and sort invariant, no pool/overflow
//! machinery. Cubic (`gray_render_cubic`) is not ported: `glyf` outlines
//! are quadratic-only (CFF/cubic rasterization is a later addition once
//! CFF glyph rasterization is needed).

const std = @import("std");
const Allocator = std.mem.Allocator;
const parsing = @import("parsing.zig");
const hinting = @import("hinting.zig");

pub const cff_hint = @import("rasterization/cff_hints.zig");
/// Apple `hvgl` outlines through the OS's libhvf (`-Dhvgl`, Apple targets).
pub const hvgl_enabled = @import("build_options").hvgl;
pub const hvgl = if (hvgl_enabled) @import("rasterization/hvgl.zig") else struct {
    pub fn available() bool {
        return false;
    }
};

pub const ftMulFix = common.ftMulFix;
pub const ftDivFix = common.ftDivFix;
pub const emboldenStrength = common.emboldenStrength;
pub const roundedPpem = common.roundedPpem;
pub const ppem26Dot6 = common.ppem26Dot6;
pub const emboldenUnits = common.emboldenUnits;

pub const CoverageContrast = mask_gamma.CoverageContrast;

const colr = @import("rasterization/colr.zig");
const common = @import("rasterization/common.zig");
const mask_gamma = @import("rasterization/mask_gamma.zig");
const Rasterizer = @import("rasterization/rasterizer.zig").Rasterizer;

test {
    _ = cff_hint;
    _ = hvgl;
    _ = colr;
    _ = common;
    _ = mask_gamma;
    _ = @import("rasterization/rasterizer.zig");
}

const ColrWalker = colr.ColrWalker;
const Affine = colr.Affine;
const ScaledPoint = common.ScaledPoint;
const DrawOp = common.DrawOp;
const IPoint = common.IPoint;

pub const Bitmap8bit = struct {
    width: u32,
    rows: u32,
    left: i32,
    top: i32,
    pixels_row_major: []u8,

    pub const empty = Bitmap8bit{ .width = 0, .rows = 0, .left = 0, .top = 0, .pixels_row_major = zero_len_slice: {
        var b: []u8 = undefined;
        b.len = 0;
        break :zero_len_slice b;
    } };
    pub fn deinit(self: Bitmap8bit, alloc: Allocator) void {
        alloc.free(self.pixels_row_major);
    }
};

pub const RasterizeError = Allocator.Error;

pub const SubpixelOffset = struct { x: i32 = 0, y: i32 = 0 };

/// `want_pixels` false stops after the grid fit: the result carries the real
/// `width`/`rows`/`left`/`top` but no pixels, for callers that only need a
/// glyph's box (text layout/atlas placement) and not its coverage.
pub fn rasterizeCffOutline(
    alloc: Allocator,
    output_allocator: Allocator,
    outline: parsing.Table.cff.Outline,
    units_per_em: u16,
    ppem: f32,
    phase: SubpixelOffset,
    embolden: i32,
    want_pixels: bool,
    coverage_lut: ?*const [256]u8,
) RasterizeError!Bitmap8bit {
    if (outline.segments.len == 0) return .empty;
    const scale = ppemScale(units_per_em, ppem);

    var cbox_min_x: i32 = std.math.maxInt(i32);
    var cbox_min_y: i32 = std.math.maxInt(i32);
    var cbox_max_x: i32 = std.math.minInt(i32);
    var cbox_max_y: i32 = std.math.minInt(i32);

    const scaled = try alloc.alloc(common.IScaledCffSegment, outline.segments.len);
    defer alloc.free(scaled);

    for (outline.segments, 0..) |segment, i| {
        switch (segment) {
            .move_to => |p| {
                const sp = common.scaleCffPoint(p, scale, phase);
                cbox_min_x = @min(cbox_min_x, sp.x);
                cbox_min_y = @min(cbox_min_y, sp.y);
                cbox_max_x = @max(cbox_max_x, sp.x);
                cbox_max_y = @max(cbox_max_y, sp.y);
                scaled[i] = .{ .move_to = sp };
            },
            .line_to => |p| {
                const sp = common.scaleCffPoint(p, scale, phase);
                cbox_min_x = @min(cbox_min_x, sp.x);
                cbox_min_y = @min(cbox_min_y, sp.y);
                cbox_max_x = @max(cbox_max_x, sp.x);
                cbox_max_y = @max(cbox_max_y, sp.y);
                scaled[i] = .{ .line_to = sp };
            },
            .curve_to => |c| {
                const c1 = common.scaleCffPoint(c.c1, scale, phase);
                const c2 = common.scaleCffPoint(c.c2, scale, phase);
                const to = common.scaleCffPoint(c.to, scale, phase);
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

    return common.renderScaledCffSegments(alloc, output_allocator, scaled, embolden, want_pixels, coverage_lut, common.maxBitmapDimension(ppem));
}

/// `scaler`'s glyph `glyph_id` at `normalized_coords`, scaled like a CFF
/// outline (hvgl coordinates are fractional font units).
pub fn rasterizeHvgl(
    alloc: Allocator,
    output_allocator: Allocator,
    scaler: *hvgl.Scaler,
    glyph_id: u16,
    normalized_coords: []const f32,
    units_per_em: u16,
    ppem: f32,
    phase: SubpixelOffset,
    embolden: i32,
    want_pixels: bool,
    coverage_lut: ?*const [256]u8,
) (RasterizeError || parsing.Font.ParseError)!Bitmap8bit {
    const segments = try scaler.outline(alloc, glyph_id, normalized_coords, ppemScale(units_per_em, ppem), phase);
    defer alloc.free(segments);
    if (segments.len == 0) return .empty;
    return common.renderScaledCffSegments(alloc, output_allocator, segments, embolden, want_pixels, coverage_lut, common.maxBitmapDimension(ppem));
}

pub const CffHintError = RasterizeError || cff_hint.interp.InterpError || parsing.Font.ParseError;

fn cffHintPointToF26Dot6(p: cff_hint.glyphpath.Point, phase: SubpixelOffset) IPoint {
    return .{ .x = fixed16ToF26Dot6(p.x) + phase.x, .y = fixed16ToF26Dot6(p.y) + phase.y };
}

fn fixed16ToF26Dot6(x: i32) i32 {
    return x >> 10;
}

pub fn rasterizeCffOutlineHinted(
    alloc: Allocator,
    output_allocator: Allocator,
    cff_data: []const u8,
    glyph_id: u16,
    units_per_em: u16,
    ppem: f32,
    phase: SubpixelOffset,
    embolden: i32,
    darken: bool,
    want_pixels: bool,
) CffHintError!Bitmap8bit {
    var ctx = try parsing.Table.cff.Context.init(cff_data);
    return rasterizeCffOutlineHintedWithContext(alloc, output_allocator, &ctx, glyph_id, units_per_em, ppem, phase, embolden, darken, want_pixels, null);
}

/// Like `rasterizeCffOutlineHinted`, but reuses a caller-owned per-font CFF
/// context instead of re-parsing the font's INDEXes/DICTs for every glyph.
pub fn rasterizeCffOutlineHintedWithContext(
    alloc: Allocator,
    output_allocator: Allocator,
    ctx: *parsing.Table.cff.Context,
    glyph_id: u16,
    units_per_em: u16,
    ppem: f32,
    phase: SubpixelOffset,
    embolden: i32,
    darken: bool,
    want_pixels: bool,
    coverage_lut: ?*const [256]u8,
) CffHintError!Bitmap8bit {
    const empty: Bitmap8bit = .empty;

    const charstring_data = try ctx.charstringAndSubrs(glyph_id);
    const private_hints = try ctx.privateHints(glyph_id);

    // cf2 darkens by the integer y_ppem but scales by the 26.6 size.
    const cf2_ppem = cff_hint.intToFixed(roundedPpem(ppem));
    const scale = cff_hint.divFix(ppem26Dot6(ppem) << 10, cff_hint.intToFixed(@as(i32, units_per_em)));

    const result = try cff_hint.interp.render(alloc, charstring_data, private_hints, units_per_em, .{
        .scale_x = scale,
        .scale_y = scale,
        .ppem = cf2_ppem,
        .darken = darken,
    });
    defer alloc.free(result.segments);
    if (result.segments.len == 0) return empty;

    const scaled = try alloc.alloc(common.IScaledCffSegment, result.segments.len);
    defer alloc.free(scaled);

    for (result.segments, 0..) |segment, i| {
        scaled[i] = switch (segment) {
            .move_to => |p| .{ .move_to = cffHintPointToF26Dot6(p, phase) },
            .line_to => |p| .{ .line_to = cffHintPointToF26Dot6(p, phase) },
            .cube_to => |c| .{ .curve_to = .{
                .c1 = cffHintPointToF26Dot6(c.c1, phase),
                .c2 = cffHintPointToF26Dot6(c.c2, phase),
                .to = cffHintPointToF26Dot6(c.to, phase),
            } },
        };
    }

    return common.renderScaledCffSegments(alloc, output_allocator, scaled, embolden, want_pixels, coverage_lut, common.maxBitmapDimension(ppem));
}

pub fn rasterizeTrueTypeGlyfOutline(
    alloc: Allocator,
    output_allocator: Allocator,
    outline: parsing.Table.glyf.Outline,
    units_per_em: u16,
    ppem: f32,
    phase: SubpixelOffset,
    embolden: i32,
    want_pixels: bool,
    coverage_lut: ?*const [256]u8,
) RasterizeError!Bitmap8bit {
    const empty: Bitmap8bit = .empty;
    if (outline.points.len == 0 or outline.end_points_of_contours.len == 0) return empty;

    const scale = ppemScale(units_per_em, ppem);

    const scaled_points = try alloc.alloc(ScaledPoint, outline.points.len);
    defer alloc.free(scaled_points);

    for (outline.points, 0..) |pt, i| {
        const sx = common.ftMulFix(pt.x, scale) + phase.x;
        const sy = common.ftMulFix(pt.y, scale) + phase.y;
        scaled_points[i] = .{ .p = .{ .x = sx, .y = sy }, .on = pt.on_curve };
    }

    return common.renderScaledPoints(alloc, output_allocator, scaled_points, outline.end_points_of_contours, embolden, want_pixels, coverage_lut, common.maxBitmapDimension(ppem));
}

pub const HintError = RasterizeError || hinting.Error || parsing.Font.ParseError;

/// FreeType's `x_scale`: font units to 26.6 pixels at a fractional ppem.
pub fn ppemScale(units_per_em: u16, ppem: f32) i32 {
    return common.ftDivFix(ppem26Dot6(ppem), units_per_em);
}

/// `tt_size_reset`'s hinting scale: whole-pixel ppem when `head.flags`
/// bit 3 asks for it, as the TrueType spec mandates, else `ppemScale`.
pub fn hintedPpemScale(head_flags: u16, units_per_em: u16, ppem: f32) i32 {
    if (head_flags & 8 != 0) return common.ftDivFix(@as(i32, roundedPpem(ppem)) * 64, units_per_em);
    return ppemScale(units_per_em, ppem);
}

pub fn scaleCvtFwordTableToF26Dot6Pixels(alloc: Allocator, cvt_data: []const u8, scale: i32) Allocator.Error![]i32 {
    const count = parsing.Table.cvt.count(cvt_data);
    const out = try alloc.alloc(i32, count);
    for (out, 0..) |*v, i| v.* = common.ftMulFix(parsing.Table.cvt.entry(cvt_data, @intCast(i)), scale);
    return out;
}

pub const VerticalMetrics = struct {
    vmtx_data: []const u8 = &.{},
    number_of_v_metrics: u16 = 0,
    /// `TT_Get_VMetrics` without `vhea`: OS/2 typo metrics, else `hhea`.
    fallback_ascender: i16 = 0,
    fallback_descender: i16 = 0,
};

fn phantomOrusPositions(bounds: parsing.Table.glyf.HeaderBounds, h_metric: parsing.Table.hmtx.Metric, v_metric: parsing.Table.vmtx.Metric) [4]hinting.Point {
    const pp1x: i32 = @as(i32, bounds.x_min) - h_metric.left_side_bearing;
    return .{
        .{ .x = pp1x, .y = 0 },
        .{ .x = pp1x + h_metric.advance_width, .y = 0 },
        .{ .x = 0, .y = @as(i32, bounds.y_max) + v_metric.top_side_bearing },
        .{ .x = 0, .y = @as(i32, bounds.y_max) + v_metric.top_side_bearing - v_metric.advance_height },
    };
}

fn scalePhantomToF26Dot6Pixels(phantom_orus: [4]hinting.Point, scale: i32, phase: SubpixelOffset) [4]hinting.Point {
    var cur: [4]hinting.Point = undefined;
    for (phantom_orus, 0..) |p, k| {
        cur[k] = .{ .x = common.ftMulFix(p.x, scale) + phase.x, .y = common.ftMulFix(p.y, scale) + phase.y };
    }
    return cur;
}

/// `TT_Hint_Glyph` rounds only `cur`; `org` keeps the unrounded phantoms.
fn roundPhantoms(phantoms: *[4]hinting.Point) void {
    phantoms[0].x = common.ftPixRound(phantoms[0].x);
    phantoms[1].x = common.ftPixRound(phantoms[1].x);
    phantoms[2].y = common.ftPixRound(phantoms[2].y);
    phantoms[3].y = common.ftPixRound(phantoms[3].y);
}

/// `tt_size_init_bytecode`'s per-size twilight zone. `declared_points` is
/// `maxp.maxTwilightPoints`; `limits.max_twilight_points` always wins over
/// what the (attacker-controlled) font claims.
pub fn allocTwilightZone(state_allocator: Allocator, declared_points: u16, limits: hinting.Limits) Allocator.Error!hinting.Zone {
    const n = @min(declared_points, limits.max_twilight_points);
    const point_bufs = try state_allocator.alloc(hinting.Point, @as(usize, n) * 2);
    errdefer state_allocator.free(point_bufs);
    const tags = try state_allocator.alloc(u8, n);
    return .{ .n_points = n, .n_contours = 0, .cur = point_bufs[0..n], .org = point_bufs[n .. @as(usize, n) * 2], .tags = tags };
}

pub fn freeTwilightZone(state_allocator: Allocator, zone: hinting.Zone) void {
    state_allocator.free(zone.cur.ptr[0 .. zone.cur.len * 2]);
    state_allocator.free(zone.tags);
}

// Every glyph program starts from a zeroed twilight zone, unlike FreeType,
// which only zeroes it once per size before `prep`.
fn runGlyphProgramWithZeroedTwilight(interp: *hinting.Interpreter, code: []const u8, pts: hinting.Zone, twilight: hinting.Zone, is_composite: bool) hinting.Error!void {
    @memset(twilight.cur, .{});
    @memset(twilight.org, .{});
    @memset(twilight.tags, 0);
    try interp.runGlyphProgram(code, pts, twilight, is_composite);
}

/// `FT_GlyphLoader`: every simple glyph appends its hinted points here and
/// composites transform their children's range in place, so a glyph tree
/// ends up as one outline without per-component copies. Contour end points
/// are absolute indices into `points`.
const HintedOutline = struct {
    points: std.ArrayList(hinting.Point) = .empty,
    tags: std.ArrayList(u8) = .empty,
    contours: std.ArrayList(u16) = .empty,

    fn deinit(self: *HintedOutline, scratch_allocator: Allocator) void {
        self.points.deinit(scratch_allocator);
        self.tags.deinit(scratch_allocator);
        self.contours.deinit(scratch_allocator);
    }
};

const max_component_depth = 8;

/// Loads `glyph_id` into `hinted` and returns its hinted phantom points.
fn hintGlyphComponentRek(
    scratch_allocator: Allocator,
    interp: *hinting.Interpreter,
    twilight: hinting.Zone,
    hinted: *HintedOutline,
    glyf_data: []const u8,
    loca_data: []const u8,
    index_to_loc_format: i16,
    hmtx_data: []const u8,
    number_of_h_metrics: u16,
    vertical: VerticalMetrics,
    glyph_id: u16,
    scale: i32,
    phase: SubpixelOffset,
    depth: u32,
) HintError![4]hinting.Point {
    if (depth > max_component_depth) return error.RecursionLimitExceeded;
    const no_phantoms: [4]hinting.Point = .{ .{}, .{}, .{}, .{} };

    const glyph_data = try parsing.Table.glyf.readGlyph(scratch_allocator, glyf_data, loca_data, index_to_loc_format, glyph_id);
    defer parsing.Table.glyf.freeGlyphData(scratch_allocator, glyph_data);
    if (glyph_data == .empty) return no_phantoms;
    if (glyph_data == .simple and glyph_data.simple.points.len == 0) return no_phantoms;

    const bounds = (try parsing.Table.glyf.headerBounds(glyf_data, loca_data, index_to_loc_format, glyph_id)) orelse
        return error.InvalidTableFormat;
    const h_metric = parsing.Table.hmtx.metricForGlyph(hmtx_data, glyph_id, number_of_h_metrics);
    const v_metric = if (vertical.number_of_v_metrics != 0)
        parsing.Table.vmtx.metricForGlyph(vertical.vmtx_data, glyph_id, vertical.number_of_v_metrics)
    else
        parsing.Table.vmtx.Metric{
            .advance_height = @truncate(@abs(@as(i32, vertical.fallback_ascender) - vertical.fallback_descender)),
            .top_side_bearing = @truncate(@as(i32, vertical.fallback_ascender) - bounds.y_max),
        };
    const phantom_orus = phantomOrusPositions(bounds, h_metric, v_metric);
    const phantoms = scalePhantomToF26Dot6Pixels(phantom_orus, scale, phase);

    switch (glyph_data) {
        .empty => unreachable,

        .simple => |outline| {
            const base = hinted.points.items.len;
            const n_real = outline.points.len;
            const n_total = n_real + 4;
            const cur = try hinted.points.addManyAsSlice(scratch_allocator, n_total);
            const tags = try hinted.tags.addManyAsSlice(scratch_allocator, n_total);
            for (outline.points, cur[0..n_real], tags[0..n_real]) |pt, *cur_point, *tag| {
                cur_point.* = .{
                    .x = common.ftMulFix(pt.x, scale) + phase.x,
                    .y = common.ftMulFix(pt.y, scale) + phase.y,
                };
                tag.* = if (pt.on_curve) hinting.on_curve else 0;
            }
            cur[n_real..][0..4].* = phantoms;
            @memset(tags[n_real..], 0);

            // `TT_Hint_Glyph` with `n_ins == 0` leaves the scaled points as they are.
            if (outline.instructions.len == 0) {
                roundPhantoms(cur[n_real..][0..4]);
            } else {
                const org_and_orus = try scratch_allocator.alloc(hinting.Point, n_total * 2);
                defer scratch_allocator.free(org_and_orus);
                const org = org_and_orus[0..n_total];
                const orus = org_and_orus[n_total..];
                @memcpy(org, cur);
                roundPhantoms(cur[n_real..][0..4]);
                for (outline.points, orus[0..n_real]) |pt, *orus_point| orus_point.* = .{ .x = pt.x, .y = pt.y };
                orus[n_real..][0..4].* = phantom_orus;

                try runGlyphProgramWithZeroedTwilight(interp, outline.instructions, .{
                    .n_points = @intCast(n_total),
                    .n_contours = @intCast(outline.end_points_of_contours.len),
                    .cur = cur,
                    .org = org,
                    .orus = orus,
                    .tags = tags,
                    .contours = outline.end_points_of_contours,
                }, twilight, false);
            }

            const hinted_phantoms = cur[n_real..][0..4].*;
            hinted.points.shrinkRetainingCapacity(base + n_real);
            hinted.tags.shrinkRetainingCapacity(base + n_real);
            const contours = try hinted.contours.addManyAsSlice(scratch_allocator, outline.end_points_of_contours.len);
            for (outline.end_points_of_contours, contours) |end_point, *contour| {
                contour.* = std.math.cast(u16, base + end_point) orelse return error.InvalidTableFormat;
            }
            return hinted_phantoms;
        },

        .composite => |composite| {
            const point_base = hinted.points.items.len;
            const contour_base = hinted.contours.items.len;
            var composite_phantoms = phantoms;

            for (composite.components) |c| {
                const child_base = hinted.points.items.len;
                const child_phantoms = try hintGlyphComponentRek(
                    scratch_allocator,
                    interp,
                    twilight,
                    hinted,
                    glyf_data,
                    loca_data,
                    index_to_loc_format,
                    hmtx_data,
                    number_of_h_metrics,
                    vertical,
                    c.glyph_index,
                    scale,
                    phase,
                    depth + 1,
                );
                if (c.use_my_metrics) composite_phantoms = child_phantoms;
                if (hinted.points.items.len == child_base) continue;

                // `TT_Process_Composite_Component`: transform, then offset.
                if (c.has_scale) {
                    const xx: i32 = @intFromFloat(@round(c.xx * 65536.0));
                    const xy: i32 = @intFromFloat(@round(c.xy * 65536.0));
                    const yx: i32 = @intFromFloat(@round(c.yx * 65536.0));
                    const yy: i32 = @intFromFloat(@round(c.yy * 65536.0));
                    for (hinted.points.items[child_base..]) |*p| {
                        // Copy first: a struct literal assigned to `p.*` writes `.x` before `.y` reads it.
                        const q = p.*;
                        p.* = .{
                            .x = common.ftMulFix(q.x, xx) + common.ftMulFix(q.y, xy),
                            .y = common.ftMulFix(q.x, yx) + common.ftMulFix(q.y, yy),
                        };
                    }
                }

                var ox: i32 = 0;
                var oy: i32 = 0;
                if (c.args_are_xy) {
                    const x, const y = parsing.Table.glyf.componentXyOffset(c, c.arg1, c.arg2);
                    ox = common.ftMulFix(@intFromFloat(@round(x)), scale);
                    oy = common.ftMulFix(@intFromFloat(@round(y)), scale);
                    if (c.round_xy_to_grid) {
                        ox = common.ftPixRound(ox);
                        oy = common.ftPixRound(oy);
                    }
                } else {
                    const anchor = c.pointIndices();
                    const k = point_base + anchor[0];
                    const l = child_base + anchor[1];
                    if (k >= child_base or l >= hinted.points.items.len) return error.InvalidTableFormat;
                    ox = hinted.points.items[k].x - hinted.points.items[l].x;
                    oy = hinted.points.items[k].y - hinted.points.items[l].y;
                }
                for (hinted.points.items[child_base..]) |*p| p.* = .{ .x = p.x + ox, .y = p.y + oy };
            }

            const n_real = hinted.points.items.len - point_base;
            if (composite.instructions.len == 0 or n_real == 0) return composite_phantoms;

            const n_total = n_real + 4;
            try hinted.points.appendSlice(scratch_allocator, &composite_phantoms);
            const cur = hinted.points.items[point_base..];

            // `TT_Hint_Glyph`'s undocumented composite special-case:
            // `org`/`orus` are a copy of the already-hinted `cur`; the
            // interpreter reads `orus` at identity scale for composites.
            const org_and_orus = try scratch_allocator.alloc(hinting.Point, n_total * 2);
            defer scratch_allocator.free(org_and_orus);
            const org = org_and_orus[0..n_total];
            const orus = org_and_orus[n_total..];
            @memcpy(org, cur);
            @memcpy(orus, cur);
            roundPhantoms(cur[n_real..][0..4]);
            // Tag edits (FLIPPT and friends) from a composite program don't
            // reach the outline; only the moved points do.
            const zone_tags = try scratch_allocator.alloc(u8, n_total);
            defer scratch_allocator.free(zone_tags);
            for (zone_tags[0..n_real], hinted.tags.items[point_base..]) |*zone_tag, tag| zone_tag.* = tag & ~hinting.touch_both;
            @memset(zone_tags[n_real..], 0);
            const zone_contours = try scratch_allocator.alloc(u16, hinted.contours.items.len - contour_base);
            defer scratch_allocator.free(zone_contours);
            for (hinted.contours.items[contour_base..], zone_contours) |end_point, *zone_contour| {
                zone_contour.* = @intCast(end_point - point_base);
            }

            try runGlyphProgramWithZeroedTwilight(interp, composite.instructions, .{
                .n_points = @intCast(n_total),
                .n_contours = @intCast(zone_contours.len),
                .cur = cur,
                .org = org,
                .orus = orus,
                .tags = zone_tags,
                .contours = zone_contours,
            }, twilight, true);

            const hinted_phantoms = cur[n_real..][0..4].*;
            hinted.points.shrinkRetainingCapacity(point_base + n_real);
            return hinted_phantoms;
        },
    }
}

/// `twilight` is the size's zone from `allocTwilightZone`.
pub fn rasterizeGlyfHinted(
    alloc: Allocator,
    output_allocator: Allocator,
    interp: *hinting.Interpreter,
    twilight: hinting.Zone,
    glyf_data: []const u8,
    loca_data: []const u8,
    index_to_loc_format: i16,
    hmtx_data: []const u8,
    number_of_h_metrics: u16,
    vertical: VerticalMetrics,
    glyph_id: u16,
    phase: SubpixelOffset,
    embolden: i32,
    want_pixels: bool,
    coverage_lut: ?*const [256]u8,
) HintError!Bitmap8bit {
    const scale = interp.scale;
    interp.discardGlyphWrites();

    var hinted: HintedOutline = .{};
    defer hinted.deinit(alloc);
    const phantoms = try hintGlyphComponentRek(
        alloc,
        interp,
        twilight,
        &hinted,
        glyf_data,
        loca_data,
        index_to_loc_format,
        hmtx_data,
        number_of_h_metrics,
        vertical,
        glyph_id,
        scale,
        phase,
        0,
    );
    if (hinted.points.items.len == 0 or hinted.contours.items.len == 0) return .empty;

    const pp1_x = phantoms[0].x;
    const scaled_points = try alloc.alloc(ScaledPoint, hinted.points.items.len);
    defer alloc.free(scaled_points);
    for (hinted.points.items, hinted.tags.items, scaled_points) |p, tag, *scaled_point| {
        scaled_point.* = .{ .p = .{ .x = p.x - pp1_x, .y = p.y }, .on = (tag & hinting.on_curve) != 0 };
    }

    return common.renderScaledPoints(alloc, output_allocator, scaled_points, hinted.contours.items, embolden, want_pixels, coverage_lut, common.maxBitmapDimension(@floatFromInt(interp.cur_ppem)));
}

pub const VerticalOrigin = struct {
    /// Where the vertical pen's y-position sits, in the same pixel space
    /// (origin at the bitmap's top-left, y increases downward from there)
    /// as `Bitmap.top` - place the bitmap at `pen_y - origin_y + bitmap.top`.
    origin_y: i32,
    /// Pixel distance to advance the pen for the next glyph (subtract from
    /// `pen_y`, since vertical text flows top-to-bottom).
    advance_height: i32,
};

pub fn verticalOrigin(bitmap: Bitmap8bit, vertical_metric: parsing.Table.vmtx.Metric, units_per_em: u16, ppem: f32) VerticalOrigin {
    const scale = ppemScale(units_per_em, ppem);
    return .{
        .origin_y = bitmap.top + (common.ftMulFix(vertical_metric.top_side_bearing, scale) >> 6),
        .advance_height = common.ftMulFix(vertical_metric.advance_height, scale) >> 6,
    };
}

pub const BitmapRgba8bit = Bitmap8bit;
pub const RasterizeSbixError = parsing.Font.ParseError || parsing.Table.sbix.GraphicError || parsing.PngDecodeError || Allocator.Error;

pub const SbixFallbackOutline = struct {
    glyf_data: []const u8,
    loca_data: []const u8,
    index_to_loc_format: i16,
    hmtx_data: []const u8,
    number_of_h_metrics: u16,
    units_per_em: u16,
};

const RgbaVector = @Vector(4, f32);

fn premultipliedPixel(pixel: *const [4]u8) RgbaVector {
    const channels: RgbaVector = @floatFromInt(@as(@Vector(4, u8), pixel.*));
    return channels * RgbaVector{ channels[3], channels[3], channels[3], 1 };
}

/// Bilinear-resamples a straight-alpha RGBA8 image to `new_width`x`new_height`, allocated
/// with `alloc` (the caller frees `src` and owns the result). Interpolates premultiplied
/// like Skia, so the color of transparent pixels doesn't bleed into edges.
pub fn resizeImageBilinear(alloc: Allocator, src: parsing.png.Image, new_width: u32, new_height: u32) Allocator.Error!parsing.png.Image {
    if (new_width == 0 or new_height == 0 or src.width == 0 or src.height == 0) {
        return .{ .width = 0, .height = 0, .pixels = try alloc.alloc(u8, 0) };
    }
    const pixels = try alloc.alloc(u8, @as(usize, new_width) * new_height * 4);
    errdefer alloc.free(pixels);
    const src_w_f: f32 = @floatFromInt(src.width);
    const src_h_f: f32 = @floatFromInt(src.height);
    const dst_w_f: f32 = @floatFromInt(new_width);
    const dst_h_f: f32 = @floatFromInt(new_height);
    const src_w_max: i32 = @as(i32, @intCast(src.width)) - 1;
    const src_h_max: i32 = @as(i32, @intCast(src.height)) - 1;

    const Column = struct { x0: usize, x1: usize, wx: f32 };
    const columns = try alloc.alloc(Column, new_width);
    defer alloc.free(columns);
    for (columns, 0..) |*column, dx| {
        const sx_f = (@as(f32, @floatFromInt(dx)) + 0.5) * src_w_f / dst_w_f - 0.5;
        const sx0f = @floor(sx_f);
        column.* = .{
            .x0 = @intCast(std.math.clamp(@as(i32, @intFromFloat(sx0f)), 0, src_w_max)),
            .x1 = @intCast(std.math.clamp(@as(i32, @intFromFloat(sx0f)) + 1, 0, src_w_max)),
            .wx = sx_f - sx0f,
        };
    }

    const zero: RgbaVector = @splat(0);
    const one: RgbaVector = @splat(1);
    const max: RgbaVector = @splat(255);
    var dy: u32 = 0;
    while (dy < new_height) : (dy += 1) {
        const sy_f = (@as(f32, @floatFromInt(dy)) + 0.5) * src_h_f / dst_h_f - 0.5;
        const sy0f = @floor(sy_f);
        const wy: RgbaVector = @splat(sy_f - sy0f);
        const sy0: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(sy0f)), 0, src_h_max));
        const sy1: usize = @intCast(std.math.clamp(@as(i32, @intFromFloat(sy0f)) + 1, 0, src_h_max));
        const row0 = src.pixels[sy0 * src.width * 4 ..];
        const row1 = src.pixels[sy1 * src.width * 4 ..];
        const out_row = pixels[@as(usize, dy) * new_width * 4 ..];

        for (columns, 0..) |column, dx| {
            const wx: RgbaVector = @splat(column.wx);
            const top = premultipliedPixel(row0[column.x0 * 4 ..][0..4]) * (one - wx) + premultipliedPixel(row0[column.x1 * 4 ..][0..4]) * wx;
            const bottom = premultipliedPixel(row1[column.x0 * 4 ..][0..4]) * (one - wx) + premultipliedPixel(row1[column.x1 * 4 ..][0..4]) * wx;
            const mixed = top * (one - wy) + bottom * wy;
            const alpha = mixed[3];
            const straight = if (alpha > 0) mixed / RgbaVector{ alpha, alpha, alpha, 1 } else zero;
            const rounded = @round(@min(@max(straight, zero), max));
            out_row[dx * 4 ..][0..4].* = @as(@Vector(4, u8), @intFromFloat(rounded));
        }
    }
    return .{ .width = new_width, .height = new_height, .pixels = pixels };
}

/// `scratch_alloc` backs temp buffers freed before this returns; `alloc`
/// backs the returned pixels (exactly `width * rows * 4` bytes), owned by
/// the caller.
pub fn rasterizeSbix(
    scratch_alloc: Allocator,
    alloc: Allocator,
    sbix_data: []const u8,
    ppem: u16,
    glyph_id: u16,
    fallback_outline: ?SbixFallbackOutline,
) RasterizeSbixError!?BitmapRgba8bit {
    const strike = try parsing.Table.sbix.findStrike(sbix_data, ppem) orelse return null;
    var decoded = try parsing.Table.sbix.decodeGlyph(scratch_alloc, alloc, sbix_data, strike, glyph_id) orelse return null;
    errdefer decoded.image.deinit(alloc);

    const box = try sbixBox(strike.ppem, ppem, .{
        .width = decoded.image.width,
        .height = decoded.image.height,
        .origin_offset_x = decoded.origin_offset_x,
        .origin_offset_y = decoded.origin_offset_y,
    }, glyph_id, fallback_outline) orelse {
        decoded.image.deinit(alloc);
        return null;
    };

    if (box.width != decoded.image.width or box.rows != decoded.image.height) {
        const resized = try resizeImageBilinear(alloc, decoded.image, box.width, box.rows);
        decoded.image.deinit(alloc);
        decoded.image = resized;
    }
    return .{ .width = box.width, .rows = box.rows, .left = box.left, .top = box.top, .pixels_row_major = decoded.image.pixels };
}

/// `rasterizeSbix`'s box without decoding the PNG; `pixels_row_major` is empty.
pub fn sbixBounds(sbix_data: []const u8, ppem: u16, glyph_id: u16, fallback_outline: ?SbixFallbackOutline) RasterizeSbixError!?BitmapRgba8bit {
    const strike = try parsing.Table.sbix.findStrike(sbix_data, ppem) orelse return null;
    const dimensions = try parsing.Table.sbix.glyphDimensions(sbix_data, strike, glyph_id) orelse return null;
    const box = try sbixBox(strike.ppem, ppem, dimensions, glyph_id, fallback_outline) orelse return null;
    return .{ .width = box.width, .rows = box.rows, .left = box.left, .top = box.top, .pixels_row_major = Bitmap8bit.empty.pixels_row_major };
}

fn sbixBox(
    strike_ppem: u16,
    ppem: u16,
    dimensions: parsing.Table.sbix.Dimensions,
    glyph_id: u16,
    fallback_outline: ?SbixFallbackOutline,
) parsing.Font.ParseError!?struct { width: u32, rows: u32, left: i32, top: i32 } {
    var width = dimensions.width;
    var rows = dimensions.height;
    var origin_offset_x = dimensions.origin_offset_x;
    var origin_offset_y = dimensions.origin_offset_y;

    // sbix only embeds a handful of fixed-size strikes; scale the nearest
    // one (picked by findStrike) to the requested ppem.
    if (strike_ppem != ppem) {
        const scale: f32 = @as(f32, @floatFromInt(ppem)) / @as(f32, @floatFromInt(strike_ppem));
        width = @intFromFloat(@round(@as(f32, @floatFromInt(width)) * scale));
        rows = @intFromFloat(@round(@as(f32, @floatFromInt(rows)) * scale));
        // A tiny strike ppem makes the upscale font-controlled.
        const max_dimension = common.maxBitmapDimension(@floatFromInt(ppem));
        if (width > max_dimension or rows > max_dimension or rgbaOverAreaCap(width, rows)) return null;
        origin_offset_x = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(origin_offset_x)) * scale), std.math.minInt(i16), std.math.maxInt(i16)));
        origin_offset_y = @intFromFloat(std.math.clamp(@round(@as(f32, @floatFromInt(origin_offset_y)) * scale), std.math.minInt(i16), std.math.maxInt(i16)));
    }

    var left: i32 = origin_offset_x;
    var top: i32 = @as(i32, origin_offset_y) + @as(i32, @intCast(rows));

    if (fallback_outline) |fo| {
        const header = try parsing.Table.glyf.headerBounds(fo.glyf_data, fo.loca_data, fo.index_to_loc_format, glyph_id);
        if (header) |h| {
            if (h.number_of_contours > 0) {
                const scale = common.ftDivFix(@as(i32, ppem) * 64, fo.units_per_em);
                const lsb = parsing.Table.hmtx.metricForGlyph(fo.hmtx_data, glyph_id, fo.number_of_h_metrics).left_side_bearing;
                left += common.ftMulFix(lsb, scale) >> 6;
                top += common.ftMulFix(h.y_min, scale) >> 6;
            }
        }
    }
    return .{ .width = width, .rows = rows, .left = left, .top = top };
}

pub const RasterizeCbdtError = parsing.Font.ParseError || parsing.Table.CBLC.GraphicError || parsing.PngDecodeError || Allocator.Error;

/// `scratch_alloc` backs temp buffers freed before this returns; `alloc`
/// backs the returned pixels (exactly `width * rows * 4` bytes), owned by
/// the caller.
pub fn rasterizeCbdt(
    scratch_alloc: Allocator,
    alloc: Allocator,
    cblc_data: []const u8,
    cbdt_data: []const u8,
    ppem: u16,
    glyph_id: u16,
) RasterizeCbdtError!?BitmapRgba8bit {
    const strike = try parsing.Table.CBLC.findStrike(cblc_data, ppem) orelse return null;
    var decoded = try parsing.Table.CBLC.decodeGlyph(scratch_alloc, alloc, cblc_data, cbdt_data, strike, glyph_id) orelse return null;
    errdefer decoded.image.deinit(alloc);

    const box = cbdtBox(strike.ppem(), ppem, .{
        .width = decoded.image.width,
        .height = decoded.image.height,
        .hori_bearing_x = decoded.hori_bearing_x,
        .hori_bearing_y = decoded.hori_bearing_y,
    }) orelse {
        decoded.image.deinit(alloc);
        return null;
    };
    if (box.width != decoded.image.width or box.rows != decoded.image.height) {
        const resized = try resizeImageBilinear(alloc, decoded.image, box.width, box.rows);
        decoded.image.deinit(alloc);
        decoded.image = resized;
    }
    return .{ .width = box.width, .rows = box.rows, .left = box.left, .top = box.top, .pixels_row_major = decoded.image.pixels };
}

// RGBA takes four bytes a pixel, so the outline area cap is quartered to keep the same byte bound.
fn rgbaOverAreaCap(width: u32, rows: u32) bool {
    return @as(i64, width) * rows > common.max_bitmap_pixels / 4;
}

// Scales the chosen strike's bitmap box to `ppem`, as `sbixBox` does.
fn cbdtBox(strike_ppem: u16, ppem: u16, dimensions: parsing.Table.CBLC.Dimensions) ?struct { width: u32, rows: u32, left: i32, top: i32 } {
    if (strike_ppem == ppem or strike_ppem == 0) {
        return .{ .width = dimensions.width, .rows = dimensions.height, .left = dimensions.hori_bearing_x, .top = dimensions.hori_bearing_y };
    }
    const scale: f32 = @as(f32, @floatFromInt(ppem)) / @as(f32, @floatFromInt(strike_ppem));
    const width: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(dimensions.width)) * scale));
    const rows: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(dimensions.height)) * scale));
    // A tiny strike ppem makes the upscale font-controlled.
    const max_dimension = common.maxBitmapDimension(@floatFromInt(ppem));
    if (width > max_dimension or rows > max_dimension or rgbaOverAreaCap(width, rows)) return null;
    return .{
        .width = width,
        .rows = rows,
        .left = @intFromFloat(@round(@as(f32, @floatFromInt(dimensions.hori_bearing_x)) * scale)),
        .top = @intFromFloat(@round(@as(f32, @floatFromInt(dimensions.hori_bearing_y)) * scale)),
    };
}

/// `rasterizeCbdt`'s box without decoding the PNG; `pixels_row_major` is empty.
pub fn cbdtBounds(cblc_data: []const u8, cbdt_data: []const u8, ppem: u16, glyph_id: u16) RasterizeCbdtError!?BitmapRgba8bit {
    const strike = try parsing.Table.CBLC.findStrike(cblc_data, ppem) orelse return null;
    const dimensions = try parsing.Table.CBLC.glyphDimensions(cblc_data, cbdt_data, strike, glyph_id) orelse return null;
    const box = cbdtBox(strike.ppem(), ppem, dimensions) orelse return null;
    return .{ .width = box.width, .rows = box.rows, .left = box.left, .top = box.top, .pixels_row_major = Bitmap8bit.empty.pixels_row_major };
}

pub const OutlineSource = union(enum) {
    glyf: struct { glyf_data: []const u8, loca_data: []const u8, index_to_loc_format: i16, variation: ?GlyfVariation = null },
    cff: struct { cff_data: []const u8 },
    cff2: struct { cff2_data: []const u8, normalized_coords: []const f32 = &.{} },

    /// `glyf.outlineVaried`'s inputs, for a non-default instance.
    pub const GlyfVariation = struct {
        hmtx_data: []const u8,
        number_of_h_metrics: u16,
        gvar_header: parsing.Table.gvar.Header,
        gvar_data: []const u8,
        normalized_coords: []const f32,
    };
};

pub const RasterizeColrError = parsing.Font.ParseError || RasterizeError;

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    pub fn fromCpal(c: parsing.Table.CPAL.Color) Rgba {
        return .{ .r = c.red, .g = c.green, .b = c.blue, .a = c.alpha };
    }
};

pub const GradientPoint = struct { x: f64, y: f64 };

pub const GradientStop = struct { offset: f64, color: Rgba, alpha: f32 };

pub const GradientGeometry = union(enum) {
    linear: struct { p0: GradientPoint, p1: GradientPoint, p2: GradientPoint },
    radial: struct { c0: GradientPoint, r0: f64, c1: GradientPoint, r1: f64 },
    sweep: struct { center: GradientPoint, start_deg: f64, end_deg: f64 },
};

pub const CoverageMaskFillSource = union(enum) {
    solid: struct { color: Rgba, alpha: f32 },
    /// `inverse` maps device pixels (bitmap-local, `.left`/`.top`-relative
    /// coordinates as documented on `Bitmap`) back into the space `geometry`
    /// is expressed in — pass `Affine{}` (identity) to give `geometry` in
    /// device-pixel space directly.
    gradient: struct { geometry: GradientGeometry, extend: u8, stops: []const GradientStop, inverse: Affine },
    /// A fully pre-composited RGBA8 source (`PaintComposite`'s rendered
    /// sub-graph result) — the owning `DrawOp.bitmap` is an all-255 mask
    /// the same size as `rgba`, so the shared per-pixel loop in
    /// `compositeOpsToCanvas` reads color straight from `rgba` instead of
    /// resolving a solid/gradient.
    image: struct { rgba: []const u8 },
    /// A tileable RGBA8 source sampled through `inverse` the same way
    /// `gradient` is, but indexed into a `width` x `height` pixel grid
    /// (row-major, straight alpha) instead of evaluated along a color
    /// line — `extend` reuses the gradient pad(0)/repeat(1)/reflect(2)
    /// convention, applied independently to both axes. Not a COLRv1 paint
    /// format; for callers building their own `Paint` (e.g.
    /// `fillMaskedOutline`) that want a raster pattern fill.
    pattern: struct { rgba: []const u8, width: u32, height: u32, extend: u8, inverse: Affine },

    pub fn free(paint: CoverageMaskFillSource, alloc: Allocator) void {
        switch (paint) {
            .gradient => |g| alloc.free(g.stops),
            .image => |im| alloc.free(im.rgba),
            .pattern => |p| alloc.free(p.rgba),
            .solid => {},
        }
    }
};

pub fn recolorCoverageMask(
    alloc: Allocator,
    mask: Bitmap8bit,
    paint: CoverageMaskFillSource,
    coverage_contrast: CoverageContrast,
) RasterizeColrError!BitmapRgba8bit {
    return common.compositeOpsToCanvas(alloc, &.{.{ .bitmap = mask, .paint = paint }}, coverage_contrast, null);
}

pub fn freeOps(alloc: Allocator, ops: []const DrawOp) void {
    for (ops) |op| {
        op.bitmap.deinit(alloc);
        op.paint.free(alloc);
    }
}

pub const RasterizeColrOptions = struct {
    palette_index: u16 = 0,
    foreground_color: Rgba = .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    coverage_contrast: CoverageContrast = .{},
    /// For the Var* paint formats; the outlines vary through `source`.
    normalized_coords: []const f32 = &.{},
    /// Returns the box with empty pixels, skipping the composite.
    bounds_only: bool = false,
};

/// Returns `null` if `glyph_id` isn't a color glyph in this `COLR` table.
/// `scratch_allocator` backs the per-layer paint ops (freed before this
/// returns); `output_allocator` backs the returned pixels (exactly
/// `width * rows * 4` bytes), owned by the caller.
pub fn rasterizeColr(
    scratch_allocator: Allocator,
    output_allocator: Allocator,
    colr_data: []const u8,
    cpal_data: []const u8,
    source: OutlineSource,
    units_per_em: u16,
    ppem: f32,
    glyph_id: u16,
    options: RasterizeColrOptions,
) RasterizeColrError!?BitmapRgba8bit {
    var coverage_contrast = options.coverage_contrast;
    coverage_contrast.ppem = ppem;

    var walker: ColrWalker = .{
        .scratch_allocator = scratch_allocator,
        .colr_data = colr_data,
        .cpal_data = cpal_data,
        .palette_index = options.palette_index,
        .foreground_color = options.foreground_color,
        .source = source,
        .normalized_coords = options.normalized_coords,
        .coverage_contrast = coverage_contrast,
        // Generous for real layers (background rects, glyphs without a
        // ClipBox), small enough that per-layer canvases stay bounded.
        .max_extent_px = colrMaxExtentPx(ppem),
    };
    defer walker.deinit();

    const pixel_scale = @as(f64, ppem) / @as(f64, @floatFromInt(units_per_em));
    const root_matrix = Affine.scale(pixel_scale, pixel_scale);

    var clip: ?common.PixelRect = null;
    if (try parsing.Table.COLR.baseGlyphPaintOffset(colr_data, glyph_id)) |paint_offset| {
        clip = colrClipRect(colr_data, units_per_em, ppem, glyph_id, options.normalized_coords);
        try walker.walkPaint(try parsing.Table.COLR.paintAt(colr_data, paint_offset), root_matrix, 0);
    } else if (try parsing.Table.COLR.baseGlyphV0(colr_data, glyph_id)) |base| {
        var i: u16 = 0;
        while (i < base.num_layers) : (i += 1) {
            const layer = try parsing.Table.COLR.layerV0At(colr_data, base.first_layer_index, i);
            const resolved = try walker.resolvedColor(layer.palette_index, 1);
            try walker.drawGlyph(layer.glyph_id, root_matrix, .{ .solid = .{ .color = resolved.color, .alpha = resolved.alpha } });
        }
    } else {
        return null;
    }

    if (options.bounds_only) {
        const rect = try common.opsCanvas(walker.ops.items, clip) orelse return .{ .width = 0, .rows = 0, .left = 0, .top = 0, .pixels_row_major = Bitmap8bit.empty.pixels_row_major };
        return .{ .width = @intCast(rect.right - rect.left), .rows = @intCast(rect.top - rect.bottom), .left = rect.left, .top = rect.top, .pixels_row_major = Bitmap8bit.empty.pixels_row_major };
    }
    return try common.compositeOpsToCanvas(output_allocator, walker.ops.items, walker.coverage_contrast, clip);
}

fn colrMaxExtentPx(ppem: f32) f64 {
    return @min(1 << 14, 8 * @as(f64, ppem) + 64);
}

/// Skia's COLRv1 path: a base glyph's ClipBox, rounded out, is both its
/// bounds and the clip its paint graph draws through.
fn colrClipRect(colr_data: []const u8, units_per_em: u16, ppem: f32, glyph_id: u16, normalized_coords: []const f32) ?common.PixelRect {
    const box = parsing.Table.COLR.clipBox(colr_data, glyph_id, normalized_coords) orelse return null;
    const pixel_scale = @as(f64, ppem) / @as(f64, @floatFromInt(units_per_em));
    // The font controls the box; clamp like the walker clamps layer geometry.
    const extent = colrMaxExtentPx(ppem);
    const left: i32 = @intFromFloat(std.math.clamp(@floor(box.x_min * pixel_scale), -extent, extent));
    const right: i32 = @intFromFloat(std.math.clamp(@ceil(box.x_max * pixel_scale), -extent, extent));
    const bottom: i32 = @intFromFloat(std.math.clamp(@floor(box.y_min * pixel_scale), -extent, extent));
    const top: i32 = @intFromFloat(std.math.clamp(@ceil(box.y_max * pixel_scale), -extent, extent));
    if (right <= left or top <= bottom) return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    return .{ .left = left, .top = top, .right = right, .bottom = bottom };
}

/// `rasterizeColr`'s box for a COLRv1 glyph with a ClipBox, without walking
/// its paint graph; null when `rasterizeColr` would have to render to know.
/// `pixels_row_major` is empty.
pub fn colrClipBounds(colr_data: []const u8, units_per_em: u16, ppem: f32, glyph_id: u16, normalized_coords: []const f32) parsing.Font.ParseError!?BitmapRgba8bit {
    if (try parsing.Table.COLR.baseGlyphPaintOffset(colr_data, glyph_id) == null) return null;
    const rect = colrClipRect(colr_data, units_per_em, ppem, glyph_id, normalized_coords) orelse return null;
    return .{ .width = @intCast(rect.right - rect.left), .rows = @intCast(rect.top - rect.bottom), .left = rect.left, .top = rect.top, .pixels_row_major = Bitmap8bit.empty.pixels_row_major };
}
