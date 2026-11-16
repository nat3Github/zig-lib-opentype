//! Minimal PNG decoder for embedded color-glyph images (`sbix`/`CBDT`
//! `png ` graphic data). Scoped to non-interlaced grayscale/grayscale+
//! alpha/truecolor/truecolor+alpha/indexed (color types 0/2/4/6/3) — the
//! OT spec's PNG restrictions target truecolor+alpha, but real-world CBDT
//! fonts (e.g. Chromium's CBDT test corpus) ship indexed (palette) images,
//! so that's supported too. Indexed images may use bit depth 1/2/4/8;
//! every other color type stays 8-bit-only. 16-bit depth and Adam7
//! interlacing are rejected as unsupported rather than handled.
//!
//! Called from parsing.zig only: PNG bytes here are attacker-controlled
//! (embedded in an untrusted font), so this is parser-trust-boundary code,
//! not renderer code.

const std = @import("std");

pub const DecodeError = error{
    InvalidSignature,
    TruncatedChunk,
    MissingIhdr,
    DuplicateIhdr,
    UnsupportedColorType,
    UnsupportedBitDepth,
    UnsupportedInterlace,
    DimensionsTooLarge,
    ChecksumMismatch,
    ZlibError,
    InvalidFilterType,
    MissingPalette,
    InvalidPaletteIndex,
    OutOfMemory,
};

/// Decoded image, always normalized to 8-bit RGBA regardless of the
/// source PNG's color type (grayscale/gray+alpha/rgb get alpha filled in
/// as opaque or expanded from the source's own alpha channel).
pub const Image = struct {
    width: u32,
    height: u32,
    /// row-major RGBA8, `width * height * 4` bytes, no padding.
    pixels: []u8,

    pub fn deinit(self: Image, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
};

// Real color-glyph strikes are at most a few hundred px; 2048 keeps a
// crafted IHDR to 16 MiB of RGBA per glyph.
pub const max_dimension = 2048;

const png_signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

const ColorType = enum(u8) {
    grayscale = 0,
    truecolor = 2,
    indexed = 3,
    grayscale_alpha = 4,
    truecolor_alpha = 6,
};

fn channelsFor(color_type: ColorType) u8 {
    return switch (color_type) {
        .grayscale, .indexed => 1,
        .truecolor => 3,
        .grayscale_alpha => 2,
        .truecolor_alpha => 4,
    };
}

/// One packed sample from a bit-packed (depth < 8) PNG row: samples are
/// packed MSB-first, left to right, never crossing a byte boundary.
fn packedSampleAt(row: []const u8, index: usize, bit_depth: u8) u8 {
    const samples_per_byte = 8 / bit_depth;
    const byte_index = index / samples_per_byte;
    const bit_offset: u3 = @intCast((samples_per_byte - 1 - index % samples_per_byte) * bit_depth);
    const mask: u8 = @intCast((@as(u16, 1) << @intCast(bit_depth)) - 1);
    return (row[byte_index] >> bit_offset) & mask;
}

fn paletteColor(plte: []const u8, trns: []const u8, index: u8) DecodeError![4]u8 {
    const p = @as(usize, index) * 3;
    if (p + 3 > plte.len) return error.InvalidPaletteIndex;
    const alpha: u8 = if (index < trns.len) trns[index] else 255;
    return .{ plte[p], plte[p + 1], plte[p + 2], alpha };
}

const Ihdr = struct { width: u32, height: u32, bit_depth: u8, color_type: ColorType };

fn parseIhdr(chunk_data: []const u8) DecodeError!Ihdr {
    if (chunk_data.len < 13) return error.TruncatedChunk;
    const width = std.mem.readInt(u32, chunk_data[0..4], .big);
    const height = std.mem.readInt(u32, chunk_data[4..8], .big);
    const bit_depth = chunk_data[8];
    const color_type: ColorType = switch (chunk_data[9]) {
        0 => .grayscale,
        2 => .truecolor,
        3 => .indexed,
        4 => .grayscale_alpha,
        6 => .truecolor_alpha,
        else => return error.UnsupportedColorType,
    };
    const interlace = chunk_data[12];
    if (color_type == .indexed) {
        if (bit_depth != 1 and bit_depth != 2 and bit_depth != 4 and bit_depth != 8) return error.UnsupportedBitDepth;
    } else if (bit_depth != 8) return error.UnsupportedBitDepth;
    if (interlace != 0) return error.UnsupportedInterlace;
    if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) return error.DimensionsTooLarge;
    return .{ .width = width, .height = height, .bit_depth = bit_depth, .color_type = color_type };
}

