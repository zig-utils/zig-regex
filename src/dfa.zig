//! Lazy DFA for fast search, with byte equivalence classes, SIMD exit-byte
//! state acceleration, and empty-width assertion support.
//!
//! The Thompson NFA simulation (`vm.matchAt`) pays per-byte thread bookkeeping;
//! this builds an equivalent DFA on demand — each DFA state is a set of NFA
//! states, and each byte is a single cached table lookup through a minimal byte
//! equivalence class table. It powers `count`, `isMatch`, and the match-locating
//! half of `find`/`findAll` for all-greedy, capture-free-equivalent patterns
//! where longest-match equals the engine's semantics.
//!
//! Assertions (`^` `$` `\A` `\z` `\b` `\B`, including multiline) are handled the
//! RE2 way: a DFA state carries, in addition to its NFA-state set, the
//! "look-behind" context that was true on entry — whether we're at the start of
//! text, whether the previous byte was a newline, and whether it was a word
//! byte. Each step evaluates the empty-width assertions that hold at the current
//! boundary from (those stored flags, the byte class about to be read), follows
//! the enabled anchor transitions, then consumes the byte. A virtual end-of-input
//! symbol (`eof_sym`) lets `$`/`\z`/`\b` fire at end of input.
//!
//! ECMAScript's multiline `^`/`$` also treat CR, U+2028 and U+2029 as line
//! terminators. U+2028/U+2029 are three WTF-8 bytes (`E2 80 A8/A9`), so a
//! second virtual symbol (`lt_lead_sym`) stands for an `E2` that starts one —
//! giving `$` its look-ahead — and two transient look-behind bits carry the
//! triple through its last byte, where `^` becomes true.
//!
//! ECMAScript is leftmost-first, not leftmost-longest (`/ab|abcd/` matches
//! "ab" in "abcd"), so a match-end DFA for an `ecmascript` pattern runs in
//! `ordered` mode, the way RE2's DFA does for leftmost-first search: a state is
//! the priority-ordered list of NFA states its threads resume at, each step
//! recomputes that list's closure depth-first in transition order -- with the
//! VM's empty-iteration rule -- and the closure stops at the first accepting
//! state, dropping every lower-priority thread.

const std = @import("std");
const compiler = @import("compiler.zig");
const common = @import("common.zig");
const ast = @import("ast.zig");
const simd = @import("literals/simd.zig");

pub const Error = error{ DfaOverflow, OutOfMemory };

const UNCOMPUTED: i32 = -2;
const DEAD: i32 = -1;

// Transition encoding for the branch-reduced hot loop. A computed transition is
// non-negative: bits 0..29 hold the premultiplied target row offset
// (`target_state_id * stride`, bounded by `MAX_STATES * 258 < 2^23`), and
// bit 30 is set when the target is an (anchor-free) accepting state.
const ACCEPT_BIT: i32 = 1 << 30;
const STATE_MASK: i32 = ACCEPT_BIT - 1;

/// Cap on materialized DFA states; beyond this we reset (up to `MAX_RESETS`
/// times at scan boundaries) or bail to the NFA.
const MAX_STATES: usize = 16384;
const MAX_RESETS: u8 = 2;

/// Maximum supported key length (NFA-set bytes + 1 flag byte) for the
/// stack-composed lookup key. Larger NFAs bail to the slower engine.
const MAX_KEY: usize = 2056;

// Look-behind flag bits stored per DFA state (the context on entry).
const FLAG_START: u8 = 1; // position 0 of the text
const FLAG_PREV_WORD: u8 = 2; // previous byte was a word byte
const FLAG_PREV_NL: u8 = 4; // previous character was a line terminator
// Under `ecma_lines` only: inside U+2028/U+2029, after its first (LT2) or
// second (LT1) byte. The third byte turns them into FLAG_PREV_NL.
const FLAG_LT2: u8 = 8;
const FLAG_LT1: u8 = 16;

const ByteMask = [4]u64;

const WORD_MASK: ByteMask = blk: {
    var m: ByteMask = .{ 0, 0, 0, 0 };
    var b: usize = 0;
    while (b < 256) : (b += 1) {
        const c: u8 = @intCast(b);
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_') {
            m[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
        }
    }
    break :blk m;
};

