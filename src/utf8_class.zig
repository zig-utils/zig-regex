//! Lower a code-point `class_set` (how `\s`, `\S`, and `/v` Unicode bracket
//! expressions are modelled) into a UTF-8 *byte* automaton so it can run on the
//! byte-oriented Thompson NFA / lazy DFA instead of the backtracking engine.
//!
//! A class such as `\s` matches a handful of code points, most of them ASCII
//! (`\t`..`\r`, space) plus a few multi-byte ones (NBSP, the Unicode spaces,
//! etc.). Encoding each code-point range as a sequence of byte ranges — the
//! classic "utf8-ranges" decomposition (Russ Cox) — lets a pattern like
//! `\w+\s+\w+` stay on the fast path end-to-end instead of collapsing onto the
//! O(n·…) backtracker the moment a `\s` appears.
//!
//! Only the representable shapes are lowered: a union (possibly complemented)
//! of code-point ranges, single-code-point string items, and nested unions of
//! the same. Unicode-property operands, multi-code-point `\q{...}` strings, and
//! intersection/difference sets return null so the caller keeps using the
//! backtracking engine (exact same behaviour as before).

const std = @import("std");
const ast = @import("ast.zig");
const unicode = @import("unicode.zig");

const CpRange = ast.Node.CpRange;
const ClassSet = ast.Node.ClassSet;

/// A single byte-range within a UTF-8 sequence: a byte matches if `lo <= b <= hi`.
pub const ByteRange = struct { lo: u8, hi: u8 };

/// One UTF-8 byte-range sequence (1–4 bytes). A code point matches the sequence
/// when each of its `len` bytes falls inside the corresponding range.
pub const Utf8Seq = struct {
    len: u3,
    ranges: [4]ByteRange,
};

/// Largest scalar value with `i+1`-byte UTF-8 encoding.
const MAX_FOR_LEN = [4]u21{ 0x7F, 0x7FF, 0xFFFF, 0x10FFFF };

const SURROGATE_LO: u21 = 0xD800;
const SURROGATE_HI: u21 = 0xDFFF;
const MAX_CP: u21 = 0x10FFFF;

/// Whether `set` is a shape we can lower to a byte automaton. Must agree with
/// `toCodepointRanges` returning non-null so the engine-selection check and the
/// compiler stay in lockstep.
pub fn compilable(set: *const ClassSet) bool {
    if (set.op != .union_) return false;
    for (set.items) |it| {
        switch (it) {
            .range => {},
            .string => |s| if (s.len != 1) return false,
            .property => return false,
            .nested => |n| {
                if (!compilable(n)) return false;
            },
        }
    }
    return true;
}

/// Members written out in a class that are checked one by one; more than this
/// and scanning the ~1,400 folds costs less.
const MAX_CHECKED_MEMBERS = 64;

/// Case invariance of a class whose nested operands are all invariant, or null
/// when its own members are too many to go through. Sets that are closed under
/// folding stay closed in a union, an intersection, a difference and a
/// complement, so only the members written out in a union are left to check:
/// `[^>]` asks about `>` and `[\s\S]` about nothing.
fn caseInvariantByMembers(set: *const ClassSet) ?bool {
    var members: usize = 0;
    for (set.items) |item| switch (item) {
        .nested => {},
        .range => |r| if (r.lo <= r.hi) {
            members += @as(usize, r.hi - r.lo) + 1;
        },
        .string => |s| {
            if (s.len != 1) return null;
            members += 1;
        },
        .property => return null,
    };
    if (members == 0) return true;
    if (set.op != .union_ or members > MAX_CHECKED_MEMBERS) return null;
    for (set.items) |item| switch (item) {
        .range => |r| {
            var cp: u32 = r.lo;
            while (cp <= r.hi) : (cp += 1) if (!hasFoldPartners(set, @intCast(cp))) return false;
        },
        .string => |s| if (!hasFoldPartners(set, @intCast(s[0]))) return false,
        else => {},
    };
    return true;
}

/// Whether the other cases of a member are in the class too. What a negated
/// class lists is what it leaves out, and its complement is closed when it is.
fn hasFoldPartners(set: *const ClassSet, member: u21) bool {
    var buf: [4]u21 = undefined;
    for (@import("unicode_casefold_data.zig").simpleFoldClass(member, &buf)) |partner| {
        if (set.matchesMode(partner, .none) == set.negated) return false;
    }
    return true;
}

