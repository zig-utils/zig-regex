//! One-pass capture matcher for "disjoint-boundary atom sequence" patterns.
//!
//! Many capture patterns are a concatenation of atoms — `(\w+)@(\w+)`,
//! `(\d+)-(\d+)`, `([a-z]+)([0-9]+)`, `(foo)(\d+)` — where each variable-length
//! atom's byte set is disjoint from whatever follows it. For those, greedy
//! left-to-right matching is provably correct (no backtracking is ever needed:
//! a `+`/`{m,n}` run stops exactly where the next atom must begin), and capture
//! group boundaries are just the positions between atoms.
//!
//! This engine matches such patterns deterministically with a single byte walk
//! per atom and no NFA thread simulation — fast capture extraction. It is built
//! only when the pattern provably fits the shape (see `build`); everything else
//! returns null and the caller uses the NFA. Output is a `vm.MatchResult`, so it
//! is a drop-in replacement for `vm.matchAt` on eligible patterns.
//!
//! Restrictions (any failure => null => NFA fallback):
//!   - Thompson-eligible only: no backreferences, lookaround.
//!   - No alternation, no anchors (^ $ \b), no case-insensitive.
//!   - Atoms are a single base (literal / char-class / `.`) with an optional
//!     greedy quantifier (`+`, `*`, `?`, `{m,n}`); `{0,0}` is rejected.
//!   - Quantifiers wrap only a base, never a group.
//!   - Every variable-length atom's byte set is disjoint from the next atom's —
//!     this is what makes greedy matching unambiguous even for nullable atoms.

const std = @import("std");
const ast = @import("ast.zig");
const common = @import("common.zig");
const vm = @import("vm.zig");
const simd = @import("literals/simd.zig");

const SegmentAccel = union(enum) {
    table,
    single: u8,
    neg1: u8,
    neg2: [2]u8,
    range: struct { lo: u8, span: u8 },
    shufti: simd.Shufti,

    fn classify(tbl: *const [256]bool) SegmentAccel {
        var n_set: usize = 0;
        var first_in: u8 = 0;
        var last_in: u8 = 0;
        var miss: [2]u8 = .{ 0, 0 };
        var n_miss: usize = 0;
        for (0..256) |b| {
            if (tbl[b]) {
                if (n_set == 0) first_in = @intCast(b);
                last_in = @intCast(b);
                n_set += 1;
            } else {
                if (n_miss < 2) miss[n_miss] = @intCast(b);
                n_miss += 1;
            }
        }
        if (n_set == 1) return .{ .single = first_in };
        if (n_miss == 1) return .{ .neg1 = miss[0] };
        if (n_miss == 2) return .{ .neg2 = miss };
        if (n_set >= 2 and n_set < 256 and @as(usize, last_in) - @as(usize, first_in) + 1 == n_set) {
            return .{ .range = .{ .lo = first_in, .span = last_in - first_in } };
        }
        if (simd.has_shuffle) {
            if (simd.Shufti.build(tbl)) |sh| return .{ .shufti = sh };
        }
        return .table;
    }
};

