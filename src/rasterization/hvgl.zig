//! Apple `hvgl` outlines (PingFang's system UI faces) through the OS's own
//! scaler, libhvf (public since macOS 15.4 / iOS 18.4). dlopen'd like
//! Fontconfig, so older systems build and run without it: `available()` is
//! false there and `hvgl` faces stay unrendered.
// Port of FreeType's src/hvf/hvfload.c and hvfobjs.c (Apple, FTL); see
// THIRD_PARTY_LICENSES.

const std = @import("std");
const common = @import("common.zig");
const SubpixelOffset = @import("../rasterization.zig").SubpixelOffset;

const PartRenderer = opaque {};

const Instruction = enum(c_int) {
    begin_part,
    begin_path,
    add_point,
    add_line,
    add_quad,
    add_cubic,
    close_path,
    end_path,
    end_part,
    stop,
    _,
};

const Action = enum(c_int) { @"continue", skip, stop };

const Point = extern struct { x: f64, y: f64 };

const Parameters = extern union {
    part_id: usize,
    add_point: Point,
    add_quad: extern struct { off: Point, on: Point },
    add_cubic: extern struct { c1: Point, c2: Point, on: Point },
};

const RenderContext = *const fn (Instruction, *const Parameters, ?*anyopaque) callconv(.c) Action;

/// Function table looked up by field name, like fontconfig.zig's `Lib`.
const Lib = struct {
    handle: std.DynLib,
    HVF_part_renderer_storage_size: *const fn () callconv(.c) usize,
    HVF_open_part_renderer: *const fn (*const anyopaque, usize, ?*const anyopaque, usize, *anyopaque, usize) callconv(.c) c_int,
    HVF_glyph_count: *const fn (*PartRenderer) callconv(.c) u32,
    HVF_set_render_part: *const fn (*PartRenderer, usize) callconv(.c) c_int,
    HVF_render_part_axis_count: *const fn (*PartRenderer) callconv(.c) c_int,
    HVF_set_axis_value: *const fn (*PartRenderer, c_int, f64) callconv(.c) c_int,
    HVF_render_current_part: *const fn (*PartRenderer, RenderContext, ?*anyopaque) callconv(.c) c_int,
    HVF_clear_part_cache: *const fn (*PartRenderer) callconv(.c) c_int,
    HVF_close_part_renderer: *const fn (*PartRenderer) callconv(.c) c_int,

    fn load() !Lib {
        var self: Lib = undefined;
        self.handle = try std.DynLib.open("/usr/lib/libhvf.dylib");
        errdefer self.handle.close();
        const lib_info = @typeInfo(Lib).@"struct";
        inline for (lib_info.field_names, lib_info.field_types) |field_name, FieldType| {
            if (comptime std.mem.eql(u8, field_name, "handle")) continue;
            @field(self, field_name) = self.handle.lookup(FieldType, field_name) orelse return error.SymbolNotFound;
        }
        return self;
    }
};

const LoadState = enum(u8) { untried, loading, loaded, unavailable };
var load_state: std.atomic.Value(LoadState) = .init(.untried);
var lib: Lib = undefined;

/// The renderer's own storage is a few KiB; anything past this is a broken
/// or foreign library.
const max_storage_size = 1 << 20;

/// True once libhvf is loaded; the first call loads it.
pub fn available() bool {
    while (true) {
        switch (load_state.load(.acquire)) {
            .loaded => return true,
            .unavailable => return false,
            .loading => std.atomic.spinLoopHint(),
            .untried => {
                if (load_state.cmpxchgStrong(.untried, .loading, .acquire, .monotonic) != null) continue;
                const loaded: ?Lib = Lib.load() catch null;
                const usable = if (loaded) |l| blk: {
                    const size = l.HVF_part_renderer_storage_size();
                    break :blk size != 0 and size <= max_storage_size;
                } else false;
                if (usable) lib = loaded.?;
                load_state.store(if (usable) .loaded else .unavailable, .release);
                return usable;
            },
        }
    }
}

pub const Error = std.mem.Allocator.Error || error{InvalidTableFormat};

/// FreeType's HVF_CACHE_CLEAR_COUNT: libhvf caches loaded parts without
/// bound, so drop them every this many glyphs.
const cache_clear_interval = 17;

/// Segments one glyph may emit; libhvf draws strokes as many small
/// overlapping contours, but nothing a real glyph needs comes near this.
const max_segments_per_glyph = 1 << 16;

