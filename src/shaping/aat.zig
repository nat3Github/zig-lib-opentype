// Derived from HarfBuzz (Old MIT); see THIRD_PARTY_LICENSES.
//! AAT `morx` substitution, ported from hb-aat-layout-morx-table.hh,
//! hb-aat-layout-common.hh, hb-aat-layout.cc and hb-aat-map.cc. The `ltag`
//! language match in compile_flags and the legacy `mort` table are not ported.
const std = @import("std");
const parsing = @import("../parsing.zig");
const common = @import("common.zig");
const fallback_mod = @import("fallback.zig");
const morx = parsing.Table.morx;
const Buffer = common.Buffer;
const Digest = common.Digest;
const Direction = common.Direction;
const GlyphInfo = common.GlyphInfo;
const Tag = common.Tag;
const Entry = morx.Entry;
const StateTable = morx.StateTable;
const Lookup = morx.Lookup;
const deleted_glyph = morx.deleted_glyph;

const tag_morx = Tag{ 'm', 'o', 'r', 'x' };
const tag_feat = Tag{ 'f', 'e', 'a', 't' };
const tag_kerx = Tag{ 'k', 'e', 'r', 'x' };
const tag_gsub = Tag{ 'G', 'S', 'U', 'B' };
const tag_gdef = Tag{ 'G', 'D', 'E', 'F' };
const tag_maxp = Tag{ 'm', 'a', 'x', 'p' };

const coverage_vertical: u8 = 0x80;
const coverage_backwards: u8 = 0x40;
const coverage_all_directions: u8 = 0x20;
const coverage_logical: u8 = 0x10;

const flag_set_mark: u16 = 0x8000;
const flag_dont_advance: u16 = 0x4000;
/// HB_MAX_CONTEXT_LENGTH.
const max_context_length = 64;

const feature_type_character_alternatives: u16 = 17;
const feature_type_letter_case: u16 = 3;
const feature_selector_small_caps: u16 = 3;
const feature_type_lower_case: u16 = 37;
const feature_selector_lower_case_small_caps: u16 = 1;

const FeatureMapping = struct { tag: Tag, type: u16, on: u16, off: u16 };

