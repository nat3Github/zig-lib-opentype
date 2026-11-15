const std = @import("std");
const root = @import("root.zig");
const unicode = @import("unicode.zig");

const Bidi = unicode.Bidi;

/// Which side of a byte offset the caret belongs to where the characters on
/// either side of it are drawn apart (a wrap point, a level-run boundary).
pub const Affinity = enum { before, after };

pub const Caret = struct { byte: usize, affinity: Affinity };

/// One place the caret can sit on a placed line, and where that is on
/// screen. `rtl` is the direction of the run it belongs to, which decides
/// where the caret goes when a step runs off the end of the line. `frag`
/// names the caller's piece of the line the stop came from.
pub const CaretStop = struct {
    x: f32,
    byte: usize,
    affinity: Affinity,
    rtl: bool,
    frag: usize,
};

fn lessThanX(_: void, a: CaretStop, b: CaretStop) bool {
    return a.x < b.x;
}

/// Sorts a line's stops left to right. Pieces meeting inside one level run
/// name the same byte at the same x: keep one stop, or a keypress moves nowhere.
pub fn sortStops(stops: []CaretStop) []CaretStop {
    std.mem.sort(CaretStop, stops, {}, lessThanX);
    var kept: usize = 0;
    for (stops) |st| {
        if (kept > 0) {
            const prev = &stops[kept - 1];
            if (prev.byte == st.byte and @abs(prev.x - st.x) < 0.01) {
                if (st.affinity == .after) prev.* = st;
                continue;
            }
        }
        stops[kept] = st;
        kept += 1;
    }
    return stops[0..kept];
}

/// Which stop the caret is at. A level-run boundary is two stops sharing a
/// byte at two different x, so affinity picks between them; a stale affinity
/// still finds the byte.
pub fn stopIndex(stops: []const CaretStop, byte: usize, affinity: Affinity) ?usize {
    var by_byte: ?usize = null;
    for (stops, 0..) |st, i| {
        if (st.byte != byte) continue;
        if (st.affinity == affinity) return i;
        by_byte = by_byte orelse i;
    }
    return by_byte;
}

/// The stop TextKit gives `byte`: at a level-run boundary the side in a run
/// of the paragraph's direction, whatever the affinity.
pub fn paragraphSideStop(stops: []const CaretStop, byte: usize, paragraph_rtl: bool) ?usize {
    var found: ?usize = null;
    for (stops, 0..) |st, i| {
        if (st.byte != byte) continue;
        if (st.rtl == paragraph_rtl) return i;
        found = found orelse i;
    }
    return found;
}

/// Screen x of the line's edges on the paragraph's start and end sides.
pub fn paragraphEdges(stops: []const CaretStop, paragraph_rtl: bool) [2]f32 {
    const left = stops[0].x;
    const right = stops[stops.len - 1].x;
    return if (paragraph_rtl) .{ right, left } else .{ left, right };
}

/// Where the caret for `byte` is drawn (TextKit): the line's first byte at
/// the paragraph's start edge, its last byte next to the last character,
/// any other byte on its paragraph side.
pub fn drawnStop(stops: []const CaretStop, byte: usize, line_bytes: [2]usize, paragraph_rtl: bool) ?CaretStop {
    if (stops.len == 0) return null;
    if (byte == line_bytes[0]) {
        var st = stops[paragraphSideStop(stops, byte, paragraph_rtl) orelse return null];
        st.x = paragraphEdges(stops, paragraph_rtl)[0];
        return st;
    }
    if (byte == line_bytes[1]) {
        for (stops) |st| if (st.byte == byte and st.affinity == .before) return st;
    }
    return stops[paragraphSideStop(stops, byte, paragraph_rtl) orelse return null];
}

