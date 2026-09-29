const std = @import("std");
const discovery = @import("../discovery.zig");
const parsing = @import("../parsing.zig");
const UserCoord = @import("../render.zig").UserCoord;
const system = @import("system.zig");
const web_fallback = @import("web_fallback.zig");
const font_fallback = @import("build_options").font_fallback;

/// Faces registered by the app or found by OS discovery, matched by family
/// and CSS properties, plus faces for codepoints no requested family covers:
/// the OS's pick where there is an OS, on-demand Noto on the web.
const FontSet = @This();

pub const name_max_len = 50;
pub const Name = [name_max_len:0]u8;

/// `s` as a `Name`, cut to `name_max_len` (OS-supplied family names can be longer).
pub fn name(s: []const u8) Name {
    var v: Name = @splat(0);
    const len = @min(s.len, name_max_len);
    @memcpy(v[0..len], s[0..len]);
    return v;
}

pub fn nameSlice(n: *const Name) [:0]const u8 {
    return std.mem.sliceTo(n, 0);
}

pub const Face = struct {
    family: Name = @splat(0),
    size: f32 = 0, // zero means size-agnostic
    weight: discovery.Weight = .normal,
    style: discovery.Style = .normal,
    stretch: discovery.Stretch = .normal,

    bytes: []const u8, // ttf bytes
    /// Set when `bytes` is a mapping of the font file rather than a heap
    /// copy; released by `releaseBytes`, not by `allocator`.
    memory_map: ?std.Io.File.MemoryMap = null,
    /// If not null, this will be used to free `bytes` and `path`.
    allocator: ?std.mem.Allocator = null,
    /// Face index into `bytes` when it's a .ttc collection (OS font
    /// discovery can match a specific weight/style to a non-zero face);
    /// ignored for a plain sfnt.
    collection_index: u32 = 0,
    /// Axis values the discovered face is a named instance of (e.g. Android's
    /// sans-serif-condensed = Roboto at wdth 75); beat the request's
    /// weight/stretch but lose to explicit variations.
    pinned_axes: [discovery.Properties.max_pinned_axes]UserCoord = undefined,
    pinned_axis_count: u8 = 0,
    /// Family name from the font's `name` table, for display: `family` may be
    /// a synthetic key (e.g. "fb:1a2b3c"). Empty unless set by fallback.
    display_family: Name = @splat(0),
    /// File `bytes` came from, owned by `allocator`; set only for
    /// OS-discovered faces, whose unused bytes `releaseUnused` may drop and
    /// `find` maps back in.
    path: ?[]const u8 = null,
    /// Consecutive `releaseUnused` calls that found `bytes` unreferenced.
    unreferenced_resets: u16 = 0,

    pub fn familyName(self: *const Face) []const u8 {
        return nameSlice(&self.family);
    }

    pub fn pinnedAxes(self: *const Face) []const UserCoord {
        return self.pinned_axes[0..self.pinned_axis_count];
    }

    /// `display_family` if set, else `familyName()`: which font a face came from.
    pub fn displayName(self: *const Face) []const u8 {
        const d = nameSlice(&self.display_family);
        return if (d.len > 0) d else self.familyName();
    }

    pub fn name(self: *const Face, allocator: std.mem.Allocator) []const u8 {
        const bold = if (self.weight.value >= discovery.Weight.bold.value) " Bold" else "";
        const style = switch (self.style) {
            .normal => "",
            .italic => " Italic",
            .oblique => " Oblique",
        };
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ self.familyName(), bold, style }) catch "";
    }

    fn properties(self: *const Face) discovery.Properties {
        return .{ .weight = self.weight, .style = self.style, .stretch = self.stretch };
    }

    /// Drops `bytes` alone, leaving the rest usable so `find` can map them
    /// back in from `path`.
    pub fn releaseBytes(self: *Face, io: std.Io) void {
        if (self.memory_map) |*mm| {
            mm.destroy(io);
            self.memory_map = null;
        } else if (self.allocator) |alloc| {
            alloc.free(self.bytes);
        }
        self.bytes = &.{};
    }

    pub fn deinit(self: *Face, io: std.Io) void {
        defer self.* = undefined;
        self.releaseBytes(io);
        if (self.allocator) |alloc| {
            if (self.path) |p| alloc.free(p);
        }
    }

    /// A face OS discovery found, registered as `family` with `props`;
    /// `gpa` owns its bytes and path.
    pub fn fromSystem(gpa: std.mem.Allocator, family: Name, props: discovery.Properties, found: system.Face) Face {
        var face: Face = .{
            .family = family,
            .weight = props.weight,
            .style = props.style,
            .stretch = props.stretch,
            .bytes = found.bytes,
            .memory_map = found.memory_map,
            .allocator = gpa,
            .collection_index = found.collection_index,
            .path = found.path,
        };
        for (found.properties.pinnedAxes(), 0..) |axis, i| face.pinned_axes[i] = .{ .tag = axis.tag, .value = axis.value };
        face.pinned_axis_count = found.properties.pinned_axis_count;
        return face;
    }
};