/// The image size `decode` would report, read from IHDR alone. Pixel data
/// isn't inflated, so a corrupt IDAT that `decode` rejects still passes here.
pub fn dimensions(data: []const u8) DecodeError!struct { width: u32, height: u32 } {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], &png_signature)) return error.InvalidSignature;
    var pos: usize = 8;
    while (pos + 8 <= data.len) {
        const length = std.mem.readInt(u32, data[pos..][0..4], .big);
        const chunk_type = data[pos + 4 ..][0..4];
        const data_start = pos + 8;
        if (@as(u64, data_start) + length + 4 > data.len) return error.TruncatedChunk;
        if (std.mem.eql(u8, chunk_type, "IEND")) break;
        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            const chunk_data = data[data_start..][0..length];
            var crc_hasher = std.hash.Crc32.init();
            crc_hasher.update(chunk_type);
            crc_hasher.update(chunk_data);
            if (crc_hasher.final() != std.mem.readInt(u32, data[data_start + length ..][0..4], .big)) return error.ChecksumMismatch;
            const ihdr = try parseIhdr(chunk_data);
            return .{ .width = ihdr.width, .height = ihdr.height };
        }
        pos = data_start + length + 4;
    }
    return error.MissingIhdr;
}

/// `scratch_allocator` backs temp buffers (compressed IDAT bytes, inflated
/// rows, unfiltered in place) freed before this returns;
/// `allocator` backs the returned `Image.pixels`, owned by the caller.
pub fn decode(scratch_allocator: std.mem.Allocator, allocator: std.mem.Allocator, data: []const u8) DecodeError!Image {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], &png_signature)) return error.InvalidSignature;

    var pos: usize = 8;
    var width: u32 = 0;
    var height: u32 = 0;
    var bit_depth: u8 = 0;
    var color_type: ColorType = .truecolor_alpha;
    var seen_ihdr = false;

    var idat: std.ArrayListUnmanaged(u8) = .empty;
    defer idat.deinit(scratch_allocator);
    var plte_data: []const u8 = &.{};
    var trns_data: []const u8 = &.{};

    while (pos + 8 <= data.len) {
        const length = std.mem.readInt(u32, data[pos..][0..4], .big);
        const chunk_type = data[pos + 4 ..][0..4];
        const data_start = pos + 8;
        if (@as(u64, data_start) + length + 4 > data.len) return error.TruncatedChunk;
        const chunk_data = data[data_start..][0..length];

        var crc_hasher = std.hash.Crc32.init();
        crc_hasher.update(chunk_type);
        crc_hasher.update(chunk_data);
        const expected_crc = std.mem.readInt(u32, data[data_start + length ..][0..4], .big);
        if (crc_hasher.final() != expected_crc) return error.ChecksumMismatch;

        if (std.mem.eql(u8, chunk_type, "IHDR")) {
            // `dimensions` reads the first IHDR, so a second one would change the size it reported.
            if (seen_ihdr) return error.DuplicateIhdr;
            const ihdr = try parseIhdr(chunk_data);
            width = ihdr.width;
            height = ihdr.height;
            bit_depth = ihdr.bit_depth;
            color_type = ihdr.color_type;
            seen_ihdr = true;
        } else if (std.mem.eql(u8, chunk_type, "PLTE")) {
            if (!seen_ihdr) return error.MissingIhdr;
            plte_data = chunk_data;
        } else if (std.mem.eql(u8, chunk_type, "tRNS")) {
            if (!seen_ihdr) return error.MissingIhdr;
            trns_data = chunk_data;
        } else if (std.mem.eql(u8, chunk_type, "IDAT")) {
            if (!seen_ihdr) return error.MissingIhdr;
            idat.appendSlice(scratch_allocator, chunk_data) catch return error.OutOfMemory;
        } else if (std.mem.eql(u8, chunk_type, "IEND")) {
            break;
        }

        pos = data_start + length + 4;
    }

    if (!seen_ihdr) return error.MissingIhdr;
    if (color_type == .indexed and plte_data.len == 0) return error.MissingPalette;
    const channels = channelsFor(color_type);
    const bits_per_pixel = @as(usize, bit_depth) * channels;
    const bpp = @max(1, (bits_per_pixel + 7) / 8);
    const stride = (@as(usize, width) * bits_per_pixel + 7) / 8;
    std.debug.assert(stride >= bpp);

    // Sized by IHDR (capped by max_dimension), so a zlib bomb in IDAT can't grow it; extra data is ignored like libpng.
    const raw = scratch_allocator.alloc(u8, (stride + 1) * height) catch return error.OutOfMemory;
    defer scratch_allocator.free(raw);
    var in_reader: std.Io.Reader = .fixed(idat.items);
    var decompress_buffer: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress: std.compress.flate.Decompress = .init(&in_reader, .zlib, &decompress_buffer);
    decompress.reader.readSliceAll(raw) catch return error.ZlibError;

    var previous_row: ?[]const u8 = null;
    for (0..height) |row| {
        const line = raw[row * (stride + 1) ..][0 .. stride + 1];
        try unfilterRow(line[0], line[1..], previous_row, bpp);
        previous_row = line[1..];
    }

    const pixels = allocator.alloc(u8, @as(usize, width) * height * 4) catch return error.OutOfMemory;
    errdefer allocator.free(pixels);

    for (0..height) |row| {
        const pixel_row = raw[row * (stride + 1) + 1 ..][0..stride];
        const out_row = pixels[row * @as(usize, width) * 4 ..][0 .. @as(usize, width) * 4];
        switch (color_type) {
            .truecolor_alpha => @memcpy(out_row, pixel_row),
            .truecolor => for (0..width) |x| {
                out_row[x * 4 ..][0..4].* = .{ pixel_row[x * 3], pixel_row[x * 3 + 1], pixel_row[x * 3 + 2], 255 };
            },
            .grayscale => for (0..width) |x| {
                const gray = pixel_row[x];
                out_row[x * 4 ..][0..4].* = .{ gray, gray, gray, 255 };
            },
            .grayscale_alpha => for (0..width) |x| {
                const gray = pixel_row[x * 2];
                out_row[x * 4 ..][0..4].* = .{ gray, gray, gray, pixel_row[x * 2 + 1] };
            },
            .indexed => for (0..width) |x| {
                const index = if (bit_depth == 8) pixel_row[x] else packedSampleAt(pixel_row, x, bit_depth);
                out_row[x * 4 ..][0..4].* = try paletteColor(plte_data, trns_data, index);
            },
        }
    }

    return .{ .width = width, .height = height, .pixels = pixels };
}