/// hb-aat-layout.cc's `feature_mappings`, data courtesy of Apple.
const feature_mappings = [_]FeatureMapping{
    .{ .tag = "afrc".*, .type = 11, .on = 1, .off = 0 },
    .{ .tag = "c2pc".*, .type = 38, .on = 2, .off = 0 },
    .{ .tag = "c2sc".*, .type = 38, .on = 1, .off = 0 },
    .{ .tag = "calt".*, .type = 36, .on = 0, .off = 1 },
    .{ .tag = "case".*, .type = 33, .on = 0, .off = 1 },
    .{ .tag = "clig".*, .type = 1, .on = 18, .off = 19 },
    .{ .tag = "cpsp".*, .type = 33, .on = 2, .off = 3 },
    .{ .tag = "cswh".*, .type = 36, .on = 4, .off = 5 },
    .{ .tag = "dlig".*, .type = 1, .on = 4, .off = 5 },
    .{ .tag = "expt".*, .type = 20, .on = 10, .off = 16 },
    .{ .tag = "frac".*, .type = 11, .on = 2, .off = 0 },
    .{ .tag = "fwid".*, .type = 22, .on = 1, .off = 7 },
    .{ .tag = "halt".*, .type = 22, .on = 6, .off = 7 },
    .{ .tag = "hist".*, .type = 40, .on = 0, .off = 1 },
    .{ .tag = "hkna".*, .type = 34, .on = 0, .off = 1 },
    .{ .tag = "hlig".*, .type = 1, .on = 20, .off = 21 },
    .{ .tag = "hngl".*, .type = 23, .on = 1, .off = 0 },
    .{ .tag = "hojo".*, .type = 20, .on = 12, .off = 16 },
    .{ .tag = "hwid".*, .type = 22, .on = 2, .off = 7 },
    .{ .tag = "ital".*, .type = 32, .on = 2, .off = 3 },
    .{ .tag = "jp04".*, .type = 20, .on = 11, .off = 16 },
    .{ .tag = "jp78".*, .type = 20, .on = 2, .off = 16 },
    .{ .tag = "jp83".*, .type = 20, .on = 3, .off = 16 },
    .{ .tag = "jp90".*, .type = 20, .on = 4, .off = 16 },
    .{ .tag = "liga".*, .type = 1, .on = 2, .off = 3 },
    .{ .tag = "lnum".*, .type = 21, .on = 1, .off = 2 },
    .{ .tag = "mgrk".*, .type = 15, .on = 10, .off = 11 },
    .{ .tag = "nlck".*, .type = 20, .on = 13, .off = 16 },
    .{ .tag = "onum".*, .type = 21, .on = 0, .off = 2 },
    .{ .tag = "ordn".*, .type = 10, .on = 3, .off = 0 },
    .{ .tag = "palt".*, .type = 22, .on = 5, .off = 7 },
    .{ .tag = "pcap".*, .type = 37, .on = 2, .off = 0 },
    .{ .tag = "pkna".*, .type = 22, .on = 0, .off = 7 },
    .{ .tag = "pnum".*, .type = 6, .on = 1, .off = 4 },
    .{ .tag = "pwid".*, .type = 22, .on = 0, .off = 7 },
    .{ .tag = "qwid".*, .type = 22, .on = 4, .off = 7 },
    .{ .tag = "rlig".*, .type = 1, .on = 0, .off = 1 },
    .{ .tag = "ruby".*, .type = 28, .on = 2, .off = 3 },
    .{ .tag = "sinf".*, .type = 10, .on = 4, .off = 0 },
    .{ .tag = "smcp".*, .type = 37, .on = 1, .off = 0 },
    .{ .tag = "smpl".*, .type = 20, .on = 1, .off = 16 },
    .{ .tag = "ss01".*, .type = 35, .on = 2, .off = 3 },
    .{ .tag = "ss02".*, .type = 35, .on = 4, .off = 5 },
    .{ .tag = "ss03".*, .type = 35, .on = 6, .off = 7 },
    .{ .tag = "ss04".*, .type = 35, .on = 8, .off = 9 },
    .{ .tag = "ss05".*, .type = 35, .on = 10, .off = 11 },
    .{ .tag = "ss06".*, .type = 35, .on = 12, .off = 13 },
    .{ .tag = "ss07".*, .type = 35, .on = 14, .off = 15 },
    .{ .tag = "ss08".*, .type = 35, .on = 16, .off = 17 },
    .{ .tag = "ss09".*, .type = 35, .on = 18, .off = 19 },
    .{ .tag = "ss10".*, .type = 35, .on = 20, .off = 21 },
    .{ .tag = "ss11".*, .type = 35, .on = 22, .off = 23 },
    .{ .tag = "ss12".*, .type = 35, .on = 24, .off = 25 },
    .{ .tag = "ss13".*, .type = 35, .on = 26, .off = 27 },
    .{ .tag = "ss14".*, .type = 35, .on = 28, .off = 29 },
    .{ .tag = "ss15".*, .type = 35, .on = 30, .off = 31 },
    .{ .tag = "ss16".*, .type = 35, .on = 32, .off = 33 },
    .{ .tag = "ss17".*, .type = 35, .on = 34, .off = 35 },
    .{ .tag = "ss18".*, .type = 35, .on = 36, .off = 37 },
    .{ .tag = "ss19".*, .type = 35, .on = 38, .off = 39 },
    .{ .tag = "ss20".*, .type = 35, .on = 40, .off = 41 },
    .{ .tag = "subs".*, .type = 10, .on = 2, .off = 0 },
    .{ .tag = "sups".*, .type = 10, .on = 1, .off = 0 },
    .{ .tag = "swsh".*, .type = 36, .on = 2, .off = 3 },
    .{ .tag = "titl".*, .type = 19, .on = 4, .off = 0 },
    .{ .tag = "tnam".*, .type = 20, .on = 14, .off = 16 },
    .{ .tag = "tnum".*, .type = 6, .on = 0, .off = 4 },
    .{ .tag = "trad".*, .type = 20, .on = 0, .off = 16 },
    .{ .tag = "twid".*, .type = 22, .on = 3, .off = 7 },
    .{ .tag = "unic".*, .type = 3, .on = 14, .off = 15 },
    .{ .tag = "valt".*, .type = 22, .on = 5, .off = 7 },
    .{ .tag = "vert".*, .type = 4, .on = 0, .off = 1 },
    .{ .tag = "vhal".*, .type = 22, .on = 6, .off = 7 },
    .{ .tag = "vkna".*, .type = 34, .on = 2, .off = 3 },
    .{ .tag = "vpal".*, .type = 22, .on = 5, .off = 7 },
    .{ .tag = "vrt2".*, .type = 4, .on = 0, .off = 1 },
    .{ .tag = "vrtr".*, .type = 4, .on = 2, .off = 3 },
    .{ .tag = "zero".*, .type = 14, .on = 4, .off = 5 },
};

