// Derived from brotli (MIT) c/dec/bit_reader.h v1.2.0; see THIRD_PARTY_LICENSES.
const std = @import("std");

// brotli 1.2 layout: unconsumed bits sit at the bottom of `val` and
// `bit_pos` counts them, so a symbol read is `val & mask` with no shift by
// position on the decode critical path. 64-bit register only.
const RegT = u64;

const bit_mask_table = [33]u32{
    0x0000,     0x00000001, 0x00000003, 0x00000007, 0x0000000F, 0x0000001F, 0x0000003F, 0x0000007F,
    0x000000FF, 0x000001FF, 0x000003FF, 0x000007FF, 0x00000FFF, 0x00001FFF, 0x00003FFF, 0x00007FFF,
    0x0000FFFF, 0x0001FFFF, 0x0003FFFF, 0x0007FFFF, 0x000FFFFF, 0x001FFFFF, 0x003FFFFF, 0x007FFFFF,
    0x00FFFFFF, 0x01FFFFFF, 0x03FFFFFF, 0x07FFFFFF, 0x0FFFFFFF, 0x1FFFFFFF, 0x3FFFFFFF, 0x7FFFFFFF,
    0xFFFFFFFF,
};

fn bitMask(n: u32) u32 {
    return bit_mask_table[n];
}

pub const BitReader = struct {
    val: RegT = 0,
    bit_pos: u32 = 0,
    next_in: u32 = 0,
    avail_in: u32 = 0,

    pub fn init() BitReader {
        return .{};
    }

    pub fn remainingBytes(self: BitReader) u32 {
        if (self.overran()) return 0;
        const buffered = self.bit_pos >> 3;
        // Refills read ahead, so avail_in wraps while those bytes still sit in `val`.
        const read_ahead = 0 -% self.avail_in;
        if (read_ahead <= 64) return buffered -| read_ahead;
        return self.avail_in + buffered;
    }

    // More bits consumed than the input and its padding hold: bit_pos wrapped below zero.
    pub fn overran(self: BitReader) bool {
        return self.bit_pos > 64;
    }

    // Every refill is bounded against `input.len`: a crafted stream that
    // never sets is_last (e.g. a chain of zero-length metadata blocks) can
    // walk next_in past the padded buffer before decode.zig's metablock
    // budget trips. Once refills stop, bit_pos wraps below zero, refills
    // stay off, and reads see zero bits, which the decoder's corruption
    // checks reject. avail_in may wrap the same way; remainingBytes accounts
    // for it.
    inline fn fill(self: *BitReader, comptime bytes: u32, input: []const u8) void {
        if (self.bit_pos > 64 - 8 * bytes or self.next_in + 8 > input.len) return;
        const shift: u6 = @intCast(self.bit_pos);
        if (bytes == 4) {
            self.val |= @as(RegT, std.mem.readInt(u32, input[self.next_in..][0..4], .little)) << shift;
        } else {
            self.val |= std.mem.readInt(u64, input[self.next_in..][0..8], .little) << shift;
        }
        self.bit_pos += 8 * bytes;
        self.avail_in -%= bytes;
        self.next_in += bytes;
    }

    // BrotliFillBitWindow: constant widths <= 16 get the 7/6-byte refill,
    // everything else (including runtime widths <= 24) the 4-byte one.
    inline fn fillBitWindowConst(self: *BitReader, comptime n_bits: u32, input: []const u8) void {
        if (n_bits <= 8) {
            self.fill(7, input);
        } else if (n_bits <= 16) {
            self.fill(6, input);
        } else {
            self.fill(4, input);
        }
    }

    // Guarantees only 16 bits, reading at most 4 bytes of input.
    pub fn fillBitWindow16(self: *BitReader, input: []const u8) void {
        self.fill(4, input);
    }

    fn pullByte(self: *BitReader, input: []const u8) bool {
        if (self.avail_in == 0) return false;
        self.val |= @as(RegT, input[self.next_in]) << @intCast(self.bit_pos);
        self.bit_pos += 8;
        self.avail_in -= 1;
        self.next_in += 1;
        return true;
    }

    pub fn getBitsUnmasked(self: BitReader) RegT {
        return self.val;
    }

    pub fn get16BitsUnmasked(self: *BitReader, input: []const u8) u32 {
        self.fillBitWindowConst(16, input);
        return @truncate(self.val);
    }

    pub fn getBits(self: *BitReader, n_bits: u32, input: []const u8) u32 {
        self.fill(4, input);
        return @as(u32, @truncate(self.val)) & bitMask(n_bits);
    }

    pub fn dropBits(self: *BitReader, n_bits: u32) void {
        self.val >>= @as(u6, @truncate(n_bits));
        self.bit_pos -%= n_bits;
    }

    fn takeBits(self: *BitReader, n_bits: u32) u32 {
        const v = @as(u32, @truncate(self.val)) & bitMask(n_bits);
        self.dropBits(n_bits);
        return v;
    }

    // n_bits <= 24.
    pub fn readBits(self: *BitReader, n_bits: u32, input: []const u8) u32 {
        self.fill(4, input);
        return self.takeBits(n_bits);
    }

    // Advances to the next byte boundary; false if the skipped padding bits
    // were nonzero (malformed stream).
    pub fn jumpToByteBoundary(self: *BitReader) bool {
        const pad_bits_count: u32 = self.bit_pos & 0x7;
        return pad_bits_count == 0 or self.takeBits(pad_bits_count) == 0;
    }

    // Copies remaining buffered bytes to dest. num must not exceed remainingBytes().
    pub fn copyBytes(self: *BitReader, dest: []u8, num_in: u32, input: []const u8) void {
        var num = num_in;
        var offset: u32 = 0;
        while (self.bit_pos >= 8 and num > 0) {
            dest[offset] = @truncate(self.val);
            self.dropBits(8);
            offset += 1;
            num -= 1;
        }
        @memcpy(dest[offset..][0..num], input[self.next_in..][0..num]);
        self.avail_in -= num;
        self.next_in += num;
    }

    pub fn warmup(self: *BitReader, input: []const u8) bool {
        if (self.bit_pos == 0 and !self.pullByte(input)) return false;
        return true;
    }
};

test "reads bits LSB-first across refills of every width" {
    var data: [96]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i *% 151 +% 7);
    const widths = [_]u32{ 1, 15, 3, 24, 8, 16, 5, 7, 12, 2, 24, 9 };
    var br = BitReader.init();
    br.avail_in = 88;
    try std.testing.expect(br.warmup(&data));
    var bit: usize = 0;
    var round: usize = 0;
    while (bit + 40 < 64 * 8) : (round += 1) {
        const width = if (round % 3 == 2) @min(widths[round % widths.len], 16) else widths[round % widths.len];
        const got = switch (round % 3) {
            0 => br.readBits(width, &data),
            1 => br.getBits(width, &data),
            else => br.get16BitsUnmasked(&data) & bitMask(width),
        };
        if (round % 3 != 0) br.dropBits(width);
        var want: u32 = 0;
        for (0..width) |k| want |= @as(u32, (data[(bit + k) / 8] >> @intCast((bit + k) % 8)) & 1) << @intCast(k);
        try std.testing.expectEqual(want, got);
        bit += width;
    }
    try std.testing.expectEqual(@as(u32, @intCast(88 - (bit + 7) / 8)), br.remainingBytes());
}

test "warmup on exhausted input fails" {
    var br = BitReader.init();
    try std.testing.expect(!br.warmup(&[_]u8{0}));
}