/// One stop per byte for arrow keys: the drawn one, except that the line's
/// last byte sits at the paragraph's end edge, so a step past either edge
/// leaves the line (TextKit).
pub fn movementStops(arena: std.mem.Allocator, stops: []const CaretStop, line_bytes: [2]usize, paragraph_rtl: bool) []const CaretStop {
    if (stops.len == 0) return &.{};
    var moves: std.ArrayList(CaretStop) = .empty;
    const edges = paragraphEdges(stops, paragraph_rtl);
    for (stops, 0..) |st, i| {
        if (paragraphSideStop(stops, st.byte, paragraph_rtl) != i) continue;
        var move = st;
        if (st.byte == line_bytes[0]) move.x = edges[0] else if (st.byte == line_bytes[1]) move.x = edges[1];
        moves.append(arena, move) catch break;
    }
    std.mem.sort(CaretStop, moves.items, {}, lessThanX);
    return moves.items;
}

/// The neighbouring stop at a different x. A level-run boundary draws two
/// bytes at one x; like TextKit, take the one in a run of the paragraph's
/// direction, so typing there continues the paragraph's side, then the one
/// in the piece being left.
pub fn nextVisualStop(stops: []const CaretStop, from: usize, right: bool, paragraph_rtl: bool) ?usize {
    const rank = struct {
        fn rank(st: CaretStop, from_frag: usize, para_rtl: bool) u2 {
            return @as(u2, @intFromBool(st.rtl == para_rtl)) * 2 + @intFromBool(st.frag == from_frag);
        }
    }.rank;
    var best: ?usize = null;
    var i = from;
    while (true) {
        if (right) {
            if (i + 1 >= stops.len) break;
            i += 1;
        } else {
            if (i == 0) break;
            i -= 1;
        }
        if (@abs(stops[i].x - stops[from].x) < 0.01) continue;
        if (best) |b| {
            if (@abs(stops[i].x - stops[b].x) >= 0.01) break;
            if (rank(stops[i], stops[from].frag, paragraph_rtl) > rank(stops[b], stops[from].frag, paragraph_rtl)) best = i;
        } else best = i;
    }
    return best;
}

/// Bytes of each neighbouring piece used as shaping context. Joining and
/// kerning reach one glyph, ligatures a few more; a cap keeps a line's
/// reshape linear in piece count. Raise it if a real feature spans more.
pub const neighbour_context_bytes = 32;

pub fn contextTail(text: []const u8) []const u8 {
    if (text.len <= neighbour_context_bytes) return text;
    var i = text.len - neighbour_context_bytes;
    while (i < text.len and text[i] & 0xc0 == 0x80) i += 1;
    return text[i..];
}

pub fn contextHead(text: []const u8) []const u8 {
    if (text.len <= neighbour_context_bytes) return text;
    var i: usize = neighbour_context_bytes;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return text[0..i];
}

/// Nothing joins, ligates or kerns across whitespace, so a boundary with
/// whitespace on either side needs no context pass.
pub fn stickyBoundary(before: []const u8, after: []const u8) bool {
    if (before.len == 0 or after.len == 0) return false;
    return !std.ascii.isWhitespace(before[before.len - 1]) and !std.ascii.isWhitespace(after[0]);
}

/// CSS `text-align`; `.start` and `.end` follow the paragraph direction.
pub const Align = enum {
    start,
    end,
    left,
    right,
    center,

    /// Share of a line's free space that goes before it: 0 left, 1 right.
    pub fn factor(self: Align, paragraph_rtl: bool) f32 {
        return switch (self) {
            .left => 0,
            .right => 1,
            .center => 0.5,
            .start => if (paragraph_rtl) 1 else 0,
            .end => if (paragraph_rtl) 0 else 1,
        };
    }
};