const Segment = struct {
    table: [256]bool,
    accel: SegmentAccel,
    min: usize,
    max: ?usize, // null = unbounded
    /// True when the atom can match a variable number of bytes (max != min).
    variable: bool,
    /// True when no byte >= 0x80 is in `table` (zero non-ASCII checks needed).
    ascii_only: bool,

    fn scanRaw(self: *const Segment, input: []const u8, start: usize, limit: usize) usize {
        const V = @Vector(16, u8);
        var p = start;
        switch (self.accel) {
            .single => |b| {
                const vb: V = @splat(b);
                while (p + 16 <= limit) : (p += 16) {
                    const miss = @as(V, input[p..][0..16].*) != vb;
                    if (@reduce(.Or, miss)) return p + @ctz(@as(u16, @bitCast(miss)));
                }
                while (p < limit and input[p] == b) : (p += 1) {}
                return p;
            },
            .neg1 => |b| return std.mem.indexOfScalarPos(u8, input[0..limit], start, b) orelse limit,
            .neg2 => |ab| {
                const va: V = @splat(ab[0]);
                const vb: V = @splat(ab[1]);
                while (p + 16 <= limit) : (p += 16) {
                    const c: V = input[p..][0..16].*;
                    const stop = (c == va) | (c == vb);
                    if (@reduce(.Or, stop)) return p + @ctz(@as(u16, @bitCast(stop)));
                }
                while (p < limit and input[p] != ab[0] and input[p] != ab[1]) : (p += 1) {}
                return p;
            },
            .range => |r| {
                const vlo: V = @splat(r.lo);
                const vspan: V = @splat(r.span);
                while (p + 16 <= limit) : (p += 16) {
                    const miss = (@as(V, input[p..][0..16].*) -% vlo) > vspan;
                    if (@reduce(.Or, miss)) return p + @ctz(@as(u16, @bitCast(miss)));
                }
                while (p < limit and (input[p] -% r.lo) <= r.span) : (p += 1) {}
                return p;
            },
            .shufti => |sh| return sh.skipWhile(input, start, limit),
            .table => {
                while (p < limit and self.table[input[p]]) : (p += 1) {}
                return p;
            },
        }
    }

    fn scan(self: *const Segment, input: []const u8, start: usize, bytes_mode: bool) error{OnePassNonAscii}!usize {
        const mx = self.max orelse std.math.maxInt(usize);
        const limit = start + @min(input.len - start, mx);
        if (self.ascii_only or bytes_mode) return self.scanRaw(input, start, limit);

        // Non-bytes mode with a segment that can match >= 0x80 (e.g. `.` or `[^"]+`):
        // check both stop-condition and non-ASCII bit in SIMD per 16B chunk.
        const V = @Vector(16, u8);
        const hi_bit: V = @splat(0x80);
        const zero: V = @splat(0);
        var p = start;
        switch (self.accel) {
            .neg1 => |b| {
                const vb: V = @splat(b);
                while (p + 16 <= limit) : (p += 16) {
                    const c: V = input[p..][0..16].*;
                    const stop_m: u16 = @bitCast(c == vb);
                    const hi_m: u16 = @bitCast((c & hi_bit) != zero);
                    if ((stop_m | hi_m) != 0) {
                        if (@ctz(hi_m) < @ctz(stop_m)) return error.OnePassNonAscii;
                        return p + @ctz(stop_m);
                    }
                }
            },
            .neg2 => |ab| {
                const va: V = @splat(ab[0]);
                const vb: V = @splat(ab[1]);
                while (p + 16 <= limit) : (p += 16) {
                    const c: V = input[p..][0..16].*;
                    const stop_m: u16 = @bitCast((c == va) | (c == vb));
                    const hi_m: u16 = @bitCast((c & hi_bit) != zero);
                    if ((stop_m | hi_m) != 0) {
                        if (@ctz(hi_m) < @ctz(stop_m)) return error.OnePassNonAscii;
                        return p + @ctz(stop_m);
                    }
                }
            },
            .shufti => |sh| {
                if (simd.has_shuffle) {
                    while (p + 16 <= limit) : (p += 16) {
                        const c: V = input[p..][0..16].*;
                        const stop_m: u16 = ~sh.matchMask16(c);
                        const hi_m: u16 = @bitCast((c & hi_bit) != zero);
                        if ((stop_m | hi_m) != 0) {
                            if (@ctz(hi_m) < @ctz(stop_m)) return error.OnePassNonAscii;
                            return p + @ctz(stop_m);
                        }
                    }
                }
            },
            else => {},
        }
        while (p < limit and self.table[input[p]]) : (p += 1) {
            if (input[p] >= 0x80) return error.OnePassNonAscii;
        }
        return p;
    }
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    segs: []Segment,
    num_groups: usize,
    bytes_mode: bool,
    /// For group g (0-based): the segment index before which it starts, and the
    /// segment index after which it ends. Both always lie within the sequence,
    /// so a group always participates when the overall match succeeds.
    group_start_before: []usize,
    group_end_after: []usize,

    pub fn deinit(self: *Plan) void {
        self.allocator.free(self.segs);
        self.allocator.free(self.group_start_before);
        self.allocator.free(self.group_end_after);
        self.allocator.destroy(self);
    }

    /// Signals that this plan cannot decide `input`: its segment tables are
    /// per-BYTE, so a segment that consumes a byte outside ASCII would count the
    /// bytes of one multi-byte character as several characters (and could stop
    /// mid-sequence). The caller must fall back to the general engine, which
    /// matches whole code points. Pure-ASCII input — the overwhelmingly common
    /// case — never raises it, so the fast path keeps its cost.
    pub const NonAscii = error.OnePassNonAscii;

    /// Match anchored at `start`, returning the (longest, and only) match or null.
    /// Captures are allocated only after the match succeeds (zero allocations on
    /// failed probes). Returns `error.OnePassNonAscii` if deciding the match would
    /// require consuming a non-ASCII byte outside byte mode; see `NonAscii`.
    pub fn matchAt(self: *const Plan, allocator: std.mem.Allocator, input: []const u8, start: usize) !?vm.MatchResult {
        var stack_bounds: [65]usize = undefined;
        var heap_bounds: ?[]usize = null;
        defer if (heap_bounds) |b| allocator.free(b);
        const bounds: []usize = if (self.segs.len + 1 <= stack_bounds.len)
            stack_bounds[0 .. self.segs.len + 1]
        else blk: {
            heap_bounds = try allocator.alloc(usize, self.segs.len + 1);
            break :blk heap_bounds.?;
        };

        var pos = start;
        bounds[0] = pos;
        for (self.segs, 0..) |*seg, i| {
            const next_pos = try seg.scan(input, pos, self.bytes_mode);
            if (next_pos - pos < seg.min) return null;
            pos = next_pos;
            bounds[i + 1] = pos;
        }

        const caps = try allocator.alloc(vm.Capture, self.num_groups);
        for (0..self.num_groups) |g| {
            const gs = bounds[self.group_start_before[g]];
            const ge = bounds[self.group_end_after[g] + 1];
            caps[g] = .{
                .start = gs,
                .end = ge,
                .text = input[gs..ge],
                .matched = true,
            };
        }
        return vm.MatchResult{ .start = start, .end = pos, .captures = caps };
    }

    /// Match end at `start` without building captures — for count/isMatch.
    pub fn matchEndAt(self: *const Plan, input: []const u8, start: usize) !?usize {
        var pos = start;
        for (self.segs) |*seg| {
            const next_pos = try seg.scan(input, pos, self.bytes_mode);
            if (next_pos - pos < seg.min) return null;
            pos = next_pos;
        }
        return pos;
    }

    /// Next start position to try after a failed `matchAt(scan)`. When the first
    /// atom is unbounded (`+`/`*`), a failure means no start within its current
    /// run can match (every such start consumes the same run — by disjointness
    /// the next atom can't begin inside it — and hits the same later failure), so
    /// skip past the whole run. Otherwise advance by one. Always makes progress.
    pub fn nextScan(self: *const Plan, input: []const u8, scan: usize) usize {
        if (self.segs[0].max == null) {
            const s = self.segs[0].scanRaw(input, scan, input.len);
            if (s > scan) return s;
        }
        return scan + 1;
    }
};