/// hb_aat_map_builder_t::feature_info_t.
const FeatureInfo = struct {
    type: u16,
    setting: u16,
    is_exclusive: bool,
    seq: u32,

    fn lessThan(_: void, a: FeatureInfo, b: FeatureInfo) bool {
        if (a.type != b.type) return a.type < b.type;
        if (!a.is_exclusive and a.setting & ~@as(u16, 1) != b.setting & ~@as(u16, 1)) return a.setting < b.setting;
        return a.seq < b.seq;
    }
};

fn isHorizontal(direction: Direction) bool {
    return direction == .left_to_right or direction == .right_to_left;
}

fn numGlyphs(font: parsing.Font) u32 {
    const data = font.tableData(tag_maxp) orelse return 0;
    const maxp = parsing.Table.maxp.parse(data) catch return 0;
    return maxp.num_glyphs;
}

/// AAT::morx::is_blocklisted: AALMAGHRIBI.ttf,
/// https://github.com/harfbuzz/harfbuzz/issues/4108
fn isBlocklisted(font: parsing.Font, table: []const u8) bool {
    const gsub_len = if (font.tableData(tag_gsub)) |d| d.len else 0;
    const gdef_len = if (font.tableData(tag_gdef)) |d| d.len else 0;
    return table.len == 19892 and gsub_len == 2794 and gdef_len == 340;
}

fn hasGsub(font: parsing.Font) bool {
    const data = font.tableData(tag_gsub) orelse return false;
    return (morx.be32(data, 0) orelse 0) != 0;
}

pub fn hasKerx(font: parsing.Font) bool {
    const data = font.tableData(tag_kerx) orelse return false;
    return (morx.be16(data, 0) orelse 0) != 0;
}

/// hb's aat map plus the morx accelerator's per-subtable first sets.
pub const Plan = struct {
    table: []const u8,
    num_glyphs: u32,
    /// hb's chain_flags, for its one global feature range. One per chain: a
    /// sanitized chain takes 16 table bytes, so the table bounds the count.
    chain_flags: []u32,
    /// Superset of hb's `first_set`, one per subtable across all chains.
    first_digests: []Digest,

    /// Null when hb's `_hb_apply_morx` says no.
    pub fn init(allocator: std.mem.Allocator, font: parsing.Font, direction: Direction, extra_features: anytype) error{OutOfMemory}!?Plan {
        const table = font.tableData(tag_morx) orelse return null;
        // https://github.com/harfbuzz/harfbuzz/issues/2124
        if (!isHorizontal(direction) and hasGsub(font)) return null;
        const num_glyphs = numGlyphs(font);
        if (!morx.sanitize(table, num_glyphs) or isBlocklisted(font, table)) return null;

        const features = try compileFeatures(allocator, font, extra_features);
        defer allocator.free(features);

        const chain_count = morx.chainCount(table);
        const chain_flags = try allocator.alloc(u32, chain_count);
        errdefer allocator.free(chain_flags);

        var subtable_count: u64 = 0;
        var chain_at = morx.first_chain;
        for (chain_flags) |*flags| {
            const chain = morx.chainAt(table, chain_at).?;
            flags.* = compileFlags(table, chain, features);
            subtable_count += chain.subtable_count;
            chain_at += chain.length;
        }

        const first_digests = try allocator.alloc(Digest, @intCast(subtable_count));
        errdefer allocator.free(first_digests);
        var digest_index: usize = 0;
        chain_at = morx.first_chain;
        for (0..chain_count) |_| {
            const chain = morx.chainAt(table, chain_at).?;
            var subtable_at = chain.firstSubtable();
            for (0..chain.subtable_count) |_| {
                const subtable = morx.subtableAt(table, subtable_at).?;
                first_digests[digest_index] = firstDigest(table, subtable, num_glyphs);
                digest_index += 1;
                subtable_at += subtable.length;
            }
            chain_at += chain.length;
        }
        std.debug.assert(digest_index == first_digests.len);

        return .{ .table = table, .num_glyphs = num_glyphs, .chain_flags = chain_flags, .first_digests = first_digests };
    }

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        allocator.free(self.chain_flags);
        allocator.free(self.first_digests);
        self.* = undefined;
    }
};