inline fn maskSet(m: *ByteMask, b: u8) void {
    m[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
}

inline fn maskSetRange(m: *ByteMask, lo: u8, hi: u8) void {
    var w: usize = lo >> 6;
    const end_w: usize = hi >> 6;
    while (w <= end_w) : (w += 1) {
        const first: u6 = if (w == (lo >> 6)) @intCast(lo & 63) else 0;
        const last: u6 = if (w == end_w) @intCast(hi & 63) else 63;
        const width: u7 = @as(u7, last) - @as(u7, first) + 1;
        const bits: u64 = if (width == 64) std.math.maxInt(u64) else ((@as(u64, 1) << @intCast(width)) - 1) << first;
        m[w] |= bits;
    }
}

fn refineSingleByte(classes: *[256]ByteMask, byte_class: *[256]u8, count: *usize, b: u8) void {
    const c = byte_class[b];
    const word = b >> 6;
    const bit = @as(u64, 1) << @intCast(b & 63);
    var m = classes[c];
    m[word] &= ~bit;
    if ((m[0] | m[1] | m[2] | m[3]) == 0) return;
    classes[c] = m;
    const new_c: u8 = @intCast(count.*);
    count.* += 1;
    classes[new_c] = .{ 0, 0, 0, 0 };
    classes[new_c][word] = bit;
    byte_class[b] = new_c;
}

fn refineMask(classes: *[256]ByteMask, byte_class: *[256]u8, count: *usize, mask: ByteMask) void {
    const n = count.*;
    var c: usize = 0;
    while (c < n) : (c += 1) {
        const cur = classes[c];
        const inside = ByteMask{
            cur[0] & mask[0],
            cur[1] & mask[1],
            cur[2] & mask[2],
            cur[3] & mask[3],
        };
        if ((inside[0] | inside[1] | inside[2] | inside[3]) == 0) continue;
        const outside = ByteMask{
            cur[0] & ~mask[0],
            cur[1] & ~mask[1],
            cur[2] & ~mask[2],
            cur[3] & ~mask[3],
        };
        if ((outside[0] | outside[1] | outside[2] | outside[3]) == 0) continue;
        classes[c] = outside;
        const new_c: u8 = @intCast(count.*);
        count.* += 1;
        classes[new_c] = inside;
        for (inside, 0..) |word, wi| {
            var w = word;
            const base = wi * 64;
            while (w != 0) {
                const bit = @ctz(w);
                w &= w - 1;
                byte_class[base + bit] = new_c;
            }
        }
    }
}

/// Find the earliest position >= `start` in `slice` whose byte equals one of
/// `needles[0..n]` (`n` in `1..=3`), or `slice.len` if none is present.
inline fn scanExitBytes(slice: []const u8, start: usize, n: u8, needles: [3]u8) usize {
    if (n == 1) {
        return std.mem.indexOfScalarPos(u8, slice, start, needles[0]) orelse slice.len;
    }
    var p = start;
    const Vec = @Vector(16, u8);
    const v0: Vec = @splat(needles[0]);
    const v1: Vec = @splat(needles[1]);
    if (n == 2) {
        while (p + 64 <= slice.len) : (p += 64) {
            const c0: Vec = slice[p..][0..16].*;
            const c1: Vec = slice[p + 16 ..][0..16].*;
            const c2: Vec = slice[p + 32 ..][0..16].*;
            const c3: Vec = slice[p + 48 ..][0..16].*;
            const h0 = (c0 == v0) | (c0 == v1);
            const h1 = (c1 == v0) | (c1 == v1);
            const h2 = (c2 == v0) | (c2 == v1);
            const h3 = (c3 == v0) | (c3 == v1);
            if (@reduce(.Or, h0 | h1 | h2 | h3)) {
                if (@reduce(.Or, h0)) return p + @ctz(@as(u16, @bitCast(h0)));
                if (@reduce(.Or, h1)) return p + 16 + @ctz(@as(u16, @bitCast(h1)));
                if (@reduce(.Or, h2)) return p + 32 + @ctz(@as(u16, @bitCast(h2)));
                return p + 48 + @ctz(@as(u16, @bitCast(h3)));
            }
        }
        while (p + 16 <= slice.len) : (p += 16) {
            const chunk: Vec = slice[p..][0..16].*;
            const hit = (chunk == v0) | (chunk == v1);
            if (@reduce(.Or, hit)) return p + @ctz(@as(u16, @bitCast(hit)));
        }
        while (p < slice.len) : (p += 1) {
            const c = slice[p];
            if (c == needles[0] or c == needles[1]) return p;
        }
        return slice.len;
    } else {
        const v2: Vec = @splat(needles[2]);
        while (p + 64 <= slice.len) : (p += 64) {
            const c0: Vec = slice[p..][0..16].*;
            const c1: Vec = slice[p + 16 ..][0..16].*;
            const c2: Vec = slice[p + 32 ..][0..16].*;
            const c3: Vec = slice[p + 48 ..][0..16].*;
            const h0 = (c0 == v0) | (c0 == v1) | (c0 == v2);
            const h1 = (c1 == v0) | (c1 == v1) | (c1 == v2);
            const h2 = (c2 == v0) | (c2 == v1) | (c2 == v2);
            const h3 = (c3 == v0) | (c3 == v1) | (c3 == v2);
            if (@reduce(.Or, h0 | h1 | h2 | h3)) {
                if (@reduce(.Or, h0)) return p + @ctz(@as(u16, @bitCast(h0)));
                if (@reduce(.Or, h1)) return p + 16 + @ctz(@as(u16, @bitCast(h1)));
                if (@reduce(.Or, h2)) return p + 32 + @ctz(@as(u16, @bitCast(h2)));
                return p + 48 + @ctz(@as(u16, @bitCast(h3)));
            }
        }
        while (p + 16 <= slice.len) : (p += 16) {
            const chunk: Vec = slice[p..][0..16].*;
            const hit = (chunk == v0) | (chunk == v1) | (chunk == v2);
            if (@reduce(.Or, hit)) return p + @ctz(@as(u16, @bitCast(hit)));
        }
        while (p < slice.len) : (p += 1) {
            const c = slice[p];
            if (c == needles[0] or c == needles[1] or c == needles[2]) return p;
        }
        return slice.len;
    }
}

const KeySpan = struct { off: u32, len: u32 };

const KeyMapContext = struct {
    arena: *const std.ArrayList(u8),

    pub fn hash(ctx: KeyMapContext, span: KeySpan) u64 {
        return std.hash.Wyhash.hash(0, ctx.arena.items[span.off .. span.off + span.len]);
    }
    pub fn eql(ctx: KeyMapContext, a: KeySpan, b: KeySpan) bool {
        return std.mem.eql(u8, ctx.arena.items[a.off .. a.off + a.len], ctx.arena.items[b.off .. b.off + b.len]);
    }
};

const KeyLookupAdapter = struct {
    arena: *const std.ArrayList(u8),

    pub fn hash(_: KeyLookupAdapter, key: []const u8) u64 {
        return std.hash.Wyhash.hash(0, key);
    }
    pub fn eql(ctx: KeyLookupAdapter, key: []const u8, span: KeySpan) bool {
        return std.mem.eql(u8, key, ctx.arena.items[span.off .. span.off + span.len]);
    }
};

/// Compact per-state acceleration descriptor (8 bytes per DFA state):
///   kind == 0: unknown (not yet checked)
///   kind == 1: not accelerable
///   kind == 2: SIMD exit-byte scan (1..3 exit bytes in `bytes[0..n]`)
///   kind == 3: general 256-byte self-loop table at `accel_sets[table_idx]`
///   kind == 4: all 256 bytes self-loop
///   kind == 5: SIMD contiguous byte range self-loop (`bytes[0] = lo, bytes[1] = span`)
///   kind == 6: SIMD exact Shufti self-loop at `accel_shufti[table_idx]`
const Accel = struct {
    kind: u8 = 0,
    n: u8 = 0,
    bytes: [3]u8 = .{ 0, 0, 0 },
    table_idx: u16 = 0,
};

pub const LazyDfa = struct {
    allocator: std.mem.Allocator,
    nfa: *compiler.NFA,
    flags: common.CompileFlags,
    num_states: usize,
    word_count: usize, // u64 words per NFA-state-set bitset
    key_len: usize, // word_count * 8 + 1 flag byte
    anchored: bool, // NFA contains an anchor transition (else look-behind flags are inert)
    has_start_anchor: bool,
    has_word_anchor: bool,
    has_multiline_anchor: bool,
    // ECMAScript multiline `^`/`$`: CR, U+2028 and U+2029 end lines as '\n' does.
    ecma_lines: bool,
    unanchored: bool, // search mode: every step re-seeds the start (implicit `.*` prefix)
    // Leftmost-first match ends (ECMAScript): states are ordered NFA-state
    // lists keyed as [flags][u32 ids...], not bitsets.
    ordered: bool,

    // Byte equivalence classes: bytes indistinguishable to the NFA and its anchors
    // share a single column, shrinking transition rows by 10-40x.
    byte_class: [256]u8,
    class_rep: [256]u8,
    class_count: usize,
    eof_sym: usize,
    lt_lead_sym: usize,
    stride: usize, // power-of-2 columns per DFA state row
    stride_shift: u5,

    start_closure: []u64, // epsilon closure of the NFA start state (the re-seed set)
    accept_ids: std.ArrayList(usize),

    // Flat tables indexed by DFA state for cache-friendly stepping:
    //   trans[(state << stride_shift) + sym] -> UNCOMPUTED / DEAD / (next_row | ACCEPT_BIT)
    //   acc[(state << stride_shift) + sym]   -> accepting at this position (allocated ONLY when `anchored`)
    //   acc_state[state]                     -> stored set accepts (sym-independent)
    //   accel[state]                         -> compact 8B acceleration descriptor
    //   accel_sets                           -> sparse [256]bool tables for kind==3 states only
    //   accel_shufti                         -> exact SIMD Shufti matchers for kind==6 states
    //   key_arena / key_spans                -> flat arena holding all state keys (0 per-state allocs)
    trans: std.ArrayList(i32),
    acc: std.ArrayList(bool),
    acc_state: std.ArrayList(bool),
    accel: std.ArrayList(Accel),
    accel_sets: std.ArrayList([256]bool),
    accel_shufti: std.ArrayList(simd.Shufti),
    key_arena: std.ArrayList(u8),
    key_spans: std.ArrayList(KeySpan),
    map: std.HashMapUnmanaged(KeySpan, i32, KeyMapContext, std.hash_map.default_max_load_percentage),

    start_cache: [32]i32, // start state id per look-behind flag combination
    overflow: bool,
    resets: u8,

    // scratch reused across steps
    move_buf: []u64,
    closure_buf: []u64,
    stack: std.ArrayList(usize),
    // ordered-mode scratch: the depth-first frames, the quantifier loops each
    // path entered since the last consumed byte, and two NFA-state lists
    ostack: std.ArrayList(OFrame),
    ochain: std.ArrayList(OLink),
    olist: std.ArrayList(u32),
    onext: std.ArrayList(u32),

    pub fn init(allocator: std.mem.Allocator, nfa: *compiler.NFA, flags: common.CompileFlags) !LazyDfa {
        return initMode(allocator, nfa, flags, false);
    }

    /// Unanchored search DFA: every step re-seeds the NFA start state, so a single
    /// left-to-right pass finds whether the pattern matches anywhere (an implicit
    /// `.*` prefix). Used by isMatch; correct because existence has no
    /// leftmost/longest subtlety.
    pub fn initSearch(allocator: std.mem.Allocator, nfa: *compiler.NFA, flags: common.CompileFlags) !LazyDfa {
        return initMode(allocator, nfa, flags, true);
    }

    fn initMode(allocator: std.mem.Allocator, nfa: *compiler.NFA, flags: common.CompileFlags, unanchored: bool) !LazyDfa {
        const num_states = nfa.states.items.len;
        const word_count = (num_states + 63) / 64;

        var anchored = false;
        var has_start_anchor = false;
        var has_word_anchor = false;
        var line_anchor = false;

        var classes: [256]ByteMask = undefined;
        classes[0] = .{
            std.math.maxInt(u64),
            std.math.maxInt(u64),
            std.math.maxInt(u64),
            std.math.maxInt(u64),
        };
        var byte_class: [256]u8 = @splat(0);
        var class_count: usize = 1;

        var accept_ids: std.ArrayList(usize) = .empty;
        errdefer accept_ids.deinit(allocator);

        for (nfa.states.items, 0..) |st, st_id| {
            if (st.is_accepting) try accept_ids.append(allocator, st_id);
            for (st.transitions.items) |t| {
                switch (t.transition_type) {
                    .literal_assertion => return error.NotImplemented,
                    .anchor => {
                        if (t.data.anchor == .end_text_before_newline) return error.NotImplemented;
                        anchored = true;
                        switch (t.data.anchor) {
                            .start_text => has_start_anchor = true,
                            .start_line => {
                                has_start_anchor = true;
                                line_anchor = true;
                            },
                            .end_line => line_anchor = true,
                            .word_boundary, .non_word_boundary => has_word_anchor = true,
                            .end_text => {},
                            .end_text_before_newline => unreachable,
                        }
                    },
                    .char => refineSingleByte(&classes, &byte_class, &class_count, t.data.char),
                    .any => if (!flags.dot_all) refineSingleByte(&classes, &byte_class, &class_count, '\n'),
                    .char_class => {
                        var m: ByteMask = .{ 0, 0, 0, 0 };
                        for (t.data.char_class.ranges) |r| {
                            if (r.start <= r.end) maskSetRange(&m, r.start, r.end);
                        }
                        refineMask(&classes, &byte_class, &class_count, m);
                    },
                    .epsilon => {},
                }
            }
        }

        const has_multiline_anchor = flags.multiline and line_anchor;
        const ecma_lines = flags.ecmascript and has_multiline_anchor;
        if (has_word_anchor) refineMask(&classes, &byte_class, &class_count, WORD_MASK);
        if (has_multiline_anchor) refineSingleByte(&classes, &byte_class, &class_count, '\n');
        if (ecma_lines) {
            refineSingleByte(&classes, &byte_class, &class_count, '\r');
            refineSingleByte(&classes, &byte_class, &class_count, 0xE2);
            refineSingleByte(&classes, &byte_class, &class_count, 0x80);
            refineSingleByte(&classes, &byte_class, &class_count, 0xA8);
            refineSingleByte(&classes, &byte_class, &class_count, 0xA9);
        }

        var class_rep: [256]u8 = @splat(0);
        for (0..class_count) |k| {
            for (classes[k], 0..) |w, wi| {
                if (w != 0) {
                    class_rep[k] = @intCast(wi * 64 + @ctz(w));
                    break;
                }
            }
        }

        const eof_sym = class_count;
        const lt_lead_sym = class_count + 1;
        const raw_stride = if (ecma_lines) class_count + 2 else if (anchored) class_count + 1 else class_count;
        const stride_shift: u5 = @intCast(std.math.log2_int_ceil(usize, @max(raw_stride, 1)));
        const stride: usize = @as(usize, 1) << stride_shift;

        const start_closure = try allocator.alloc(u64, word_count);
        errdefer allocator.free(start_closure);
        const move_buf = try allocator.alloc(u64, word_count);
        errdefer allocator.free(move_buf);
        const closure_buf = try allocator.alloc(u64, word_count);
        errdefer allocator.free(closure_buf);
        var self: LazyDfa = .{
            .allocator = allocator,
            .nfa = nfa,
            .flags = flags,
            .num_states = num_states,
            .word_count = word_count,
            .key_len = word_count * @sizeOf(u64) + 1,
            .anchored = anchored,
            .has_start_anchor = has_start_anchor,
            .has_word_anchor = has_word_anchor,
            .has_multiline_anchor = has_multiline_anchor,
            .ecma_lines = ecma_lines,
            .unanchored = unanchored,
            .ordered = flags.ecmascript and !unanchored,
            .byte_class = byte_class,
            .class_rep = class_rep,
            .class_count = class_count,
            .eof_sym = eof_sym,
            .lt_lead_sym = lt_lead_sym,
            .stride = stride,
            .stride_shift = stride_shift,
            .start_closure = start_closure,
            .accept_ids = accept_ids,
            .trans = .empty,
            .acc = .empty,
            .acc_state = .empty,
            .accel = .empty,
            .accel_sets = .empty,
            .accel_shufti = .empty,
            .key_arena = .empty,
            .key_spans = .empty,
            .map = .empty,
            .start_cache = @splat(UNCOMPUTED),
            .overflow = false,
            .resets = 0,
            .move_buf = move_buf,
            .closure_buf = closure_buf,
            .stack = .empty,
            .ostack = .empty,
            .ochain = .empty,
            .olist = .empty,
            .onext = .empty,
        };
        // Precompute the start state's epsilon closure (the re-seed set for
        // unanchored search). Anchor transitions are deferred to per-step masks,
        // so this is epsilon-only.
        @memset(self.start_closure, 0);
        @memset(self.move_buf, 0);
        errdefer self.stack.deinit(allocator);
        if (nfa.start_state < num_states) {
            bitSet(self.move_buf, nfa.start_state);
            try self.closure(self.move_buf, 0, self.start_closure);
        }
        @memset(self.move_buf, 0);
        return self;
    }

    /// DFA states built so far.
    pub fn stateCount(self: *const LazyDfa) usize {
        return self.key_spans.items.len;
    }

    /// Flush all materialized DFA states while retaining backing allocations.
    /// Safe to call between top-level scans so a long-lived `Matcher` is not
    /// permanently locked out after one complex input hits `MAX_STATES`.
    pub fn reset(self: *LazyDfa) void {
        self.trans.clearRetainingCapacity();
        self.acc.clearRetainingCapacity();
        self.acc_state.clearRetainingCapacity();
        self.accel.clearRetainingCapacity();
        self.accel_sets.clearRetainingCapacity();
        self.accel_shufti.clearRetainingCapacity();
        self.key_arena.clearRetainingCapacity();
        self.key_spans.clearRetainingCapacity();
        self.map.clearRetainingCapacity();
        self.start_cache = @splat(UNCOMPUTED);
        self.overflow = false;
    }

    inline fn maybeResetBeforeScan(self: *LazyDfa) void {
        if (self.key_spans.items.len >= MAX_STATES and self.resets < MAX_RESETS) {
            self.reset();
            self.resets += 1;
        }
    }

    pub fn deinit(self: *LazyDfa) void {
        self.accept_ids.deinit(self.allocator);
        self.trans.deinit(self.allocator);
        self.acc.deinit(self.allocator);
        self.acc_state.deinit(self.allocator);
        self.accel.deinit(self.allocator);
        self.accel_sets.deinit(self.allocator);
        self.accel_shufti.deinit(self.allocator);
        self.key_arena.deinit(self.allocator);
        self.key_spans.deinit(self.allocator);
        self.map.deinit(self.allocator);
        self.allocator.free(self.start_closure);
        self.allocator.free(self.move_buf);
        self.allocator.free(self.closure_buf);
        self.stack.deinit(self.allocator);
        self.ostack.deinit(self.allocator);
        self.ochain.deinit(self.allocator);
        self.olist.deinit(self.allocator);
        self.onext.deinit(self.allocator);
    }

    inline fn bitSet(buf: []u64, i: usize) void {
        buf[i >> 6] |= (@as(u64, 1) << @intCast(i & 63));
    }
    inline fn bitTest(buf: []const u64, i: usize) bool {
        return (buf[i >> 6] & (@as(u64, 1) << @intCast(i & 63))) != 0;
    }

    inline fn isWordByte(c: u8) bool {
        return (WORD_MASK[c >> 6] & (@as(u64, 1) << @intCast(c & 63))) != 0;
    }

    /// Bitmask of the empty-width assertions (indexed by `@intFromEnum(AnchorType)`)
    /// that hold at the boundary described by the entry `flags` and the symbol
    /// class `sym` about to be read (`sym == eof_sym` at end of input).
    fn emptyMask(self: *const LazyDfa, flags: u8, sym: usize) u8 {
        const at_start = (flags & FLAG_START) != 0;
        const prev_word = (flags & FLAG_PREV_WORD) != 0;
        const prev_nl = (flags & FLAG_PREV_NL) != 0;
        const at_eof = sym == self.eof_sym;
        const is_lt = self.ecma_lines and sym == self.lt_lead_sym;
        const c: u8 = if (at_eof) 0 else if (is_lt) 0xE2 else self.class_rep[sym];

        const begin_text = at_start;
        const end_text = at_eof;
        const begin_line = if (self.flags.multiline) (at_start or prev_nl) else at_start;
        const end_line = if (self.flags.multiline)
            (at_eof or c == '\n' or (self.ecma_lines and (c == '\r' or is_lt)))
        else
            at_eof;
        const cur_word = !at_eof and isWordByte(c);
        const word_boundary = prev_word != cur_word;

        var m: u8 = 0;
        if (begin_line) m |= @as(u8, 1) << @backingInt(ast.AnchorType.start_line);
        if (end_line) m |= @as(u8, 1) << @backingInt(ast.AnchorType.end_line);
        if (begin_text) m |= @as(u8, 1) << @backingInt(ast.AnchorType.start_text);
        if (end_text) m |= @as(u8, 1) << @backingInt(ast.AnchorType.end_text);
        if (word_boundary) m |= @as(u8, 1) << @backingInt(ast.AnchorType.word_boundary);
        if (!word_boundary) m |= @as(u8, 1) << @backingInt(ast.AnchorType.non_word_boundary);
        return m;
    }

    /// Expand `seed` into a closed set in `out`, following epsilon transitions
    /// always and anchor transitions whose assertion bit is set in `mask`.
    fn closure(self: *LazyDfa, seed: []const u64, mask: u8, out: []u64) !void {
        @memset(out, 0);
        self.stack.clearRetainingCapacity();
        for (seed, 0..) |word, wi| {
            var w = word;
            const base = wi * 64;
            while (w != 0) {
                const bit = @ctz(w);
                w &= w - 1;
                const id = base + bit;
                bitSet(out, id);
                try self.stack.append(self.allocator, id);
            }
        }
        while (self.stack.pop()) |id| {
            const state = &self.nfa.states.items[id];
            for (state.transitions.items) |t| {
                switch (t.transition_type) {
                    .epsilon => {
                        if (!bitTest(out, t.to)) {
                            bitSet(out, t.to);
                            try self.stack.append(self.allocator, t.to);
                        }
                    },
                    .anchor => {
                        const bit = @as(u8, 1) << @backingInt(t.data.anchor);
                        if (mask & bit != 0 and !bitTest(out, t.to)) {
                            bitSet(out, t.to);
                            try self.stack.append(self.allocator, t.to);
                        }
                    },
                    else => {},
                }
            }
        }
    }

    fn closureFromBytes(self: *LazyDfa, seed_bytes: []const u8, mask: u8, out: []u64) !void {
        const seed_words = std.mem.bytesAsSlice(u64, seed_bytes);
        @memset(out, 0);
        self.stack.clearRetainingCapacity();
        for (seed_words, 0..) |word, wi| {
            var w = word;
            const base = wi * 64;
            while (w != 0) {
                const bit = @ctz(w);
                w &= w - 1;
                const id = base + bit;
                bitSet(out, id);
                try self.stack.append(self.allocator, id);
            }
        }
        while (self.stack.pop()) |id| {
            const state = &self.nfa.states.items[id];
            for (state.transitions.items) |t| {
                switch (t.transition_type) {
                    .epsilon => {
                        if (!bitTest(out, t.to)) {
                            bitSet(out, t.to);
                            try self.stack.append(self.allocator, t.to);
                        }
                    },
                    .anchor => {
                        const bit = @as(u8, 1) << @backingInt(t.data.anchor);
                        if (mask & bit != 0 and !bitTest(out, t.to)) {
                            bitSet(out, t.to);
                            try self.stack.append(self.allocator, t.to);
                        }
                    },
                    else => {},
                }
            }
        }
    }

    fn matchesByte(self: *const LazyDfa, t: compiler.Transition, c: u8) bool {
        return switch (t.transition_type) {
            .char => t.data.char == c,
            .any => if (self.flags.dot_all) true else c != '\n',
            .char_class => t.data.char_class.matches(c),
            else => false,
        };
    }

    inline fn hasAccepting(self: *const LazyDfa, set: []const u64) bool {
        for (self.accept_ids.items) |acc_id| {
            if (bitTest(set, acc_id)) return true;
        }
        return false;
    }

    /// Intern a closed NFA-state set plus look-behind `flags` as a DFA state,
    /// returning its index. May reallocate `trans`/`acc`/`key_arena` — callers
    /// must re-fetch cached slices afterwards.
    fn intern(self: *LazyDfa, set: []const u64, flags: u8) Error!i32 {
        if (self.key_len > MAX_KEY) {
            self.overflow = true;
            return Error.DfaOverflow;
        }
        var key_buf: [MAX_KEY]u8 = undefined;
        const set_bytes = std.mem.sliceAsBytes(set);
        @memcpy(key_buf[0..set_bytes.len], set_bytes);
        key_buf[set_bytes.len] = flags;
        const key = key_buf[0..self.key_len];

        if (self.map.getAdapted(key, KeyLookupAdapter{ .arena = &self.key_arena })) |idx| return idx;
        if (self.key_spans.items.len >= MAX_STATES) {
            self.overflow = true;
            return Error.DfaOverflow;
        }
        // Reserve everything first so OOM leaves no partial state behind.
        try self.trans.ensureUnusedCapacity(self.allocator, self.stride);
        if (self.anchored) try self.acc.ensureUnusedCapacity(self.allocator, self.stride);
        try self.acc_state.ensureUnusedCapacity(self.allocator, 1);
        try self.accel.ensureUnusedCapacity(self.allocator, 1);
        try self.key_arena.ensureUnusedCapacity(self.allocator, key.len);
        try self.key_spans.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, .{ .arena = &self.key_arena });

        const idx: i32 = @intCast(self.key_spans.items.len);
        const off: u32 = @intCast(self.key_arena.items.len);
        self.key_arena.appendSliceAssumeCapacity(key);
        const span: KeySpan = .{ .off = off, .len = @intCast(key.len) };

        self.trans.appendNTimesAssumeCapacity(UNCOMPUTED, self.stride);
        if (self.anchored) self.acc.appendNTimesAssumeCapacity(false, self.stride);
        self.acc_state.appendAssumeCapacity(self.hasAccepting(set));
        self.accel.appendAssumeCapacity(.{});
        self.key_spans.appendAssumeCapacity(span);
        self.map.putAssumeCapacityContext(span, idx, .{ .arena = &self.key_arena });
        return idx;
    }

    inline fn stateKey(self: *const LazyDfa, idx: i32) []const u8 {
        const span = self.key_spans.items[@intCast(idx)];
        return self.key_arena.items[span.off .. span.off + span.len];
    }
    inline fn stateSetBytes(self: *const LazyDfa, idx: i32) []const u8 {
        return self.stateKey(idx)[0 .. self.word_count * @sizeOf(u64)];
    }
    inline fn stateFlags(self: *const LazyDfa, idx: i32) u8 {
        return self.stateKey(idx)[self.word_count * @sizeOf(u64)];
    }

    inline fn nextContextFlags(self: *const LazyDfa, prev_flags: u8, c: u8, is_lt_lead: bool) u8 {
        if (!self.anchored) return 0;
        var new_flags: u8 = 0; // not at start after consuming a byte
        if (self.has_word_anchor and isWordByte(c)) new_flags |= FLAG_PREV_WORD;
        if (self.has_multiline_anchor and c == '\n') new_flags |= FLAG_PREV_NL;
        if (self.ecma_lines) {
            if (c == '\r') {
                new_flags |= FLAG_PREV_NL;
            } else if (is_lt_lead) {
                new_flags |= FLAG_LT2;
            } else if (prev_flags & FLAG_LT2 != 0 and c == 0x80) {
                new_flags |= FLAG_LT1;
            } else if (prev_flags & FLAG_LT1 != 0 and (c == 0xA8 or c == 0xA9)) {
                new_flags |= FLAG_PREV_NL;
            }
        }
        return new_flags;
    }

    /// Compute and cache the transition and accept bit for `dfa_index` on symbol
    /// class `sym` (`0..stride`). Slow path of stepping; may grow the tables.
    fn computeStep(self: *LazyDfa, dfa_index: i32, sym: usize) Error!i32 {
        if (self.ordered) return self.computeStepOrdered(dfa_index, sym);
        const flags = self.stateFlags(dfa_index);
        const mask = if (self.anchored) self.emptyMask(flags, sym) else 0;
        // Follow enabled anchors + epsilon from the stored (epsilon-closed) set.
        if (self.anchored) {
            try self.closureFromBytes(self.stateSetBytes(dfa_index), mask, self.closure_buf);
        } else {
            // Stored set is already epsilon-closed when anchor-free: copy words directly.
            const src = std.mem.bytesAsSlice(u64, self.stateSetBytes(dfa_index));
            @memcpy(self.closure_buf, src);
        }
        const accept_val = if (self.anchored) self.hasAccepting(self.closure_buf) else false;

        var result: i32 = DEAD;
        if (!self.anchored or sym != self.eof_sym) {
            const is_lt = self.ecma_lines and sym == self.lt_lead_sym;
            const c: u8 = if (is_lt) 0xE2 else self.class_rep[sym];
            @memset(self.move_buf, 0);
            var any_move = false;
            for (self.closure_buf, 0..) |word, wi| {
                var w = word;
                const base = wi * 64;
                while (w != 0) {
                    const bit = @ctz(w);
                    w &= w - 1;
                    const id = base + bit;
                    for (self.nfa.states.items[id].transitions.items) |t| {
                        if (self.matchesByte(t, c)) {
                            bitSet(self.move_buf, t.to);
                            any_move = true;
                        }
                    }
                }
            }
            if (any_move or self.unanchored) {
                if (any_move) {
                    try self.closure(self.move_buf, 0, self.closure_buf);
                } else {
                    @memset(self.closure_buf, 0);
                }
                // `start_closure` is already epsilon-closed; OR it *after*
                // closing `move_buf` so we never re-traverse start epsilon edges.
                if (self.unanchored) {
                    for (0..self.word_count) |w| self.closure_buf[w] |= self.start_closure[w];
                }
                const new_flags = self.nextContextFlags(flags, c, is_lt);
                result = try self.intern(self.closure_buf, new_flags); // may realloc
            }
        }

        // Store premultiplied target row offset + anchor-free accept bit.
        var stored: i32 = DEAD;
        if (result != DEAD) {
            stored = @intCast(@as(usize, @intCast(result)) << self.stride_shift);
            if (self.acc_state.items[@intCast(result)]) stored |= ACCEPT_BIT;
        }
        const cell = (@as(usize, @intCast(dfa_index)) << self.stride_shift) + sym;
        self.trans.items[cell] = stored;
        if (self.anchored) self.acc.items[cell] = accept_val;
        return stored;
    }

    const no_link: u32 = std.math.maxInt(u32);
    const OLink = struct { loop: u32, parent: u32 };
    const OFrame = struct { state: u32, chain: u32 };

    inline fn orderedFlags(self: *const LazyDfa, idx: i32) u8 {
        return self.stateKey(idx)[0];
    }
    inline fn orderedIds(self: *const LazyDfa, idx: i32) []align(1) const u32 {
        return std.mem.bytesAsSlice(u32, self.stateKey(idx)[1..]);
    }

    /// Intern a priority-ordered NFA-state list with look-behind `flags`.
    fn internOrdered(self: *LazyDfa, ids: []const u32, flags: u8) Error!i32 {
        const len = 1 + ids.len * @sizeOf(u32);
        if (len > MAX_KEY) {
            self.overflow = true;
            return Error.DfaOverflow;
        }
        var key_buf: [MAX_KEY]u8 = undefined;
        key_buf[0] = flags;
        @memcpy(key_buf[1..len], std.mem.sliceAsBytes(ids));
        const key = key_buf[0..len];

        if (self.map.getAdapted(key, KeyLookupAdapter{ .arena = &self.key_arena })) |idx| return idx;
        if (self.key_spans.items.len >= MAX_STATES) {
            self.overflow = true;
            return Error.DfaOverflow;
        }
        const accepts = if (self.anchored) false else try self.closureOrdered(ids, 0, null);
        try self.trans.ensureUnusedCapacity(self.allocator, self.stride);
        if (self.anchored) try self.acc.ensureUnusedCapacity(self.allocator, self.stride);
        try self.acc_state.ensureUnusedCapacity(self.allocator, 1);
        try self.accel.ensureUnusedCapacity(self.allocator, 1);
        try self.key_arena.ensureUnusedCapacity(self.allocator, key.len);
        try self.key_spans.ensureUnusedCapacity(self.allocator, 1);
        try self.map.ensureUnusedCapacityContext(self.allocator, 1, .{ .arena = &self.key_arena });

        const idx: i32 = @intCast(self.key_spans.items.len);
        const off: u32 = @intCast(self.key_arena.items.len);
        self.key_arena.appendSliceAssumeCapacity(key);
        const span: KeySpan = .{ .off = off, .len = @intCast(key.len) };

        self.trans.appendNTimesAssumeCapacity(UNCOMPUTED, self.stride);
        if (self.anchored) self.acc.appendNTimesAssumeCapacity(false, self.stride);
        self.acc_state.appendAssumeCapacity(accepts);
        self.accel.appendAssumeCapacity(.{});
        self.key_spans.appendAssumeCapacity(span);
        self.map.putAssumeCapacityContext(span, idx, .{ .arena = &self.key_arena });
        return idx;
    }

    fn closureOrdered(self: *LazyDfa, seeds: []align(1) const u32, mask: u8, out: ?*std.ArrayList(u32)) Error!bool {
        if (out) |o| o.clearRetainingCapacity();
        const visited = self.closure_buf;
        @memset(visited, 0);
        self.ochain.clearRetainingCapacity();
        for (seeds) |seed| {
            self.ostack.clearRetainingCapacity();
            try self.ostack.append(self.allocator, .{ .state = seed, .chain = no_link });
            while (self.ostack.pop()) |frame| {
                const id: usize = frame.state;
                if (bitTest(visited, id)) continue;
                const state = &self.nfa.states.items[id];
                if (state.loop_exit) |loop| {
                    if (self.orderedChainHas(frame.chain, loop)) continue;
                }
                bitSet(visited, id);
                if (state.is_accepting) return true;
                var consuming = false;
                var t = state.transitions.items.len;
                while (t > 0) {
                    t -= 1;
                    const tr = state.transitions.items[t];
                    const follow = switch (tr.transition_type) {
                        .epsilon => true,
                        .anchor => mask & (@as(u8, 1) << @backingInt(tr.data.anchor)) != 0,
                        else => blk: {
                            consuming = true;
                            break :blk false;
                        },
                    };
                    if (!follow or bitTest(visited, tr.to)) continue;
                    var chain = frame.chain;
                    if (tr.enters_loop) |loop| {
                        try self.ochain.append(self.allocator, .{ .loop = loop, .parent = chain });
                        chain = @intCast(self.ochain.items.len - 1);
                    }
                    try self.ostack.append(self.allocator, .{ .state = @intCast(tr.to), .chain = chain });
                }
                if (consuming) if (out) |o| try o.append(self.allocator, @intCast(id));
            }
        }
        return false;
    }

    fn orderedChainHas(self: *const LazyDfa, chain: u32, loop: u32) bool {
        var link = chain;
        while (link != no_link) {
            const node = self.ochain.items[link];
            if (node.loop == loop) return true;
            link = node.parent;
        }
        return false;
    }

    fn computeStepOrdered(self: *LazyDfa, dfa_index: i32, sym: usize) Error!i32 {
        const flags = self.orderedFlags(dfa_index);
        const mask = if (self.anchored) self.emptyMask(flags, sym) else 0;
        const accept_val = try self.closureOrdered(self.orderedIds(dfa_index), mask, &self.olist);

        var result: i32 = DEAD;
        if (!self.anchored or sym != self.eof_sym) {
            const is_lt = self.ecma_lines and sym == self.lt_lead_sym;
            const c: u8 = if (is_lt) 0xE2 else self.class_rep[sym];
            self.onext.clearRetainingCapacity();
            @memset(self.move_buf, 0);
            for (self.olist.items) |id| {
                for (self.nfa.states.items[id].transitions.items) |tr| {
                    if (!self.matchesByte(tr, c) or bitTest(self.move_buf, tr.to)) continue;
                    bitSet(self.move_buf, tr.to);
                    try self.onext.append(self.allocator, @intCast(tr.to));
                }
            }
            if (self.onext.items.len != 0) {
                const new_flags = self.nextContextFlags(flags, c, is_lt);
                result = try self.internOrdered(self.onext.items, new_flags); // may realloc
            }
        }

        var stored: i32 = DEAD;
        if (result != DEAD) {
            stored = @intCast(@as(usize, @intCast(result)) << self.stride_shift);
            if (self.acc_state.items[@intCast(result)]) stored |= ACCEPT_BIT;
        }
        const cell = (@as(usize, @intCast(dfa_index)) << self.stride_shift) + sym;
        self.trans.items[cell] = stored;
        if (self.anchored) self.acc.items[cell] = accept_val;
        return stored;
    }

    /// Look-behind flags for a scan starting at `start` within `input`. Inert
    /// (always 0) for anchor-free patterns so the DFA isn't split by context.
    fn startFlags(self: *const LazyDfa, input: []const u8, start: usize) u8 {
        if (!self.anchored) return 0;
        var f: u8 = 0;
        if (self.has_start_anchor and start == 0) f |= FLAG_START;
        if (start > 0) {
            const prev = input[start - 1];
            if (self.has_word_anchor and isWordByte(prev)) f |= FLAG_PREV_WORD;
            if (self.has_multiline_anchor and prev == '\n') f |= FLAG_PREV_NL;
            if (self.ecma_lines) {
                if (common.lineTerminatorBefore(input, start, self.flags)) {
                    f |= FLAG_PREV_NL;
                } else if (common.isLsPsAt(input, start - 1)) {
                    f |= FLAG_LT2;
                } else if (start >= 2 and common.isLsPsAt(input, start - 2)) {
                    f |= FLAG_LT1;
                }
            }
        }
        return f;
    }

    /// The table column for `input[p]`: `lt_lead_sym` for an `E2` that starts
    /// U+2028/U+2029 when ECMAScript line anchors need to see it, else the byte class.
    inline fn symAt(self: *const LazyDfa, input: []const u8, p: usize) usize {
        const c = input[p];
        if (c == 0xE2 and self.ecma_lines and common.isLsPsAt(input, p)) return self.lt_lead_sym;
        return self.byte_class[c];
    }

    fn getStart(self: *LazyDfa, flags: u8) Error!i32 {
        if (self.start_cache[flags] != UNCOMPUTED) return self.start_cache[flags];
        if (self.ordered) {
            const seed = if (self.nfa.start_state < self.num_states)
                &[_]u32{@intCast(self.nfa.start_state)}
            else
                &[_]u32{};
            const idx = try self.internOrdered(seed, flags);
            self.start_cache[flags] = idx;
            return idx;
        }
        const idx = try self.intern(self.start_closure, flags);
        self.start_cache[flags] = idx;
        return idx;
    }

    /// Result of an anchored scan: the longest match end (or null), plus `stop` —
    /// the position where the DFA halted (died or end of input).
    pub const Scan = struct { end: ?usize, stop: usize };

    /// Longest match starting at `start` (identical boundaries to `vm.matchAt`),
    /// reporting where the scan stopped.
    pub fn longestMatchFrom(self: *LazyDfa, input: []const u8, start: usize) Error!Scan {
        if (!common.isMatchStart(input, start, self.flags)) return .{ .end = null, .stop = start };
        self.maybeResetBeforeScan();
        const start_id = try self.getStart(self.startFlags(input, start));
        const shift = self.stride_shift;
        var row: usize = @as(usize, @intCast(start_id)) << shift;
        var last: ?usize = null;
        var p = start;

        if (!self.anchored) {
            var trans = self.trans.items;
            const bc = &self.byte_class;
            if (self.acc_state.items[@intCast(start_id)]) last = start;
            while (p < input.len) {
                const t = trans[row + bc[input[p]]];
                if (t < 0) {
                    if (t == UNCOMPUTED) {
                        _ = try self.computeStep(@intCast(row >> shift), bc[input[p]]);
                        trans = self.trans.items;
                        continue;
                    }
                    break; // DEAD
                }
                const next_row: usize = @intCast(t & STATE_MASK);
                p += 1;
                if (t >= ACCEPT_BIT) last = p;
                if (next_row == row) {
                    const s_id = row >> shift;
                    if (self.accel.items[s_id].kind == 0) {
                        try self.prepAccel(s_id);
                        trans = self.trans.items;
                    }
                    const a = self.accel.items[s_id];
                    if (a.kind >= 2) {
                        const q = self.skipSelfLoop(a, input, p);
                        if (q > p) {
                            p = q;
                            if (t >= ACCEPT_BIT) last = p;
                        }
                    }
                }
                row = next_row;
            }
            return .{ .end = last, .stop = p };
        }

        var trans = self.trans.items;
        var acc = self.acc.items;
        while (true) {
            const sym: usize = if (p < input.len) self.symAt(input, p) else self.eof_sym;
            const cell = row + sym;
            var t = trans[cell];
            if (t == UNCOMPUTED) {
                t = try self.computeStep(@intCast(row >> shift), sym);
                trans = self.trans.items;
                acc = self.acc.items;
            }
            if (acc[cell]) last = p;
            if (sym == self.eof_sym) break;
            if (t == DEAD) break;
            const next_row: usize = @intCast(t & STATE_MASK);
            p += 1;
            if (next_row == row) {
                const s_id = row >> shift;
                if (self.accel.items[s_id].kind == 0) {
                    try self.prepAccel(s_id);
                    trans = self.trans.items;
                    acc = self.acc.items;
                }
                const a = self.accel.items[s_id];
                if (a.kind >= 2) {
                    p = self.skipSelfLoop(a, input, p);
                }
            }
            row = next_row;
        }
        return .{ .end = last, .stop = p };
    }

    /// Analyze state `s`'s self-looping byte classes (only `class_count` transitions
    /// needed!) and build a compact SIMD exit-byte, range, Shufti, or table accelerator.
    fn prepAccel(self: *LazyDfa, s: usize) Error!void {
        const s_row: i32 = @intCast(s << self.stride_shift);
        var cls_self: [256]bool = @splat(false);
        for (0..self.class_count) |sym| {
            const cell = (s << self.stride_shift) + sym;
            if (self.trans.items[cell] == UNCOMPUTED) _ = try self.computeStep(@intCast(s), sym);
            const t = self.trans.items[cell];
            // In anchor-free mode, `anyMatch` returns before reaching self-loop
            // accel when `t >= ACCEPT_BIT`, while `longestMatchFrom` benefits
            // hugely from accelerating accepting self-loops (`\w+`, `[0-9]+`, `.*`).
            cls_self[sym] = if (self.anchored)
                (t >= 0 and (t & STATE_MASK) == s_row and !self.acc.items[cell])
            else
                (t >= 0 and (t & STATE_MASK) == s_row);
        }

        var set: [256]bool = undefined;
        var exit_bytes: [3]u8 = .{ 0, 0, 0 };
        var exit_count: usize = 0;
        var self_count: usize = 0;
        var first_self: u8 = 0;
        var last_self: u8 = 0;
        for (0..256) |b| {
            const is_self = cls_self[self.byte_class[b]] and !(self.ecma_lines and b == 0xE2);
            set[b] = is_self;
            if (is_self) {
                if (self_count == 0) first_self = @intCast(b);
                last_self = @intCast(b);
                self_count += 1;
            } else {
                if (exit_count < 3) exit_bytes[exit_count] = @intCast(b);
                exit_count += 1;
            }
        }

        if (exit_count == 0) {
            self.accel.items[s] = .{ .kind = 4 };
        } else if (exit_count <= 3) {
            self.accel.items[s] = .{ .kind = 2, .n = @intCast(exit_count), .bytes = exit_bytes };
        } else if (self_count >= 2 and @as(usize, last_self) - @as(usize, first_self) + 1 == self_count) {
            self.accel.items[s] = .{ .kind = 5, .bytes = .{ first_self, last_self - first_self, 0 } };
        } else if (simd.has_shuffle and self_count >= 4 and self.accel_shufti.items.len < std.math.maxInt(u16)) {
            if (simd.Shufti.build(&set)) |sh| {
                const idx: u16 = @intCast(self.accel_shufti.items.len);
                try self.accel_shufti.append(self.allocator, sh);
                self.accel.items[s] = .{ .kind = 6, .table_idx = idx };
                return;
            }
            if (self_count >= 32 and self.accel_sets.items.len < std.math.maxInt(u16)) {
                const idx: u16 = @intCast(self.accel_sets.items.len);
                try self.accel_sets.append(self.allocator, set);
                self.accel.items[s] = .{ .kind = 3, .table_idx = idx };
            } else {
                self.accel.items[s] = .{ .kind = 1 };
            }
        } else if (self_count >= 32 and self.accel_sets.items.len < std.math.maxInt(u16)) {
            const idx: u16 = @intCast(self.accel_sets.items.len);
            try self.accel_sets.append(self.allocator, set);
            self.accel.items[s] = .{ .kind = 3, .table_idx = idx };
        } else {
            self.accel.items[s] = .{ .kind = 1 };
        }
    }

    inline fn skipSelfLoop(self: *const LazyDfa, accel: Accel, slice: []const u8, p: usize) usize {
        return switch (accel.kind) {
            2 => scanExitBytes(slice, p, accel.n, accel.bytes),
            3 => blk: {
                const set = &self.accel_sets.items[accel.table_idx];
                var q = p;
                while (q < slice.len and set[slice[q]]) q += 1;
                break :blk q;
            },
            4 => slice.len,
            5 => blk: {
                const V = @Vector(16, u8);
                const lo = accel.bytes[0];
                const span = accel.bytes[1];
                const vlo: V = @splat(lo);
                const vspan: V = @splat(span);
                var q = p;
                while (q + 16 <= slice.len) : (q += 16) {
                    const miss = (@as(V, slice[q..][0..16].*) -% vlo) > vspan;
                    if (@reduce(.Or, miss)) break :blk q + @ctz(@as(u16, @bitCast(miss)));
                }
                while (q < slice.len and (slice[q] -% lo) <= span) : (q += 1) {}
                break :blk q;
            },
            6 => self.accel_shufti.items[accel.table_idx].skipWhile(slice, p, slice.len),
            else => p,
        };
    }

    /// Whether the pattern matches anywhere in `input`, in a single left-to-right
    /// pass. Requires an unanchored (search-mode) DFA.
    pub fn anyMatch(self: *LazyDfa, input: []const u8) Error!bool {
        std.debug.assert(self.unanchored);
        self.maybeResetBeforeScan();
        const start_id = try self.getStart(self.startFlags(input, 0));
        const shift = self.stride_shift;
        var row: usize = @as(usize, @intCast(start_id)) << shift;
        var p: usize = 0;

        if (!self.anchored) {
            var trans = self.trans.items;
            const bc = &self.byte_class;
            if (self.acc_state.items[@intCast(start_id)]) return true;
            while (p < input.len) {
                const t = trans[row + bc[input[p]]];
                if (t < 0) {
                    if (t == UNCOMPUTED) {
                        _ = try self.computeStep(@intCast(row >> shift), bc[input[p]]);
                        trans = self.trans.items;
                        continue;
                    }
                    return false;
                }
                const next_row: usize = @intCast(t & STATE_MASK);
                p += 1;
                if (t >= ACCEPT_BIT) return true;
                if (next_row == row) {
                    const s_id = row >> shift;
                    if (self.accel.items[s_id].kind == 0) {
                        try self.prepAccel(s_id);
                        trans = self.trans.items;
                    }
                    const a = self.accel.items[s_id];
                    if (a.kind >= 2) {
                        p = self.skipSelfLoop(a, input, p);
                    }
                }
                row = next_row;
            }
            return false;
        }

        var trans = self.trans.items;
        var acc = self.acc.items;
        while (true) {
            const sym: usize = if (p < input.len) self.symAt(input, p) else self.eof_sym;
            const cell = row + sym;
            var t = trans[cell];
            if (t == UNCOMPUTED) {
                t = try self.computeStep(@intCast(row >> shift), sym);
                trans = self.trans.items;
                acc = self.acc.items;
            }
            if (acc[cell]) return true;
            if (sym == self.eof_sym or t == DEAD) return false;
            const next_row: usize = @intCast(t & STATE_MASK);
            p += 1;
            if (next_row == row) {
                const s_id = row >> shift;
                if (self.accel.items[s_id].kind == 0) {
                    try self.prepAccel(s_id);
                    trans = self.trans.items;
                    acc = self.acc.items;
                }
                const a = self.accel.items[s_id];
                if (a.kind >= 2) {
                    p = self.skipSelfLoop(a, input, p);
                }
            }
            row = next_row;
        }
    }

    pub fn countMatchingLines(self: *LazyDfa, input: []const u8) Error!usize {
        var count: usize = 0;
        const resume_at = try self.forMatchingLines(input, &count, struct {
            fn f(c: *usize, ls: usize, le: usize) Error!void {
                _ = ls;
                _ = le;
                c.* += 1;
            }
        }.f);
        if (resume_at != null) return Error.DfaOverflow;
        return count;
    }

    /// Match a single line `[ls, le)` against an anchor-free unanchored search DFA.
    inline fn lineMatchesUnanchored(
        self: *LazyDfa,
        input: []const u8,
        ls: usize,
        le: usize,
        start_row: usize,
        start_accepts: bool,
    ) Error!bool {
        if (start_accepts) return true;
        const shift = self.stride_shift;
        var trans = self.trans.items;
        const bc = &self.byte_class;
        const line = input[0..le];
        var row = start_row;
        var p = ls;
        while (p < le) {
            const t = trans[row + bc[line[p]]];
            if (t == UNCOMPUTED) {
                _ = try self.computeStep(@intCast(row >> shift), bc[line[p]]);
                trans = self.trans.items;
                continue;
            }
            if (t == DEAD) return false;
            const next_row: usize = @intCast(t & STATE_MASK);
            p += 1;
            if (t >= ACCEPT_BIT) return true;
            if (next_row == row) {
                const s_id = row >> shift;
                if (self.accel.items[s_id].kind == 0) {
                    try self.prepAccel(s_id);
                    trans = self.trans.items;
                }
                const a = self.accel.items[s_id];
                if (a.kind >= 2) {
                    p = self.skipSelfLoop(a, line, p);
                }
            }
            row = next_row;
        }
        return false;
    }

    pub fn forMatchingLines(
        self: *LazyDfa,
        input: []const u8,
        ctx: anytype,
        comptime emit: anytype,
    ) !?usize {
        std.debug.assert(self.unanchored and !self.anchored);
        self.maybeResetBeforeScan();
        var start_i = self.getStart(0) catch |e| switch (e) {
            error.DfaOverflow => return @as(?usize, 0),
            else => return e,
        };
        var start_s: usize = @intCast(start_i);
        var start_row = start_s << self.stride_shift;
        var start_accepts = self.acc_state.items[start_s];
        var ls: usize = 0;
        while (ls < input.len) {
            const le = std.mem.indexOfScalarPos(u8, input, ls, '\n') orelse input.len;
            const matched = self.lineMatchesUnanchored(input, ls, le, start_row, start_accepts) catch |e| switch (e) {
                error.DfaOverflow => blk: {
                    if (self.resets < MAX_RESETS) {
                        self.reset();
                        self.resets += 1;
                        start_i = self.getStart(0) catch |e2| switch (e2) {
                            error.DfaOverflow => return @as(?usize, ls),
                            else => return e2,
                        };
                        start_s = @intCast(start_i);
                        start_row = start_s << self.stride_shift;
                        start_accepts = self.acc_state.items[start_s];
                        break :blk self.lineMatchesUnanchored(input, ls, le, start_row, start_accepts) catch |e2| switch (e2) {
                            error.DfaOverflow => return @as(?usize, ls),
                            else => return e2,
                        };
                    }
                    return @as(?usize, ls);
                },
                else => return e,
            };
            if (matched) try emit(ctx, ls, le);
            if (le == input.len) break;
            ls = le + 1;
        }
        return null;
    }

    /// Match a single line `[ls, le)` against an assertion-bearing (anchored)
    /// DFA, treating the line as standalone text.
    inline fn lineMatchesAnchored(
        self: *LazyDfa,
        input: []const u8,
        ls: usize,
        le: usize,
        start_row: usize,
    ) Error!bool {
        const shift = self.stride_shift;
        var trans = self.trans.items;
        var acc = self.acc.items;
        const line = input[0..le];
        var row = start_row;
        var p = ls;
        while (true) {
            const sym: usize = if (p < le) self.symAt(line, p) else self.eof_sym;
            const cell = row + sym;
            var t = trans[cell];
            if (t == UNCOMPUTED) {
                t = try self.computeStep(@intCast(row >> shift), sym);
                trans = self.trans.items;
                acc = self.acc.items;
            }
            if (acc[cell]) return true;
            if (sym == self.eof_sym or t == DEAD) return false;
            const next_row: usize = @intCast(t & STATE_MASK);
            p += 1;
            if (next_row == row) {
                const s_id = row >> shift;
                if (self.accel.items[s_id].kind == 0) {
                    try self.prepAccel(s_id);
                    trans = self.trans.items;
                    acc = self.acc.items;
                }
                const a = self.accel.items[s_id];
                if (a.kind >= 2) {
                    p = self.skipSelfLoop(a, line, p);
                }
            }
            row = next_row;
        }
    }

    pub fn forMatchingLinesAnchored(
        self: *LazyDfa,
        input: []const u8,
        ctx: anytype,
        comptime emit: anytype,
    ) !?usize {
        std.debug.assert(self.anchored);
        self.maybeResetBeforeScan();
        const flags0 = self.startFlags(input, 0);
        var start_s = self.getStart(flags0) catch |e| switch (e) {
            error.DfaOverflow => return @as(?usize, 0),
            else => return e,
        };
        var start_row: usize = @as(usize, @intCast(start_s)) << self.stride_shift;
        var ls: usize = 0;
        while (ls < input.len) {
            const le = std.mem.indexOfScalarPos(u8, input, ls, '\n') orelse input.len;
            const matched = self.lineMatchesAnchored(input, ls, le, start_row) catch |e| switch (e) {
                error.DfaOverflow => blk: {
                    if (self.resets < MAX_RESETS) {
                        self.reset();
                        self.resets += 1;
                        start_s = self.getStart(flags0) catch |e2| switch (e2) {
                            error.DfaOverflow => return @as(?usize, ls),
                            else => return e2,
                        };
                        start_row = @as(usize, @intCast(start_s)) << self.stride_shift;
                        break :blk self.lineMatchesAnchored(input, ls, le, start_row) catch |e2| switch (e2) {
                            error.DfaOverflow => return @as(?usize, ls),
                            else => return e2,
                        };
                    }
                    return @as(?usize, ls);
                },
                else => return e,
            };
            if (matched) try emit(ctx, ls, le);
            if (le == input.len) break;
            ls = le + 1;
        }
        return null;
    }
};

