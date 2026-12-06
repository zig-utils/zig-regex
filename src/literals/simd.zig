//! Runtime byte shuffles for the literal searchers.
//!
//! `@shuffle` takes a comptime mask, so a table lookup indexed by runtime data
//! (the nibble lookups at the heart of Teddy) needs the target's own
//! instruction: `tbl` on aarch64 NEON, `pshufb` on x86_64 SSSE3 and `vpshufb`
//! on AVX2. Every other target uses a portable scalar loop with the same
//! result, so callers never branch on the architecture themselves.

const std = @import("std");
const builtin = @import("builtin");

pub const V16 = @Vector(16, u8);

const arch = builtin.cpu.arch;

/// True when `lookup16` compiles to a single shuffle instruction per 16 bytes.
pub const has_shuffle: bool = switch (arch) {
    .aarch64, .aarch64_be => std.Target.aarch64.featureSetHas(builtin.cpu.features, .neon),
    .x86_64, .x86 => std.Target.x86.featureSetHas(builtin.cpu.features, .ssse3),
    else => false,
};

const has_avx = switch (arch) {
    .x86_64, .x86 => std.Target.x86.featureSetHas(builtin.cpu.features, .avx),
    else => false,
};

const has_avx2 = switch (arch) {
    .x86_64, .x86 => std.Target.x86.featureSetHas(builtin.cpu.features, .avx2),
    else => false,
};

/// The widest vector `lookup` handles in one instruction-level step. Wider
/// requests are split into 16-byte halves by `lookup`.
pub const native_width: usize = if (has_avx2) 32 else 16;

/// Look up each byte of `idx` (each must be below 16) in the 16-entry `table`.
pub inline fn lookup16(table: V16, idx: V16) V16 {
    if (!has_shuffle) return lookupScalar(16, table, idx);
    switch (arch) {
        .aarch64, .aarch64_be => return asm ("tbl %[r].16b, { %[t].16b }, %[i].16b"
            : [r] "=w" (-> V16),
            : [t] "w" (table),
              [i] "w" (idx),
        ),
        .x86_64, .x86 => if (has_avx) {
            return asm ("vpshufb %[i], %[t], %[r]"
                : [r] "=x" (-> V16),
                : [t] "x" (table),
                  [i] "x" (idx),
            );
        } else {
            return asm ("pshufb %[i], %[r]"
                : [r] "=x" (-> V16),
                : [t] "0" (table),
                  [i] "x" (idx),
            );
        },
        else => unreachable,
    }
}

/// Look up each byte of the `W`-byte vector `idx` (each below 16) in `table`.
/// `W` must be a multiple of 16.
pub inline fn lookup(comptime W: usize, table: V16, idx: @Vector(W, u8)) @Vector(W, u8) {
    comptime std.debug.assert(W > 0 and W % 16 == 0);
    if (W == 16) return lookup16(table, idx);
    if (W == 32 and has_avx2) {
        const wide: @Vector(32, u8) = std.simd.join(table, table);
        return asm ("vpshufb %[i], %[t], %[r]"
            : [r] "=x" (-> @Vector(32, u8)),
            : [t] "x" (wide),
              [i] "x" (idx),
        );
    }
    var out: [W]u8 = undefined;
    const in: [W]u8 = idx;
    inline for (0..W / 16) |k| {
        const part: V16 = in[k * 16 ..][0..16].*;
        out[k * 16 ..][0..16].* = lookup16(table, part);
    }
    return out;
}

/// The portable reference for `lookup`; also the fallback on targets with no
/// byte shuffle instruction.
pub fn lookupScalar(comptime W: usize, table: V16, idx: @Vector(W, u8)) @Vector(W, u8) {
    const t: [16]u8 = table;
    const in: [W]u8 = idx;
    var out: [W]u8 = undefined;
    for (in, 0..) |b, k| out[k] = t[b & 15];
    return out;
}

/// Bit k of the result is set when lane k of `v` is nonzero.
pub inline fn nonzeroMask(comptime W: usize, v: @Vector(W, u8)) @Int(.unsigned, W) {
    const zero: @Vector(W, u8) = @splat(0);
    return @bitCast(v != zero);
}