/// hb_aat_map_builder_t::add_feature and compile for a single global range.
fn compileFeatures(allocator: std.mem.Allocator, font: parsing.Font, extra_features: anytype) error{OutOfMemory}![]FeatureInfo {
    const feat = font.tableData(tag_feat) orelse return allocator.alloc(FeatureInfo, 0);
    if (!parsing.Table.feat.sanitize(feat)) return allocator.alloc(FeatureInfo, 0);

    var features = try std.ArrayList(FeatureInfo).initCapacity(allocator, extra_features.len);
    errdefer features.deinit(allocator);
    for (extra_features) |feature| {
        if (std.mem.eql(u8, &feature.tag, "aalt")) {
            if (parsing.Table.feat.find(feat, feature_type_character_alternatives).setting_count == 0) continue;
            features.appendAssumeCapacity(.{
                .type = feature_type_character_alternatives,
                .setting = @truncate(feature.value),
                .is_exclusive = true,
                .seq = @intCast(features.items.len + 1),
            });
            continue;
        }
        const mapping = for (feature_mappings) |candidate| {
            if (std.mem.eql(u8, &candidate.tag, &feature.tag)) break candidate;
        } else continue;
        var name = parsing.Table.feat.find(feat, mapping.type);
        if (name.setting_count == 0) {
            // compileFlags falls back to the deprecated small caps,
            // https://github.com/harfbuzz/harfbuzz/issues/2307
            if (mapping.type != feature_type_lower_case or mapping.on != feature_selector_lower_case_small_caps) continue;
            name = parsing.Table.feat.find(feat, feature_type_letter_case);
            if (name.setting_count == 0) continue;
        }
        features.appendAssumeCapacity(.{
            .type = mapping.type,
            .setting = if (feature.value != 0) mapping.on else mapping.off,
            .is_exclusive = name.is_exclusive,
            .seq = @intCast(features.items.len + 1),
        });
    }

    const items = features.items;
    std.mem.sort(FeatureInfo, items, {}, FeatureInfo.lessThan);
    if (items.len != 0) {
        var kept: usize = 0;
        for (items[1..]) |item| {
            // Nonexclusive selectors come in on/off pairs, so the low bit
            // doesn't tell two settings apart.
            if (item.type != items[kept].type or (!item.is_exclusive and item.setting & ~@as(u16, 1) != items[kept].setting & ~@as(u16, 1))) {
                kept += 1;
                items[kept] = item;
            }
        }
        features.shrinkRetainingCapacity(kept + 1);
    }
    return features.toOwnedSlice(allocator);
}

fn hasFeature(features: []const FeatureInfo, feature_type: u16, setting: u16) bool {
    for (features) |feature| {
        if (feature.type == feature_type and feature.setting == setting) return true;
    }
    return false;
}

/// Chain::compile_flags.
fn compileFlags(table: []const u8, chain: morx.Chain, features: []const FeatureInfo) u32 {
    var flags = chain.default_flags;
    for (0..chain.feature_count) |index| {
        const feature = chain.feature(table, @intCast(index)).?;
        var requested = hasFeature(features, feature.type, feature.setting);
        // Deprecated: https://github.com/harfbuzz/harfbuzz/issues/1342
        if (!requested and feature.type == feature_type_letter_case and feature.setting == feature_selector_small_caps) {
            requested = hasFeature(features, feature_type_lower_case, feature_selector_lower_case_small_caps);
        }
        if (requested) {
            flags &= feature.disable_flags;
            flags |= feature.enable_flags;
        }
    }
    return flags;
}

fn firstDigest(table: []const u8, subtable: morx.Subtable, num_glyphs: u32) Digest {
    var digest: Digest = .{};
    switch (subtable.kind) {
        morx.subtable_rearrangement, morx.subtable_contextual, morx.subtable_ligature, morx.subtable_insertion => {
            const machine = StateTable.init(table, subtable.body, subtable.kind).?;
            machine.collectInitialGlyphs(num_glyphs, &digest);
        },
        morx.subtable_noncontextual => (Lookup{ .table = table, .offset = subtable.body }).collect(num_glyphs, null, &digest),
        else => {},
    }
    return digest;
}

