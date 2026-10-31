// Derived from HarfBuzz (Old MIT); see THIRD_PARTY_LICENSES.
//! hb-ot-shape-fallback.cc's mark positioning, for fonts without GPOS, plus
//! hb_synthesize_glyph_classes for fonts without GDEF glyph classes.
//! Extents cover glyf and CFF only: hb's sbix, CBDT and COLR extents aren't ported.

const std = @import("std");
const parsing = @import("../parsing.zig");
const unicode = @import("../unicode.zig");
const common = @import("common.zig");
const apply_mod = @import("apply.zig");
const HorizontalMetrics = apply_mod.HorizontalMetrics;
const Buffer = common.Buffer;
const Direction = common.Direction;
const GlyphInfo = common.GlyphInfo;

const attached_below_left = 200;
const attached_below = 202;
const attached_above = 214;
const attached_above_right = 216;
const below_left = 218;
const below = 220;
const below_right = 222;
const above_left = 228;
const above = 230;
const above_right = 232;
const double_below = 233;
const double_above = 234;

/// Text and font bytes are attacker-controlled and every mark moves the running
/// extents by up to 2^17: this cap keeps the i32 arithmetic in range.
const max_positioned_marks = 4096;
const max_extents_coordinate = 32767;

/// Runs while `codepoint` still holds Unicode: glyphs keep these props through GSUB.
pub fn prepare(buffer: *Buffer, recategorize_marks: bool) void {
    for (buffer.info.items) |*info| {
        const codepoint: u21 = @intCast(info.codepoint);
        if (!info.fallback.props_pinned) {
            pinProps(info, codepoint);
            info.fallback.props_pinned = false;
            if (info.fallback.unicode_mark) info.fallback_ccc = common.combiningClassOf(info);
        }
        if (recategorize_marks and info.fallback.nonspacing_mark) info.fallback_ccc = recategorize(codepoint, info.fallback_ccc);
    }
}

/// hb reads unicode props before preprocessing, so a glyph whose `codepoint`
/// is about to stop reflecting them keeps those of `props_codepoint`.
pub fn pinProps(info: *GlyphInfo, props_codepoint: u21) void {
    const nonspacing = unicode.isNonspacingMark(props_codepoint);
    const mark = unicode.isUnicodeMark(props_codepoint);
    info.fallback = .{
        .class = if (nonspacing and !unicode.isDefaultIgnorable(props_codepoint)) 3 else 1,
        .unicode_mark = mark,
        .nonspacing_mark = nonspacing,
        .props_pinned = true,
    };
    info.fallback_ccc = if (mark) unicode.modifiedCombiningClass(props_codepoint) else 0;
}

/// hb's _hb_glyph_info_set_variation_selector and set_aat_deleted: general category Format.
pub fn pinFormatProps(info: *GlyphInfo) void {
    pinProps(info, 0x00AD);
}

/// hb's recategorize_combining_class, over hb's modified class numbers.
fn recategorize(codepoint: u21, modified_class: u8) u8 {
    var class = modified_class;
    if (class >= 200) return class;
    if (codepoint & ~@as(u21, 0xFF) == 0x0E00) {
        if (class == 0) {
            switch (codepoint) {
                0x0E31, 0x0E34, 0x0E35, 0x0E36, 0x0E37, 0x0E47, 0x0E4C, 0x0E4D, 0x0E4E => class = above_right,
                0x0EB1, 0x0EB4, 0x0EB5, 0x0EB6, 0x0EB7, 0x0EBB, 0x0ECC, 0x0ECD => class = above,
                0x0EBC => class = below,
                else => {},
            }
        } else if (codepoint == 0x0E3A) class = below_right;
    }
    return switch (class) {
        // Hebrew: sheva through qubuts and meteg; moved Arabic marks read 22 and 26 here too.
        15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25 => below,
        13 => attached_above,
        10 => above_right,
        11, 14 => above_left,
        26 => above,
        // Arabic and Syriac.
        27, 28, 29, 31, 32, 34, 35, 36 => above,
        30, 33 => below,
        // Thai, Lao, Tibetan.
        3 => below_right,
        107 => above_right,
        118 => below,
        122 => above,
        129, 131 => below,
        132 => above,
        else => class,
    };
}

const Extents = struct { x_bearing: i32, y_bearing: i32, width: i32, height: i32 };