/// Outside this the 26.6 result no longer fits an i32 with room for the
/// rasterizer's own math.
const max_abs_f26dot6 = 1 << 28;

/// One libhvf part renderer over a face's `hvgl`/`hvpm` tables. Heap
/// allocated so copies of the `render.Renderer` holding it share one.
pub const Scaler = struct {
    storage: []align(8) u8,
    /// Copy of `hvgl` when the font's own bytes aren't on the 8-byte
    /// boundary libhvf requires; null when it reads them in place.
    aligned_hvgl: ?[]align(8) u8,
    glyph_count: u32,
    glyphs_since_cache_clear: u8 = 0,

    fn renderer(self: *Scaler) *PartRenderer {
        return @ptrCast(self.storage.ptr);
    }

    /// `hvgl_data`/`hvpm_data` must outlive the scaler unless copied (see
    /// `aligned_hvgl`). Null when libhvf is missing or rejects the table.
    pub fn init(state_allocator: std.mem.Allocator, hvgl_data: []const u8, hvpm_data: ?[]const u8) std.mem.Allocator.Error!?*Scaler {
        if (!available() or hvgl_data.len == 0) return null;

        const aligned_hvgl: ?[]align(8) u8 = if (std.mem.isAligned(@intFromPtr(hvgl_data.ptr), 8)) null else blk: {
            const copy = try state_allocator.alignedAlloc(u8, .@"8", hvgl_data.len);
            @memcpy(copy, hvgl_data);
            break :blk copy;
        };
        errdefer if (aligned_hvgl) |copy| state_allocator.free(copy);
        const hvgl: []const u8 = aligned_hvgl orelse hvgl_data;
        const hvpm: ?[]const u8 = if (hvpm_data) |data| (if (data.len == 0) null else data) else null;

        const storage = try state_allocator.alignedAlloc(u8, .@"8", lib.HVF_part_renderer_storage_size());
        errdefer state_allocator.free(storage);
        if (lib.HVF_open_part_renderer(hvgl.ptr, hvgl.len, if (hvpm) |data| data.ptr else null, if (hvpm) |data| data.len else 0, storage.ptr, storage.len) != 0) {
            state_allocator.free(storage);
            if (aligned_hvgl) |copy| state_allocator.free(copy);
            return null;
        }

        const self = state_allocator.create(Scaler) catch |err| {
            _ = lib.HVF_close_part_renderer(@ptrCast(storage.ptr));
            return err;
        };
        self.* = .{ .storage = storage, .aligned_hvgl = aligned_hvgl, .glyph_count = 0 };
        self.glyph_count = lib.HVF_glyph_count(self.renderer());
        return self;
    }

    pub fn deinit(self: *Scaler, state_allocator: std.mem.Allocator) void {
        _ = lib.HVF_close_part_renderer(self.renderer());
        state_allocator.free(self.storage);
        if (self.aligned_hvgl) |copy| state_allocator.free(copy);
        state_allocator.destroy(self);
    }

    /// Glyph `glyph_id` at `normalized_coords` (fvar order, after avar), as
    /// 26.6 segments: font units times `scale` (16.16, `ppemScale`), plus
    /// `phase`. Caller frees the slice with `scratch_allocator`.
    pub fn outline(
        self: *Scaler,
        scratch_allocator: std.mem.Allocator,
        glyph_id: u32,
        normalized_coords: []const f32,
        scale: i32,
        phase: SubpixelOffset,
    ) Error![]common.IScaledCffSegment {
        if (glyph_id >= self.glyph_count) return error.InvalidTableFormat;
        const part_renderer = self.renderer();
        if (lib.HVF_set_render_part(part_renderer, glyph_id) != 0) return error.InvalidTableFormat;

        // HVF_set_render_part reset every axis to 0, so only non-default ones need setting.
        const axis_count = lib.HVF_render_part_axis_count(part_renderer);
        if (axis_count > 0) {
            for (normalized_coords[0..@min(normalized_coords.len, @as(usize, @intCast(axis_count)))], 0..) |coord, axis| {
                // libhvf documents [-1, 1]; anything else is a caller bug, not worth its behavior.
                const value = if (std.math.isNan(coord)) 0 else std.math.clamp(coord, -1, 1);
                if (value != 0) _ = lib.HVF_set_axis_value(part_renderer, @intCast(axis), value);
            }
        }

        var context: Context = .{
            .allocator = scratch_allocator,
            .scale = @as(f64, @floatFromInt(scale)) / 65536.0,
            .phase = phase,
        };
        errdefer context.segments.deinit(scratch_allocator);
        const result = lib.HVF_render_current_part(part_renderer, Context.callback, &context);

        self.glyphs_since_cache_clear += 1;
        if (self.glyphs_since_cache_clear >= cache_clear_interval) {
            _ = lib.HVF_clear_part_cache(part_renderer);
            self.glyphs_since_cache_clear = 0;
        }

        if (context.failure) |err| return err;
        if (result != 0) return error.InvalidTableFormat;
        return context.segments.toOwnedSlice(scratch_allocator);
    }
};