/// Exact 16-byte SIMD byte-set matcher using nibble lookup tables (`tbl`/`pshufb`).
/// Matches byte `b` iff `((lo[b & 0xF] & hi[b >> 4]) != 0) != negated`.
pub const Shufti = struct {
    lo: V16,
    hi: V16,
    negated: bool,

    /// Try to build an exact Shufti matcher for `table` (returning null if neither
    /// the set nor its complement fits in 8 nibble bitplanes).
    pub fn build(table: *const [256]bool) ?Shufti {
        if (buildDirect(table, false)) |s| return s;
        if (buildDirect(table, true)) |s| return s;
        return null;
    }

    fn buildDirect(table: *const [256]bool, invert: bool) ?Shufti {
        // Partition by distinct non-zero 16-bit row masks (high nibble).
        var row_masks: [16]u16 = @splat(0);
        for (0..16) |hi| {
            var mask: u16 = 0;
            for (0..16) |lo| {
                const b = (hi << 4) | lo;
                if (table[b] != invert) mask |= @as(u16, 1) << @intCast(lo);
            }
            row_masks[hi] = mask;
        }
        var uniq: [8]u16 = undefined;
        var n_uniq: usize = 0;
        var fits_rows = true;
        for (row_masks) |m| {
            if (m == 0) continue;
            var found = false;
            for (uniq[0..n_uniq]) |u| {
                if (u == m) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (n_uniq == 8) {
                    fits_rows = false;
                    break;
                }
                uniq[n_uniq] = m;
                n_uniq += 1;
            }
        }
        if (fits_rows) {
            var lo_lut: [16]u8 = @splat(0);
            var hi_lut: [16]u8 = @splat(0);
            for (0..n_uniq) |k| {
                const bit = @as(u8, 1) << @intCast(k);
                const m = uniq[k];
                for (0..16) |lo| {
                    if ((m & (@as(u16, 1) << @intCast(lo))) != 0) lo_lut[lo] |= bit;
                }
                for (0..16) |hi| {
                    if (row_masks[hi] == m) hi_lut[hi] |= bit;
                }
            }
            return .{ .lo = lo_lut, .hi = hi_lut, .negated = invert };
        }

        // Partition by distinct non-zero 16-bit column masks (low nibble).
        var col_masks: [16]u16 = @splat(0);
        for (0..16) |lo| {
            var mask: u16 = 0;
            for (0..16) |hi| {
                const b = (hi << 4) | lo;
                if (table[b] != invert) mask |= @as(u16, 1) << @intCast(hi);
            }
            col_masks[lo] = mask;
        }
        n_uniq = 0;
        for (col_masks) |m| {
            if (m == 0) continue;
            var found = false;
            for (uniq[0..n_uniq]) |u| {
                if (u == m) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                if (n_uniq == 8) return null;
                uniq[n_uniq] = m;
                n_uniq += 1;
            }
        }
        var lo_lut: [16]u8 = @splat(0);
        var hi_lut: [16]u8 = @splat(0);
        for (0..n_uniq) |k| {
            const bit = @as(u8, 1) << @intCast(k);
            const m = uniq[k];
            for (0..16) |hi| {
                if ((m & (@as(u16, 1) << @intCast(hi))) != 0) hi_lut[hi] |= bit;
            }
            for (0..16) |lo| {
                if (col_masks[lo] == m) lo_lut[lo] |= bit;
            }
        }
        return .{ .lo = lo_lut, .hi = hi_lut, .negated = invert };
    }

    pub inline fn matchesByte(self: Shufti, b: u8) bool {
        const lo_arr: [16]u8 = self.lo;
        const hi_arr: [16]u8 = self.hi;
        return ((lo_arr[b & 0x0f] & hi_arr[b >> 4]) != 0) != self.negated;
    }

    /// Return a 16-bit mask where bit `k` is set iff lane `k` of `chunk` is in the set.
    pub inline fn matchMask16(self: Shufti, chunk: V16) u16 {
        const low: V16 = @splat(0x0f);
        const four: V16 = @splat(4);
        const res = lookup16(self.lo, chunk & low) & lookup16(self.hi, chunk >> four);
        const raw = nonzeroMask(16, res);
        return if (self.negated) ~raw else raw;
    }

    /// Find the first byte in `hay[from..]` belonging to the set, or null.
    pub fn findFirst(self: Shufti, hay: []const u8, from: usize) ?usize {
        var p = from;
        if (has_shuffle) {
            const low: V16 = @splat(0x0f);
            const four: V16 = @splat(4);
            while (p + 16 <= hay.len) : (p += 16) {
                const c: V16 = hay[p..][0..16].*;
                const res = lookup16(self.lo, c & low) & lookup16(self.hi, c >> four);
                const raw = nonzeroMask(16, res);
                const m = if (self.negated) ~raw else raw;
                if (m != 0) return p + @ctz(m);
            }
        }
        while (p < hay.len) : (p += 1) {
            if (self.matchesByte(hay[p])) return p;
        }
        return null;
    }

    /// Advance past bytes in `hay[from..limit]` that belong to the set.
    /// Returns the index of the first byte NOT in the set (or `limit`).
    pub fn skipWhile(self: Shufti, hay: []const u8, from: usize, limit: usize) usize {
        var p = from;
        if (has_shuffle) {
            const low: V16 = @splat(0x0f);
            const four: V16 = @splat(4);
            while (p + 16 <= limit) : (p += 16) {
                const c: V16 = hay[p..][0..16].*;
                const res = lookup16(self.lo, c & low) & lookup16(self.hi, c >> four);
                const raw = nonzeroMask(16, res);
                const non_match = if (self.negated) raw else ~raw;
                if (non_match != 0) return p + @ctz(non_match);
            }
        }
        while (p < limit and self.matchesByte(hay[p])) : (p += 1) {}
        return p;
    }
};