/// Parses face `collection_index` of `bytes`, a plain sfnt or a .ttc.
pub fn parseFace(gpa: std.mem.Allocator, bytes: []const u8, collection_index: u32) (parsing.Font.ParseError || error{OutOfMemory})!parsing.Font {
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "ttcf")) return parsing.Font.parse(gpa, bytes);
    const collection = try parsing.Collection.parse(gpa, bytes);
    defer gpa.free(collection.fonts);
    if (collection_index >= collection.fonts.len) {
        for (collection.fonts) |f| f.deinit(gpa);
        return error.InvalidCollection;
    }
    for (collection.fonts, 0..) |f, i| {
        if (i != collection_index) f.deinit(gpa);
    }
    return collection.fonts[collection_index];
}

pub const web_fallback_enabled = font_fallback;
pub const WebFallback = if (web_fallback_enabled) web_fallback.Service else void;

faces: std.ArrayList(Face) = .empty,
/// Family registered for each codepoint OS fallback was asked about; null
/// when the OS had nothing.
dynamic_fallback: std.AutoHashMapUnmanaged(u21, ?Name) = .empty,
/// BCP 47 tag picking Chinese, Japanese or Korean Han shapes in fallback.
fallback_language: ?[]const u8 = null,
web: if (web_fallback_enabled) ?WebFallback else void = if (web_fallback_enabled) null else {},

pub fn deinit(self: *FontSet, gpa: std.mem.Allocator, io: std.Io) void {
    defer self.* = undefined;
    for (self.faces.items) |*face| face.deinit(io);
    self.faces.deinit(gpa);
    self.dynamic_fallback.deinit(gpa);
    if (web_fallback_enabled) {
        if (self.web) |*service| service.deinit(gpa);
    }
}

const max_family_variants = 64;

pub const Match = struct { face: *Face, exact: bool };

/// Best registered face of `family` for `props` (CSS font matching), with
/// its bytes mapped back in if `releaseUnused` dropped them.
pub fn find(self: *FontSet, io: std.Io, family: []const u8, props: discovery.Properties) ?Match {
    var indices: [max_family_variants]usize = undefined;
    var candidates: [max_family_variants]discovery.Properties = undefined;
    var count: usize = 0;
    for (self.faces.items, 0..) |*face, i| {
        if (count >= indices.len) break;
        if (std.mem.eql(u8, family, face.familyName())) {
            indices[count] = i;
            candidates[count] = face.properties();
            count += 1;
        }
    }
    if (count == 0) return null;

    var index_buf: [max_family_variants]usize = undefined;
    const query: discovery.Properties = .{ .weight = props.weight, .style = props.style, .stretch = props.stretch };
    const chosen = discovery.findBestMatch(candidates[0..count], query, index_buf[0..count]) catch return null;
    const face = &self.faces.items[indices[chosen]];
    if (face.bytes.len == 0) {
        const path = face.path orelse return null;
        if (system.Backend == null) return null;
        const mm = system.mapFaceFile(io, path) orelse return null;
        face.memory_map = mm;
        face.bytes = mm.memory;
    }
    const exact = face.weight.value == props.weight.value and face.style == props.style and face.stretch.value == props.stretch.value;
    return .{ .face = face, .exact = exact };
}