const Context = struct {
    allocator: std.mem.Allocator,
    segments: std.ArrayList(common.IScaledCffSegment) = .empty,
    scale: f64,
    phase: SubpixelOffset,
    /// Set by BeginPath: the next point starts a contour.
    contour_pending: bool = false,
    failure: ?Error = null,

    fn point(self: *Context, p: Point) ?common.IPoint {
        // HVF_COORD_TO_FIXED truncates toward zero.
        const x = @trunc(p.x * self.scale);
        const y = @trunc(p.y * self.scale);
        if (!(@abs(x) <= max_abs_f26dot6 and @abs(y) <= max_abs_f26dot6)) return null;
        return .{ .x = @as(i32, @intFromFloat(x)) + self.phase.x, .y = @as(i32, @intFromFloat(y)) + self.phase.y };
    }

    fn fail(self: *Context, err: Error) Action {
        self.failure = err;
        return .stop;
    }

    fn append(self: *Context, segment: common.IScaledCffSegment) Action {
        if (self.segments.items.len >= max_segments_per_glyph) return self.fail(error.InvalidTableFormat);
        self.segments.append(self.allocator, segment) catch |err| return self.fail(err);
        return .@"continue";
    }

    fn callback(instruction: Instruction, parameters: *const Parameters, user_data: ?*anyopaque) callconv(.c) Action {
        const self: *Context = @ptrCast(@alignCast(user_data.?));
        switch (instruction) {
            .begin_part, .end_part, .end_path, .close_path => return .@"continue",
            .begin_path => {
                self.contour_pending = true;
                return .@"continue";
            },
            .add_point => {
                const p = self.point(parameters.add_point) orelse return self.fail(error.InvalidTableFormat);
                defer self.contour_pending = false;
                return self.append(if (self.contour_pending) .{ .move_to = p } else .{ .line_to = p });
            },
            .add_quad => {
                if (self.contour_pending or self.segments.items.len == 0) return self.fail(error.InvalidTableFormat);
                const off = self.point(parameters.add_quad.off) orelse return self.fail(error.InvalidTableFormat);
                const on = self.point(parameters.add_quad.on) orelse return self.fail(error.InvalidTableFormat);
                const from = lastPoint(self.segments.items);
                // Degree elevation; exact for a quadratic, up to 26.6 rounding.
                return self.append(.{ .curve_to = .{
                    .c1 = .{ .x = from.x + @divTrunc(2 * (off.x - from.x), 3), .y = from.y + @divTrunc(2 * (off.y - from.y), 3) },
                    .c2 = .{ .x = on.x + @divTrunc(2 * (off.x - on.x), 3), .y = on.y + @divTrunc(2 * (off.y - on.y), 3) },
                    .to = on,
                } });
            },
            .add_cubic => {
                if (self.contour_pending or self.segments.items.len == 0) return self.fail(error.InvalidTableFormat);
                const c = parameters.add_cubic;
                return self.append(.{ .curve_to = .{
                    .c1 = self.point(c.c1) orelse return self.fail(error.InvalidTableFormat),
                    .c2 = self.point(c.c2) orelse return self.fail(error.InvalidTableFormat),
                    .to = self.point(c.on) orelse return self.fail(error.InvalidTableFormat),
                } });
            },
            .stop => return .stop,
            .add_line, _ => return self.fail(error.InvalidTableFormat),
        }
    }

    fn lastPoint(segments: []const common.IScaledCffSegment) common.IPoint {
        return switch (segments[segments.len - 1]) {
            .move_to, .line_to => |p| p,
            .curve_to => |c| c.to,
        };
    }
};