/// Reverses one row's PNG filter in place; `previous` is the already unfiltered row above.
fn unfilterRow(filter_type: u8, current: []u8, previous: ?[]const u8, bpp: usize) DecodeError!void {
    switch (filter_type) {
        0 => {},
        1 => for (bpp..current.len) |x| {
            current[x] +%= current[x - bpp];
        },
        2 => if (previous) |above| for (current, above) |*byte, above_byte| {
            byte.* +%= above_byte;
        },
        3 => if (previous) |above| {
            for (0..bpp) |x| current[x] +%= above[x] / 2;
            for (bpp..current.len) |x| current[x] +%= @intCast((@as(u16, current[x - bpp]) + above[x]) / 2);
        } else for (bpp..current.len) |x| {
            current[x] +%= current[x - bpp] / 2;
        },
        // Paeth with a zero left/upper-left column picks the byte above; with no row above it picks the left byte.
        4 => if (previous) |above| {
            for (0..bpp) |x| current[x] +%= above[x];
            for (bpp..current.len) |x| current[x] +%= paeth(current[x - bpp], above[x], above[x - bpp]);
        } else for (bpp..current.len) |x| {
            current[x] +%= current[x - bpp];
        },
        else => return error.InvalidFilterType,
    }
}

fn paeth(a: u8, b: u8, c: u8) u8 {
    const p: i32 = @as(i32, a) + @as(i32, b) - @as(i32, c);
    const pa = @abs(p - @as(i32, a));
    const pb = @abs(p - @as(i32, b));
    const pc = @abs(p - @as(i32, c));
    if (pa <= pb and pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
}