test "LazyDfa byte equivalence classes, SIMD accel, and cache reset" {
    const parser = @import("parser.zig");
    const allocator = std.testing.allocator;

    // `\w+` collapses 256 bytes into just 2 equivalence classes!
    {
        var p = try parser.Parser.init(allocator, "[a-zA-Z0-9_]+");
        var tree = try p.parse();
        defer tree.deinit();
        var comp = compiler.Compiler.initWithFlags(allocator, .{ .bytes = true });
        defer comp.deinit();
        const nfa = try comp.compile(&tree);

        var d = try LazyDfa.initSearch(allocator, nfa, .{ .bytes = true });
        defer d.deinit();
        try std.testing.expectEqual(@as(usize, 2), d.class_count);
        try std.testing.expectEqual(@as(usize, 2), d.stride);
        try std.testing.expect(try d.anyMatch("!!!hello!!!"));
        try std.testing.expect(!try d.anyMatch("!!!---!!!"));

        // Reset retains functionality cleanly.
        d.reset();
        try std.testing.expectEqual(@as(usize, 0), d.stateCount());
        try std.testing.expect(try d.anyMatch("abc"));
    }

    // 2-exit-byte SIMD acceleration in anyMatch (`foo|bar` on long non-matching prefix).
    {
        var p = try parser.Parser.init(allocator, "foo|bar");
        var tree = try p.parse();
        defer tree.deinit();
        var comp = compiler.Compiler.initWithFlags(allocator, .{ .bytes = true });
        defer comp.deinit();
        const nfa = try comp.compile(&tree);

        var d = try LazyDfa.initSearch(allocator, nfa, .{ .bytes = true });
        defer d.deinit();
        var hay: [253]u8 = @splat('x');
        @memcpy(hay[200..203], "bar");
        try std.testing.expect(try d.anyMatch(&hay));
        const no_match: [200]u8 = @splat('x');
        try std.testing.expect(!try d.anyMatch(&no_match));
        // Start state should have been promoted to SIMD exit-byte accel (kind == 2, n == 2: 'f', 'b').
        try std.testing.expectEqual(@as(u8, 2), d.accel.items[0].kind);
        try std.testing.expectEqual(@as(u8, 2), d.accel.items[0].n);
    }

    // Empty NFA in ordered mode does not panic on out-of-range start_state.
    {
        var empty_nfa = compiler.NFA.init(allocator);
        defer empty_nfa.deinit();
        var d = try LazyDfa.init(allocator, &empty_nfa, .{ .ecmascript = true });
        defer d.deinit();
        const scan = try d.longestMatchFrom("abc", 0);
        try std.testing.expectEqual(@as(?usize, null), scan.end);
    }

    // ECMAScript nullable `+` matches non-empty body on 2nd iteration instead of collapsing to "".
    {
        for ([_][]const u8{ "(?:|a)+", "(?:a??)+" }) |pat| {
            var p = try parser.Parser.init(allocator, pat);
            p.ecmascript = true;
            var tree = try p.parse();
            defer tree.deinit();
            var comp = compiler.Compiler.initWithFlags(allocator, .{ .ecmascript = true });
            defer comp.deinit();
            const nfa = try comp.compile(&tree);
            var d = try LazyDfa.init(allocator, nfa, .{ .ecmascript = true });
            defer d.deinit();
            const scan = try d.longestMatchFrom("a", 0);
            try std.testing.expectEqual(@as(?usize, 1), scan.end);
        }
    }

    // Accepting self-loop SIMD acceleration in longestMatchFrom (range kind==5 and Shufti kind==6).
    {
        var p = try parser.Parser.init(allocator, "[0-9]+");
        var tree = try p.parse();
        defer tree.deinit();
        var comp = compiler.Compiler.initWithFlags(allocator, .{ .bytes = true });
        defer comp.deinit();
        const nfa = try comp.compile(&tree);
        var d = try LazyDfa.init(allocator, nfa, .{ .bytes = true });
        defer d.deinit();
        const scan = try d.longestMatchFrom("012345678901234567890123456789!end", 0);
        try std.testing.expectEqual(@as(?usize, 30), scan.end);
        try std.testing.expectEqual(@as(u8, 5), d.accel.items[1].kind);
    }
    {
        var p = try parser.Parser.init(allocator, "[a-zA-Z0-9_]+");
        var tree = try p.parse();
        defer tree.deinit();
        var comp = compiler.Compiler.initWithFlags(allocator, .{ .bytes = true });
        defer comp.deinit();
        const nfa = try comp.compile(&tree);
        var d = try LazyDfa.init(allocator, nfa, .{ .bytes = true });
        defer d.deinit();
        const scan = try d.longestMatchFrom("abcDEF_0123456789_xyz_987654321!end", 0);
        try std.testing.expectEqual(@as(?usize, 31), scan.end);
        if (simd.has_shuffle) try std.testing.expectEqual(@as(u8, 6), d.accel.items[1].kind);
    }
}