const Context = struct {
    allocator: std.mem.Allocator,
    font: parsing.Font,
    metrics: *const HorizontalMetrics,
    gdef: apply_mod.Gdef,
    normalized_coords: []const f32,
    direction: Direction,
    /// hb reads plan->props.direction for ligature components, the buffer's elsewhere.
    target_direction: Direction,
    adjust_offsets_when_zeroing: bool,
    y_gap: i32,

    fn glyphExtents(self: Context, glyph: u32) error{OutOfMemory}!?Extents {
        const glyph_id: u16 = @intCast(glyph & 0xFFFF);
        if (self.font.tableData("glyf".*)) |glyf| if (self.font.tableData("loca".*)) |loca| {
            if (try self.glyfExtents(glyf, loca, glyph_id)) |extents| return extents;
        };
        if (self.font.tableData("CFF2".*)) |cff2| {
            const bounds = parsing.Table.cff2.glyphBounds(self.allocator, cff2, glyph_id, self.normalized_coords) catch |err| return outOfMemoryOrNull(err);
            return boxExtents(bounds.x_min, bounds.y_min, bounds.x_max, bounds.y_max);
        }
        if (self.font.tableData("CFF ".*)) |cff| {
            const bounds = parsing.Table.cff.glyphBounds(self.allocator, cff, glyph_id) catch |err| return outOfMemoryOrNull(err);
            return boxExtents(bounds.x_min, bounds.y_min, bounds.x_max, bounds.y_max);
        }
        return null;
    }

    fn glyfExtents(self: Context, glyf: []const u8, loca: []const u8, glyph_id: u16) error{OutOfMemory}!?Extents {
        const glyf_table = parsing.Table.glyf;
        const head_data = self.font.tableData("head".*) orelse return null;
        const loc_format = (parsing.Table.head.parse(head_data) catch return null).index_to_loc_format;
        if (self.normalized_coords.len == 0) {
            const header = (glyf_table.headerBounds(glyf, loca, loc_format, glyph_id) catch return null) orelse return .{ .x_bearing = 0, .y_bearing = 0, .width = 0, .height = 0 };
            if (header.number_of_contours == 0) return .{ .x_bearing = 0, .y_bearing = 0, .width = 0, .height = 0 };
            // hb's "undocumented rasterizer behavior": xMin reads as the hmtx lsb.
            const metric = parsing.Table.hmtx.metricForGlyph(self.metrics.hmtx, glyph_id, self.metrics.number_of_h_metrics);
            return .{
                .x_bearing = metric.left_side_bearing,
                .y_bearing = @max(header.y_min, header.y_max),
                .width = @as(i32, @max(header.x_min, header.x_max)) - @min(header.x_min, header.x_max),
                .height = @as(i32, @min(header.y_min, header.y_max)) - @max(header.y_min, header.y_max),
            };
        }
        const gvar_data = self.font.tableData("gvar".*) orelse &[_]u8{};
        if (gvar_data.len == 0) {
            const outline = glyf_table.outline(self.allocator, glyf, loca, loc_format, glyph_id) catch |err| return outOfMemoryOrNull(err);
            defer self.allocator.free(outline.points);
            defer self.allocator.free(outline.end_points_of_contours);
            if (outline.points.len == 0) return .{ .x_bearing = 0, .y_bearing = 0, .width = 0, .height = 0 };
            var x_min: i32 = std.math.maxInt(i32);
            var y_min: i32 = std.math.maxInt(i32);
            var x_max: i32 = std.math.minInt(i32);
            var y_max: i32 = std.math.minInt(i32);
            for (outline.points) |point| {
                x_min = @min(x_min, point.x);
                y_min = @min(y_min, point.y);
                x_max = @max(x_max, point.x);
                y_max = @max(y_max, point.y);
            }
            if (x_min >= x_max or y_min >= y_max) return .{ .x_bearing = 0, .y_bearing = 0, .width = 0, .height = 0 };
            return .{ .x_bearing = x_min, .y_bearing = y_max, .width = x_max - x_min, .height = y_min - y_max };
        }
        const gvar_header = parsing.Table.gvar.parseHeader(gvar_data) catch return null;
        const bounds = glyf_table.boundsVaried(self.allocator, glyf, loca, loc_format, self.metrics.hmtx, self.metrics.number_of_h_metrics, gvar_header, gvar_data, glyph_id, self.normalized_coords) catch |err| return outOfMemoryOrNull(err);
        // hb's contour_bounds_t.
        if (bounds.x_min >= bounds.x_max or bounds.y_min >= bounds.y_max) return .{ .x_bearing = 0, .y_bearing = 0, .width = 0, .height = 0 };
        // hb's roundf is floor(x + 0.5): -69.5 goes to -69.
        const x_bearing = @floor(bounds.x_min + 0.5);
        const y_bearing = @floor(bounds.y_max + 0.5);
        return .{
            .x_bearing = clampedExtent(x_bearing),
            .y_bearing = clampedExtent(y_bearing),
            .width = clampedExtent(@floor(bounds.x_max - x_bearing + 0.5)),
            .height = clampedExtent(@floor(bounds.y_min - y_bearing + 0.5)),
        };
    }
};

