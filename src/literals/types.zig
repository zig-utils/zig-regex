//! Types shared by every literal searcher.

const std = @import("std");

/// One literal to search for. `bytes` may hold any byte values, 0x00 and 0xff
/// included. `id` is reported back in every `Match`; ids need not be unique or
/// dense.
pub const Pattern = struct {
    bytes: []const u8,
    id: u32,
};

/// One occurrence of a pattern: `haystack[start..end]` equals the pattern
/// (under ASCII case folding when the searcher was built with it).
pub const Match = struct {
    /// The `id` of the pattern that matched.
    pattern: u32,
    start: usize,
    end: usize,
};

pub const Options = struct {
    /// Match ASCII letters regardless of case. Every other byte, including
    /// bytes 0x80 to 0xff, still has to match exactly.
    ascii_case_insensitive: bool = false,
};

/// Lowercase an ASCII letter and leave every other byte alone.
pub inline fn fold(b: u8) u8 {
    return b | (@as(u8, @intFromBool(b -% 'A' < 26)) << 5);
}

/// Compare `hay` with `lit`, where `lit` is already folded when `nocase`.
pub inline fn eqlFolded(hay: []const u8, lit: []const u8, nocase: bool) bool {
    std.debug.assert(hay.len == lit.len);
    if (!nocase) return std.mem.eql(u8, hay, lit);
    var i: usize = 0;
    if (hay.len >= 16) {
        const V = @Vector(16, u8);
        const vA: V = @splat('A');
        const v26: V = @splat(26);
        const v20: V = @splat(0x20);
        const v0: V = @splat(0);
        while (i + 16 <= hay.len) : (i += 16) {
            const a: V = hay[i..][0..16].*;
            const b: V = lit[i..][0..16].*;
            const is_upper = (a -% vA) < v26;
            const folded = a | @select(u8, is_upper, v20, v0);
            if (@reduce(.Or, folded ^ b) != 0) return false;
        }
    }
    while (i < hay.len) : (i += 1) {
        if (fold(hay[i]) != lit[i]) return false;
    }
    return true;
}

test "fold only touches ASCII letters" {
    for (0..256) |i| {
        const b: u8 = @intCast(i);
        try std.testing.expectEqual(std.ascii.toLower(b), fold(b));
    }
    // Exercise SIMD (16B+) and scalar tail paths of eqlFolded.
    const upper = "ABCDEFGHIJKLMNOPQRSTUVWX0123456789\x80\xff!@#";
    const lower = "abcdefghijklmnopqrstuvwx0123456789\x80\xff!@#";
    try std.testing.expect(eqlFolded(upper, lower, true));
    try std.testing.expect(!eqlFolded(upper, lower, false));
    var bad = lower.*;
    bad[15] = 'z';
    try std.testing.expect(!eqlFolded(upper, &bad, true));
    var bad_tail = lower.*;
    bad_tail[lower.len - 1] = '?';
    try std.testing.expect(!eqlFolded(upper, &bad_tail, true));
}