/// CSS `line-break`, `word-break` and `overflow-wrap` for picking where a
/// line that ran out of width wraps.
pub const Wrap = struct {
    strictness: root.LineBreakStrictness = .strict,
    word_break: root.WordBreakMode = .normal,
    word_dictionaries: root.WordDictionaries = .embedded,
    /// `overflow-wrap: anywhere`: an over-long word breaks between
    /// characters instead of overflowing whole.
    anywhere: bool = true,

    pub const Point = struct {
        /// Bytes the line takes.
        end: usize,
        /// Bytes that are drawn: `end` less a trailing hard break and hanging spaces.
        ink_end: usize,
        /// No break opportunity: the word runs past the width to its end.
        overflow: bool = false,
    };

    /// Where `text` wraps when only its first `fits` bytes fit, or null to
    /// break between characters at `fits`.
    pub fn point(self: Wrap, scratch: std.mem.Allocator, text: []const u8, fits: usize) ?Point {
        // Spaces past the width hang (CSS white-space: normal) and UAX #14 only
        // breaks after them, so search from past the run. Only U+0020 hangs.
        var hang_end = fits;
        while (hang_end < text.len and text[hang_end] == ' ') hang_end += 1;
        if (root.firstHardBreak(text[hang_end..])) |hb| {
            if (hb.start == 0) hang_end += hb.len;
        }
        // `+ 1` decodes the codepoint at `hang_end`, so a break right at
        // `hang_end` isn't discarded as the window-edge eot.
        const found = if (hang_end == text.len) text.len else root.lastLineBreakOpportunity(scratch, text, hang_end + 1, self.strictness, self.word_break, self.word_dictionaries);
        if (found) |end| {
            var ink_end = end - root.trailingHardBreakLen(text[0..end]);
            while (ink_end > 0 and text[ink_end - 1] == ' ') ink_end -= 1;
            if (ink_end == 0) ink_end = end;
            return .{ .end = end, .ink_end = ink_end };
        }
        if (self.anywhere) return null;
        const end = root.nextLineBreakOpportunity(scratch, text, fits, self.strictness, self.word_break, self.word_dictionaries) orelse text.len;
        return .{ .end = end, .ink_end = end, .overflow = true };
    }

    /// The break opportunity before `end`, if one leaves the line non-empty.
    pub fn previous(self: Wrap, scratch: std.mem.Allocator, text: []const u8, end: usize) ?usize {
        const prev = root.lastLineBreakOpportunity(scratch, text, end, self.strictness, self.word_break, self.word_dictionaries) orelse return null;
        if (prev == 0 or prev >= end) return null;
        return prev;
    }
};

/// Byte length of the widest grapheme-aligned logical prefix of `text` that
/// fits `max_width` with an ellipsis `ellipsis_width` wide after it.
/// `measure.fit(text, width)` is how many bytes of `text` shaped whole fit
/// `width`; `measure.width(text)` is `text` shaped alone.
pub fn ellipsisCut(text: []const u8, max_width: f32, ellipsis_width: f32, measure: anytype) usize {
    const end = measure.fit(text, max_width - ellipsis_width);
    var cut: usize = 0;
    while (cut < end) {
        const next = unicode.nextGraphemeBoundary(text, cut);
        if (next > end) break;
        cut = next;
    }
    // The walk above measured inside the whole line's shape; the prefix is
    // drawn shaped on its own (joining forms at the cut can differ).
    while (cut > 0 and measure.width(text[0..cut]) + ellipsis_width > max_width) {
        var prev: usize = 0;
        while (true) {
            const next = unicode.nextGraphemeBoundary(text, prev);
            if (next >= cut) break;
            prev = next;
        }
        cut = prev;
    }
    return cut;
}

/// How a placed line is selected: a logical byte range, or the graphemes
/// whose centre lies strictly between two x.
pub const Selection = union(enum) {
    bytes: [2]usize,
    x: [2]f32,
};