pub const Resolved = struct {
    face: Face,
    how: enum { exact, closest, system },
};

/// `find`, else the OS's best face of `family`, registered under `family`
/// with `props` so the next lookup finds it. Null when neither has one.
pub fn resolve(self: *FontSet, gpa: std.mem.Allocator, io: std.Io, family: []const u8, props: discovery.Properties) std.mem.Allocator.Error!?Resolved {
    if (self.find(io, family, props)) |match| return .{ .face = match.face.*, .how = if (match.exact) .exact else .closest };
    const found = system.findFace(gpa, io, family, props) orelse return null;
    var face = Face.fromSystem(gpa, name(family), props, found);
    self.faces.append(gpa, face) catch |err| {
        face.deinit(io);
        return err;
    };
    return .{ .face = face, .how = .system };
}

/// Family of the OS's fallback face for `codepoint`, registered on first
/// use under a synthetic name; null without an OS backend or a face.
pub fn fallbackFamily(self: *FontSet, gpa: std.mem.Allocator, io: std.Io, codepoint: u21) ?Name {
    if (system.Backend == null) return null;
    if (self.dynamic_fallback.get(codepoint)) |cached| return cached;
    const found = self.loadFallback(gpa, io, codepoint);
    self.dynamic_fallback.put(gpa, codepoint, found) catch {};
    return found;
}

/// Switches the Han shapes fallback picks (a BCP 47 tag, null for the OS
/// locale) and forgets earlier picks so they resolve again.
pub fn setFallbackLanguage(self: *FontSet, language: ?[]const u8) void {
    self.fallback_language = language;
    self.dynamic_fallback.clearRetainingCapacity();
}

fn loadFallback(self: *FontSet, gpa: std.mem.Allocator, io: std.Io, codepoint: u21) ?Name {
    var path_storage: [4096]u8 = undefined;
    const face_path = system.fallbackFacePath(gpa, codepoint, self.fallback_language, &path_storage) orelse return null;

    var hasher = std.hash.Wyhash.init(0);
    hasher.update(face_path.path);
    hasher.update(std.mem.asBytes(&face_path.font_index));
    var family_buf: [32]u8 = undefined;
    const family = name(std.fmt.bufPrint(&family_buf, "fb:{x}", .{hasher.final()}) catch return null);

    if (self.find(io, nameSlice(&family), .{})) |match| {
        if (match.exact) return family; // another codepoint already loaded it
    }

    const found = system.openFace(gpa, io, face_path) orelse return null;
    var face = Face.fromSystem(gpa, family, .{}, found);
    face.display_family = nameTableFamily(gpa, found.bytes, found.collection_index);
    self.faces.append(gpa, face) catch {
        face.deinit(io);
        return null;
    };
    return family;
}

fn nameTableFamily(gpa: std.mem.Allocator, bytes: []const u8, collection_index: u32) Name {
    const parsed = parseFace(gpa, bytes, collection_index) catch return @splat(0);
    defer parsed.deinit(gpa);
    const name_table = parsed.tableData(.{ 'n', 'a', 'm', 'e' }) orelse return @splat(0);
    var buf: [name_max_len]u8 = undefined;
    const found = parsing.Table.name.familyName(name_table, &buf) orelse return @splat(0);
    return name(found);
}

/// How many consecutive `releaseUnused` calls must find a discovered face's
/// bytes unused before they are dropped.
pub const release_after_unused_calls = 600;

