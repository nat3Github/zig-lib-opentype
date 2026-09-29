const std = @import("std");

/// Which side of a byte offset the caret belongs to where the characters on
/// either side of it are drawn apart (a wrap point, a level-run boundary).
pub const Affinity = enum { before, after };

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