/// hb_aat_layout_substitute: mortmorx::apply and Chain::apply.
pub fn substitute(plan: *const Plan, buffer: *Buffer, direction: Direction) error{OutOfMemory}!void {
    if (!buffer.successful) return;
    std.debug.assert(!buffer.have_output and !buffer.have_positions);
    const horizontal = isHorizontal(direction);
    const backward = direction == .right_to_left or direction == .bottom_to_top;

    var digest_index: usize = 0;
    var chain_at = morx.first_chain;
    for (plan.chain_flags) |chain_flags| {
        const chain = morx.chainAt(plan.table, chain_at).?;
        var reversed = false;
        var subtable_at = chain.firstSubtable();
        for (0..chain.subtable_count) |_| {
            const subtable = morx.subtableAt(plan.table, subtable_at).?;
            subtable_at += subtable.length;
            const first_digest = plan.first_digests[digest_index];
            digest_index += 1;

            if (subtable.flags & chain_flags == 0) continue;
            if (subtable.coverage & coverage_all_directions == 0 and !horizontal != (subtable.coverage & coverage_vertical != 0)) continue;
            if (!buffer.digest.mayIntersect(first_digest)) continue;

            const backwards = subtable.coverage & coverage_backwards != 0;
            const reverse = if (subtable.coverage & coverage_logical != 0) backwards else backwards != backward;
            if (reverse != reversed) {
                buffer.reverse();
                reversed = !reversed;
            }

            try applySubtable(plan, subtable, buffer);
            if (!buffer.successful) break;
        }
        if (reversed) buffer.reverse();
        chain_at += chain.length;
        if (!buffer.successful) return;
    }
}

fn applySubtable(plan: *const Plan, subtable: morx.Subtable, buffer: *Buffer) error{OutOfMemory}!void {
    const table = plan.table;
    switch (subtable.kind) {
        morx.subtable_rearrangement => {
            var context: Rearrangement = .{};
            try drive(&context, StateTable.init(table, subtable.body, subtable.kind).?, buffer, plan.num_glyphs);
        },
        morx.subtable_contextual => {
            var context: Contextual = .{ .table = table, .num_glyphs = plan.num_glyphs, .list = subtable.body + morx.be32(table, subtable.body + 16).? };
            try drive(&context, StateTable.init(table, subtable.body, subtable.kind).?, buffer, plan.num_glyphs);
        },
        morx.subtable_ligature => {
            var context: Ligature = .{
                .table = table,
                .actions = subtable.body + morx.be32(table, subtable.body + 16).?,
                .components = subtable.body + morx.be32(table, subtable.body + 20).?,
                .ligatures = subtable.body + morx.be32(table, subtable.body + 24).?,
            };
            try drive(&context, StateTable.init(table, subtable.body, subtable.kind).?, buffer, plan.num_glyphs);
        },
        morx.subtable_noncontextual => {
            const substitutions: Lookup = .{ .table = table, .offset = subtable.body };
            for (0..buffer.info.items.len) |index| {
                const glyph = buffer.info.items[index].codepoint;
                if (substitutions.value(glyph, plan.num_glyphs)) |replacement| replaceInPlace(buffer, index, replacement);
            }
        },
        morx.subtable_insertion => {
            var context: Insertion = .{ .table = table, .actions = subtable.body + morx.be32(table, subtable.body + 16).? };
            try drive(&context, StateTable.init(table, subtable.body, subtable.kind).?, buffer, plan.num_glyphs);
        },
        else => {},
    }
}

fn markDeleted(buffer: *Buffer, info: *GlyphInfo) void {
    buffer.has_aat_deleted = true;
    info.is_aat_deleted = true;
    info.is_hidden = true;
    fallback_mod.pinFormatProps(info);
}

/// hb_aat_apply_context_t::replace_glyph_inplace. GDEF props follow lazily:
/// `gdef_class_glyph` no longer matches the new glyph.
fn replaceInPlace(buffer: *Buffer, index: usize, glyph: u32) void {
    const info = &buffer.info.items[index];
    info.codepoint = glyph;
    if (glyph == deleted_glyph) markDeleted(buffer, info);
    buffer.digest.add(glyph);
}

/// hb_aat_apply_context_t::replace_glyph.
fn replaceGlyph(buffer: *Buffer, glyph: u32) error{OutOfMemory}!void {
    if (glyph == deleted_glyph) markDeleted(buffer, buffer.curPtr(0));
    try buffer.replaceGlyph(glyph);
}

/// A rewind costs its distance here, which hb's move_to doesn't charge: a font
/// could otherwise spend O(buffer) per transition inside the transition budget.
fn moveToCharged(buffer: *Buffer, target: usize) error{OutOfMemory}!void {
    buffer.max_ops -= @intCast(buffer.out_len -| target);
    try buffer.moveTo(target);
}