/// Counts, per discovered face, the calls that found its bytes unused
/// (`referenced.bytesReferenced(bytes)` false) and drops them once there
/// have been `release_after_unused_calls`. True if any were dropped, so
/// anything holding pointers into font bytes must let go.
pub fn releaseUnused(self: *FontSet, io: std.Io, referenced: anytype) bool {
    var released = false;
    for (self.faces.items) |*face| {
        if (face.path == null or face.bytes.len == 0) continue;
        if (referenced.bytesReferenced(face.bytes)) {
            face.unreferenced_resets = 0;
            continue;
        }
        face.unreferenced_resets += 1;
        if (face.unreferenced_resets < release_after_unused_calls) continue;
        face.unreferenced_resets = 0;
        face.releaseBytes(io);
        released = true;
    }
    return released;
}

/// Turns web fallback on (fetching from `base_url`) or off.
pub fn setWebFallback(self: *FontSet, gpa: std.mem.Allocator, enabled: bool, base_url: []const u8) void {
    if (!web_fallback_enabled) return;
    if (self.web) |*service| service.deinit(gpa);
    self.web = if (enabled) .{ .base_url = base_url } else null;
}

fn webFamily(font: u16) Name {
    var buf: [16]u8 = undefined;
    return name(std.fmt.bufPrint(&buf, "wf:{d}", .{font}) catch unreachable);
}

/// Family of the loaded web fallback face covering `codepoint`; else the
/// codepoint is queued for `processWebFallback` and this is null.
pub fn webFallbackFamily(self: *FontSet, gpa: std.mem.Allocator, codepoint: u21) ?Name {
    if (!web_fallback_enabled) return null;
    const service = if (self.web) |*s| s else return null;
    if (service.registeredFontFor(codepoint)) |font| return webFamily(font);
    service.addMissingCodepoint(gpa, codepoint) catch {};
    return null;
}

/// Picks faces for the queued codepoints and hands each to
/// `fetcher.fetch(font: u16, url)`; the reply comes back through
/// `webFallbackLoaded` or `webFallbackFailed`.
pub fn processWebFallback(self: *FontSet, gpa: std.mem.Allocator, scratch: std.mem.Allocator, fetcher: anytype) void {
    if (!web_fallback_enabled) return;
    const service = if (self.web) |*s| s else return;
    if (!service.needs_process) return;
    service.language = self.fallback_language;
    var fonts: std.ArrayList(u16) = .empty;
    defer fonts.deinit(scratch);
    service.process(gpa, scratch, &fonts) catch return;
    var url_buf: [512]u8 = undefined;
    for (fonts.items) |font| {
        const url = service.url(font, &url_buf) catch {
            service.fontFailed(gpa, font);
            continue;
        };
        fetcher.fetch(font, url);
    }
}

/// Registers fetched web fallback face `font`; takes `bytes` (from `gpa`).
/// True if it was registered, so shaped text may now pick it.
pub fn webFallbackLoaded(self: *FontSet, gpa: std.mem.Allocator, font: u16, bytes: []u8) bool {
    if (!web_fallback_enabled) {
        gpa.free(bytes);
        return false;
    }
    const service = self.knownWebFallback(font) orelse {
        gpa.free(bytes);
        return false;
    };
    const parsed = parseFace(gpa, bytes, 0) catch {
        gpa.free(bytes);
        service.fontFailed(gpa, font);
        return false;
    };
    gpa.free(parsed.table_records);
    // A WOFF face is decompressed into a copy it owns.
    const face_bytes = if (parsed.owned_data) blk: {
        gpa.free(bytes);
        break :blk parsed.data;
    } else bytes;
    self.faces.append(gpa, .{
        .family = webFamily(font),
        .bytes = face_bytes,
        .allocator = gpa,
        .display_family = name(service.set.fonts[font].name),
    }) catch {
        gpa.free(face_bytes);
        service.fontFailed(gpa, font);
        return false;
    };
    service.fontLoaded(font);
    return true;
}

pub fn webFallbackFailed(self: *FontSet, gpa: std.mem.Allocator, font: u16) void {
    if (!web_fallback_enabled) return;
    if (self.knownWebFallback(font)) |service| service.fontFailed(gpa, font);
}

fn knownWebFallback(self: *FontSet, font: u16) ?*WebFallback {
    const service = if (self.web) |*s| s else return null;
    if (service.tables == null or font >= service.set.fonts.len) return null;
    return service;
}