test "Shufti matches common regex classes exactly" {
    // \w: [0-9A-Za-z_]
    var word_tbl: [256]bool = @splat(false);
    for ('0'..'9' + 1) |b| word_tbl[b] = true;
    for ('A'..'Z' + 1) |b| word_tbl[b] = true;
    for ('a'..'z' + 1) |b| word_tbl[b] = true;
    word_tbl['_'] = true;

    const sw = Shufti.build(&word_tbl).?;
    for (0..256) |b| {
        try std.testing.expectEqual(word_tbl[b], sw.matchesByte(@intCast(b)));
    }
    try std.testing.expectEqual(@as(?usize, 18), sw.findFirst("------------------abc123---", 0));
    try std.testing.expectEqual(@as(usize, 24), sw.skipWhile("------------------abc123---", 18, 27));

    // \W: complement of \w
    var non_word_tbl: [256]bool = undefined;
    for (0..256) |b| non_word_tbl[b] = !word_tbl[b];
    const snw = Shufti.build(&non_word_tbl).?;
    for (0..256) |b| {
        try std.testing.expectEqual(non_word_tbl[b], snw.matchesByte(@intCast(b)));
    }
    try std.testing.expectEqual(@as(?usize, 20), snw.findFirst("abcdefghijklmnopqrst!xyz", 0));
    try std.testing.expectEqual(@as(usize, 18), snw.skipWhile("------------------abc", 0, 21));
}

test "lookup matches the scalar reference" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    for (0..2000) |_| {
        var t: [16]u8 = undefined;
        var i32b: [32]u8 = undefined;
        r.bytes(&t);
        r.bytes(&i32b);
        for (&i32b) |*b| b.* &= 15;
        const i16b: [16]u8 = i32b[0..16].*;
        const got16: [16]u8 = lookup16(t, i16b);
        const want16: [16]u8 = lookupScalar(16, t, i16b);
        try std.testing.expectEqualSlices(u8, &want16, &got16);
        const got32: [32]u8 = lookup(32, t, i32b);
        const want32: [32]u8 = lookupScalar(32, t, i32b);
        try std.testing.expectEqualSlices(u8, &want32, &got32);
    }
}

test "nonzeroMask sets one bit per nonzero lane" {
    var v: [16]u8 = @splat(0);
    v[0] = 1;
    v[5] = 0x80;
    v[15] = 3;
    try std.testing.expectEqual(@as(u16, 1 | (1 << 5) | (1 << 15)), nonzeroMask(16, v));
}