fn clampedExtent(value: f64) i32 {
    return @intFromFloat(std.math.clamp(value, -max_extents_coordinate, max_extents_coordinate));
}

fn outOfMemoryOrNull(err: anyerror) error{OutOfMemory}!?Extents {
    return if (err == error.OutOfMemory) error.OutOfMemory else null;
}

fn boxExtents(raw_x_min: i32, raw_y_min: i32, raw_x_max: i32, raw_y_max: i32) Extents {
    const x_min = std.math.clamp(raw_x_min, -max_extents_coordinate, max_extents_coordinate);
    const y_min = std.math.clamp(raw_y_min, -max_extents_coordinate, max_extents_coordinate);
    const x_max = std.math.clamp(raw_x_max, -max_extents_coordinate, max_extents_coordinate);
    const y_max = std.math.clamp(raw_y_max, -max_extents_coordinate, max_extents_coordinate);
    var extents: Extents = .{ .x_bearing = 0, .y_bearing = 0, .width = 0, .height = 0 };
    if (x_min < x_max) {
        extents.x_bearing = x_min;
        extents.width = x_max - x_min;
    }
    if (y_min < y_max) {
        extents.y_bearing = y_max;
        extents.height = y_min - y_max;
    }
    return extents;
}

fn isForward(direction: Direction) bool {
    return direction == .left_to_right or direction == .top_to_bottom;
}

fn zeroMarkAdvances(context: Context, buffer: *Buffer, start: usize, end: usize) void {
    for (buffer.info.items[start..end], buffer.pos.items[start..end]) |info, *pos| {
        if (!info.fallback.nonspacing_mark) continue;
        if (context.adjust_offsets_when_zeroing) {
            pos.x_offset -= pos.x_advance;
            pos.y_offset -= pos.y_advance;
        }
        pos.x_advance = 0;
        pos.y_advance = 0;
    }
}

fn positionMark(context: Context, buffer: *Buffer, base_extents: *Extents, index: usize, class: u8) error{OutOfMemory}!void {
    const mark_extents = (try context.glyphExtents(buffer.info.items[index].codepoint)) orelse return;
    const y_gap = context.y_gap;
    const pos = &buffer.pos.items[index];
    pos.x_offset = 0;
    pos.y_offset = 0;

    const centered = base_extents.x_bearing + @divTrunc(base_extents.width - mark_extents.width, 2) - mark_extents.x_bearing;
    pos.x_offset += switch (class) {
        double_below, double_above => switch (context.direction) {
            .left_to_right => base_extents.x_bearing + base_extents.width - @divTrunc(mark_extents.width, 2) - mark_extents.x_bearing,
            .right_to_left => base_extents.x_bearing - @divTrunc(mark_extents.width, 2) - mark_extents.x_bearing,
            else => centered,
        },
        attached_below_left, below_left, above_left => base_extents.x_bearing - mark_extents.x_bearing,
        attached_above_right, below_right, above_right => base_extents.x_bearing + base_extents.width - mark_extents.width - mark_extents.x_bearing,
        else => centered,
    };

    switch (class) {
        double_below, below_left, below, below_right, attached_below_left, attached_below => {
            if (class != attached_below_left and class != attached_below) base_extents.height -= y_gap;
            pos.y_offset = base_extents.y_bearing + base_extents.height - mark_extents.y_bearing;
            // Never shift up "below" marks.
            if ((y_gap > 0) == (pos.y_offset > 0)) {
                base_extents.height -= pos.y_offset;
                pos.y_offset = 0;
            }
            base_extents.height += mark_extents.height;
        },
        double_above, above_left, above, above_right, attached_above, attached_above_right => {
            if (class != attached_above and class != attached_above_right) {
                base_extents.y_bearing += y_gap;
                base_extents.height -= y_gap;
            }
            pos.y_offset = base_extents.y_bearing - (mark_extents.y_bearing + mark_extents.height);
            // Don't shift down "above" marks too much.
            if ((y_gap > 0) != (pos.y_offset > 0)) {
                const correction = @divTrunc(-pos.y_offset, 2);
                base_extents.y_bearing += correction;
                base_extents.height -= correction;
                pos.y_offset += correction;
            }
            base_extents.y_bearing -= mark_extents.height;
            base_extents.height += mark_extents.height;
        },
        else => {},
    }
}