fn classAtCursor(machine: StateTable, buffer: *const Buffer, num_glyphs: u32) u32 {
    if (buffer.idx >= buffer.info.items.len) return morx.class_end_of_text;
    return machine.classOf(buffer.info.items[buffer.idx].codepoint, num_glyphs);
}

/// StateTableDriver::drive. `max_ops` bounds the transitions that don't
/// advance; once spent, every transition advances, so this always ends.
fn drive(context: anytype, machine: StateTable, buffer: *Buffer, num_glyphs: u32) error{OutOfMemory}!void {
    const in_place = @TypeOf(context.*).in_place;
    if (!in_place) buffer.clearOutput();

    const start = morx.state_start_of_text;
    const start_state_safe_to_break_eot = !machine.isActionable(machine.entry(start, morx.class_end_of_text));
    var state: u32 = start;
    buffer.idx = 0;
    run: while (buffer.successful) {
        var class = classAtCursor(machine, buffer, num_glyphs);
        const entry = while (true) {
            const candidate = machine.entry(state, class);
            const advances = candidate.flags & flag_dont_advance == 0;
            // Start state to start state with no action, for as long as the
            // class stays the same: runs of glyphs the machine ignores.
            if (state != start or candidate.new_state != start or !start_state_safe_to_break_eot or machine.isActionable(candidate) or !advances) break candidate;
            const old_class = class;
            while (true) {
                try context.transition(buffer, candidate);
                if (buffer.idx == buffer.info.items.len or !buffer.successful) break :run;
                try buffer.nextGlyph();
                class = classAtCursor(machine, buffer, num_glyphs);
                if (class != old_class) break;
            }
            if (buffer.idx == buffer.info.items.len or !buffer.successful) break :run;
        };
        const next_state = entry.new_state;
        const advances = entry.flags & flag_dont_advance == 0;

        if (!isSafeToBreak(machine, state, class, entry) and buffer.backtrackLen() != 0 and buffer.idx < buffer.info.items.len) {
            buffer.unsafeToBreakFromOutBuffer(buffer.backtrackLen() - 1, buffer.idx + 1);
        }

        try context.transition(buffer, entry);
        state = next_state;

        if (buffer.idx == buffer.info.items.len) break;
        if (advances) {
            try buffer.nextGlyph();
        } else {
            const spent = buffer.max_ops <= 0;
            buffer.max_ops -= 1;
            if (spent) try buffer.nextGlyph();
        }
    }
    if (!in_place) try buffer.sync();
}

fn isSafeToBreak(machine: StateTable, state: u32, class: u32, entry: Entry) bool {
    const start = morx.state_start_of_text;
    if (machine.isActionable(entry)) return false;
    const same_as_restart = state == start or (entry.flags & flag_dont_advance != 0 and entry.new_state == start) or blk: {
        const wouldbe = machine.entry(start, class);
        break :blk !machine.isActionable(wouldbe) and entry.new_state == wouldbe.new_state and
            entry.flags & flag_dont_advance == wouldbe.flags & flag_dont_advance;
    };
    return same_as_restart and !machine.isActionable(machine.entry(state, morx.class_end_of_text));
}

const Rearrangement = struct {
    const in_place = true;
    start: usize = 0,
    end: usize = 0,

    const mark_first: u16 = 0x8000;
    const mark_last: u16 = 0x2000;
    const verb_mask: u16 = 0x000F;
    /// Start-side and end-side nibbles: move that many to the other side, 3
    /// meaning move two and flip them.
    const verbs = [16]u8{ 0x00, 0x10, 0x01, 0x11, 0x20, 0x30, 0x02, 0x03, 0x12, 0x13, 0x21, 0x31, 0x22, 0x32, 0x23, 0x33 };

    fn transition(self: *Rearrangement, buffer: *Buffer, entry: Entry) error{OutOfMemory}!void {
        const flags = entry.flags;
        const len = buffer.info.items.len;
        if (flags & mark_first != 0) self.start = buffer.idx;
        if (flags & mark_last != 0) self.end = @min(buffer.idx + 1, len);
        if (flags & verb_mask == 0 or self.start >= self.end) return;

        const verb = verbs[flags & verb_mask];
        const l: usize = @min(2, verb >> 4);
        const r: usize = @min(2, verb & 0x0F);
        const start = self.start;
        const end = self.end;
        if (end - start < l + r or end - start > max_context_length) return;

        buffer.mergeClusters(start, @min(buffer.idx + 1, len));
        buffer.mergeClusters(start, end);

        const info = buffer.info.items;
        var saved: [4]GlyphInfo = undefined;
        @memcpy(saved[0..l], info[start..][0..l]);
        @memcpy(saved[2..][0..r], info[end - r..][0..r]);
        const middle = end - start - l - r;
        if (r < l) {
            std.mem.copyForwards(GlyphInfo, info[start + r..][0..middle], info[start + l..][0..middle]);
        } else if (r > l) {
            std.mem.copyBackwards(GlyphInfo, info[start + r..][0..middle], info[start + l..][0..middle]);
        }
        @memcpy(info[start..][0..r], saved[2..][0..r]);
        @memcpy(info[end - l..][0..l], saved[0..l]);
        if (verb >> 4 == 3) std.mem.swap(GlyphInfo, &info[end - 1], &info[end - 2]);
        if (verb & 0x0F == 3) std.mem.swap(GlyphInfo, &info[start], &info[start + 1]);
    }
};