const Builder = struct {
    allocator: std.mem.Allocator,
    flags: common.CompileFlags,
    segs: std.ArrayList(Segment),
    starts: std.ArrayList(usize), // group_start_before, indexed by group-1
    ends: std.ArrayList(usize), // group_end_after, indexed by group-1
    num_groups: usize,

    /// Append the base table for a literal / char-class / any node, or return
    /// false if `node` isn't a base.
    fn baseTable(self: *Builder, node: *ast.Node, table: *[256]bool) bool {
        @memset(table, false);
        switch (node.node_type) {
            .literal => table[node.data.literal] = true,
            .char_class => {
                const cc = node.data.char_class;
                var b: usize = 0;
                while (b < 256) : (b += 1) {
                    if (cc.matches(@intCast(b))) table[b] = true;
                }
            },
            .any => {
                var b: usize = 0;
                while (b < 256) : (b += 1) {
                    if (self.flags.dot_all) {
                        table[b] = true;
                    } else if (self.flags.bytes) {
                        table[b] = b != '\n';
                    } else {
                        table[b] = b != '\n' and b != '\r';
                    }
                }
            },
            else => return false,
        }
        return true;
    }

    fn pushSegment(self: *Builder, table: [256]bool, min: usize, max: ?usize) !void {
        var ascii_only = true;
        for (128..256) |b| {
            if (table[b]) {
                ascii_only = false;
                break;
            }
        }
        try self.segs.append(self.allocator, .{
            .table = table,
            .accel = SegmentAccel.classify(&table),
            .min = min,
            .max = max,
            .variable = (max == null) or (max.? != min),
            .ascii_only = ascii_only,
        });
    }

    /// Flatten `node` into segments + capture markers. Returns false if the node
    /// is not part of the supported shape.
    ///
    /// A sequence nests once per element, so its right spine (and a
    /// non-capturing group's child) is walked in a loop rather than by
    /// recursion: a long flat pattern overflowed the stack here (#48).
    fn flatten(self: *Builder, root: *ast.Node) !bool {
        var table: [256]bool = undefined;
        var node = root;
        while (true) switch (node.node_type) {
            .literal, .char_class, .any => {
                _ = self.baseTable(node, &table);
                try self.pushSegment(table, 1, 1);
                return true;
            },
            .plus => {
                if (!node.data.plus.greedy) return false;
                if (!self.baseTable(node.data.plus.child, &table)) return false;
                try self.pushSegment(table, 1, null);
                return true;
            },
            .star => {
                if (!node.data.star.greedy) return false;
                if (!self.baseTable(node.data.star.child, &table)) return false;
                try self.pushSegment(table, 0, null);
                return true;
            },
            .optional => {
                if (!node.data.optional.greedy) return false;
                if (!self.baseTable(node.data.optional.child, &table)) return false;
                try self.pushSegment(table, 0, 1);
                return true;
            },
            .repeat => {
                const r = node.data.repeat;
                if (!r.greedy) return false;
                if (r.bounds.max) |mx| {
                    if (mx == 0) return false; // {0,0} matches nothing useful
                }
                if (!self.baseTable(r.child, &table)) return false;
                try self.pushSegment(table, r.bounds.min, r.bounds.max);
                return true;
            },
            .concat => {
                if (!try self.flatten(node.data.concat.left)) return false;
                node = node.data.concat.right;
            },
            .group => {
                const grp = node.data.group;
                if (grp.mod != null) return false; // inline-flag group
                if (grp.capture_index) |idx| {
                    // 1-based capture index -> 0-based group slot.
                    if (idx == 0 or idx > self.num_groups) return false;
                    self.starts.items[idx - 1] = self.segs.items.len;
                    if (!try self.flatten(grp.child)) return false;
                    self.ends.items[idx - 1] = self.segs.items.len - 1;
                    return true;
                }
                node = grp.child;
            },
            else => return false, // alternation, anchor, backref, lookaround, ...
        };
    }
};