/// A selection extended between an anchor and a focus caret, resolved line
/// by line in visual order (TextKit): across a direction boundary it covers
/// the graphemes on screen between the two carets, which can be several
/// logical ranges. Feed it each placed line top to bottom through
/// `lineSelection`, each piece's selected offsets through `record`, then
/// read the result with `finish`.
pub const VisualSelection = struct {
    pub const max_ranges = 8;

    anchor_seen: bool = false,
    focus_seen: bool = false,
    anchor_x: f32 = 0,
    focus_x: f32 = 0,
    anchor_y: f32 = 0,
    focus_y: f32 = 0,
    /// The line holding the selection's lower caret, which Left/Right
    /// collapse onto when the selection spans lines.
    top_line_mixed: bool = false,
    top_line_rtl: bool = false,
    top_line_end: usize = 0,
    ranges: [max_ranges][2]usize = undefined,
    len: usize = 0,
    overflow: bool = false,

    pub const Result = struct {
        /// Logical ranges in text order.
        ranges: []const [2]usize,
        /// Where Left/Right collapse the selection.
        left: Caret,
        right: Caret,
    };

    /// How the placed `line` (a `*const Line(_)`) is selected: between the
    /// two carets on one line; on the first line from the caret to the
    /// line's visual end, on the last from the line's visual start to the
    /// caret. A line without direction changes selects logically.
    pub fn lineSelection(self: *VisualSelection, arena: std.mem.Allocator, line: anytype, shaping: anytype, anchor: Caret, focus: Caret, text_done: bool, paragraph_rtl: bool) Selection {
        const line_first, const line_last = line.bytes();
        const line_y = line.pieces.items[0].y;
        const anchor_x = if (line.caret(arena, shaping, anchor, text_done, paragraph_rtl)) |st| st.x else null;
        // A caret at the line's logical start or end selects out to the line's
        // edge on the paragraph's side, wherever it is drawn (TextKit: Shift+Cmd+
        // Right in "abc שלום" selects all of it).
        const inf = std.math.inf(f32);
        const edge_sign: f32 = if (paragraph_rtl) -1 else 1;
        var focus_x = if (line.caret(arena, shaping, focus, text_done, paragraph_rtl)) |st| st.x else null;
        if (focus_x != null and line_first != line_last) {
            if (focus.byte == line_first) focus_x = -edge_sign * inf;
            if (focus.byte == line_last) focus_x = edge_sign * inf;
        }
        if (anchor_x) |x| {
            self.anchor_seen = true;
            self.anchor_x = x;
            self.anchor_y = line_y;
        }
        if (focus_x) |x| {
            self.focus_seen = true;
            self.focus_x = x;
            self.focus_y = line_y;
        }

        const lo = @min(anchor.byte, focus.byte);
        const hi = @max(anchor.byte, focus.byte);
        const mixed = line.mixedDirection();
        if ((anchor_x != null and anchor.byte == lo) or (focus_x != null and focus.byte == lo)) {
            self.top_line_mixed = mixed;
            self.top_line_rtl = paragraph_rtl;
            self.top_line_end = line_last;
        }
        // A focus on the line's first or last byte selects logically (TextKit:
        // Shift+Cmd+Left from "abc שלום"'s end selects all of it).
        const focus_at_line_edge = focus_x != null and (focus.byte == line_first or focus.byte == line_last);
        if (!mixed or focus_at_line_edge or (anchor_x == null and focus_x == null)) return .{ .bytes = .{ lo, hi } };
        if (anchor_x) |ax| if (focus_x) |fx| return .{ .x = .{ @min(ax, fx), @max(ax, fx) } };

        const x = anchor_x orelse focus_x.?;
        const first_line = (if (anchor_x != null) anchor.byte else focus.byte) == lo;
        return .{ .x = if (first_line != paragraph_rtl) .{ x, inf } else .{ -inf, x } };
    }

    /// Adds the offsets `piece` of a piece starting at `piece_byte` that
    /// `Line.selected` reported, in emit (logical) order.
    pub fn record(self: *VisualSelection, piece_byte: usize, piece: [2]usize) void {
        if (piece[0] == piece[1]) return;
        const range = [2]usize{ piece_byte + piece[0], piece_byte + piece[1] };
        if (self.len > 0 and self.ranges[self.len - 1][1] == range[0]) {
            self.ranges[self.len - 1][1] = range[1];
        } else if (self.len < max_ranges) {
            self.ranges[self.len] = range;
            self.len += 1;
        } else {
            self.overflow = true;
        }
    }

    /// Null when a caret was never laid out or the ranges overflowed.
    pub fn finish(self: *const VisualSelection, anchor: Caret, focus: Caret) ?Result {
        if (!self.anchor_seen or !self.focus_seen or self.overflow or self.len == 0) return null;
        const ranges = self.ranges[0..self.len];
        // Left/Right collapse onto whichever of the anchor and focus is further
        // that way on screen (TextKit). Across lines they collapse onto the top
        // line: toward its paragraph start the lower caret, toward its end the
        // higher one, or the line's own end when the line mixes directions.
        if (self.anchor_y == self.focus_y) {
            const anchor_left = self.anchor_x <= self.focus_x;
            return .{ .ranges = ranges, .left = if (anchor_left) anchor else focus, .right = if (anchor_left) focus else anchor };
        }
        const anchor_lower = anchor.byte <= focus.byte;
        const lower = if (anchor_lower) anchor else focus;
        const higher = if (anchor_lower) focus else anchor;
        const toward_end: Caret = if (self.top_line_mixed) .{ .byte = self.top_line_end, .affinity = .before } else higher;
        return .{
            .ranges = ranges,
            .left = if (self.top_line_rtl) toward_end else lower,
            .right = if (self.top_line_rtl) lower else toward_end,
        };
    }
};