const Contextual = struct {
    const in_place = true;
    table: []const u8,
    num_glyphs: u32,
    /// `substitutionTables`: u32 offsets, from here, to glyph lookups.
    list: u64,
    mark_set: bool = false,
    mark: usize = 0,

    fn replacement(self: *const Contextual, index: u16, glyph: u32) ?u16 {
        if (index == 0xFFFF) return null;
        const offset = morx.be32(self.table, self.list + @as(u64, index) * 4) orelse return null;
        return (Lookup{ .table = self.table, .offset = self.list + offset }).value(glyph, self.num_glyphs);
    }

    fn transition(self: *Contextual, buffer: *Buffer, entry: Entry) error{OutOfMemory}!void {
        const len = buffer.info.items.len;
        // CoreText applies neither substitution at end of text if the mark
        // was never set.
        if (buffer.idx == len and !self.mark_set) return;

        if (self.replacement(entry.first_index, buffer.info.items[self.mark].codepoint)) |glyph| {
            buffer.unsafeToBreak(self.mark, @min(buffer.idx + 1, len));
            replaceInPlace(buffer, self.mark, glyph);
        }
        const current = @min(buffer.idx, len - 1);
        if (self.replacement(entry.second_index, buffer.info.items[current].codepoint)) |glyph| {
            replaceInPlace(buffer, current, glyph);
        }
        if (entry.flags & flag_set_mark != 0) {
            self.mark_set = true;
            self.mark = buffer.idx;
        }
    }
};

const Ligature = struct {
    const in_place = false;
    table: []const u8,
    actions: u64,
    components: u64,
    ligatures: u64,
    match_length: usize = 0,
    match_positions: [max_context_length]usize = undefined,

    const set_component: u16 = 0x8000;
    const perform_action: u16 = 0x2000;
    const action_last: u32 = 0x80000000;
    const action_store: u32 = 0x40000000;
    const action_offset: u32 = 0x3FFFFFFF;

    fn position(self: *const Ligature, index: usize) usize {
        return self.match_positions[index % max_context_length];
    }

    fn transition(self: *Ligature, buffer: *Buffer, entry: Entry) error{OutOfMemory}!void {
        if (entry.flags & set_component != 0) {
            // Never mark the same index twice, in case DontAdvance was used.
            if (self.match_length != 0 and self.position(self.match_length - 1) == buffer.out_len) self.match_length -= 1;
            self.match_positions[self.match_length % max_context_length] = buffer.out_len;
            self.match_length += 1;
        }
        if (entry.flags & perform_action == 0) return;

        const end = buffer.out_len;
        if (self.match_length == 0 or buffer.idx >= buffer.info.items.len or buffer.max_ops <= 0) return;

        var cursor = self.match_length;
        var action_at = self.actions + @as(u64, entry.first_index) * 4;
        var ligature_index: u32 = 0;
        while (true) {
            if (cursor == 0) {
                // Stack underflow. Clear the stack.
                self.match_length = 0;
                break;
            }
            cursor -= 1;
            try moveToCharged(buffer, self.position(cursor));
            if (!buffer.successful or buffer.max_ops <= 0) return;
            std.debug.assert(buffer.idx < buffer.info.items.len);

            const action = morx.be32(self.table, action_at) orelse break;
            var offset = action & action_offset;
            if (offset & 0x20000000 != 0) offset |= 0xC0000000;
            const component_index = buffer.cur(0).codepoint +% offset;
            ligature_index +%= morx.be16(self.table, self.components + @as(u64, component_index) * 2) orelse break;

            if (action & (action_store | action_last) != 0) {
                const glyph = morx.be16(self.table, self.ligatures + @as(u64, ligature_index) * 2) orelse break;
                try replaceGlyph(buffer, glyph);
                if (!buffer.successful) return;

                const ligature_end = self.position(self.match_length - 1) + 1;
                // Now go and delete all subsequent components.
                while (self.match_length - 1 > cursor) {
                    self.match_length -= 1;
                    try moveToCharged(buffer, self.position(self.match_length));
                    if (!buffer.successful or buffer.max_ops <= 0) return;
                    std.debug.assert(buffer.idx < buffer.info.items.len);
                    try replaceGlyph(buffer, deleted_glyph);
                    if (!buffer.successful) return;
                }
                try moveToCharged(buffer, ligature_end);
                if (!buffer.successful) return;
                buffer.mergeOutClusters(self.position(cursor), buffer.out_len);
            }

            action_at += 4;
            if (action & action_last != 0) break;
        }
        try moveToCharged(buffer, end);
    }
};