/// ECMA-262 Canonicalize (22.2.2.7.3) leaves a class unchanged exactly when
/// membership agrees across every simple-fold edge. The generated table also
/// covers incoming edges (Kelvin sign -> k), which checking only members misses.
/// Require closure of nested operands too: ASCII folding precedes their
/// complements during lowering. Legacy mode is a subset of these fold edges.
pub fn caseInvariant(set: *const ClassSet) bool {
    if (!compilable(set)) return false;
    for (set.items) |item| switch (item) {
        .nested => |nested| if (!caseInvariant(nested)) return false,
        else => {},
    };
    return caseInvariantByMembers(set) orelse caseInvariantByFolds(set);
}

fn caseInvariantByFolds(set: *const ClassSet) bool {
    const folds = @import("unicode_casefold_data.zig");
    for (folds.fold_ranges) |range| {
        var cp = range.start;
        while (cp <= range.end) : (cp += 1) {
            const folded: u21 = @intCast(@as(i32, cp) + range.delta);
            if (set.matchesMode(cp, .none) != set.matchesMode(folded, .none)) return false;
        }
    }
    for (folds.fold_specials) |entry| {
        if (set.matchesMode(entry.cp, .none) != set.matchesMode(entry.folded, .none)) return false;
    }
    return true;
}

/// Unicode-mode dispatch must still exclude complements at every nesting
/// level: its input can contain WTF-8 surrogate code units from an astral pair.
pub fn containsComplement(set: *const ClassSet) bool {
    if (set.negated) return true;
    for (set.items) |item| switch (item) {
        .nested => |nested| if (containsComplement(nested)) return true,
        else => {},
    };
    return false;
}

/// Collect every code-point range a `union_` set (and its nested unions)
/// contributes, appending to `out`. Caller guarantees `compilable(set)`.
fn collectUnion(set: *const ClassSet, out: *std.ArrayList(CpRange), allocator: std.mem.Allocator, fold_ascii: bool) std.mem.Allocator.Error!void {
    for (set.items) |it| {
        switch (it) {
            .range => |r| try out.append(allocator, r),
            .string => |s| try out.append(allocator, .{ .lo = @intCast(s[0]), .hi = @intCast(s[0]) }),
            .nested => |n| {
                // Materialize a nested operand's complement before unioning it
                // with its siblings; flattening first loses [\S\s] semantics.
                const ranges = (try toCodepointRanges(allocator, n, fold_ascii)).?;
                defer allocator.free(ranges);
                try out.appendSlice(allocator, ranges);
            },
            .property => unreachable, // excluded by compilable()
        }
    }
}

fn lessThanRange(_: void, a: CpRange, b: CpRange) bool {
    return a.lo < b.lo;
}

/// Sort + merge overlapping/adjacent ranges. Returns a clean, ascending list.
fn normalize(allocator: std.mem.Allocator, ranges: []CpRange) ![]CpRange {
    var out: std.ArrayList(CpRange) = .empty;
    errdefer out.deinit(allocator);
    // Clamp to [0, MAX_CP] and filter empty ranges BEFORE sorting/merging so
    // an invalid or out-of-range interval cannot swallow valid neighbors or
    // overflow `cur.hi + 1`.
    var valid_len: usize = 0;
    for (ranges) |r| {
        const hi = @min(r.hi, MAX_CP);
        if (r.lo <= hi) {
            ranges[valid_len] = .{ .lo = r.lo, .hi = hi };
            valid_len += 1;
        }
    }
    if (valid_len == 0) return out.toOwnedSlice(allocator);
    const valid = ranges[0..valid_len];

    std.mem.sort(CpRange, valid, {}, lessThanRange);
    var cur = valid[0];
    for (valid[1..]) |r| {
        // Merge when overlapping or touching (r.lo <= cur.hi + 1).
        if (r.lo <= cur.hi +| 1) {
            if (r.hi > cur.hi) cur.hi = r.hi;
        } else {
            try out.append(allocator, cur);
            cur = r;
        }
    }
    try out.append(allocator, cur);
    return out.toOwnedSlice(allocator);
}