/// Build a one-pass plan for `root`, or null if the pattern isn't eligible.
/// `num_groups` is the capture count.
pub fn build(allocator: std.mem.Allocator, root: *ast.Node, num_groups: usize, flags: common.CompileFlags) !?*Plan {
    if (flags.case_insensitive) return null;
    if (flags.unicode or flags.unicode_sets) return null;
    if (num_groups == 0) return null; // capture-free patterns use the DFA path

    var b = Builder{
        .allocator = allocator,
        .flags = flags,
        .segs = .empty,
        .starts = .empty,
        .ends = .empty,
        .num_groups = num_groups,
    };
    defer b.segs.deinit(allocator);
    defer b.starts.deinit(allocator);
    defer b.ends.deinit(allocator);

    // Sentinel-fill marker arrays; every group must get assigned during flatten.
    try b.starts.appendNTimes(allocator, std.math.maxInt(usize), num_groups);
    try b.ends.appendNTimes(allocator, std.math.maxInt(usize), num_groups);

    if (!(try b.flatten(root))) return null;
    if (b.segs.items.len == 0) return null;

    // Every group must have been assigned a start and end within the sequence.
    for (b.starts.items) |s| {
        if (s == std.math.maxInt(usize)) return null;
    }
    for (b.ends.items) |e| {
        if (e == std.math.maxInt(usize)) return null;
    }

    // Disjoint-boundary check: a variable-length atom's byte set must be disjoint
    // from every reachable following atom (FIRST(segs[i+1..]), stopping after the
    // first non-nullable segment), so greedy matching never has to give bytes back.
    for (b.segs.items, 0..) |seg, i| {
        if (!seg.variable) continue;
        var j = i + 1;
        while (j < b.segs.items.len) : (j += 1) {
            const next = b.segs.items[j];
            var byte: usize = 0;
            while (byte < 256) : (byte += 1) {
                if (seg.table[byte] and next.table[byte]) return null; // overlap -> ambiguous
            }
            if (next.min > 0) break;
        }
    }

    const plan = try allocator.create(Plan);
    errdefer allocator.destroy(plan);
    plan.* = .{
        .allocator = allocator,
        .segs = try b.segs.toOwnedSlice(allocator),
        .num_groups = num_groups,
        .bytes_mode = flags.bytes,
        .group_start_before = try b.starts.toOwnedSlice(allocator),
        .group_end_after = try b.ends.toOwnedSlice(allocator),
    };
    return plan;
}

const parser = @import("parser.zig");
const compiler = @import("compiler.zig");

fn capEq(a: ?vm.MatchResult, b: ?vm.MatchResult) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    const x = a.?;
    const y = b.?;
    if (x.start != y.start or x.end != y.end) return false;
    if (x.captures.len != y.captures.len) return false;
    for (x.captures, y.captures) |cx, cy| {
        if (cx.matched != cy.matched) return false;
        if (cx.matched and (cx.start != cy.start or cx.end != cy.end)) return false;
    }
    return true;
}