fn positionAroundBase(context: Context, buffer: *Buffer, base: usize, end: usize) error{OutOfMemory}!void {
    buffer.unsafeToBreak(base, end);
    const infos = buffer.info.items;
    var base_extents = (try context.glyphExtents(infos[base].codepoint)) orelse {
        zeroMarkAdvances(context, buffer, base + 1, end);
        return;
    };
    base_extents.y_bearing += buffer.pos.items[base].y_offset;
    // hb: the horizontal advance also works for zero-ink glyphs.
    base_extents.x_bearing = 0;
    base_extents.width = context.metrics.advance(infos[base].codepoint);

    const lig_id = infos[base].lig_id;
    const num_lig_components: i32 = apply_mod.ligNumComps(context.gdef, &infos[base]);
    const forward = isForward(context.direction);
    var x_offset: i32 = 0;
    var y_offset: i32 = 0;
    if (forward) {
        x_offset -= buffer.pos.items[base].x_advance;
        y_offset -= buffer.pos.items[base].y_advance;
    }

    var component_extents = base_extents;
    var last_lig_component: i32 = -1;
    var last_class: u32 = 255;
    var cluster_extents = base_extents;
    for (base + 1..end) |i| {
        const class = infos[i].fallback_ccc;
        if (class == 0) {
            const sign: i32 = if (forward) -1 else 1;
            x_offset += sign * buffer.pos.items[i].x_advance;
            y_offset += sign * buffer.pos.items[i].y_advance;
            continue;
        }
        if (num_lig_components > 1) {
            var this_component: i32 = @as(i32, infos[i].lig_comp) - 1;
            if (lig_id == 0 or lig_id != infos[i].lig_id or this_component >= num_lig_components) this_component = num_lig_components - 1;
            if (last_lig_component != this_component) {
                last_lig_component = this_component;
                last_class = 255;
                component_extents = base_extents;
                const steps = if (context.target_direction == .right_to_left) num_lig_components - 1 - this_component else this_component;
                component_extents.x_bearing += @divTrunc(steps * component_extents.width, num_lig_components);
                component_extents.width = @divTrunc(component_extents.width, num_lig_components);
            }
        }
        if (last_class != class) {
            last_class = class;
            cluster_extents = component_extents;
        }
        try positionMark(context, buffer, &cluster_extents, i, class);
        const pos = &buffer.pos.items[i];
        pos.x_advance = 0;
        pos.y_advance = 0;
        pos.x_offset += x_offset;
        pos.y_offset += y_offset;
    }
}

fn positionCluster(context: Context, buffer: *Buffer, start: usize, end: usize) error{OutOfMemory}!void {
    if (end - start < 2) return;
    const infos = buffer.info.items;
    var i = start;
    while (i < end) : (i += 1) {
        if (infos[i].fallback.unicode_mark) continue;
        var j = i + 1;
        while (j < end) : (j += 1) {
            if (infos[j].is_hidden or common.isIgnorable(infos[j])) continue;
            if (!infos[j].fallback.unicode_mark) break;
        }
        const positioned_end = @min(j, i + 1 + max_positioned_marks);
        try positionAroundBase(context, buffer, i, positioned_end);
        zeroMarkAdvances(context, buffer, positioned_end, j);
        i = j - 1;
    }
}

/// hb's _hb_ot_shape_fallback_mark_position. Runs before the backward-direction reverse.
pub fn positionMarks(
    allocator: std.mem.Allocator,
    font: parsing.Font,
    metrics: *const HorizontalMetrics,
    gdef: apply_mod.Gdef,
    normalized_coords: []const f32,
    buffer: *Buffer,
    direction: Direction,
    target_direction: Direction,
    adjust_offsets_when_zeroing: bool,
) error{OutOfMemory}!void {
    const head_data = font.tableData("head".*) orelse return;
    const units_per_em: i32 = (parsing.Table.head.parse(head_data) catch return).units_per_em;
    const context: Context = .{
        .allocator = allocator,
        .font = font,
        .metrics = metrics,
        .gdef = gdef,
        .normalized_coords = normalized_coords,
        .direction = direction,
        .target_direction = target_direction,
        .adjust_offsets_when_zeroing = adjust_offsets_when_zeroing,
        .y_gap = @divTrunc(units_per_em, 16),
    };
    const infos = buffer.info.items;
    if (infos.len == 0) return;
    var start: usize = 0;
    for (1..infos.len) |i| {
        if (infos[i].fallback.unicode_mark or infos[i].is_hidden or common.isIgnorable(infos[i])) continue;
        try positionCluster(context, buffer, start, i);
        start = i;
    }
    try positionCluster(context, buffer, start, infos.len);
}