/// Append `r` clamped to the JS code-point space this engine can represent.
fn appendClamped(allocator: std.mem.Allocator, out: *std.ArrayList(CpRange), r: CpRange) !void {
    const lo = r.lo;
    var hi = r.hi;
    if (hi > MAX_CP) hi = MAX_CP;
    if (lo > hi) return;
    try out.append(allocator, .{ .lo = lo, .hi = hi });
}

/// Complement an ascending, normalized range list over the JS code-point space.
fn complement(allocator: std.mem.Allocator, ranges: []const CpRange) ![]CpRange {
    var out: std.ArrayList(CpRange) = .empty;
    errdefer out.deinit(allocator);
    var next: u21 = 0;
    for (ranges) |r| {
        if (r.lo > next) try appendClamped(allocator, &out, .{ .lo = next, .hi = r.lo - 1 });
        if (r.hi >= next) next = r.hi + 1;
    }
    if (next <= MAX_CP) try appendClamped(allocator, &out, .{ .lo = next, .hi = MAX_CP });
    return out.toOwnedSlice(allocator);
}

/// Append each range's opposite-case ASCII-letter span (in place), so the set
/// matches both cases. Must run on the *positive* ranges **before** any
/// complement, or a negated set would wrongly re-include the folded letters.
fn caseFoldAscii(list: *std.ArrayList(CpRange), allocator: std.mem.Allocator) !void {
    const n = list.items.len;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const r = list.items[i];
        if (r.lo <= 'z' and r.hi >= 'a') {
            const lo: u21 = @max(r.lo, 'a');
            const hi: u21 = @min(r.hi, 'z');
            try list.append(allocator, .{ .lo = lo - 'a' + 'A', .hi = hi - 'a' + 'A' });
        }
        if (r.lo <= 'Z' and r.hi >= 'A') {
            const lo: u21 = @max(r.lo, 'A');
            const hi: u21 = @min(r.hi, 'Z');
            try list.append(allocator, .{ .lo = lo - 'A' + 'a', .hi = hi - 'A' + 'a' });
        }
    }
}

/// The set's matching code points as a clean ascending range list, or null if
/// the set isn't a lowerable shape. With `fold_ascii`, both ASCII cases are
/// added to the positive set before any complement (correct for negated sets).
/// Caller owns the returned slice.
pub fn toCodepointRanges(allocator: std.mem.Allocator, set: *const ClassSet, fold_ascii: bool) std.mem.Allocator.Error!?[]CpRange {
    if (!compilable(set)) return null;

    var raw: std.ArrayList(CpRange) = .empty;
    defer raw.deinit(allocator);
    try collectUnion(set, &raw, allocator, fold_ascii);
    if (fold_ascii) try caseFoldAscii(&raw, allocator);

    const positive = try normalize(allocator, raw.items);
    if (!set.negated) return positive;
    defer allocator.free(positive);
    return try complement(allocator, positive);
}

/// Encode the same-length range [lo, hi] into byte-range sequences, recursing
/// at code-unit boundaries so every emitted sequence is a valid, non-overlong
/// rectangle of byte ranges.
fn encodeRange(allocator: std.mem.Allocator, out: *std.ArrayList(Utf8Seq), lo: u21, hi: u21) !void {
    if (lo > hi) return;

    if (lo <= SURROGATE_HI and hi >= SURROGATE_LO) {
        if (lo < SURROGATE_LO) try encodeRange(allocator, out, lo, SURROGATE_LO - 1);
        try encodeSurrogateRange(allocator, out, @max(lo, SURROGATE_LO), @min(hi, SURROGATE_HI));
        if (hi > SURROGATE_HI) try encodeRange(allocator, out, SURROGATE_HI + 1, hi);
        return;
    }

    // Split across UTF-8 length boundaries first.
    for (MAX_FOR_LEN) |max| {
        if (lo <= max and max < hi) {
            try encodeRange(allocator, out, lo, max);
            try encodeRange(allocator, out, max + 1, hi);
            return;
        }
    }

    // Single-byte ASCII ranges have no continuation bytes and never need splitting.
    if (hi <= 0x7F) {
        try out.append(allocator, .{
            .len = 1,
            .ranges = .{
                .{ .lo = @intCast(lo), .hi = @intCast(hi) },
                undefined,
                undefined,
                undefined,
            },
        });
        return;
    }

    // Same length: split so each continuation byte spans a full 0x80..0xBF run.
    var i: u5 = 1;
    while (i < 4) : (i += 1) {
        const m: u21 = (@as(u21, 1) << (6 * @as(u5, @intCast(i)))) - 1;
        if ((lo & ~m) != (hi & ~m)) {
            if ((lo & m) != 0) {
                try encodeRange(allocator, out, lo, lo | m);
                try encodeRange(allocator, out, (lo | m) + 1, hi);
                return;
            }
            if ((hi & m) != m) {
                try encodeRange(allocator, out, lo, (hi & ~m) - 1);
                try encodeRange(allocator, out, hi & ~m, hi);
                return;
            }
        }
    }

    // Emit [lo, hi] as one byte-range sequence.
    var lb: [4]u8 = undefined;
    var hb: [4]u8 = undefined;
    const n = unicode.encodeUtf8(lo, &lb) catch return;
    _ = unicode.encodeUtf8(hi, &hb) catch return;
    var seq: Utf8Seq = .{ .len = n, .ranges = undefined };
    var k: usize = 0;
    while (k < n) : (k += 1) seq.ranges[k] = .{ .lo = lb[k], .hi = hb[k] };
    try out.append(allocator, seq);
}