// The one-pass plan must agree with the NFA (vm.matchAt) on the match bounds and
// every capture group, at every start position, for eligible patterns. This is
// the safety net: if the plan or its eligibility is ever wrong, this fails.
test "onepass: differential vs NFA across patterns/inputs/positions" {
    const allocator = std.testing.allocator;
    const patterns = [_][]const u8{
        "(\\w+)@(\\w+)", "(\\d+)-(\\d+)",   "([a-z]+)([0-9]+)",
        "(foo)([0-9]+)", "(a+)(b+)",        "(\\w+):(\\d+)",
        "x(\\d+)y",      "([A-Z])([a-z]+)", "(\\d{2,4})-(\\d+)",
        "(ab+)(c)",      "(\\d+)\\.(\\d+)",
        // nullable atoms (still disjoint-bounded)
        "(\\w*)@(\\w*)",
        "(\\d*)-(\\d+)", "(a?)(b+)",        "(x*)(y*)",
        "(\\w*)",        "(-?)(\\d+)",
    };
    const inputs = [_][]const u8{
        "",                 "a",             "ab12",
        "foo@bar baz@qux",  "12-34 5-6 78-", "aaabbb ab x",
        "Hello World abC1", "v1.2.33 9.9",   "x123y x4 xy y9y",
        "a1b2c3 word 99",   "::: 1:2 ab:cd", "ab12c abbc abc",
    };
    var tested: usize = 0;
    for (patterns) |pat| {
        var p = try parser.Parser.init(allocator, pat);
        var tree = try p.parse();
        defer tree.deinit();

        const plan = (try build(allocator, tree.root, tree.capture_count, .{})) orelse continue;
        defer plan.deinit();

        var comp = compiler.Compiler.init(allocator);
        defer comp.deinit();
        const nfa = try comp.compile(&tree);
        var v = vm.VM.init(allocator, nfa, tree.capture_count, .{});
        defer v.deinit();

        for (inputs) |inp| {
            var s: usize = 0;
            while (s <= inp.len) : (s += 1) {
                var pr = try plan.matchAt(allocator, inp, s);
                defer if (pr) |*r| r.deinit(allocator);
                var nr = try v.matchAt(inp, s);
                defer if (nr) |*r| r.deinit(allocator);
                if (!capEq(pr, nr)) {
                    std.debug.print("MISMATCH pat={s} input={s} pos={d}\n", .{ pat, inp, s });
                    return error.OnePassMismatch;
                }
                tested += 1;
            }
        }
    }
    try std.testing.expect(tested > 0);
}

test "onepass: rejects overlap across nullable intermediate segments" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "(a+)(b?)(a)",
        "(\\w+)(@?)(\\w+)",
        "(a+)(b*)(c?)(a)",
    }) |pat| {
        var p = try parser.Parser.init(allocator, pat);
        var tree = try p.parse();
        defer tree.deinit();
        const plan = try build(allocator, tree.root, tree.capture_count, .{});
        try std.testing.expect(plan == null);
    }
}

test "onepass: dot excludes CR in default mode and allows CR in bytes/dot_all mode" {
    const allocator = std.testing.allocator;
    const pat = "(.+)(\\n)";
    var p = try parser.Parser.init(allocator, pat);
    var tree = try p.parse();
    defer tree.deinit();

    // Default (non-bytes) mode: `.` must not match '\r'.
    const plan_default = (try build(allocator, tree.root, tree.capture_count, .{})) orelse return error.TestExpectedPlan;
    defer plan_default.deinit();
    var r0 = try plan_default.matchAt(allocator, "foo\rbar\n", 0);
    defer if (r0) |*r| r.deinit(allocator);
    try std.testing.expect(r0 == null);
    var r4 = (try plan_default.matchAt(allocator, "foo\rbar\n", 4)) orelse return error.TestExpectedMatch;
    defer r4.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4), r4.start);
    try std.testing.expectEqual(@as(usize, 8), r4.end);
    try std.testing.expectEqualStrings("bar", r4.captures[0].text);

    // Bytes mode: `.` matches '\r'.
    const plan_bytes = (try build(allocator, tree.root, tree.capture_count, .{ .bytes = true })) orelse return error.TestExpectedPlan;
    defer plan_bytes.deinit();
    var rb = (try plan_bytes.matchAt(allocator, "foo\rbar\n", 0)) orelse return error.TestExpectedMatch;
    defer rb.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), rb.start);
    try std.testing.expectEqual(@as(usize, 8), rb.end);
    try std.testing.expectEqualStrings("foo\rbar", rb.captures[0].text);
}
