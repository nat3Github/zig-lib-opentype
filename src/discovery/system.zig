const std = @import("std");
const discovery = @import("../discovery.zig");

/// The OS font-discovery backend compiled in, or null (e.g. wasm, or
/// `font-fallback` off).
pub const Backend: ?type = blk: {
    if (@hasDecl(discovery.fontconfig, "Fontconfig")) break :blk discovery.fontconfig.Fontconfig;
    if (@hasDecl(discovery.core_text, "CoreText")) break :blk discovery.core_text.CoreText;
    if (@hasDecl(discovery.directwrite, "DirectWrite")) break :blk discovery.directwrite.DirectWrite;
    if (@hasDecl(discovery.android, "Android")) break :blk discovery.android.Android;
    break :blk null;
};

/// A face found by OS discovery. `bytes` is `memory_map`'s memory when set,
/// otherwise a copy owned by the allocator it was loaded with, which also
/// owns `path`.
pub const Face = struct {
    bytes: []const u8,
    memory_map: ?std.Io.File.MemoryMap = null,
    collection_index: u32 = 0,
    /// File `bytes` came from; null for a backend that handed back memory.
    path: ?[]const u8 = null,
    properties: discovery.Properties = .{},
};

pub const FacePath = @FieldType(discovery.Handle, "path");

/// The whole font file, memory-mapped: only the pages actually parsed or
/// rasterized fault in, so a few glyphs out of a 55MB CJK face cost a few
/// pages instead of a full read. Where mapping is unavailable it reads the
/// file instead. `MAP.SHARED`: a file truncated underneath us faults on
/// access rather than returning short data.
pub fn mapFaceFile(io: std.Io, path: []const u8) ?std.Io.File.MemoryMap {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const size = (file.stat(io) catch return null).size;
    const len = std.math.cast(usize, size) orelse return null;
    if (len == 0) return null;
    // std maps with MAP_SHARED_VALIDATE, which Linux < 4.15 (still shipped on
    // Android 12 phones) rejects with EINVAL, and std panics on EINVAL.
    if (@import("builtin").os.tag == .linux) {
        const memory = std.posix.mmap(null, len, .{ .READ = true }, .{ .TYPE = .SHARED }, file.handle, 0) catch return null;
        return .{ .file = file, .offset = 0, .memory = memory, .section = {} };
    }
    return file.createMemoryMap(io, .{
        .len = len,
        .protection = .{ .read = true },
        .populate = false,
    }) catch null;
}

/// Maps `face_path` and copies its path into `gpa`.
pub fn openFace(gpa: std.mem.Allocator, io: std.Io, face_path: FacePath) ?Face {
    const path = gpa.dupe(u8, face_path.path) catch return null;
    const mm = mapFaceFile(io, face_path.path) orelse {
        gpa.free(path);
        return null;
    };
    return .{ .bytes = mm.memory, .memory_map = mm, .collection_index = face_path.font_index, .path = path };
}

/// Knobs every discovery call honors where the backend supports them.
pub const Options = struct {
    /// BCP 47 tag picking Chinese, Japanese or Korean Han shapes in
    /// fallback; null for the OS locale.
    language: ?[]const u8 = null,
    /// Find, list and fall back to Apple `hvgl` faces (PingFang's system UI
    /// faces) where libhvf can draw them; off treats them as undrawable.
    allow_apple_hvgl: bool = true,

    fn apply(options: Options, backend: anytype) void {
        if (@hasField(@TypeOf(backend.*), "language")) backend.language = options.language;
        if (@hasField(@TypeOf(backend.*), "allow_apple_hvgl")) backend.allow_apple_hvgl = options.allow_apple_hvgl;
    }
};

/// Best installed face of `family` for `properties` (CSS font matching).
pub fn findFace(gpa: std.mem.Allocator, io: std.Io, family: []const u8, properties: discovery.Properties, options: Options) ?Face {
    const SysBackend = Backend orelse return null;

    var backend = SysBackend.init() catch return null;
    defer backend.deinit();
    options.apply(&backend);

    var handle_buf: [16]discovery.Handle = undefined;
    var properties_buf: [16]discovery.Properties = undefined;
    var index_buf: [16]usize = undefined;
    var path_storage: [4096]u8 = undefined;

    const match = discovery.selectBestMatch(
        &backend,
        &.{discovery.FamilyName.fromString(family)},
        properties,
        &handle_buf,
        &properties_buf,
        &index_buf,
        .{ &path_storage, gpa },
    ) orelse return null;

    var face: Face = switch (match.handle) {
        .path => |p| openFace(gpa, io, p) orelse return null,
        .memory => |m| .{ .bytes = gpa.dupe(u8, m.bytes) catch return null, .collection_index = m.font_index },
        .url => return null, // web-only handle; native discovery backends never return one
    };
    face.properties = match.properties;
    return face;
}

/// The OS's pick of a face covering `codepoint`, without loading it.
/// The path lives in `path_storage`.
pub fn fallbackFacePath(gpa: std.mem.Allocator, codepoint: u21, options: Options, path_storage: *[4096]u8) ?FacePath {
    const SysBackend = Backend orelse return null;
    if (!@hasDecl(SysBackend, "selectFallbackForCodepoint")) return null;

    var backend = SysBackend.init() catch return null;
    defer backend.deinit();
    options.apply(&backend);

    const needs_allocator = @typeInfo(@TypeOf(SysBackend.selectFallbackForCodepoint)).@"fn".param_types.len == 4;
    const handle: discovery.Handle = if (needs_allocator)
        backend.selectFallbackForCodepoint(codepoint, path_storage, gpa) catch return null
    else
        backend.selectFallbackForCodepoint(codepoint, path_storage) catch return null;

    return switch (handle) {
        .path => |p| p,
        .memory, .url => null, // fallback backends only ever return .path
    };
}

/// Every installed family no longer than `max_name_len`, alphabetically.
/// Empty without a backend. Names slice into `name_storage`; both buffers
/// are hard caps, so the list may be truncated.
pub fn availableFamilies(names_buf: [][]const u8, name_storage: []u8, gpa: std.mem.Allocator, max_name_len: usize, options: Options) []const []const u8 {
    const SysBackend = Backend orelse return names_buf[0..0];

    var backend = SysBackend.init() catch return names_buf[0..0];
    defer backend.deinit();
    options.apply(&backend);

    const families = backend.availableFamilies(names_buf, name_storage, gpa);

    var count: usize = 0;
    for (names_buf[0..families.len]) |family| {
        if (family.len > max_name_len) continue;
        names_buf[count] = family;
        count += 1;
    }

    const sorted = names_buf[0..count];
    std.mem.sortUnstable([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lessThan);
    return sorted;
}