/// Encode JS lone surrogates as the WTF-8 byte range accepted by the decoder.
fn encodeSurrogateRange(allocator: std.mem.Allocator, out: *std.ArrayList(Utf8Seq), lo: u21, hi: u21) !void {
    if (lo > hi) return;

    var lb: [3]u8 = undefined;
    var hb: [3]u8 = undefined;
    encodeWtf8Surrogate(lo, &lb);
    encodeWtf8Surrogate(hi, &hb);

    if (lb[1] != hb[1]) {
        if ((lo & 0x3F) != 0) {
            const lo_group_end = (lo & ~@as(u21, 0x3F)) | 0x3F;
            try encodeSurrogateRange(allocator, out, lo, lo_group_end);
            try encodeSurrogateRange(allocator, out, lo_group_end + 1, hi);
            return;
        }
        if ((hi & 0x3F) != 0x3F) {
            const hi_group_start = hi & ~@as(u21, 0x3F);
            try encodeSurrogateRange(allocator, out, lo, hi_group_start - 1);
            try encodeSurrogateRange(allocator, out, hi_group_start, hi);
            return;
        }
    }

    try out.append(allocator, .{
        .len = 3,
        .ranges = .{
            .{ .lo = 0xED, .hi = 0xED },
            .{ .lo = lb[1], .hi = hb[1] },
            .{ .lo = lb[2], .hi = hb[2] },
            undefined,
        },
    });
}

fn encodeWtf8Surrogate(cp: u21, out: *[3]u8) void {
    out[0] = 0xED;
    out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[2] = @intCast(0x80 | (cp & 0x3F));
}

/// Decompose an ascending code-point range list into UTF-8 byte-range
/// sequences. Caller owns the returned slice.
pub fn toUtf8Sequences(allocator: std.mem.Allocator, ranges: []const CpRange) ![]Utf8Seq {
    var out: std.ArrayList(Utf8Seq) = .empty;
    errdefer out.deinit(allocator);
    for (ranges) |r| try encodeRange(allocator, &out, r.lo, r.hi);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Reference: does any emitted sequence accept the UTF-8 encoding of `cp`?
fn seqsMatch(seqs: []const Utf8Seq, cp: u21) bool {
    var buf: [4]u8 = undefined;
    const n = if (cp >= SURROGATE_LO and cp <= SURROGATE_HI) n: {
        encodeWtf8Surrogate(cp, buf[0..3]);
        break :n 3;
    } else unicode.encodeUtf8(cp, &buf) catch return false;
    for (seqs) |s| {
        if (s.len != n) continue;
        var ok = true;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            if (buf[k] < s.ranges[k].lo or buf[k] > s.ranges[k].hi) {
                ok = false;
                break;
            }
        }
        if (ok) return true;
    }
    return false;
}