/// One line of styled text pieces, appended in logical order and placed
/// once the line is complete: reshaped across piece boundaries, split and
/// reordered into visual order (UAX #9 L2), and aligned. Answers caret, hit
/// and selection queries against where the pieces landed.
///
/// Every function taking `shaping` calls back into the caller's shaper:
/// - `caretOffset(*const Piece, off) f32`: caret x after `off` logical bytes,
///   from the piece's left edge (an RTL piece starts at its right edge).
/// - `byteAtOffset(*const Piece, x) usize`: inverse of `caretOffset`.
/// - `sameRun(*const Piece, *const Piece) bool`: the two can shape as one
///   run (same font), so one is shaping context for the other.
/// - `reshape(*Piece, context, item_start, ReshapeOptions) bool`: shape
///   `piece.text`, found at `context[item_start..]`, with the rest of
///   `context` around it; sets `w` (and `h` for a split). False on failure,
///   where a split must still leave a usable width.
pub fn Line(comptime Payload: type) type {
    return struct {
        const Self = @This();

        pub const Piece = struct {
            text: []const u8,
            /// Offset of `text` within the caller's whole text.
            byte: usize,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            /// Odd bidi level: the logical prefix occupies the right of `[x, x + w)`.
            rtl: bool = false,
            /// `text` ends in the hard break that closes the line.
            newline: bool,
            data: Payload,

            /// Caret x after `off` logical bytes, from the pen positions of
            /// the shape (ink widths are not additive).
            pub fn caretX(piece: *const Piece, shaping: anytype, off: usize) f32 {
                return piece.x + shaping.caretOffset(piece, off);
            }

            /// The caret for a point at `x` inside the piece. Landing on the
            /// logical end is the far side of a level-run boundary, and
            /// `.before` keeps the caret there instead of letting the next
            /// run claim the byte and draw it elsewhere.
            pub fn hit(piece: *const Piece, shaping: anytype, x: f32) Caret {
                const off = @min(shaping.byteAtOffset(piece, x - piece.x), piece.text.len);
                return .{ .byte = piece.byte + off, .affinity = if (off == piece.text.len) .before else .after };
            }
        };

        pub const ReshapeOptions = struct {
            base_direction: Bidi.ParagraphDirection,
            /// Where on its line the piece starts, for tab stops.
            tab_origin: f32 = 0,
            /// The piece was cut from a longer one by bidi reordering, so any
            /// shape it carries covers bytes it no longer owns.
            split: bool = false,
        };

        pieces: std.ArrayList(Piece) = .empty,
        /// Some piece may hold RTL text or a bidi control; false skips the
        /// bidi pass on an LTR paragraph.
        maybe_rtl: bool = false,

        pub fn append(self: *Self, arena: std.mem.Allocator, piece: Piece) std.mem.Allocator.Error!void {
            try self.pieces.append(arena, piece);
            self.maybe_rtl = self.maybe_rtl or Bidi.mayNeedReorder(piece.text);
        }

        pub fn clear(self: *Self) void {
            self.pieces.clearRetainingCapacity();
            self.maybe_rtl = false;
        }

        /// An RTL base direction reorders lines holding no RTL character at
        /// all: digits take an even level above it and the neutrals between
        /// them the odd base level.
        pub fn needsReorder(self: *const Self, base_direction: Bidi.ParagraphDirection) bool {
            return self.maybe_rtl or base_direction == .rtl;
        }

        /// Places the complete line and returns how far alignment moved it.
        /// `direction` is the paragraph's base direction, `.auto` until its
        /// first strong character, which pins it.
        pub fn place(self: *Self, arena: std.mem.Allocator, shaping: anytype, direction: *Bidi.ParagraphDirection, text_align: Align, width: f32) f32 {
            self.reshapeAcrossPieces(arena, shaping, direction.*);
            if (self.needsReorder(direction.*)) self.reorder(arena, shaping, direction);
            return self.alignTo(text_align.factor(direction.* == .rtl), width);
        }

        /// Reshape pieces at non-whitespace boundaries with their neighbours'
        /// bytes as context (Arabic joining, kerning), then re-place the line
        /// since joined forms are narrower.
        fn reshapeAcrossPieces(self: *Self, arena: std.mem.Allocator, shaping: anytype, base_direction: Bidi.ParagraphDirection) void {
            const items = self.pieces.items;
            if (items.len < 2) return;
            var any = false;
            for (items, 0..) |*piece, i| {
                // A different font is a different shaping run: its glyphs would
                // be context in the wrong typeface, and nothing joins across it.
                const before = if (i > 0 and shaping.sameRun(&items[i - 1], piece)) contextTail(items[i - 1].text) else "";
                const after = if (i + 1 < items.len and shaping.sameRun(&items[i + 1], piece)) contextHead(items[i + 1].text) else "";
                const lead = if (stickyBoundary(before, piece.text)) before else "";
                const trail = if (stickyBoundary(piece.text, after)) after else "";
                if (lead.len == 0 and trail.len == 0) continue;
                const context = std.mem.concat(arena, u8, &.{ lead, piece.text, trail }) catch continue;
                if (shaping.reshape(piece, context, lead.len, ReshapeOptions{ .base_direction = base_direction, .tab_origin = piece.x })) any = true;
            }
            if (!any) return;
            var x = items[0].x;
            for (items) |*piece| {
                piece.x = x;
                x += piece.w;
            }
        }

        /// Splits the line into level-run pieces, kept in logical order, and
        /// lays them out left to right in visual order (rule L2).
        fn reorder(self: *Self, arena: std.mem.Allocator, shaping: anytype, direction: *Bidi.ParagraphDirection) void {
            const items = self.pieces.items;
            const texts = arena.alloc([]const u8, items.len) catch return;
            for (items, texts) |piece, *t| t.* = piece.text;
            const runs = (Bidi.lineRuns(arena, texts, direction) catch return) orelse return;

            var out: std.ArrayList(Piece) = .empty;
            out.ensureTotalCapacityPrecise(arena, runs.len) catch return;
            for (runs) |run| {
                const src = items[run.slice];
                var piece = src;
                piece.text = src.text[run.start..run.end];
                piece.byte = src.byte + run.start;
                piece.rtl = run.level % 2 == 1;
                if (run.start != 0 or run.end != src.text.len) {
                    // Only the piece holding the source's tail closes the line.
                    piece.newline = src.newline and run.end == src.text.len;
                    _ = shaping.reshape(&piece, src.text, run.start, ReshapeOptions{ .base_direction = direction.*, .split = true });
                }
                out.appendAssumeCapacity(piece);
            }

            const levels = arena.alloc(u8, runs.len) catch return;
            for (runs, levels) |run, *l| l.* = run.level;
            const order = Bidi.reorderVisual(arena, levels) catch return;
            var x = items[0].x;
            for (order) |i| {
                out.items[i].x = x;
                x += out.items[i].w;
            }
            self.pieces = out;
        }

        fn alignTo(self: *Self, align_factor: f32, width: f32) f32 {
            const items = self.pieces.items;
            if (align_factor == 0 or items.len == 0) return 0;
            var right = items[0].x;
            for (items) |piece| right = @max(right, piece.x + piece.w);
            // A caller that has no width yet leaves the line where it is.
            const shift = (width - right) * align_factor;
            if (width == 0 or shift <= 0) return 0;
            for (items) |*piece| piece.x += shift;
            return shift;
        }

        /// First and last caret byte; a trailing hard break is not a caret
        /// position of its own.
        pub fn bytes(self: *const Self) [2]usize {
            var range: [2]usize = .{ std.math.maxInt(usize), 0 };
            for (self.pieces.items) |piece| {
                range[0] = @min(range[0], piece.byte);
                range[1] = @max(range[1], piece.byte + piece.text.len - root.trailingHardBreakLen(piece.text));
            }
            return range;
        }

        /// Far-right byte: the logical end of a line read left to right, the
        /// logical start of one read right to left.
        pub fn endByte(self: *const Self) usize {
            const items = self.pieces.items;
            var last = items[0];
            for (items) |piece| {
                if (piece.x + piece.w > last.x + last.w) last = piece;
            }
            if (last.rtl) return last.byte;
            return last.byte + last.text.len - root.trailingHardBreakLen(last.text);
        }

        pub fn leftX(self: *const Self) f32 {
            var left = self.pieces.items[0].x;
            for (self.pieces.items) |piece| left = @min(left, piece.x);
            return left;
        }

        pub fn mixedDirection(self: *const Self) bool {
            const items = self.pieces.items;
            for (items) |piece| if (piece.rtl != items[0].rtl) return true;
            return false;
        }

        /// Every caret position on the line, left to right. Quadratic in the
        /// line length; one line per query is cheap enough.
        pub fn stops(self: *const Self, arena: std.mem.Allocator, shaping: anytype) []const CaretStop {
            var list: std.ArrayList(CaretStop) = .empty;
            for (self.pieces.items, 0..) |*piece, index| {
                // A trailing hard break is not a caret position of its own: the
                // caret past it belongs to the next line.
                const text = piece.text[0 .. piece.text.len - root.trailingHardBreakLen(piece.text)];
                var off: usize = 0;
                while (true) {
                    list.append(arena, .{
                        .x = piece.caretX(shaping, off),
                        .byte = piece.byte + off,
                        // A lone hard break closes no text, so it is not the far side of any.
                        .affinity = if (off == text.len and off > 0) .before else .after,
                        .rtl = piece.rtl,
                        .frag = index,
                    }) catch break;
                    if (off >= text.len) break;
                    off = unicode.nextGraphemeBoundary(text, off);
                }
            }
            return sortStops(list.items);
        }

        /// Where the caret for `caret` is drawn, or null when another line
        /// owns it. A wrap point belongs to the line its affinity points
        /// into; `text_done` says no line follows to claim the end.
        pub fn caret(self: *const Self, arena: std.mem.Allocator, shaping: anytype, at: Caret, text_done: bool, paragraph_rtl: bool) ?CaretStop {
            const range = self.textBytes();
            if (at.byte < range[0] or at.byte > range[1]) return null;
            if (at.byte == range[0] and at.affinity == .before and range[0] != 0) return null;
            if (at.byte == range[1] and at.affinity == .after and !text_done) return null;
            return drawnStop(self.stops(arena, shaping), at.byte, self.bytes(), paragraph_rtl);
        }

        fn textBytes(self: *const Self) [2]usize {
            var range: [2]usize = .{ std.math.maxInt(usize), 0 };
            for (self.pieces.items) |piece| {
                range[0] = @min(range[0], piece.byte);
                range[1] = @max(range[1], piece.byte + piece.text.len);
            }
            return range;
        }

        pub const Hit = struct { index: usize, caret: Caret };

        /// Which piece a point hits, scanned by visual x. `line_end` answers
        /// a point past the far edge of a hard-broken line; a wrapped line's
        /// far edge is left to the caller, which knows where the next starts.
        pub fn hit(self: *const Self, shaping: anytype, x: f32, y: f32, line_end: usize) ?Hit {
            const items = self.pieces.items;
            if (items.len == 0) return null;
            // Above the line there is no x to read, so the answer is where the
            // line starts in the text.
            if (y < items[0].y) return .{ .index = 0, .caret = .{ .byte = items[0].byte, .affinity = .after } };

            var before: ?usize = null;
            var past_end = false;
            for (items, 0..) |*piece, i| {
                if (y >= piece.y + piece.h) continue;
                if (x < piece.x) {
                    if (before == null or piece.x < items[before.?].x) before = i;
                } else if (x < piece.x + piece.w) {
                    return .{ .index = i, .caret = piece.hit(shaping, x) };
                } else if (piece.newline) {
                    past_end = true;
                }
            }
            if (before) |i| {
                const piece = items[i];
                return .{ .index = i, .caret = .{ .byte = if (piece.rtl) piece.byte + piece.text.len else piece.byte, .affinity = .after } };
            }
            if (!past_end) return null;
            // The far-right byte can sit in any piece of a reordered line.
            for (items, 0..) |piece, i| {
                if (line_end >= piece.byte and line_end < piece.byte + piece.text.len) return .{ .index = i, .caret = .{ .byte = line_end, .affinity = .after } };
            }
            return .{ .index = items.len - 1, .caret = .{ .byte = line_end, .affinity = .after } };
        }

        /// Offsets of piece `index`'s text that `selection` covers. A piece is
        /// one level run, so what lies between two x on screen is one range.
        pub fn selected(self: *const Self, shaping: anytype, index: usize, selection: Selection) [2]usize {
            const piece = &self.pieces.items[index];
            switch (selection) {
                .bytes => |b| {
                    const start = std.math.clamp(b[0], piece.byte, piece.byte + piece.text.len) - piece.byte;
                    const end = std.math.clamp(b[1], piece.byte, piece.byte + piece.text.len) - piece.byte;
                    return .{ start, @max(start, end) };
                },
                .x => |span| {
                    var first: ?usize = null;
                    var last: usize = 0;
                    var off: usize = 0;
                    var x0 = piece.caretX(shaping, 0);
                    while (off < piece.text.len) {
                        const next = unicode.nextGraphemeBoundary(piece.text, off);
                        const x1 = piece.caretX(shaping, next);
                        const center = (x0 + x1) / 2;
                        if (center > span[0] and center < span[1]) {
                            if (first == null) first = off;
                            last = next;
                        }
                        off = next;
                        x0 = x1;
                    }
                    return .{ first orelse 0, if (first != null) last else 0 };
                },
            }
        }

        pub const Step = struct {
            /// Where the caret landed, null if it did not move on this line.
            to: ?Caret,
            /// Logical steps left over that leave the line (positive forward).
            logical: i8,
        };

        /// Steps the caret `count` graphemes across the line in visual order
        /// (positive right). A step past the paragraph's end edge from the
        /// line's last byte, or past its start edge from the first, is handed
        /// back as a logical count that leaves the line (TextKit).
        pub fn stepVisual(self: *const Self, arena: std.mem.Allocator, shaping: anytype, from: Caret, count: i8, paragraph_rtl: bool) Step {
            if (count == 0) return .{ .to = null, .logical = 0 };
            if (self.pieces.items.len == 0) return .{ .to = null, .logical = if (paragraph_rtl) -count else count };
            const range = self.bytes();
            const moves = movementStops(arena, self.stops(arena, shaping), range, paragraph_rtl);
            var idx = stopIndex(moves, from.byte, from.affinity) orelse return .{ .to = null, .logical = count };

            var left = count;
            var to: ?Caret = null;
            while (left != 0) {
                const right = left > 0;
                idx = nextVisualStop(moves, idx, right, paragraph_rtl) orelse break;
                to = .{ .byte = moves[idx].byte, .affinity = if (moves[idx].byte == range[1]) .before else .after };
                left -= if (right) 1 else -1;
            }
            // A count that outruns the line after a step landed is dropped;
            // key repeat brings the rest.
            if (to != null) return .{ .to = to, .logical = 0 };
            const toward_end = (left > 0) != paragraph_rtl;
            const at = moves[idx].byte;
            if (toward_end and at == range[1] or !toward_end and at == range[0]) {
                return .{ .to = null, .logical = if (paragraph_rtl) -left else left };
            }
            return .{ .to = null, .logical = 0 };
        }
    };
}