const Insertion = struct {
    const in_place = false;
    table: []const u8,
    actions: u64,
    mark: usize = 0,

    const current_is_before: u16 = 0x0800;
    const marked_is_before: u16 = 0x0400;
    const current_count_mask: u16 = 0x03E0;
    const marked_count_mask: u16 = 0x001F;

    /// hb_aat_apply_context_t::output_glyphs.
    fn outputGlyphs(self: *const Insertion, buffer: *Buffer, start: u16, count: u32) error{OutOfMemory}!void {
        for (0..count) |index| {
            const glyph: u32 = morx.be16(self.table, self.actions + (@as(u64, start) + index) * 2).?;
            const at_end_of_text = buffer.idx == buffer.info.items.len;
            if (at_end_of_text) {
                try buffer.outputGlyph(glyph);
                if (!buffer.successful) return;
            }
            if (glyph == deleted_glyph) {
                markDeleted(buffer, if (at_end_of_text) &buffer.outItems()[buffer.outLen() - 1] else buffer.curPtr(0));
            }
            if (!at_end_of_text) {
                try buffer.outputGlyph(glyph);
                if (!buffer.successful) return;
            }
        }
    }

    /// hb's check_array on the glyphs: out of range inserts nothing.
    fn clampedCount(self: *const Insertion, start: u16, count: u32) u32 {
        if (count == 0) return 0;
        return if (morx.be16(self.table, self.actions + (@as(u64, start) + count - 1) * 2) != null) count else 0;
    }

    fn insert(self: *const Insertion, buffer: *Buffer, start: u16, count: u32, before: bool) error{OutOfMemory}!void {
        const copy_first = buffer.idx < buffer.info.items.len and !before;
        if (copy_first) {
            try buffer.copyGlyph();
            if (!buffer.successful) return;
        }
        try self.outputGlyphs(buffer, start, count);
        if (!buffer.successful) return;
        if (copy_first) buffer.skipGlyph();
    }

    fn transition(self: *Insertion, buffer: *Buffer, entry: Entry) error{OutOfMemory}!void {
        const flags = entry.flags;
        const mark_location = buffer.out_len;
        const current_index = entry.first_index;
        const marked_index = entry.second_index;

        if (marked_index != 0xFFFF) {
            var count: u32 = flags & marked_count_mask;
            buffer.max_ops -= count;
            if (buffer.max_ops <= 0) return;
            count = self.clampedCount(marked_index, count);
            const end = buffer.out_len;
            try moveToCharged(buffer, self.mark);
            if (!buffer.successful) return;
            try self.insert(buffer, marked_index, count, flags & marked_is_before != 0);
            if (!buffer.successful) return;
            try moveToCharged(buffer, end + count);
            if (!buffer.successful) return;
            buffer.unsafeToBreakFromOutBuffer(self.mark, @min(buffer.idx + 1, buffer.info.items.len));
        }

        if (flags & flag_set_mark != 0) self.mark = mark_location;

        if (current_index != 0xFFFF) {
            var count: u32 = (flags & current_count_mask) >> 5;
            buffer.max_ops -= count;
            if (buffer.max_ops <= 0) return;
            count = self.clampedCount(current_index, count);
            const end = buffer.out_len;
            try self.insert(buffer, current_index, count, flags & current_is_before != 0);
            if (!buffer.successful) return;
            // https://github.com/harfbuzz/harfbuzz/issues/1224#issuecomment-427691417
            try moveToCharged(buffer, if (flags & flag_dont_advance != 0) end else end + count);
        }
    }
};