test "utf8 sequences cover ascii and multibyte ranges exactly" {
    const a = testing.allocator;
    const ranges = [_]CpRange{
        .{ .lo = 0x09, .hi = 0x0D },
        .{ .lo = 0x20, .hi = 0x20 },
        .{ .lo = 0xA0, .hi = 0xA0 },
        .{ .lo = 0x2000, .hi = 0x200A },
        .{ .lo = 0x3000, .hi = 0x3000 },
    };
    const seqs = try toUtf8Sequences(a, &ranges);
    defer a.free(seqs);

    // Spot-check membership across the whole BMP plus a couple astral points.
    var cp: u21 = 0;
    while (cp <= 0x3010) : (cp += 1) {
        if (cp >= SURROGATE_LO and cp <= SURROGATE_HI) continue;
        var want = false;
        for (ranges) |r| {
            if (cp >= r.lo and cp <= r.hi) want = true;
        }
        try testing.expectEqual(want, seqsMatch(seqs, cp));
    }
}

test "complement preserves surrogates and excludes the positive set" {
    const a = testing.allocator;
    var raw = [_]CpRange{.{ .lo = 0x20, .hi = 0x20 }};
    const pos = try normalize(a, &raw);
    defer a.free(pos);
    const comp = try complement(a, pos);
    defer a.free(comp);

    const seqs = try toUtf8Sequences(a, comp);
    defer a.free(seqs);

    try testing.expect(!seqsMatch(seqs, 0x20)); // space excluded
    try testing.expect(seqsMatch(seqs, 'a')); // letters included
    try testing.expect(seqsMatch(seqs, 0x00E9)); // é included
    var sc: u21 = SURROGATE_LO;
    while (sc <= SURROGATE_HI) : (sc += 1) try testing.expect(seqsMatch(seqs, sc));
}

test "surrogate ranges lower to wtf8 byte sequences" {
    const a = testing.allocator;
    const ranges = [_]CpRange{.{ .lo = SURROGATE_LO, .hi = SURROGATE_HI }};
    const seqs = try toUtf8Sequences(a, &ranges);
    defer a.free(seqs);

    try testing.expect(!seqsMatch(seqs, SURROGATE_LO - 1));
    try testing.expect(seqsMatch(seqs, SURROGATE_LO));
    try testing.expect(seqsMatch(seqs, 0xDBFF));
    try testing.expect(seqsMatch(seqs, 0xDC00));
    try testing.expect(seqsMatch(seqs, SURROGATE_HI));
    try testing.expect(!seqsMatch(seqs, SURROGATE_HI + 1));
}

test "ranges merge and normalize" {
    const a = testing.allocator;
    var raw = [_]CpRange{
        .{ .lo = 0x30, .hi = 0x39 },
        .{ .lo = 0x3A, .hi = 0x40 }, // adjacent -> merges
        .{ .lo = 0x10, .hi = 0x12 },
    };
    const norm = try normalize(a, &raw);
    defer a.free(norm);
    try testing.expectEqual(@as(usize, 2), norm.len);
    try testing.expectEqual(@as(u21, 0x10), norm[0].lo);
    try testing.expectEqual(@as(u21, 0x12), norm[0].hi);
    try testing.expectEqual(@as(u21, 0x30), norm[1].lo);
    try testing.expectEqual(@as(u21, 0x40), norm[1].hi);
}

test "nested complements are unioned after complement and remain allocation safe" {
    var inner: ClassSet = .{ .op = .union_, .negated = true, .items = &.{ .{ .range = .{ .lo = 'a', .hi = 'c' } }, .{ .range = .{ .lo = 0xa0, .hi = 0xa0 } } } };
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, set: *const ClassSet) !void {
            const ranges = (try toCodepointRanges(allocator, set, true)).?;
            defer allocator.free(ranges);
        }
    };
    for ([_]bool{ false, true }) |negated| {
        const outer: ClassSet = .{ .op = .union_, .negated = negated, .items = &.{ .{ .nested = &inner }, .{ .range = .{ .lo = 'b', .hi = 'b' } } } };
        try testing.expect(compilable(&outer));
        try testing.expect(containsComplement(&outer));
        for ([_]bool{ false, true }) |fold_ascii| {
            const ranges = (try toCodepointRanges(testing.allocator, &outer, fold_ascii)).?;
            defer testing.allocator.free(ranges);
            var cp: u21 = 0;
            while (cp <= MAX_CP) : (cp += 1) {
                var actual = false;
                for (ranges) |range| if (cp >= range.lo and cp <= range.hi) {
                    actual = true;
                    break;
                };
                try testing.expectEqual(outer.matchesMode(cp, if (fold_ascii) .legacy else .none), actual);
            }
        }
        try testing.checkAllAllocationFailures(testing.allocator, Probe.run, .{&outer});
    }
}

test "surrogate and ASCII ranges emit minimal sequences" {
    // Full surrogate range collapses to 1 sequence [ED][A0..BF][80..BF] (was 32).
    const full_surr = try toUtf8Sequences(testing.allocator, &.{.{ .lo = SURROGATE_LO, .hi = SURROGATE_HI }});
    defer testing.allocator.free(full_surr);
    try testing.expectEqual(@as(usize, 1), full_surr.len);
    for (SURROGATE_LO..SURROGATE_HI + 1) |cp| {
        try testing.expect(seqsMatch(full_surr, @intCast(cp)));
    }

    // Partial surrogate range emits <= 3 sequences and matches exact bounds.
    const part_surr = try toUtf8Sequences(testing.allocator, &.{.{ .lo = 0xD810, .hi = 0xD920 }});
    defer testing.allocator.free(part_surr);
    try testing.expect(part_surr.len <= 3);
    for (SURROGATE_LO..SURROGATE_HI + 1) |cp| {
        const expected = cp >= 0xD810 and cp <= 0xD920;
        try testing.expectEqual(expected, seqsMatch(part_surr, @intCast(cp)));
    }

    // ASCII range crossing 0x3F/0x40 stays unsplit (1 sequence, was 2).
    const ascii = try toUtf8Sequences(testing.allocator, &.{.{ .lo = 0x20, .hi = 0x7E }});
    defer testing.allocator.free(ascii);
    try testing.expectEqual(@as(usize, 1), ascii.len);
    try testing.expectEqual(@as(u8, 0x20), ascii[0].ranges[0].lo);
    try testing.expectEqual(@as(u8, 0x7E), ascii[0].ranges[0].hi);
}

test "case invariance of a class's members agrees with every fold" {
    const Item = std.meta.Child(@FieldType(ClassSet, "items"));
    const range = struct {
        fn of(lo: u21, hi: u21) Item {
            return .{ .range = .{ .lo = lo, .hi = hi } };
        }
    }.of;
    var space: ClassSet = .{ .op = .union_, .items = &.{ range('\t', '\r'), range(' ', ' ') } };
    var not_space = space;
    not_space.negated = true;
    var word: ClassSet = .{ .op = .union_, .items = &.{ range('0', '9'), range('A', 'Z'), range('_', '_'), range('a', 'z'), range(0x17f, 0x17f), range(0x212a, 0x212a) } };
    const lists = [_][]const Item{
        &.{range('>', '>')},
        &.{ range('"', '"'), range('\'', '\'') },
        &.{range('a', 'z')},
        &.{ range('a', 'j'), range('A', 'J') },
        &.{ range('a', 'z'), range('A', 'Z') },
        &.{ range('k', 'k'), range('K', 'K') },
        &.{ range('k', 'k'), range('K', 'K'), range(0x212a, 0x212a) },
        &.{ range('s', 's'), range('S', 'S'), range(0x17f, 0x17f) },
        &.{range(0x3c3, 0x3c3)},
        &.{ range(0x3a3, 0x3a3), range(0x3c2, 0x3c3) },
        &.{range(0x80, 0x10ffff)},
        &.{ .{ .nested = &space }, .{ .nested = &not_space } },
        &.{ .{ .nested = &space }, range('>', '>') },
        &.{ .{ .nested = &word }, range('-', '-') },
        &.{ .{ .nested = &not_space }, range('a', 'a') },
        &.{ .{ .nested = &space }, range('a', 'a') },
        &.{.{ .nested = &word }},
        &.{},
    };
    var by_members: usize = 0;
    for (lists) |items| for ([_]bool{ false, true }) |negated| for ([_]@FieldType(ClassSet, "op"){ .union_, .intersection, .difference }) |op| {
        const set: ClassSet = .{ .op = op, .items = items, .negated = negated };
        const expected = caseInvariantByFolds(&set);
        if (caseInvariantByMembers(&set)) |actual| {
            try std.testing.expectEqual(expected, actual);
            by_members += 1;
        }
        try std.testing.expectEqual(compilable(&set) and expected, caseInvariant(&set));
    };
    try std.testing.expect(by_members > 2 * lists.len);
}
