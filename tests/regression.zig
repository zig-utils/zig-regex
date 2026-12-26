const std = @import("std");
const builtin = @import("builtin");
const Regex = @import("regex").Regex;
const RegexError = @import("regex").RegexError;

// =============================================================================
// Regression tests for specific fixes applied to the codebase
// =============================================================================

// --- $0 replacement (full match) ---

test "regression: $0 replacement expands to full match" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\d+");
    defer regex.deinit();

    const result = try regex.replace(allocator, "abc 123 def", "[$0]");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("abc [123] def", result);
}

test "regression: $0 replacement with captures" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "(\\w+)@(\\w+)");
    defer regex.deinit();

    const result = try regex.replace(allocator, "email: user@host ok", "match=$0,user=$1,host=$2");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("email: match=user@host,user=user,host=host ok", result);
}

test "regression: $0 in replaceAll" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\w+");
    defer regex.deinit();

    const result = try regex.replaceAll(allocator, "a b c", "[$0]");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("[a] [b] [c]", result);
}

// --- Case-insensitive backreference ---

test "regression: case-insensitive backreference" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "(\\w+) \\1", .{ .case_insensitive = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("hello HELLO"));
    try std.testing.expect(try regex.isMatch("ABC abc"));
    try std.testing.expect(try regex.isMatch("Test Test"));
}

test "regression: case-sensitive backreference rejects case mismatch" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "(\\w+) \\1");
    defer regex.deinit();

    try std.testing.expect(!try regex.isMatch("hello HELLO"));
    try std.testing.expect(try regex.isMatch("hello hello"));
}

test "regression: unmatched named backreference matches empty" {
    // ECMAScript: each iteration resets the groups, so `c` leaves both unset.
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "(?:(?:(?<x>a)|(?<x>b)|c)\\k<x>){2}", .{ .ecmascript = true });
    defer regex.deinit();

    var match = (try regex.find("aac")).?;
    defer match.deinit(allocator);
    try std.testing.expectEqualStrings("aac", match.slice);
    try std.testing.expect(regex.getNamedCapture(&match, "x") == null);
}

test "regression: ambiguous adjacent quantified captures use ECMAScript partition" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "(b+)(b*)");
    defer regex.deinit();

    if (try regex.find("abbbbbbbc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);

        try std.testing.expectEqualStrings("bbbbbbb", match.slice);
        try std.testing.expectEqual(@as(usize, 2), match.captures.len);
        try std.testing.expectEqualStrings("bbbbbbb", match.captures[0]);
        try std.testing.expectEqualStrings("", match.captures[1]);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expect(match.captures_present[1]);
    } else {
        return error.TestExpectedMatch;
    }

    var suffix_regex = try Regex.compile(allocator, "(b+)(b*)c");
    defer suffix_regex.deinit();

    if (try suffix_regex.find("abbbbbbbc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);

        try std.testing.expectEqualStrings("bbbbbbbc", match.slice);
        try std.testing.expectEqualStrings("bbbbbbb", match.captures[0]);
        try std.testing.expectEqualStrings("", match.captures[1]);
    } else {
        return error.TestExpectedMatch;
    }
}

test "regression: nullable quantified iteration can continue with progress" {
    const allocator = std.testing.allocator;

    // ECMAScript rejects the empty second iteration and makes `b??` consume.
    var regex = try Regex.compileWithFlags(allocator, "(a?b??)*", .{ .ecmascript = true });
    defer regex.deinit();

    if (try regex.find("ab")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);

        try std.testing.expectEqualStrings("ab", match.slice);
    } else {
        return error.TestExpectedMatch;
    }

    // PCRE takes the empty second iteration and stops there, as PCRE2 does.
    var pcre = try Regex.compile(allocator, "(a?b??)*");
    defer pcre.deinit();
    if (try pcre.find("ab")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("a", match.slice);
        try std.testing.expectEqualStrings("", match.captures[0]);
    } else return error.TestExpectedMatch;
}

test "regression: required zero-width quantified lookahead preserves captures" {
    const allocator = std.testing.allocator;

    var required = try Regex.compile(allocator, "(?:(?=(abc))){1,1}a");
    defer required.deinit();
    if (try required.find("abc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("a", match.slice);
        try std.testing.expectEqualStrings("abc", match.captures[0]);
        try std.testing.expect(match.captures_present[0]);
    } else {
        return error.TestExpectedMatch;
    }

    // ECMAScript rejects the optional's empty iteration; PCRE takes it,
    // lookahead captures and all, as PCRE2 does.
    var optional = try Regex.compileWithFlags(allocator, "(?:(?=(abc)))?a", .{ .ecmascript = true });
    defer optional.deinit();
    if (try optional.find("abc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("a", match.slice);
        try std.testing.expect(!match.captures_present[0]);
    } else {
        return error.TestExpectedMatch;
    }
    var pcre = try Regex.compile(allocator, "(?:(?=(abc)))?a");
    defer pcre.deinit();
    if (try pcre.find("abc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("a", match.slice);
        try std.testing.expectEqualStrings("abc", match.captures[0]);
    } else return error.TestExpectedMatch;
}

// --- min > max quantifier rejection ---

test "regression: {10,5} is rejected as invalid" {
    const allocator = std.testing.allocator;
    const result = Regex.compile(allocator, "a{10,5}");
    try std.testing.expectError(RegexError.InvalidQuantifier, result);
}

test "regression: {5,3} is rejected" {
    const allocator = std.testing.allocator;
    const result = Regex.compile(allocator, "x{5,3}");
    try std.testing.expectError(RegexError.InvalidQuantifier, result);
}

test "regression: {3,3} is accepted (min == max)" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "a{3,3}");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("aaa"));
    try std.testing.expect(!try regex.isMatch("aa"));
}

test "regression: max-safe quantifier counts compile and fail short inputs" {
    const allocator = std.testing.allocator;

    var exact = try Regex.compile(allocator, "b{9007199254740991}");
    defer exact.deinit();
    try std.testing.expect(!try exact.isMatch(""));

    var unbounded = try Regex.compile(allocator, "b{9007199254740991,}?");
    defer unbounded.deinit();
    try std.testing.expect(!try unbounded.isMatch("a"));

    var bounded = try Regex.compile(allocator, "b{9007199254740991,9007199254740991}");
    defer bounded.deinit();
    try std.testing.expect(!try bounded.isMatch("b"));
}

// --- {0,n} quantifier correctness ---

test "regression: {0,3} matches 0 to 3 occurrences" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^a{0,3}$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch(""));
    try std.testing.expect(try regex.isMatch("a"));
    try std.testing.expect(try regex.isMatch("aa"));
    try std.testing.expect(try regex.isMatch("aaa"));
    try std.testing.expect(!try regex.isMatch("aaaa"));
}

test "regression: {0,1} is equivalent to ?" {
    const allocator = std.testing.allocator;
    var regex1 = try Regex.compile(allocator, "^ab{0,1}c$");
    defer regex1.deinit();
    var regex2 = try Regex.compile(allocator, "^ab?c$");
    defer regex2.deinit();

    const inputs = [_][]const u8{ "ac", "abc", "abbc", "" };
    for (inputs) |input| {
        try std.testing.expectEqual(try regex1.isMatch(input), try regex2.isMatch(input));
    }
}

test "regression: {0,0} matches empty only" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^a{0,0}b$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("b"));
    try std.testing.expect(!try regex.isMatch("ab"));
}

// --- Prefix optimization searches all positions ---

test "regression: prefix optimization finds match after false prefix start" {
    const allocator = std.testing.allocator;
    // Pattern with prefix "ab" - but first "ab" at position 0 doesn't complete the full match
    var regex = try Regex.compile(allocator, "abc\\d+");
    defer regex.deinit();

    // "ab" appears at position 0, but "abc" + digits is only at position 5
    if (try regex.find("ab   abc123 end")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("abc123", match.slice);
    } else {
        return error.TestExpectedMatch;
    }
}

// --- Step counter reset per position ---

test "regression: backtrack step counter resets between positions" {
    const allocator = std.testing.allocator;
    // This pattern uses backtracking via backreference.
    var regex = try Regex.compile(allocator, "(\\w+) \\1");
    defer regex.deinit();

    // Verify basic backreference works
    try std.testing.expect(try regex.isMatch("hello hello"));

    // Match appears after some non-matching prefix
    if (try regex.find("abc def hello hello xyz")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("hello hello", match.slice);
    } else {
        return error.TestExpectedMatch;
    }
}

test "regression: backreference backtracks captured quantifier" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^(a+)\\1*,\\1+$");
    defer regex.deinit();

    const match = try regex.find("aaaaaaaaaa,aaaaaaaaaaaaaaa") orelse return error.TestExpectedMatch;
    var mut_match = match;
    defer mut_match.deinit(allocator);

    try std.testing.expectEqualStrings("aaaaaaaaaa,aaaaaaaaaaaaaaa", match.slice);
    try std.testing.expectEqual(@as(usize, 1), match.captures.len);
    try std.testing.expectEqualStrings("aaaaa", match.captures[0]);
}

// --- deinit safety ---

test "regression: deinit on regex that was never used" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "test");
    regex.deinit();
    // Should not crash - just testing that deinit works without any find/match calls
}

test "regression: double pattern compile and deinit" {
    const allocator = std.testing.allocator;
    {
        var regex = try Regex.compile(allocator, "abc");
        defer regex.deinit();
        try std.testing.expect(try regex.isMatch("abc"));
    }
    {
        var regex = try Regex.compile(allocator, "def");
        defer regex.deinit();
        try std.testing.expect(try regex.isMatch("def"));
    }
}

// --- findAll quadratic blowup (issue: "findAll is O(n^2), not linear") ---
//
// Before the fix, matchAt kept iterating to input.len after all threads died,
// and findAll restarted matchAt per match, so a scan with m matches over n
// bytes cost ~O(n*m). The guard below doubles the input and checks the time
// ratio: a linear scan stays near ~2x, the pre-fix quadratic path was ~4x and
// growing. A ratio (not an absolute bound) keeps this independent of build
// mode (Debug vs ReleaseFast) and machine speed.

fn monotonicNs() u64 {
    const clk: std.c.clockid_t = switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => .UPTIME_RAW,
        else => .MONOTONIC,
    };
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(clk, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

const FindAllScan = struct { ns: u64, count: usize, first_start: usize, last_end: usize };

fn timeFindAll(allocator: std.mem.Allocator, regex: *const Regex, n: usize) !FindAllScan {
    const buf = try allocator.alloc(u8, n);
    defer allocator.free(buf);
    @memset(buf, '.');
    var i: usize = 0;
    while (i + 8 <= n) : (i += 64) @memcpy(buf[i .. i + 8], "Sherlock");

    // Warm up (allocator caches, code paths), then take the min of a few runs
    // to suppress scheduler noise without depending on absolute timing.
    {
        const warm = try regex.findAll(allocator, buf);
        for (warm) |*m| {
            var mm = m.*;
            mm.deinit(allocator);
        }
        allocator.free(warm);
    }

    var best: u64 = std.math.maxInt(u64);
    var count: usize = 0;
    var first_start: usize = 0;
    var last_end: usize = 0;
    var rep: usize = 0;
    while (rep < 3) : (rep += 1) {
        const t0 = monotonicNs();
        const matches = try regex.findAll(allocator, buf);
        const dt = monotonicNs() - t0;
        count = matches.len;
        if (matches.len > 0) {
            first_start = matches[0].start;
            last_end = matches[matches.len - 1].end;
        }
        for (matches) |*m| {
            var mm = m.*;
            mm.deinit(allocator);
        }
        allocator.free(matches);
        if (dt < best) best = dt;
    }
    return .{ .ns = best, .count = count, .first_start = first_start, .last_end = last_end };
}

test "regression: findAll scales linearly (no O(n^2) blowup)" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "Sherlock");
    defer regex.deinit();

    const n1: usize = 16 * 1024;
    const n2: usize = 32 * 1024; // exactly 2x

    const r1 = try timeFindAll(allocator, &regex, n1);
    const r2 = try timeFindAll(allocator, &regex, n2);

    // Correctness: a "Sherlock" every 64 bytes, found at the right places.
    try std.testing.expectEqual(n1 / 64, r1.count);
    try std.testing.expectEqual(n2 / 64, r2.count);
    try std.testing.expectEqual(@as(usize, 0), r2.first_start);
    try std.testing.expectEqual(((n2 - 8) / 64) * 64 + 8, r2.last_end);

    // Linearity guard: doubling input must not more-than-triple the time.
    // Linear ≈ 2x; the pre-fix quadratic path was ≈ 4x (and worsening).
    try std.testing.expect(r1.ns > 0);
    try std.testing.expect(r2.ns * 10 < r1.ns * 30); // r2/r1 < 3.0
}

test "regression: anchored repeated class matches large UTF-8 input quickly" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "^\\D+$");
    defer regex.deinit();

    var buf = try std.ArrayList(u8).initCapacity(allocator, 64 * 1024);
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < 16 * 1024) : (i += 1) try buf.appendSlice(allocator, "é");

    try std.testing.expect(try regex.isMatch(buf.items));
    try std.testing.expect((try regex.find(buf.items)) != null);

    try buf.append(allocator, '5');
    try std.testing.expect(!try regex.isMatch(buf.items));
    try std.testing.expect((try regex.find(buf.items)) == null);
}

test "regression: anchored repeated Unicode property scans large UTF-8 input quickly" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compileWithFlags(allocator, "^\\p{Script_Extensions=Han}+$", .{ .unicode = true });
    defer regex.deinit();

    var buf = try std.ArrayList(u8).initCapacity(allocator, 64 * 1024);
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < 16 * 1024) : (i += 1) try buf.appendSlice(allocator, "一");

    try std.testing.expect(try regex.isMatch(buf.items));
    const m = (try regex.find(buf.items)).?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqual(buf.items.len, m.end);

    try buf.append(allocator, 'a');
    try std.testing.expect(!try regex.isMatch(buf.items));
    try std.testing.expect((try regex.find(buf.items)) == null);
}

fn appendScalarUtf8(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, cp: u21) !void {
    var tmp: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(cp, &tmp);
    try buf.appendSlice(allocator, tmp[0..len]);
}

fn isCypriotScriptExtensionTestPoint(cp: u21) bool {
    return (cp >= 0x010100 and cp <= 0x010102) or
        (cp >= 0x010107 and cp <= 0x010133) or
        (cp >= 0x010137 and cp <= 0x01013F) or
        (cp >= 0x010800 and cp <= 0x010805) or
        cp == 0x010808 or
        (cp >= 0x01080A and cp <= 0x010835) or
        (cp >= 0x010837 and cp <= 0x010838) or
        cp == 0x01083C or
        cp == 0x01083F;
}

test "regression: Script_Extensions complement scans generated Cypriot gaps quickly" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compileWithFlags(allocator, "^\\P{Script_Extensions=Cypriot}+$", .{ .unicode = true });
    defer regex.deinit();

    var buf = try std.ArrayList(u8).initCapacity(allocator, 512 * 1024);
    defer buf.deinit(allocator);

    var cp: u21 = 0;
    while (cp <= 0x020000) : (cp += 1) {
        if (cp >= 0x00D800 and cp <= 0x00DFFF) continue;
        if (isCypriotScriptExtensionTestPoint(cp)) continue;
        try appendScalarUtf8(&buf, allocator, cp);
    }

    try std.testing.expect(try regex.isMatch(buf.items));
    try appendScalarUtf8(&buf, allocator, 0x010100);
    try std.testing.expect(!try regex.isMatch(buf.items));
}

// --- `\s` shorthand lowered to the byte engine (issue #10) ---
//
// `\s`/`\S` are code-point class sets (ECMAScript whitespace spans Unicode, not
// just ASCII), so they used to force the whole pattern onto the backtracking
// engine. A pattern such as `\w+\s+\w+` therefore fell off the lazy-DFA fast
// path and ran ~10-30x slower the instant a `\s` appeared. They now lower to a
// UTF-8 byte automaton; these guard correctness (incl. multi-byte whitespace)
// and that the pattern stays on the fast engine.

test "regression: `\\w+\\s+\\w+` matches like the reference engine" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\w+\\s+\\w+");
    defer regex.deinit();

    const matches = try regex.findAll(allocator, "foo bar  baz\tqux");
    defer {
        for (matches) |*m| {
            var mm = m.*;
            mm.deinit(allocator);
        }
        allocator.free(matches);
    }
    // Greedy `\s+` joins each adjacent word pair: "foo bar", "baz\tqux".
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expectEqualStrings("foo bar", matches[0].slice);
    try std.testing.expectEqualStrings("baz\tqux", matches[1].slice);
}

test "regression: `\\s` matches multi-byte Unicode whitespace" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "a\\sb");
    defer regex.deinit();

    // U+00A0 NBSP (C2 A0), U+2003 EM SPACE (E2 80 83), U+3000 (E3 80 80).
    try std.testing.expect(try regex.isMatch("a\u{00A0}b"));
    try std.testing.expect(try regex.isMatch("a\u{2003}b"));
    try std.testing.expect(try regex.isMatch("a\u{3000}b"));
    try std.testing.expect(try regex.isMatch("a b"));
    try std.testing.expect(!try regex.isMatch("axb"));
    // A bare continuation byte must not be mistaken for whitespace.
    try std.testing.expect(!try regex.isMatch("a\xa0b"));
}

test "regression: bracket `\\s` uses ECMAScript whitespace" {
    const allocator = std.testing.allocator;
    var ws = try Regex.compile(allocator, "^[\\s]+$");
    defer ws.deinit();
    var not_ws = try Regex.compile(allocator, "^[^\\s]+$");
    defer not_ws.deinit();
    var non_ws = try Regex.compile(allocator, "^[\\S]+$");
    defer non_ws.deinit();

    try std.testing.expect(try ws.isMatch("\u{FEFF}"));
    try std.testing.expect(!try not_ws.isMatch("\u{FEFF}"));
    try std.testing.expect(!try non_ws.isMatch("\u{FEFF}"));
}

test "regression: `\\S` excludes whitespace, includes non-ASCII" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\S+");
    defer regex.deinit();

    const m = (try regex.find("  café  ")).?;
    try std.testing.expectEqualStrings("café", m.slice);
}

test "regression: leading optional `\\s*` keeps the prefilter sound" {
    const allocator = std.testing.allocator;
    // `\s*,\s*` can begin with whitespace OR the comma; the first-byte prefilter
    // must include both, or the leftmost match (the space) is skipped.
    var regex = try Regex.compile(allocator, "\\s*,\\s*");
    defer regex.deinit();

    const parts = try regex.split(allocator, "a , b , c");
    defer allocator.free(parts);
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("a", parts[0]);
    try std.testing.expectEqualStrings("b", parts[1]);
    try std.testing.expectEqualStrings("c", parts[2]);
}

test "regression: `\\w+\\s+\\w+` stays on the byte engine (not the backtracker)" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\w+\\s+\\w+");
    defer regex.deinit();

    // The whole point of the `\s` lowering: this must run on the Thompson/DFA
    // byte engine, not collapse onto the O(n*m) backtracker the moment a `\s`
    // appears. Asserting the engine is a stable structural invariant (no flaky
    // wall-clock ratio), and a large dense input confirms it stays linear.
    try std.testing.expect(regex.engine_type == .thompson_nfa);

    var list = try std.ArrayList(u8).initCapacity(allocator, 120_000);
    defer list.deinit(allocator);
    var i: usize = 0;
    while (i < 40_000) : (i += 1) {
        if (i != 0) try list.append(allocator, ' ');
        try list.appendSlice(allocator, "wd");
    }
    try std.testing.expectEqual(@as(usize, 20_000), try regex.count(list.items));
}

test "regression: prefilter hints are exposed to callers (issue #10)" {
    const allocator = std.testing.allocator;

    {
        var re = try Regex.compile(allocator, "Sherlock Holmes");
        defer re.deinit();
        try std.testing.expectEqualStrings("Sherlock Holmes", re.literalPrefix().?);
        try std.testing.expectEqualStrings("Sherlock Holmes", re.requiredLiteral().?);
        try std.testing.expectEqual(@as(?u8, 'S'), re.firstByte());
    }
    {
        // `foo\d+` has a required literal but no single first byte set beyond 'f'.
        var re = try Regex.compile(allocator, "foo\\d+");
        defer re.deinit();
        try std.testing.expectEqualStrings("foo", re.requiredLiteral().?);
        const fb = re.firstBytes().?;
        try std.testing.expect(fb['f']);
        try std.testing.expect(!fb['g']);
    }
}

// --- `.` lowered to a UTF-8 code-point automaton (off the backtracker) ---
//
// `.` matches one code point excluding line terminators (`\n \r    `),
// and excludes astral code points unless the `u` flag is set. It used to force
// the whole pattern onto the backtracking engine; it now lowers to a UTF-8 byte
// automaton (compiler.compileAny), so `//.*`, `a.c`, `.*` run on the fast DFA.
// These guard the boundary semantics so the speedup can't silently change them.

test "regression: `.` excludes line terminators, matches everything else" {
    const allocator = std.testing.allocator;
    var re = try Regex.compile(allocator, "a.b");
    defer re.deinit();

    try std.testing.expect(try re.isMatch("axb"));
    try std.testing.expect(try re.isMatch("a b"));
    try std.testing.expect(try re.isMatch("a\tb"));
    try std.testing.expect(try re.isMatch("a\u{00E9}b")); // é (one code point)
    try std.testing.expect(!try re.isMatch("a\nb"));
    try std.testing.expect(!try re.isMatch("a\rb"));
    try std.testing.expect(!try re.isMatch("a\u{2028}b")); // LINE SEPARATOR
}

test "regression: `.*` stops at a newline; dot_all crosses it" {
    const allocator = std.testing.allocator;

    var normal = try Regex.compile(allocator, "a.*");
    defer normal.deinit();
    const m1 = (try normal.find("axy\nz")).?;
    try std.testing.expectEqualStrings("axy", m1.slice);

    var dotall = try Regex.compileWithFlags(allocator, "a.*", .{ .dot_all = true });
    defer dotall.deinit();
    const m2 = (try dotall.find("axy\nz")).?;
    try std.testing.expectEqualStrings("axy\nz", m2.slice);
}

test "regression: `//.*` stays on the byte engine (not the backtracker)" {
    const allocator = std.testing.allocator;
    var re = try Regex.compile(allocator, "//.*");
    defer re.deinit();

    // `.` used to force the backtracking engine (the 44x-slower case in issue
    // #10); it now lowers to a byte automaton. Assert the engine (a stable
    // structural invariant, not a flaky timing ratio); a large input confirms
    // it counts correctly and finishes quickly on the linear path.
    try std.testing.expect(re.engine_type == .thompson_nfa);

    var list = try std.ArrayList(u8).initCapacity(allocator, 800_000);
    defer list.deinit(allocator);
    var i: usize = 0;
    while (i < 40_000) : (i += 1) try list.appendSlice(allocator, "x = 1; // note here\n");
    try std.testing.expectEqual(@as(usize, 40_000), try re.count(list.items));
}

test "regression: literal alternation keeps source order under ECMAScript only" {
    const allocator = std.testing.allocator;

    // ECMAScript alternation is ordered: the first alternative that matches.
    var short_first = try Regex.compileWithFlags(allocator, "a|ab", .{ .ecmascript = true });
    defer short_first.deinit();
    var short_match = (try short_first.find("abc")).?;
    defer short_match.deinit(allocator);
    try std.testing.expectEqualStrings("a", short_match.slice);

    // Elsewhere the Thompson engines' leftmost-longest rule holds whichever
    // alternative comes first (#50).
    for ([_][]const u8{ "a|ab", "ab|a" }) |pattern| {
        var re = try Regex.compile(allocator, pattern);
        defer re.deinit();
        var m = (try re.find("abc")).?;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("ab", m.slice);
    }
}

// --- `\bfn\b`-style bounded-literal fast path ---
//
// A fixed literal wrapped only in zero-width assertions (`\b`, `^`, `$`, `\A`,
// `\z`, `\B`) is the whole match, so it's found with a SIMD literal scan plus an
// inline assertion check instead of running the NFA at every candidate byte
// (`\bfn\b` was ~14x slower than ripgrep's engine). These lock the boundary
// semantics, which must stay identical to the NFA's anchor evaluation.

test "regression: `\\bfn\\b` matches only whole words" {
    const allocator = std.testing.allocator;
    var re = try Regex.compile(allocator, "\\bfn\\b");
    defer re.deinit();

    try std.testing.expectEqual(@as(usize, 2), try re.count("fn fnx xfn fn end"));
    try std.testing.expect(try re.isMatch("a fn b"));
    try std.testing.expect(!try re.isMatch("fnfn"));
    try std.testing.expect(!try re.isMatch("define"));
    const m = (try re.find("  fn  ")).?;
    try std.testing.expectEqual(@as(usize, 2), m.start);
    try std.testing.expectEqualStrings("fn", m.slice);
}

test "regression: bounded-literal half boundaries and `\\B`" {
    const allocator = std.testing.allocator;

    var pre = try Regex.compile(allocator, "\\bcat");
    defer pre.deinit();
    try std.testing.expectEqual(@as(usize, 2), try pre.count("cat scatter category")); // cat, cat(egory)

    var post = try Regex.compile(allocator, "cat\\b");
    defer post.deinit();
    try std.testing.expectEqual(@as(usize, 2), try post.count("cat bobcat dog")); // cat, (bob)cat

    var nb = try Regex.compile(allocator, "\\Bcat");
    defer nb.deinit();
    try std.testing.expectEqual(@as(usize, 1), try nb.count("cat bobcat")); // only (bob)cat
}

test "regression: bounded literal honors anchors and multiline" {
    const allocator = std.testing.allocator;

    var anchored = try Regex.compile(allocator, "^fn$");
    defer anchored.deinit();
    try std.testing.expect(try anchored.isMatch("fn"));
    try std.testing.expect(!try anchored.isMatch("fn\n")); // non-multiline `$` = end of text
    try std.testing.expect(!try anchored.isMatch(" fn"));

    var ml = try Regex.compileWithFlags(allocator, "^fn$", .{ .multiline = true });
    defer ml.deinit();
    try std.testing.expectEqual(@as(usize, 2), try ml.count("fn\nx\nfn"));
}

test "regression: optional capture participates before overlapping greedy capture" {
    const allocator = std.testing.allocator;

    var anchored = try Regex.compile(allocator, "^(A)?(A.*)$");
    defer anchored.deinit();
    if (try anchored.find("AAA")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("AAA", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("A", match.captures[0]);
        try std.testing.expectEqualStrings("AA", match.captures[1]);
    } else {
        return error.TestExpectedMatch;
    }

    var unanchored = try Regex.compile(allocator, "(A)?(A.*)");
    defer unanchored.deinit();
    if (try unanchored.find("zxcasd;fl\\  ^AAaaAAaaaf;lrlrzs")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 13), match.start);
        try std.testing.expectEqualStrings("AAaaAAaaaf;lrlrzs", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("A", match.captures[0]);
        try std.testing.expectEqualStrings("AaaAAaaaf;lrlrzs", match.captures[1]);
    } else {
        return error.TestExpectedMatch;
    }
}

test "regression: repeated capture can backtrack before trailing class" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "^([a-z]+)*[a-z]$");
    defer regex.deinit();
    if (try regex.find("ab")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("ab", match.slice);
        try std.testing.expectEqualStrings("a", match.captures[0]);
    } else {
        return error.TestExpectedMatch;
    }
}

test "regression: unicode dot captures full code points in one-pass-shaped pattern" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compileWithFlags(allocator, "b(.).(.).", .{ .unicode = true });
    defer regex.deinit();
    if (try regex.find("ab\u{1D306}defg")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), match.start);
        try std.testing.expectEqualStrings("b\u{1D306}def", match.slice);
        try std.testing.expectEqualStrings("\u{1D306}", match.captures[0]);
        try std.testing.expectEqualStrings("e", match.captures[1]);
    } else {
        return error.TestExpectedMatch;
    }
}

test "regression: duplicate named captures backtrack alternatives before named backref" {
    const allocator = std.testing.allocator;

    var pair = try Regex.compileWithFlags(allocator, "(?:(?<x>a)|(?<x>b))\\k<x>", .{ .ecmascript = true });
    defer pair.deinit();
    if (try pair.find("aa")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
    } else return error.TestExpectedMatch;
    if (try pair.find("bb")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
    } else return error.TestExpectedMatch;
    try std.testing.expect((try pair.find("abab")) == null);
    try std.testing.expect((try pair.find("cdef")) == null);

    var repeated = try Regex.compileWithFlags(allocator, "(?:(?:(?<x>a)|(?<x>b))\\k<x>){2}", .{ .ecmascript = true });
    defer repeated.deinit();
    if (try repeated.find("aabb")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("aabb", match.slice);
        try std.testing.expect(!match.captures_present[0]);
        try std.testing.expect(match.captures_present[1]);
        try std.testing.expectEqualStrings("b", match.captures[1]);
    } else {
        return error.TestExpectedMatch;
    }
    try std.testing.expect((try repeated.find("abab")) == null);

    var trailing_empty = try Regex.compileWithFlags(allocator, "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", .{ .ecmascript = true });
    defer trailing_empty.deinit();
    if (try trailing_empty.find("xz")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("xz", match.slice);
        try std.testing.expect(!match.captures_present[0]);
        try std.testing.expect(!match.captures_present[1]);
        try std.testing.expect(trailing_empty.getNamedCapture(&match, "a") == null);
    } else {
        return error.TestExpectedMatch;
    }
    if (try trailing_empty.find("yz")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("yz", match.slice);
        try std.testing.expect(!match.captures_present[0]);
        try std.testing.expect(!match.captures_present[1]);
        try std.testing.expect(trailing_empty.getNamedCapture(&match, "a") == null);
    } else {
        return error.TestExpectedMatch;
    }
    try std.testing.expect((try trailing_empty.find("xzx")) == null);
    try std.testing.expect((try trailing_empty.find("yzy")) == null);
}

test "regression: lookbehind evaluates captures in reverse direction" {
    const allocator = std.testing.allocator;

    // ECMAScript only: PCRE matches a bounded lookbehind forwards, so its
    // last iteration is the rightmost (`e`).
    var fixed = try Regex.compileWithFlags(allocator, "(?<=(\\w){3})f", .{ .ecmascript = true });
    defer fixed.deinit();
    if (try fixed.find("abcdef")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("f", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("c", match.captures[0]);
    } else return error.TestExpectedMatch;

    // An unbounded lookbehind, which PCRE2 rejects, runs right to left in
    // either mode.
    var greedy = try Regex.compile(allocator, "(?<=(?<a>\\w)+)f");
    defer greedy.deinit();
    if (try greedy.find("abcdef")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("f", match.slice);
        try std.testing.expectEqualStrings("a", greedy.getNamedCapture(&match, "a").?);
    } else return error.TestExpectedMatch;
}

test "regression: lookbehind backreferences can bind captures to their right" {
    const allocator = std.testing.allocator;

    var before_capture = try Regex.compileWithFlags(allocator, "(?<=\\1(\\w))d", .{ .case_insensitive = true, .ecmascript = true });
    defer before_capture.deinit();
    if (try before_capture.find("abcCd")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("d", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("C", match.captures[0]);
    } else return error.TestExpectedMatch;

    var mutual = try Regex.compileWithFlags(allocator, "(?<=a(.\\2)b(\\1)).{4}", .{ .ecmascript = true });
    defer mutual.deinit();
    if (try mutual.find("aabcacbc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("cacb", match.slice);
        try std.testing.expectEqualStrings("a", match.captures[0]);
        try std.testing.expectEqualStrings("", match.captures[1]);
    } else return error.TestExpectedMatch;
}

test "regression: negative lookbehind restores inner captures" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "(?<!(?<a>\\D){3})f|f");
    defer regex.deinit();
    if (try regex.find("abcdef")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("f", match.slice);
        try std.testing.expect(regex.getNamedCapture(&match, "a") == null);
    } else return error.TestExpectedMatch;
}

test "regression: hex escapes above ascii match utf8 input" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "\\xFF");
    defer regex.deinit();
    if (try regex.find("\u{00FF}")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("\u{00FF}", match.slice);
    } else return error.TestExpectedMatch;
}

test "regression: braced unicode escape is strict-mode only" {
    const allocator = std.testing.allocator;
    const unicode_flags = @import("regex").common.CompileFlags{ .unicode = true };

    const repeated_u = "uuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuuu";

    var annex_b_quantifier = try Regex.compile(allocator, "\\u{41}");
    defer annex_b_quantifier.deinit();
    if (try annex_b_quantifier.find("ABC" ++ repeated_u)) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings(repeated_u, match.slice);
    } else return error.TestExpectedMatch;
    try std.testing.expect(!try annex_b_quantifier.isMatch("ABC"));

    var annex_b_literal = try Regex.compile(allocator, "\\u{4A}");
    defer annex_b_literal.deinit();
    if (try annex_b_literal.find("JKLu{4A}")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("u{4A}", match.slice);
    } else return error.TestExpectedMatch;

    var unicode_escape = try Regex.compileWithFlags(allocator, "\\u{41}", unicode_flags);
    defer unicode_escape.deinit();
    if (try unicode_escape.find("ABC")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("A", match.slice);
    } else return error.TestExpectedMatch;
}

test "regression: empty inline modifier arithmetic is rejected" {
    const allocator = std.testing.allocator;

    try std.testing.expectError(RegexError.UnexpectedCharacter, Regex.compile(allocator, "(?-:a)"));
}

test "regression: repeated alternatives preserve source-order iterations" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "(aa|aabaac|ba|b|c)*");
    defer regex.deinit();
    if (try regex.find("aabaac")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("aaba", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("ba", match.captures[0]);
    } else return error.TestExpectedMatch;
}

test "regression: unicode surrogate escape pairs match astral input" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true };

    var pair = try Regex.compileWithFlags(allocator, "\\uD834\\uDF06", flags);
    defer pair.deinit();
    try std.testing.expect(try pair.isMatch("\u{1D306}"));

    var codepoint = try Regex.compileWithFlags(allocator, "\\u{1D306}", flags);
    defer codepoint.deinit();
    try std.testing.expect(try codepoint.isMatch("\u{1D306}"));

    var raw_pair = try Regex.compileWithFlags(allocator, "\u{1F438}", flags);
    defer raw_pair.deinit();
    try std.testing.expect(try raw_pair.isMatch("\u{1F438}"));

    var optional_pair = try Regex.compileWithFlags(allocator, "\\uD83D\\uDC38?", flags);
    defer optional_pair.deinit();
    if (try optional_pair.find("\u{1F438}")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("\u{1F438}", match.slice);
    } else return error.TestExpectedMatch;
    if (try optional_pair.find("")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("", match.slice);
    } else return error.TestExpectedMatch;

    var braced_lead = try Regex.compileWithFlags(allocator, "\\u{D83D}", flags);
    defer braced_lead.deinit();
    try std.testing.expect(!try braced_lead.isMatch("\u{1F438}"));
    try std.testing.expect(try braced_lead.isMatch(&.{ 0xED, 0xA0, 0xBD, 0xEE, 0x80, 0x80 }));

    var braced_pair = try Regex.compileWithFlags(allocator, "\\u{D83D}\\u{DC38}+", flags);
    defer braced_pair.deinit();
    try std.testing.expect(!try braced_pair.isMatch(&.{ 0xF0, 0x9F, 0x90, 0xB8, 0xED, 0xB0, 0xB8 }));
}

test "regression: multibyte atoms bind quantifiers outside unicode mode" {
    const allocator = std.testing.allocator;

    var escaped_pair_optional = try Regex.compile(allocator, "\\uD83D\\uDC38?");
    defer escaped_pair_optional.deinit();
    if (try escaped_pair_optional.find(&.{ 0xED, 0xA0, 0xBD, 0xED, 0xB0, 0xB8 })) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualSlices(u8, &.{ 0xED, 0xA0, 0xBD, 0xED, 0xB0, 0xB8 }, match.slice);
    } else return error.TestExpectedMatch;
    if (try escaped_pair_optional.find(&.{ 0xED, 0xA0, 0xBD })) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualSlices(u8, &.{ 0xED, 0xA0, 0xBD }, match.slice);
    } else return error.TestExpectedMatch;
    try std.testing.expect(!try escaped_pair_optional.isMatch(""));

    const raw_pair_pattern = [_]u8{ 0xED, 0xA0, 0xBD, 0xED, 0xB0, 0xB8, '?' };
    var raw_pair_optional = try Regex.compile(allocator, &raw_pair_pattern);
    defer raw_pair_optional.deinit();
    if (try raw_pair_optional.find(&.{ 0xED, 0xA0, 0xBD, 0xED, 0xB0, 0xB8 })) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualSlices(u8, &.{ 0xED, 0xA0, 0xBD, 0xED, 0xB0, 0xB8 }, match.slice);
    } else return error.TestExpectedMatch;
    try std.testing.expect(!try raw_pair_optional.isMatch(""));
}

test "regression: unicode ignore-case word characters include canonicalized ascii" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true };

    var word = try Regex.compileWithFlags(allocator, "(?i:\\w)", flags);
    defer word.deinit();
    try std.testing.expect(try word.isMatch("\u{017F}"));
    try std.testing.expect(try word.isMatch("\u{212A}"));

    var non_word = try Regex.compileWithFlags(allocator, "(?i:\\W)", flags);
    defer non_word.deinit();
    try std.testing.expect(!try non_word.isMatch("\u{017F}"));
    try std.testing.expect(!try non_word.isMatch("\u{212A}"));

    var boundary = try Regex.compileWithFlags(allocator, "(?i:\\b)", flags);
    defer boundary.deinit();
    try std.testing.expect(try boundary.isMatch("\u{017F}"));
    try std.testing.expect(try boundary.isMatch("\u{212A}"));

    var non_boundary = try Regex.compileWithFlags(allocator, "(?i:Z\\B)", flags);
    defer non_boundary.deinit();
    try std.testing.expect(try non_boundary.isMatch("Z\u{017F}"));
    try std.testing.expect(try non_boundary.isMatch("Z\u{212A}"));

    const global_flags = @import("regex").common.CompileFlags{ .unicode = true, .case_insensitive = true };

    var global_boundary = try Regex.compileWithFlags(allocator, "\\b", global_flags);
    defer global_boundary.deinit();
    try std.testing.expect(try global_boundary.isMatch("\u{017F}"));
    try std.testing.expect(try global_boundary.isMatch("\u{212A}"));

    var global_non_boundary = try Regex.compileWithFlags(allocator, "\\B", global_flags);
    defer global_non_boundary.deinit();
    try std.testing.expect(!try global_non_boundary.isMatch("\u{017F}"));
    try std.testing.expect(!try global_non_boundary.isMatch("\u{212A}"));

    var global_word = try Regex.compileWithFlags(allocator, "\\w", global_flags);
    defer global_word.deinit();
    try std.testing.expect(try global_word.isMatch("s"));
    try std.testing.expect(try global_word.isMatch("\u{017F}"));
    try std.testing.expect(try global_word.isMatch("k"));
    try std.testing.expect(try global_word.isMatch("\u{212A}"));

    var global_non_word = try Regex.compileWithFlags(allocator, "\\W", global_flags);
    defer global_non_word.deinit();
    try std.testing.expect(!try global_non_word.isMatch("s"));
    try std.testing.expect(!try global_non_word.isMatch("\u{017F}"));
    try std.testing.expect(!try global_non_word.isMatch("k"));
    try std.testing.expect(!try global_non_word.isMatch("\u{212A}"));

    var long_s_pair = try Regex.compileWithFlags(allocator, "i\\B\\u017F", global_flags);
    defer long_s_pair.deinit();
    try std.testing.expect(try long_s_pair.isMatch("is"));
    try std.testing.expect(!try long_s_pair.isMatch("it"));

    var kelvin_pair = try Regex.compileWithFlags(allocator, "\\u212A\\Bi", global_flags);
    defer kelvin_pair.deinit();
    try std.testing.expect(try kelvin_pair.isMatch("ki"));
    try std.testing.expect(!try kelvin_pair.isMatch("ti"));

    var upper_prop = try Regex.compileWithFlags(allocator, "(?i:\\p{Lu})", flags);
    defer upper_prop.deinit();
    try std.testing.expect(try upper_prop.isMatch("A"));
    try std.testing.expect(try upper_prop.isMatch("a"));

    var not_upper_prop = try Regex.compileWithFlags(allocator, "(?i:\\P{Lu})", flags);
    defer not_upper_prop.deinit();
    try std.testing.expect(try not_upper_prop.isMatch("A"));
    try std.testing.expect(try not_upper_prop.isMatch("a"));
}

test "regression: unicode class ignore-case uses simple common folds" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true, .case_insensitive = true };

    const cases = [_]struct {
        pattern: []const u8,
        input: []const u8,
    }{
        .{ .pattern = "[\\u0390]", .input = "\u{1FD3}" },
        .{ .pattern = "[\\u1FD3]", .input = "\u{0390}" },
        .{ .pattern = "[\\u03B0]", .input = "\u{1FE3}" },
        .{ .pattern = "[\\u1FE3]", .input = "\u{03B0}" },
        .{ .pattern = "[\\u00B5]", .input = "\u{039C}" },
        .{ .pattern = "[\\u0178]", .input = "\u{00FF}" },
        .{ .pattern = "[\\u0132]", .input = "\u{0133}" },
        .{ .pattern = "[\\u0180]", .input = "\u{0243}" },
        .{ .pattern = "[\\u1E9E]", .input = "\u{00DF}" },
        .{ .pattern = "[\\u212B]", .input = "\u{00E5}" },
        .{ .pattern = "[\\uFB05]", .input = "\u{FB06}" },
        .{ .pattern = "[\\uFB06]", .input = "\u{FB05}" },
        .{ .pattern = "[\\u{10401}-\\u{10404}]", .input = "\u{10429}" },
    };
    for (cases) |case| {
        var regex = try Regex.compileWithFlags(allocator, case.pattern, flags);
        defer regex.deinit();
        try std.testing.expect(try regex.isMatch(case.input));
    }
}

test "regression: legacy ignore-case class sets use ECMAScript canonicalization" {
    const allocator = std.testing.allocator;
    const legacy_i = @import("regex").common.CompileFlags{ .case_insensitive = true };

    var micro = try Regex.compileWithFlags(allocator, "\u{039C}", legacy_i);
    defer micro.deinit();
    try std.testing.expect(try micro.isMatch("\u{00B5}"));
    try std.testing.expect(try micro.isMatch("\u{03BC}"));

    var y_diaeresis = try Regex.compileWithFlags(allocator, "\u{0178}", legacy_i);
    defer y_diaeresis.deinit();
    try std.testing.expect(try y_diaeresis.isMatch("\u{00FF}"));

    var long_s = try Regex.compileWithFlags(allocator, "\u{017F}", legacy_i);
    defer long_s.deinit();
    try std.testing.expect(!try long_s.isMatch("s"));

    var kelvin = try Regex.compileWithFlags(allocator, "\u{212A}", legacy_i);
    defer kelvin.deinit();
    try std.testing.expect(!try kelvin.isMatch("k"));

    var sharp_s = try Regex.compileWithFlags(allocator, "\u{1E9E}", legacy_i);
    defer sharp_s.deinit();
    try std.testing.expect(!try sharp_s.isMatch("\u{00DF}"));

    var angstrom = try Regex.compileWithFlags(allocator, "\u{212B}", legacy_i);
    defer angstrom.deinit();
    try std.testing.expect(!try angstrom.isMatch("\u{00E5}"));
}

test "regression: ignore-case folds Greek symbol equivalence classes" {
    const allocator = std.testing.allocator;
    const legacy_i = @import("regex").common.CompileFlags{ .case_insensitive = true };

    var ypogegrammeni = try Regex.compileWithFlags(allocator, "\u{0345}", legacy_i);
    defer ypogegrammeni.deinit();
    try std.testing.expect(try ypogegrammeni.isMatch("\u{0399}"));
    try std.testing.expect(try ypogegrammeni.isMatch("\u{03B9}"));
    try std.testing.expect(try ypogegrammeni.isMatch("\u{1FBE}"));

    var sigma = try Regex.compileWithFlags(allocator, "\u{03C2}", legacy_i);
    defer sigma.deinit();
    try std.testing.expect(try sigma.isMatch("\u{03A3}"));
    try std.testing.expect(try sigma.isMatch("\u{03C3}"));

    var beta = try Regex.compileWithFlags(allocator, "\u{03D0}", legacy_i);
    defer beta.deinit();
    try std.testing.expect(try beta.isMatch("\u{0392}"));
    try std.testing.expect(try beta.isMatch("\u{03B2}"));

    var theta = try Regex.compileWithFlags(allocator, "\u{03D1}", legacy_i);
    defer theta.deinit();
    try std.testing.expect(try theta.isMatch("\u{0398}"));
    try std.testing.expect(try theta.isMatch("\u{03B8}"));

    var phi = try Regex.compileWithFlags(allocator, "\u{03D5}", legacy_i);
    defer phi.deinit();
    try std.testing.expect(try phi.isMatch("\u{03A6}"));
    try std.testing.expect(try phi.isMatch("\u{03C6}"));

    var pi = try Regex.compileWithFlags(allocator, "\u{03D6}", legacy_i);
    defer pi.deinit();
    try std.testing.expect(try pi.isMatch("\u{03A0}"));
    try std.testing.expect(try pi.isMatch("\u{03C0}"));

    var kappa = try Regex.compileWithFlags(allocator, "\u{03F0}", legacy_i);
    defer kappa.deinit();
    try std.testing.expect(try kappa.isMatch("\u{039A}"));
    try std.testing.expect(try kappa.isMatch("\u{03BA}"));

    var rho = try Regex.compileWithFlags(allocator, "\u{03F1}", legacy_i);
    defer rho.deinit();
    try std.testing.expect(try rho.isMatch("\u{03A1}"));
    try std.testing.expect(try rho.isMatch("\u{03C1}"));

    var epsilon = try Regex.compileWithFlags(allocator, "\u{03F5}", legacy_i);
    defer epsilon.deinit();
    try std.testing.expect(try epsilon.isMatch("\u{0395}"));
    try std.testing.expect(try epsilon.isMatch("\u{03B5}"));

    var dotted_long_s = try Regex.compileWithFlags(allocator, "\u{1E9B}", legacy_i);
    defer dotted_long_s.deinit();
    try std.testing.expect(try dotted_long_s.isMatch("\u{1E60}"));
    try std.testing.expect(try dotted_long_s.isMatch("\u{1E61}"));
}

test "regression: unicode set difference keeps string literals distinct from characters" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode_sets = true };

    var regex = try Regex.compileWithFlags(allocator, "^[\\q{0|2|4|9\\uFE0F\\u20E3}--\\p{ASCII_Hex_Digit}]+$", flags);
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("9\u{FE0F}\u{20E3}"));
    try std.testing.expect(!try regex.isMatch("0"));
    try std.testing.expect(!try regex.isMatch("2"));
    try std.testing.expect(!try regex.isMatch("4"));
}

test "regression: unicode set operators reject range operands" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode_sets = true };

    // ECMA-262 22.2.1: ClassIntersection/ClassSubtraction operands are
    // ClassSetOperands, never a ClassSetRange (which only a ClassUnion holds).
    for ([_][]const u8{ "[a-z--b]", "[a--b-c]", "[a-a--b]", "[a&&b-c]", "[a-z&&a]" }) |pattern|
        try std.testing.expectError(error.InvalidCharacterClass, Regex.compileWithFlags(allocator, pattern, flags));

    // Ranges stay valid inside a nested class operand and in a plain union.
    for ([_][]const u8{ "[[a-z]--b]", "[a--[b-c]]", "[a-z]", "[a--b--c]", "[\\d--1]" }) |pattern| {
        var regex = try Regex.compileWithFlags(allocator, pattern, flags);
        regex.deinit();
    }
    var nested = try Regex.compileWithFlags(allocator, "^[[a-z]--[aeiou]]+$", flags);
    defer nested.deinit();
    try std.testing.expect(try nested.isMatch("bcd"));
    try std.testing.expect(!try nested.isMatch("bad"));
}

test "regression: unicode string properties work as atom escapes" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode_sets = true };

    var regex = try Regex.compileWithFlags(allocator, "^\\p{Emoji_Keycap_Sequence}+$", flags);
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("#\u{FE0F}\u{20E3}"));
    try std.testing.expect(try regex.isMatch("#\u{FE0F}\u{20E3}1\u{FE0F}\u{20E3}"));
    try std.testing.expect(!try regex.isMatch("#\u{FE0F}"));
    try std.testing.expect(!try regex.isMatch("\u{FE0F}\u{20E3}"));

    try std.testing.expectError(
        RegexError.InvalidEscapeSequence,
        Regex.compileWithFlags(allocator, "\\p{Emoji_Keycap_Sequence}", .{ .unicode = true }),
    );

    var flag = try Regex.compileWithFlags(allocator, "^\\p{RGI_Emoji_Flag_Sequence}+$", flags);
    defer flag.deinit();
    try std.testing.expect(try flag.isMatch("\u{1F1FA}\u{1F1F8}"));
    try std.testing.expect(try flag.isMatch("\u{1F1FA}\u{1F1F8}\u{1F1EC}\u{1F1E7}"));
    try std.testing.expect(!try flag.isMatch("\u{1F1FA}"));

    var zwj = try Regex.compileWithFlags(allocator, "^\\p{RGI_Emoji_ZWJ_Sequence}+$", flags);
    defer zwj.deinit();
    try std.testing.expect(try zwj.isMatch("\u{1F468}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F468}"));
    try std.testing.expect(!try zwj.isMatch("\u{1F3FB}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F468}\u{1F3FB}"));

    var rgi = try Regex.compileWithFlags(allocator, "^\\p{RGI_Emoji}+$", flags);
    defer rgi.deinit();
    try std.testing.expect(try rgi.isMatch("#\u{FE0F}\u{20E3}\u{1F1FA}\u{1F1F8}\u{1F468}\u{200D}\u{1F466}"));
    try std.testing.expect(!try rgi.isMatch("\u{1F3FB}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F468}\u{1F3FB}"));
}

test "regression: unicode property aliases include generated Test262 gc aliases" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true };

    const cases = [_]struct {
        pattern: []const u8,
        should_match: []const u8,
        should_not_match: []const u8,
    }{
        .{ .pattern = "^\\p{General_Category=digit}+$", .should_match = "٣", .should_not_match = "A" },
        .{ .pattern = "^\\p{gc=punct}+$", .should_match = "!", .should_not_match = "A" },
        .{ .pattern = "^\\p{General_Category=Cased_Letter}+$", .should_match = "A", .should_not_match = "1" },
        .{ .pattern = "^\\p{gc=LC}+$", .should_match = "ǅ", .should_not_match = "1" },
    };

    for (cases) |case| {
        var regex = try Regex.compileWithFlags(allocator, case.pattern, flags);
        defer regex.deinit();
        try std.testing.expect(try regex.isMatch(case.should_match));
        try std.testing.expect(!try regex.isMatch(case.should_not_match));
    }
}

test "regression: issue 7 unicode property escapes compile without explicit unicode flag" {
    const allocator = std.testing.allocator;

    inline for (.{ "\\p{L}+", "\\p{N}+", "\\p{Lu}", "\\P{L}", "[^\\p{L}\\p{N}]" }) |pattern| {
        var regex = try Regex.compile(allocator, pattern);
        defer regex.deinit();
    }
}

test "regression: issue 7 unicode property escapes match common tokenizer classes" {
    const allocator = std.testing.allocator;

    var letters = try Regex.compile(allocator, "^\\p{L}+$");
    defer letters.deinit();
    try std.testing.expect(try letters.isMatch("café世界"));
    try std.testing.expect(!try letters.isMatch("abc123"));

    var numbers = try Regex.compile(allocator, "^\\p{N}+$");
    defer numbers.deinit();
    try std.testing.expect(try numbers.isMatch("123٣"));
    try std.testing.expect(!try numbers.isMatch("123a"));

    var not_letters = try Regex.compile(allocator, "^\\P{L}+$");
    defer not_letters.deinit();
    try std.testing.expect(try not_letters.isMatch("123!"));
    try std.testing.expect(!try not_letters.isMatch("é"));

    var not_alnum = try Regex.compile(allocator, "^[^\\p{L}\\p{N}]+$");
    defer not_alnum.deinit();
    try std.testing.expect(try not_alnum.isMatch("! \n"));
    try std.testing.expect(!try not_alnum.isMatch("é"));
    try std.testing.expect(!try not_alnum.isMatch("5"));
}

test "regression: issue 7 unicode property loose matching negation and script shorthand" {
    const allocator = std.testing.allocator;

    var loose_gc = try Regex.compile(allocator, "^\\p{general-category=lowercase-letter}+$");
    defer loose_gc.deinit();
    try std.testing.expect(try loose_gc.isMatch("é"));
    try std.testing.expect(!try loose_gc.isMatch("É"));

    var loose_binary = try Regex.compile(allocator, "^\\p{white space}+$");
    defer loose_binary.deinit();
    try std.testing.expect(try loose_binary.isMatch(" \u{00A0}\t"));
    try std.testing.expect(!try loose_binary.isMatch("x"));

    var script = try Regex.compile(allocator, "^\\p{Greek}+$");
    defer script.deinit();
    try std.testing.expect(try script.isMatch("Ωβ"));
    try std.testing.expect(!try script.isMatch("ab"));

    var loose_script = try Regex.compile(allocator, "^\\p{script extensions=old-hungarian}+$");
    defer loose_script.deinit();
    try std.testing.expect(try loose_script.isMatch("\u{10C80}"));
    try std.testing.expect(!try loose_script.isMatch("A"));

    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "^\\p{general-category=lowercase-letter}+$", .{ .unicode = true }));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "^\\p{white space}+$", .{ .unicode = true }));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "^[\\p{script extensions=old-hungarian}]+$", .{ .unicode_sets = true }));

    var caret_negation = try Regex.compile(allocator, "^\\p{^Letter}+$");
    defer caret_negation.deinit();
    try std.testing.expect(try caret_negation.isMatch("123"));
    try std.testing.expect(!try caret_negation.isMatch("abc"));

    var double_negation = try Regex.compile(allocator, "^\\P{^Letter}+$");
    defer double_negation.deinit();
    try std.testing.expect(try double_negation.isMatch("abc"));
    try std.testing.expect(!try double_negation.isMatch("123"));
}

test "regression: unicode sets reject unescaped reserved punctuators" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode_sets = true };

    const invalid = [_][]const u8{
        "[(]",
        "[)]",
        "[{]",
        "[}]",
        "[/]",
        "[-]",
        "[|]",
        "[&&]",
        "[!!]",
        "[##]",
        "[$$]",
        "[%%]",
        "[**]",
        "[++]",
        "[,,]",
        "[..]",
        "[::]",
        "[;;]",
        "[<<]",
        "[==]",
        "[>>]",
        "[??]",
        "[@@]",
        "[``]",
        "[~~]",
        "[^^^]",
        "[_^^]",
    };
    for (invalid) |pattern| {
        try std.testing.expectError(RegexError.UnexpectedCharacter, Regex.compileWithFlags(allocator, pattern, flags));
    }
}

test "regression: unicode sets reject complements containing strings" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode_sets = true };

    try std.testing.expectError(
        RegexError.UnexpectedCharacter,
        Regex.compileWithFlags(allocator, "[^\\p{Emoji_Keycap_Sequence}]", flags),
    );
    try std.testing.expectError(
        RegexError.UnexpectedCharacter,
        Regex.compileWithFlags(allocator, "[^\\q{ab}]", flags),
    );
}

test "regression: unicode mode rejects restricted identity escapes" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true };

    const invalid = [_][]const u8{
        "\\A",
        "\\z",
        "\\Z",
        "\\k",
        "[\\A]",
    };
    for (invalid) |pattern| {
        try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, pattern, flags));
    }
}

test "regression: unicode mode rejects quantified assertions" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true };

    const invalid = [_][]const u8{
        "(?=.)*",
        "(?=.)+?",
        "(?=.){1,2}",
        "(?!.)?",
        "(?!.){1,}?",
    };
    for (invalid) |pattern| {
        try std.testing.expectError(RegexError.InvalidQuantifier, Regex.compileWithFlags(allocator, pattern, flags));
    }
}

test "regression: xml shallow parser delimiter pattern is not too complex" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "[^\\]]*\\]([^\\]]+\\])*\\]+([^\\]>][^\\]]*\\]([^\\]]+\\])*\\]+)*>");
    defer regex.deinit();
    try std.testing.expect(try regex.isMatch("abc]]>"));

    var attrs = try Regex.compile(allocator, "[ \\n\\t\\r]+([A-Za-z_:]|[^\\x00-\\x7F])([A-Za-z0-9_:.-]|[^\\x00-\\x7F])*([ \\n\\t\\r]+(([A-Za-z_:]|[^\\x00-\\x7F])([A-Za-z0-9_:.-]|[^\\x00-\\x7F])*|\"[^\"]*\"|'[^']*'))*");
    defer attrs.deinit();
    try std.testing.expect(try attrs.isMatch(" name attr=\"value\""));

    var markup = try Regex.compile(allocator, "([^\\]\"'><]+|\"[^\"]*\"|'[^']*')*>");
    defer markup.deinit();
    try std.testing.expect(try markup.isMatch("name \"value\">"));
}

test "regression: repeated optional captures with trailing delimiter are not too complex" {
    const allocator = std.testing.allocator;

    var regex = try Regex.compile(allocator, "(z)((a+)?(b+)?(c))*");
    defer regex.deinit();
    if (try regex.find("zaacbbbcac")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("zaacbbbcac", match.slice);
        try std.testing.expectEqual(@as(usize, 5), match.captures.len);
        try std.testing.expectEqualStrings("z", match.captures[0]);
        try std.testing.expectEqualStrings("ac", match.captures[1]);
        try std.testing.expectEqualStrings("a", match.captures[2]);
        try std.testing.expect(!match.captures_present[3]);
        try std.testing.expectEqualStrings("c", match.captures[4]);
    } else return error.TestExpectedMatch;
}

test "regression: repeated alternatives clear captures from previous iterations" {
    // ECMAScript only; PCRE keeps `a` (see the PCRE2 table test below).
    const allocator = std.testing.allocator;

    var regex = try Regex.compileWithFlags(allocator, "((a)|(b))*", .{ .ecmascript = true });
    defer regex.deinit();
    if (try regex.find("ab")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("ab", match.slice);
        try std.testing.expectEqual(@as(usize, 3), match.captures.len);
        try std.testing.expectEqualStrings("b", match.captures[0]);
        try std.testing.expect(!match.captures_present[1]);
        try std.testing.expectEqualStrings("b", match.captures[2]);
    } else return error.TestExpectedMatch;
}

test "regression: unicode regexp group names are normalized identifiers" {
    const allocator = std.testing.allocator;

    var non_unicode = try Regex.compile(allocator, "(?<\\u{1d4d3}\\u{1d4f8}\\u{1d4f0}>dog)");
    defer non_unicode.deinit();
    if (try non_unicode.find("dog")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("dog", non_unicode.getNamedCapture(&match, "𝓓𝓸𝓰").?);
    } else return error.TestExpectedMatch;

    var dollar = try Regex.compileWithFlags(allocator, "(?<$>a)", .{ .unicode = true });
    defer dollar.deinit();
    if (try dollar.find("ba")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("a", dollar.getNamedCapture(&match, "$").?);
    } else return error.TestExpectedMatch;

    var literal = try Regex.compileWithFlags(allocator, "(?<𝓓𝓸𝓰>dog)", .{ .unicode = true });
    defer literal.deinit();
    if (try literal.find("dog")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("dog", literal.getNamedCapture(&match, "𝓓𝓸𝓰").?);
    } else return error.TestExpectedMatch;

    var escaped = try Regex.compileWithFlags(allocator, "(?<\\u{1d4d3}\\u{1d4f8}\\u{1d4f0}>dog)", .{ .unicode = true });
    defer escaped.deinit();
    if (try escaped.find("dog")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("dog", escaped.getNamedCapture(&match, "𝓓𝓸𝓰").?);
    } else return error.TestExpectedMatch;

    var surrogate = try Regex.compileWithFlags(allocator, "(?<\\ud835\\udcd3\\ud835\\udcf8\\ud835\\udcf0>dog)", .{ .unicode = true });
    defer surrogate.deinit();
    if (try surrogate.find("dog")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("dog", surrogate.getNamedCapture(&match, "𝓓𝓸𝓰").?);
    } else return error.TestExpectedMatch;

    var backref = try Regex.compileWithFlags(allocator, "(?<𝓓𝓸𝓰>dog).*\\k<\\u{1d4d3}\\u{1d4f8}\\u{1d4f0}>", .{ .unicode = true });
    defer backref.deinit();
    try std.testing.expect(try backref.isMatch("dog eat dog"));

    var wtf8_pattern: std.ArrayList(u8) = .empty;
    defer wtf8_pattern.deinit(allocator);
    try wtf8_pattern.appendSlice(allocator, "(?<");
    const dog_surrogates = [_]u16{ 0xD835, 0xDCD3, 0xD835, 0xDCF8, 0xD835, 0xDCF0 };
    for (dog_surrogates) |cu| {
        try wtf8_pattern.append(allocator, @intCast(0xE0 | (cu >> 12)));
        try wtf8_pattern.append(allocator, @intCast(0x80 | ((cu >> 6) & 0x3F)));
        try wtf8_pattern.append(allocator, @intCast(0x80 | (cu & 0x3F)));
    }
    try wtf8_pattern.appendSlice(allocator, ">dog)");

    var wtf8 = try Regex.compile(allocator, wtf8_pattern.items);
    defer wtf8.deinit();
    if (try wtf8.find("dog")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("dog", wtf8.getNamedCapture(&match, "𝓓𝓸𝓰").?);
    } else return error.TestExpectedMatch;
}

// --- two-byte memmem literal search (common first byte) ---
//
// Literal search picks a two-byte vectorized filter when the first byte is
// common (e.g. `fn` in a haystack full of `f`s). The decision is haystack-
// dependent, so exercise both strategies and the awkward boundaries (probe
// offsets, overlapping starts, repeated bytes) and confirm results match a
// naive scan.

test "regression: memmem literal search matches a naive scan" {
    const allocator = std.testing.allocator;

    const naive = struct {
        fn count(h: []const u8, n: []const u8) usize {
            var c: usize = 0;
            var i: usize = 0;
            while (i + n.len <= h.len) {
                if (std.mem.eql(u8, h[i .. i + n.len], n)) {
                    c += 1;
                    i += n.len;
                } else i += 1;
            }
            return c;
        }
    };
    const cases = [_]struct { pat: []const u8, hay: []const u8 }{
        .{ .pat = "fn", .hay = "fn if for fn self off fn" },
        .{ .pat = "ab", .hay = "ababab" }, // overlapping starts, non-overlapping count
        .{ .pat = "aa", .hay = "aaaa" }, // repeated byte → degenerate probes
        .{ .pat = "xyz", .hay = "xy xz xyz xyzz" },
        .{ .pat = "the", .hay = "the theme breathe other the" },
    };
    for (cases) |c| {
        var re = try Regex.compile(allocator, c.pat);
        defer re.deinit();
        try std.testing.expectEqual(naive.count(c.hay, c.pat), try re.count(c.hay));
        const want_first = std.mem.indexOf(u8, c.hay, c.pat).?;
        const m = (try re.find(c.hay)).?;
        try std.testing.expectEqual(want_first, m.start);
    }
}

test "regression: memmem holds on a large common-first-byte haystack" {
    const allocator = std.testing.allocator;
    // "xf...f xfn ..." — `f` everywhere (forces the two-byte filter), `fn` rare.
    var buf = try std.ArrayList(u8).initCapacity(allocator, 200 * 1000);
    defer buf.deinit(allocator);
    var i: usize = 0;
    while (i < 50_000) : (i += 1) {
        try buf.appendSlice(allocator, if (i % 100 == 0) "fn " else "ff ");
    }
    var re = try Regex.compile(allocator, "fn");
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 500), try re.count(buf.items));
}

test "regression: capture-bearing alternatives preserve participating captures" {
    const allocator = std.testing.allocator;

    var empty_left = try Regex.compile(allocator, "()|");
    defer empty_left.deinit();
    if (try empty_left.find("")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("", match.captures[0]);
    } else return error.TestExpectedMatch;

    var left_capture = try Regex.compile(allocator, "(.)..|abc");
    defer left_capture.deinit();
    if (try left_capture.find("abc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("abc", match.slice);
        try std.testing.expect(match.captures_present[0]);
        try std.testing.expectEqualStrings("a", match.captures[0]);
    } else return error.TestExpectedMatch;
}

// --- reusable Matcher (amortized DFA, grep hot path) ---
//
// `Regex.matcher()` caches the lazy DFA across calls so per-line matching
// doesn't rebuild it every call (10-50x for DFA patterns). It must produce
// results identical to the plain (DFA-rebuilt-per-call) API, and reuse must be
// safe across many calls.

test "regression: Matcher matches the plain API and reuses safely" {
    const allocator = std.testing.allocator;
    const lines = [_][]const u8{
        "fn helper() void {}", "  return x + y;", "}",  "",         "const a = 1;",
        "a1 b2 c3",            "no digits here",  "x9", "    \t  ", "word another word",
    };
    // Mix of engines: DFA (`\w+\s+\w+`, `//.*`), literal (`fn`), bounded literal
    // (`\bfn\b`), and NFA-fallback (`\w+\b\w`, `a.*?x`) + backtracking (`(\w)\1`)
    // so both the cached DFA and the cached VM paths are exercised.
    const pats = [_][]const u8{ "\\w+\\s+\\w+", "\\w+[0-9]", "fn", "[a-z]+[0-9]+", "\\bfn\\b", "//.*", "\\w+\\b\\w", "a.*?x", "(\\w)\\1" };
    for (pats) |pat| {
        var re = try Regex.compile(allocator, pat);
        defer re.deinit();
        var m = re.matcher();
        defer m.deinit();
        // Two passes over the lines confirm the cached DFA is reused safely.
        var pass: usize = 0;
        while (pass < 2) : (pass += 1) {
            for (lines) |line| {
                try std.testing.expectEqual(try re.isMatch(line), try m.isMatch(line));
                try std.testing.expectEqual(try re.count(line), try m.count(line));
                const a_m = try re.find(line);
                const b_m = try m.find(line);
                try std.testing.expectEqual(a_m == null, b_m == null);
                if (a_m) |am| {
                    var aa = am;
                    defer aa.deinit(allocator);
                    var bb = b_m.?;
                    defer bb.deinit(allocator);
                    try std.testing.expectEqual(am.start, b_m.?.start);
                    try std.testing.expectEqual(am.end, b_m.?.end);
                }
            }
        }
    }
}

test "regression: Matcher leftmost-longest count over many lines equals plain" {
    const allocator = std.testing.allocator;
    var re = try Regex.compile(allocator, "\\w+\\s+\\w+");
    defer re.deinit();
    var m = re.matcher();
    defer m.deinit();

    var total_plain: usize = 0;
    var total_matcher: usize = 0;
    var i: usize = 0;
    while (i < 5000) : (i += 1) {
        const line = if (i % 3 == 0) "alpha beta gamma" else if (i % 3 == 1) "}" else "one two";
        total_plain += try re.count(line);
        total_matcher += try m.count(line);
    }
    try std.testing.expectEqual(total_plain, total_matcher);
    try std.testing.expect(total_plain > 0);
}

// --- case-insensitive on the byte engine (folded NFA/DFA) ---
//
// Under `i` (without the `u` flag) the compiler ASCII-case-folds byte
// char/class transitions, so those case-insensitive patterns run on the fast
// byte NFA/DFA instead of the per-position NFA/backtracker. Unicode class-set
// atoms still use the backtracker because ECMAScript legacy `/i` and `/iu`
// canonicalization differ.

test "regression: case-insensitive runs on the byte engine, not the backtracker" {
    const allocator = std.testing.allocator;
    inline for (.{ "\\w+\\d+\\w+", "[a-z]+[0-9]+", "foo.*bar" }) |p| {
        var re = try Regex.compileWithFlags(allocator, p, .{ .case_insensitive = true });
        defer re.deinit();
        try std.testing.expect(re.engine_type == .thompson_nfa);
    }

    var class_set = try Regex.compileWithFlags(allocator, "\\s+", .{ .case_insensitive = true });
    defer class_set.deinit();
    try std.testing.expect(class_set.engine_type == .backtracking);
}

test "regression: case-insensitive matching folds both cases" {
    const allocator = std.testing.allocator;

    var lit = try Regex.compileWithFlags(allocator, "Foo", .{ .case_insensitive = true });
    defer lit.deinit();
    try std.testing.expect(try lit.isMatch("FOO"));
    try std.testing.expect(try lit.isMatch("foo"));
    try std.testing.expect(try lit.isMatch("fOo"));
    try std.testing.expect(!try lit.isMatch("bar"));

    var cls = try Regex.compileWithFlags(allocator, "[a-c]", .{ .case_insensitive = true });
    defer cls.deinit();
    for ([_][]const u8{ "a", "A", "b", "B", "c", "C" }) |s| try std.testing.expect(try cls.isMatch(s));
    try std.testing.expect(!try cls.isMatch("d"));
    try std.testing.expect(!try cls.isMatch("D"));
}

test "regression: negated class under `i` folds before negating" {
    const allocator = std.testing.allocator;
    // [^a-c] under `i` must exclude a-c AND A-C (folding the set, not the
    // complement). Previously the repeat-atom fold re-admitted them.
    var re = try Regex.compileWithFlags(allocator, "[^a-c]", .{ .case_insensitive = true });
    defer re.deinit();
    for ([_][]const u8{ "a", "A", "b", "B", "c", "C" }) |s| try std.testing.expect(!try re.isMatch(s));
    for ([_][]const u8{ "d", "D", "z", "Z", "0" }) |s| try std.testing.expect(try re.isMatch(s));

    var plus = try Regex.compileWithFlags(allocator, "[^a-c]+", .{ .case_insensitive = true });
    defer plus.deinit();
    try std.testing.expectEqual(@as(usize, 0), try plus.count("aAbBcC"));
    try std.testing.expectEqual(@as(usize, 1), try plus.count("xyZ"));
}

test "regression: case-insensitive prefilter (folded first bytes) finds both cases" {
    const allocator = std.testing.allocator;
    // `pub\s+fn` under `i`: the first-byte prefilter is folded to {p,P}, so the
    // DFA must still find matches starting with either case and at any position,
    // not just the first 'p'.
    var re = try Regex.compileWithFlags(allocator, "pub\\s+fn", .{ .case_insensitive = true });
    defer re.deinit();
    try std.testing.expectEqual(@as(usize, 3), try re.count("x PUB FN y pub fn z Pub Fn"));
    const m = (try re.find("...... PUB  FN")).?;
    try std.testing.expectEqualStrings("PUB  FN", m.slice);
    try std.testing.expect(!try re.isMatch("public function"));
}

test "regression: capture-heavy alternation under repeated extension group" {
    const allocator = std.testing.allocator;
    var re = try Regex.compile(allocator, "^([a-z]{2,3})(-(u((-at)+|((-([a-z0-9]{3,8}))+))))*$");
    defer re.deinit();

    try std.testing.expect(try re.isMatch("da-u-attr"));
    const match = (try re.find("da-u-attr")) orelse return error.TestExpectedMatch;
    var mut_match = match;
    defer mut_match.deinit(allocator);
    try std.testing.expectEqualStrings("da-u-attr", match.slice);
}

test "regression: test262 language tag extensions with optional privateuse suffix" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "^((([a-z]{2,3}|[a-z]{5,8})(-([a-z]{4}))?(-([a-z]{2}|[0-9]{3}))?(-([a-z0-9]{5,8}|(?:[0-9][a-z0-9]{3})))*(-((u((-([a-z0-9][a-z](-[a-z0-9]{3,8})*))+|((-([a-z0-9]{3,8}))+(-([a-z0-9][a-z](-[a-z0-9]{3,8})*))*)))|(t((-(([a-z]{2,3}|[a-z]{5,8})(-([a-z]{4}))?(-([a-z]{2}|[0-9]{3}))?(-([a-z0-9]{5,8}|(?:[0-9][a-z0-9]{3})))*)(-([a-z][0-9](-[a-z0-9]{3,8})+))*)|(-([a-z][0-9](-[a-z0-9]{3,8})+))+))|(([0-9]|[a-sv-wy-z])(-[a-z0-9]{2,8})+)))*(-(x(-[a-z0-9]{1,8})+))?))$", .{ .case_insensitive = true });
    defer re.deinit();

    try std.testing.expect(try re.isMatch("da-u-attr"));
    try std.testing.expect(try re.isMatch("sl-t-sl-1994-biske-rozaj"));
    try std.testing.expect(try re.isMatch("en-t-en-emodeng"));
}

// --- literal-alternation two-byte (Teddy-lite) prefilter ---
//
// Literal alternations use a vectorized two-byte-prefix filter to find
// candidate positions, then `Regex.literalAt` confirms them. Guard
// correctness: matches found at any position, near-miss prefixes rejected
// (`er` without `ror`), the longest literal chosen, and the len-1 fallback.

test "regression: literal-alternation two-byte prefilter finds and rejects correctly" {
    const allocator = std.testing.allocator;

    var re = try Regex.compile(allocator, "error|warning|debug");
    defer re.deinit();
    // "er"/"wa"/"de" 2-byte prefixes occur in other words but must be rejected.
    try std.testing.expectEqual(@as(usize, 3), try re.count("an error, a warning, and debug output (other, await, define)"));
    const m = (try re.find("xx where warning")).?;
    try std.testing.expectEqualStrings("warning", m.slice);
    try std.testing.expect(!try re.isMatch("erroneous wandering deduced"));

    // Overlapping match at a non-start offset.
    var f2 = try Regex.compile(allocator, "fn|var|pub");
    defer f2.deinit();
    try std.testing.expectEqual(@as(usize, 2), try f2.count("zzz pub yyy var"));

    // The longest literal at the leftmost position, as the Thompson engines
    // report it (#50); ECMAScript keeps its ordered alternation.
    var longest = try Regex.compile(allocator, "ab|abc");
    defer longest.deinit();
    var lm = (try longest.find("xabc")).?;
    defer lm.deinit(allocator);
    try std.testing.expectEqualStrings("abc", lm.slice);
    var ord = try Regex.compileWithFlags(allocator, "ab|abc", .{ .ecmascript = true });
    defer ord.deinit();
    const om = (try ord.find("xabc")).?;
    try std.testing.expectEqualStrings("ab", om.slice);

    // len-1 literal disables the two-byte path → first-byte fallback still works.
    var mixed = try Regex.compile(allocator, "x|foo");
    defer mixed.deinit();
    try std.testing.expectEqual(@as(usize, 2), try mixed.count("a foo b x c"));
}

// `Regex` follows one rule on every path for a literal alternation outside
// ECMAScript: the leftmost match, extended as far as possible, which the DFA
// and the NFA VM report for `a|ab` too. Its literal-set fast path used to
// take the first alternative in source order instead (#50).
test "regression: literal alternations are leftmost-longest on the fast path" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { pattern: []const u8, input: []const u8, want: []const []const u8 }{
        .{ .pattern = "a|ab", .input = "ab xab a", .want = &.{ "ab", "ab", "a" } },
        .{ .pattern = "foo|foobar|fo", .input = "foobar foo fo f", .want = &.{ "foobar", "foo", "fo" } },
        .{ .pattern = "ab|abc|abcd", .input = "abcd abc ab", .want = &.{ "abcd", "abc", "ab" } },
    };
    for (cases) |c| {
        var re = try Regex.compile(allocator, c.pattern);
        defer re.deinit();
        try std.testing.expect(re.opt_info.literal_set != null);
        var first = (try re.find(c.input)).?;
        defer first.deinit(allocator);
        try std.testing.expectEqualStrings(c.want[0], first.slice);
        const all = try re.findAll(allocator, c.input);
        defer {
            for (all) |*m| m.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(c.want.len, all.len);
        for (c.want, all) |w, m| try std.testing.expectEqualStrings(w, m.slice);
        try std.testing.expectEqual(c.want.len, try re.count(c.input));
        var it = re.iterator(c.input);
        for (c.want) |w| {
            var m = (try it.next(allocator)).?;
            defer m.deinit(allocator);
            try std.testing.expectEqualStrings(w, m.slice);
        }

        // The same alternation without the fast path (a capture-free group
        // around it reaches the DFA) agrees.
        const wrapped = try std.fmt.allocPrint(allocator, "(?:{s})", .{c.pattern});
        defer allocator.free(wrapped);
        var slow = try Regex.compile(allocator, wrapped);
        defer slow.deinit();
        try std.testing.expect(slow.opt_info.literal_set == null);
        var slow_first = (try slow.find(c.input)).?;
        defer slow_first.deinit(allocator);
        try std.testing.expectEqualStrings(c.want[0], slow_first.slice);

        var ecma = try Regex.compileWithFlags(allocator, c.pattern, .{ .ecmascript = true });
        defer ecma.deinit();
        var em = (try ecma.find(c.input)).?;
        defer em.deinit(allocator);
        try std.testing.expectEqualStrings(c.pattern[0..std.mem.indexOfScalar(u8, c.pattern, '|').?], em.slice);
    }
}

test "regression: PCRE mode keeps loop captures and refers to the first set duplicate name" {
    // The ECMAScript tests above in PCRE mode. A group keeps its value from an
    // earlier iteration, so several groups sharing a name can be set at once,
    // and a backreference to the name uses the lowest-numbered set one.
    // Results are PCRE2 10.47's, with (?J) for the duplicate names.
    const allocator = std.testing.allocator;
    const Group = ?[2]usize;
    const cases = [_]struct { pattern: []const u8, input: []const u8, span: ?[2]usize, groups: []const Group = &.{} }{
        .{ .pattern = "((a)|(b))*", .input = "ab", .span = .{ 0, 2 }, .groups = &.{ .{ 1, 2 }, .{ 0, 1 }, .{ 1, 2 } } },
        .{ .pattern = "(?:(?<x>a)|(?<x>b))\\k<x>", .input = "bb", .span = .{ 0, 2 }, .groups = &.{ null, .{ 0, 1 } } },
        .{ .pattern = "(?:(?:(?<x>a)|(?<x>b))\\k<x>){2}", .input = "aabb", .span = null },
        .{ .pattern = "(?:(?:(?<x>a)|(?<x>b))\\k<x>){2}", .input = "bbaa", .span = .{ 0, 4 }, .groups = &.{ .{ 2, 3 }, .{ 0, 1 } } },
        .{ .pattern = "(?:(?:(?<x>a)|(?<x>b)|c)\\k<x>){2}", .input = "aac", .span = null },
        .{ .pattern = "(?:(?:(?<x>a)|(?<x>b)|c)\\k<x>){2}", .input = "aaca", .span = .{ 0, 4 }, .groups = &.{ .{ 0, 1 }, null } },
        .{ .pattern = "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", .input = "xz", .span = null },
        .{ .pattern = "^(?:(?<a>x)|(?<a>y)|z){2}\\k<a>$", .input = "yzy", .span = .{ 0, 3 }, .groups = &.{ null, .{ 0, 1 } } },
        .{ .pattern = "(?:(?:(?<a>x)|(?<a>y))\\k<a>){2}", .input = "xxyy", .span = null },
        .{ .pattern = "(?:(?:(?<a>x)|(?<a>y))\\k<a>){2}", .input = "yyxx", .span = .{ 0, 4 }, .groups = &.{ .{ 2, 3 }, .{ 0, 1 } } },
        // Lookbehinds and negative lookaheads holding loops.
        .{ .pattern = "(?<=x(a|aa)?)c", .input = "xaac", .span = .{ 3, 4 }, .groups = &.{.{ 1, 3 }} },
        .{ .pattern = "(?<=a(.b?)?)c", .input = "abc", .span = .{ 2, 3 }, .groups = &.{.{ 1, 2 }} },
        .{ .pattern = "(?<!x(a|aa)?)c", .input = "xaac", .span = null },
        .{ .pattern = "(?<=(a)\\1)a", .input = "aa", .span = null },
        .{ .pattern = "(?<=(a)?\\1)c", .input = "bc", .span = null },
        .{ .pattern = "(?<!(a)?c|\\1|(a))", .input = "b", .span = .{ 0, 0 }, .groups = &.{ null, null } },
        .{ .pattern = "(?<=[ab](b){0,3})", .input = "baabba", .span = .{ 1, 1 }, .groups = &.{null} },
        .{ .pattern = "b(?<=.(b){0,3})", .input = "b", .span = .{ 0, 1 }, .groups = &.{null} },
        // A failed loop leaves nothing behind in a negative lookahead.
        .{ .pattern = "(?!(a){2})", .input = "a", .span = .{ 0, 0 }, .groups = &.{null} },
        .{ .pattern = "(?!([ab]){3})", .input = "b-baaa", .span = .{ 0, 0 }, .groups = &.{null} },
    };
    for (cases) |c| {
        var re = try Regex.compile(allocator, c.pattern);
        defer re.deinit();
        var found = try re.find(c.input);
        defer if (found) |*m| m.deinit(allocator);
        errdefer std.debug.print("{s} on \"{s}\"\n", .{ c.pattern, c.input });
        const span = c.span orelse {
            try std.testing.expect(found == null);
            continue;
        };
        const m = found orelse return error.TestExpectedMatch;
        try std.testing.expectEqual(span[0], m.start);
        try std.testing.expectEqual(span[1], m.end);
        for (c.groups, 0..) |want, i| {
            if (want) |g| {
                try std.testing.expect(m.captures_present[i]);
                try std.testing.expectEqual(g[0], m.capture_spans[i][0]);
                try std.testing.expectEqual(g[1], m.capture_spans[i][1]);
            } else try std.testing.expect(!m.captures_present[i]);
        }
    }
}

test "regression: dfaFailSkip does not skip matches past leading unbounded class" {
    const allocator = std.testing.allocator;
    const Case = struct {
        pattern: []const u8,
        input: []const u8,
        flags: @import("regex").common.CompileFlags = .{},
        want: []const u8,
        want_start: usize,
    };
    const cases = [_]Case{
        .{ .pattern = "\\w+\\s+\\w+:", .input = "foo bar baz:", .want = "bar baz:", .want_start = 4 },
        .{ .pattern = "\\w+-\\w+:", .input = "foo-bar-baz:", .want = "bar-baz:", .want_start = 4 },
        .{ .pattern = "[0-9]+\\.[0-9]+:", .input = "1.2.3:", .want = "2.3:", .want_start = 2 },
        .{ .pattern = "[a-z]+1[a-z]2", .input = "a1a1a2", .want = "a1a2", .want_start = 2 },
        .{ .pattern = "[^a]+a[^a]+b", .input = "xxAxxaXXb", .flags = .{ .case_insensitive = true }, .want = "xxaXXb", .want_start = 3 },
    };
    for (cases) |c| {
        var re = try Regex.compileWithFlags(allocator, c.pattern, c.flags);
        defer re.deinit();
        try std.testing.expect(try re.isMatch(c.input));
        var m = (try re.find(c.input)) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings(c.want, m.slice);
        try std.testing.expectEqual(c.want_start, m.start);
        try std.testing.expectEqual(@as(usize, 1), try re.count(c.input));
        const all = try re.findAll(allocator, c.input);
        defer {
            for (all) |*item| item.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expectEqualStrings(c.want, all[0].slice);
    }
}

test "regression: onepass nullable overlap and dot CR parity" {
    const allocator = std.testing.allocator;
    {
        var re = try Regex.compile(allocator, "(a+)(b?)(a)");
        defer re.deinit();
        var m = (try re.find("aaa")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("aaa", m.slice);
        try std.testing.expectEqualStrings("aa", m.captures[0]);
        try std.testing.expectEqualStrings("", m.captures[1]);
        try std.testing.expectEqualStrings("a", m.captures[2]);
    }
    {
        var re = try Regex.compile(allocator, "(.+)");
        defer re.deinit();
        try std.testing.expect((try re.find("\r")) == null);
    }
}

test "regression: backtracking findAll/count preserves input context" {
    const allocator = std.testing.allocator;
    {
        var re = try Regex.compile(allocator, "^(a)\\1");
        defer re.deinit();
        try std.testing.expectEqual(@as(usize, 1), try re.count("aaaa"));
        const all = try re.findAll(allocator, "aaaa");
        defer {
            for (all) |*m| m.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expectEqual(@as(usize, 0), all[0].start);
        try std.testing.expectEqual(@as(usize, 2), all[0].end);
    }
    {
        var re = try Regex.compile(allocator, "(?<=a)b");
        defer re.deinit();
        try std.testing.expectEqual(@as(usize, 2), try re.count("abab"));
        const all = try re.findAll(allocator, "abab");
        defer {
            for (all) |*m| m.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 2), all.len);
        try std.testing.expectEqual(@as(usize, 1), all[0].start);
        try std.testing.expectEqual(@as(usize, 3), all[1].start);
    }
    {
        var re = try Regex.compile(allocator, "(?<!a)b");
        defer re.deinit();
        try std.testing.expectEqual(@as(usize, 1), try re.count("bab"));
        const all = try re.findAll(allocator, "bab");
        defer {
            for (all) |*m| m.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expectEqual(@as(usize, 0), all[0].start);
    }
}

test "regression: findFrom returns null when start > input.len" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "", "a*", "^", "$", "(a)\\1?" }) |pat| {
        var re = try Regex.compile(allocator, pat);
        defer re.deinit();
        try std.testing.expect((try re.findFrom("abc", 4)) == null);
        try std.testing.expect((try re.findFrom("", 1)) == null);
    }
}

test "regression: findAll and MatchIterator populate captures_present and capture_spans" {
    const allocator = std.testing.allocator;
    {
        var re = try Regex.compile(allocator, "(?<x>a)?b");
        defer re.deinit();
        const all = try re.findAll(allocator, "b");
        defer {
            for (all) |*m| m.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expect(re.getNamedCapture(&all[0], "x") == null);

        var it = re.iterator("b");
        var m = (try it.next(allocator)) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expect(re.getNamedCapture(&m, "x") == null);
    }
    {
        var re = try Regex.compile(allocator, "(?<x>a)|(?<x>b)");
        defer re.deinit();
        const all = try re.findAll(allocator, "b");
        defer {
            for (all) |*m| m.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expectEqualStrings("b", re.getNamedCapture(&all[0], "x") orelse return error.TestExpectedMatch);

        var it = re.iterator("b");
        var m = (try it.next(allocator)) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("b", re.getNamedCapture(&m, "x") orelse return error.TestExpectedMatch);
    }
}

test "regression: empty-match advancement preserves UTF-8 codepoint boundaries" {
    const allocator = std.testing.allocator;
    var re = try Regex.compile(allocator, "");
    defer re.deinit();
    const replaced = try re.replaceAll(allocator, "é", "-");
    defer allocator.free(replaced);
    try std.testing.expectEqualStrings("-é-", replaced);

    var re_bytes = try Regex.compileWithFlags(allocator, "", .{ .bytes = true });
    defer re_bytes.deinit();
    try std.testing.expectEqual(@as(usize, 3), try re_bytes.count("é"));
}

test "regression: matcherWithScratchAllocator uses scratch allocator for VM captures" {
    const allocator = std.testing.allocator;
    var scratch_gpa = std.heap.DebugAllocator(.{}){};
    defer std.debug.assert(scratch_gpa.deinit() == .ok);

    var re = try Regex.compile(allocator, "(a+?)(b+)");
    defer re.deinit();
    var matcher = re.matcherWithScratchAllocator(scratch_gpa.allocator());
    defer matcher.deinit();

    var m = (try matcher.find("aaabb")) orelse return error.TestExpectedMatch;
    defer m.deinit(allocator);
    try std.testing.expectEqualStrings("aaabb", m.slice);
    try std.testing.expectEqualStrings("aaa", m.captures[0]);
    try std.testing.expectEqualStrings("bb", m.captures[1]);
}

test "regression: requiredFactors preserves compile_flags under scoped_modes and firstBytes bails on inline (?i:)" {
    const allocator = std.testing.allocator;
    {
        var re = try Regex.compileWithoutCaptures(allocator, "foo(?s:.*)bar", .{ .bytes = true, .case_insensitive = true });
        defer re.deinit();
        var f = (try re.requiredFactors(allocator, .{})) orelse return error.TestExpectedMatch;
        defer f.deinit(allocator);
        try std.testing.expect(f.prefix != null and f.prefix.?.case_folded);
        try std.testing.expect(f.suffix != null and f.suffix.?.case_folded);
    }
    {
        var re = try Regex.compile(allocator, "(?i:abc)");
        defer re.deinit();
        try std.testing.expect(re.firstByte() == null);
        try std.testing.expect(re.firstBytes() == null);
    }
    {
        var re = try Regex.compile(allocator, "^hello$");
        defer re.deinit();
        try std.testing.expect(re.opt_info.anchored_start);
        try std.testing.expect(re.opt_info.anchored_end);
    }
}

test "regression: replaceAll supports $10+ and ${N}, handles OOM cleanly, and countMatchingLinesParallel handles long lines" {
    const allocator = std.testing.allocator;
    {
        var re = try Regex.compile(allocator, "(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)(k)");
        defer re.deinit();
        const r1 = try re.replaceAll(allocator, "abcdefghijk", "$10-${11}-$10");
        defer allocator.free(r1);
        try std.testing.expectEqualStrings("j-k-j", r1);
    }
    {
        // OOM during replaceAll must not free uninitialized memory or leak.
        var re = try Regex.compile(allocator, "(\\d+)");
        defer re.deinit();
        var fail_alloc = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 2 });
        _ = re.replaceAll(fail_alloc.allocator(), "1 2 3 4 5", "[$1]") catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        };
    }
    {
        // A single line longer than input.len / workers must not cause starts[w] > ends[w].
        const big_line_len = 2 * 1024 * 1024;
        var buf = try allocator.alloc(u8, big_line_len + 32);
        defer allocator.free(buf);
        @memset(buf[0..big_line_len], 'a');
        buf[big_line_len] = '\n';
        @memcpy(buf[big_line_len + 1 .. big_line_len + 7], "needle");
        buf[big_line_len + 7] = '\n';
        @memset(buf[big_line_len + 8 ..], 'b');

        var re = try Regex.compile(allocator, "needle");
        defer re.deinit();
        try std.testing.expectEqual(@as(usize, 1), try re.countMatchingLinesParallel(buf));
    }
}

test "regression: parser decimal escape overflow, /v OOB, nesting depth, in_class reset, and inline (?i:)" {
    const allocator = std.testing.allocator;
    const Flags = @import("regex").common.CompileFlags;
    // Long decimal escape must not panic `[8]u8` or overflow usize.
    {
        var re = try Regex.compile(allocator, "\\812345678901234567890123456");
        defer re.deinit();
        try std.testing.expect(try re.isMatch("812345678901234567890123456"));
    }
    // Unterminated /v classes must return InvalidCharacterClass without OOB panic or leak.
    for ([_][]const u8{ "[", "[^", "[[a", "[a&&", "[a--" }) |bad| {
        try std.testing.expectError(RegexError.InvalidCharacterClass, Regex.compileWithFlags(allocator, bad, .{ .unicode_sets = true }));
    }
    // Deeply nested /v classes must hit NestingTooDeep instead of overflowing the stack.
    {
        var deep: [1040]u8 = undefined;
        @memset(deep[0..520], '[');
        @memset(deep[520..1040], ']');
        try std.testing.expectError(RegexError.NestingTooDeep, Regex.compileWithFlags(allocator, &deep, .{ .unicode_sets = true }));
    }
    // Valid empty /v classes [] and [^].
    {
        var empty_cls = try Regex.compileWithFlags(allocator, "[]", .{ .unicode_sets = true });
        defer empty_cls.deinit();
        try std.testing.expect(!try empty_cls.isMatch("a"));

        var neg_empty = try Regex.compileWithFlags(allocator, "[^]", .{ .unicode_sets = true });
        defer neg_empty.deinit();
        try std.testing.expect(try neg_empty.isMatch("a"));
    }
    // `(?x)` after `[\s]` must reset lexer.in_class so whitespace & comments stay ignored.
    {
        var re = try Regex.compile(allocator, "(?x)^[\\s] a$ # comment");
        defer re.deinit();
        try std.testing.expect(try re.isMatch(" a"));
        try std.testing.expect(!try re.isMatch("  a # comment"));
    }
    // Inline (?i:) on non-ASCII UTF-8 and Unicode special folds.
    {
        var re = try Regex.compileWithFlags(allocator, "(?i:é)", Flags{});
        defer re.deinit();
        try std.testing.expect(try re.isMatch("É"));
    }
    {
        var re = try Regex.compileWithFlags(allocator, "(?i:k)", Flags{ .unicode = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("\u{212A}"));
    }
    // ECMAScript mode rejects (?x:) and (?U:).
    try std.testing.expectError(RegexError.UnexpectedCharacter, Regex.compileWithFlags(allocator, "(?x:a)", .{ .ecmascript = true }));
    try std.testing.expectError(RegexError.UnexpectedCharacter, Regex.compileWithFlags(allocator, "(?U:a+)", .{ .ecmascript = true }));
    // [\p{RGI_Emoji}] rejected without /v.
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "[\\p{RGI_Emoji}]", .{ .unicode = true }));
}

test "regression: compiler caps NFA state blowup, /v matches astral dot, and factors handles empty repeats" {
    const allocator = std.testing.allocator;
    const factors_mod = @import("regex").factors;
    // Nested bounded repeats must hit PatternTooComplex instead of OOMing.
    try std.testing.expectError(RegexError.PatternTooComplex, Regex.compile(allocator, "(a{500}){500}"));

    // /v dot matches astral code points like emoji.
    {
        var re = try Regex.compileWithFlags(allocator, "^.$", .{ .unicode_sets = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("😀"));
    }

    // Empty repeated group must not hang factors.requiredFactors.
    {
        const f = try factors_mod.requiredFactors(allocator, "(?:){1000000000}", .{}, .{});
        try std.testing.expect(f == null);
    }

    // Unicode /i factor must not fold 'k' as ASCII-only (misses U+212A Kelvin sign).
    {
        var f = try factors_mod.requiredFactors(allocator, "(?i:kelvin)", .{ .unicode = true }, .{ .min_len = 5 });
        defer if (f) |*ff| ff.deinit(allocator);
        if (f) |ff| {
            if (ff.prefix) |p| try std.testing.expect(std.mem.indexOfScalar(u8, p.bytes, 'k') == null);
        }
    }
}

test "regression: ClassSet case-folding ranges, legacy Cyrillic, properties, and /v negated/string ops" {
    const allocator = std.testing.allocator;
    const Flags = @import("regex").common.CompileFlags;
    // /[@-Z]/iu must NOT falsely match punctuation in 0x5B..0x60.
    {
        var re = try Regex.compileWithFlags(allocator, "^[@-Z]$", Flags{ .unicode = true, .case_insensitive = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("@"));
        try std.testing.expect(try re.isMatch("a"));
        try std.testing.expect(try re.isMatch("z"));
        try std.testing.expect(!try re.isMatch("["));
        try std.testing.expect(!try re.isMatch("_"));
        try std.testing.expect(!try re.isMatch("`"));
    }
    // /[À-á]/iu must match 'ä' (fold of 'Ä' = U+00C4 in range) and /[A-a]/iu must match Kelvin U+212A.
    {
        var re = try Regex.compileWithFlags(allocator, "^[À-á]$", Flags{ .unicode = true, .case_insensitive = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("ä"));
    }
    {
        var re = try Regex.compileWithFlags(allocator, "^[A-a]$", Flags{ .unicode = true, .case_insensitive = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("\u{212A}"));
    }
    // Legacy case folding covers Cyrillic /[а-я]/i.
    {
        var re = try Regex.compileWithFlags(allocator, "^[а-я]$", Flags{ .case_insensitive = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("А"));
    }
    // /[\p{Ll}]/iu matches 'A' and 'É'.
    {
        var re = try Regex.compileWithFlags(allocator, "^[\\p{Ll}]$", Flags{ .unicode = true, .case_insensitive = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("A"));
        try std.testing.expect(try re.isMatch("É"));
    }
    // /v negated difference [^[a-z]--[a]] matches '1', and string difference [\q{ab|a}--\q{ab}] matches 'a'.
    {
        var re = try Regex.compileWithFlags(allocator, "^[^[a-z]--[a]]$", Flags{ .unicode_sets = true });
        defer re.deinit();
        try std.testing.expect(try re.isMatch("1"));
        try std.testing.expect(try re.isMatch("a"));
        try std.testing.expect(!try re.isMatch("b"));
    }
    {
        var re = try Regex.compileWithFlags(allocator, "[\\q{ab|a}--\\q{ab}]", Flags{ .unicode_sets = true });
        defer re.deinit();
        var m = (try re.find("ab")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("a", m.slice);
    }
}

test "regression: backtracker PCRE2 atomic loops, backref continuations, lookbehind flags, captures, UTF-8, /v, and ReDoS" {
    const allocator = std.testing.allocator;
    const Flags = @import("regex").common.CompileFlags;
    // Atomic group must keep PCRE loop rules in PCRE mode.
    {
        var re = try Regex.compile(allocator, "(?>x)(?:b|(a))*");
        defer re.deinit();
        var m = (try re.find("xab")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expect(m.captures_present[0]);
        try std.testing.expectEqualStrings("a", m.captures[0]);
    }
    {
        var re = try Regex.compile(allocator, "(?>x)(a??)*");
        defer re.deinit();
        var m = (try re.find("xaa")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("x", m.slice);
    }
    // PCRE backreference backtracking across same split position & inside lookbehind.
    {
        var re = try Regex.compile(allocator, "(?:ab|(a)b)\\1");
        defer re.deinit();
        var m = (try re.find("aba")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("aba", m.slice);
    }
    {
        var re = try Regex.compile(allocator, "^(.+)(.+)\\2$");
        defer re.deinit();
        var m = (try re.find("xabab")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("x", m.captures[0]);
        try std.testing.expectEqualStrings("ab", m.captures[1]);
    }
    {
        var re = try Regex.compile(allocator, "(?<=(?:ab|(a)b)\\1)c");
        defer re.deinit();
        var m = (try re.find("abac")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("c", m.slice);
    }
    // Inline flags in variable-length PCRE lookbehind.
    {
        var re = try Regex.compile(allocator, "(?<=(?i:a)b?)c");
        defer re.deinit();
        try std.testing.expect(try re.isMatch("Ac"));
    }
    {
        var re = try Regex.compile(allocator, "(?<=(?s:.)b?)c");
        defer re.deinit();
        try std.testing.expect(try re.isMatch("\nc"));
    }
    {
        var re = try Regex.compile(allocator, "(?<=(?m:^)a{1,2})b");
        defer re.deinit();
        try std.testing.expect(try re.isMatch("x\nab"));
    }
    // Failed optional & negative lookahead must not leak partial captures.
    {
        var re = try Regex.compile(allocator, "((a)b)?");
        defer re.deinit();
        var m = (try re.find("ac")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expect(!m.captures_present[0]);
        try std.testing.expect(!m.captures_present[1]);
    }
    {
        var re = try Regex.compileWithFlags(allocator, "(?!(a)b)a", Flags{ .ecmascript = true });
        defer re.deinit();
        var m = (try re.find("ac")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expect(!m.captures_present[0]);
    }
    // Negated char class in UTF-8 mode must not split multi-byte characters.
    {
        var re = try Regex.compile(allocator, "(?=\\D)^\\D$");
        defer re.deinit();
        var m = (try re.find("é")) orelse return error.TestExpectedMatch;
        defer m.deinit(allocator);
        try std.testing.expectEqualStrings("é", m.slice);
    }
    // /v \q{} empty match, string backtracking, and reverse lookbehind.
    {
        const vflags = Flags{ .ecmascript = true, .unicode_sets = true };
        var r1 = try Regex.compileWithFlags(allocator, "[\\q{}]", vflags);
        defer r1.deinit();
        var m1 = (try r1.find("a")) orelse return error.TestExpectedMatch;
        defer m1.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), m1.end);

        var r2 = try Regex.compileWithFlags(allocator, "[\\q{a|ab}]b", vflags);
        defer r2.deinit();
        try std.testing.expect(try r2.isMatch("ab"));

        var r3 = try Regex.compileWithFlags(allocator, "(?<=[\\q{a|ab}])b", vflags);
        defer r3.deinit();
        try std.testing.expect(try r3.isMatch("ab"));
    }
    // Unicode /iu property and backreference folding.
    {
        const iu = Flags{ .unicode = true, .case_insensitive = true };
        var r1 = try Regex.compileWithFlags(allocator, "^\\p{Ll}$", iu);
        defer r1.deinit();
        try std.testing.expect(try r1.isMatch("É"));
        try std.testing.expect(try r1.isMatch("\u{212A}"));

        var r2 = try Regex.compileWithFlags(allocator, "^(é)\\1$", iu);
        defer r2.deinit();
        try std.testing.expect(try r2.isMatch("éÉ"));
    }
    // Huge empty repeat inside lookbehind must not hang reachingStarts.
    {
        var re = try Regex.compile(allocator, "(?<=(?:){9000000000000000}a?)");
        defer re.deinit();
        try std.testing.expect(try re.isMatch("a"));
    }
}

test "regression: \\Z matches end of text or before final newline, unlike \\z" {
    const allocator = std.testing.allocator;
    const bt = @import("regex").bt;
    const program_mod = @import("regex").program;

    // Regex Thompson / bounded-literal path
    {
        var re_Z = try Regex.compile(allocator, "abc\\Z");
        defer re_Z.deinit();
        try std.testing.expect(try re_Z.isMatch("abc"));
        try std.testing.expect(try re_Z.isMatch("abc\n"));
        try std.testing.expect(!try re_Z.isMatch("abc\n\n"));
        try std.testing.expect(!try re_Z.isMatch("abc\nx"));

        var re_z = try Regex.compile(allocator, "abc\\z");
        defer re_z.deinit();
        try std.testing.expect(try re_z.isMatch("abc"));
        try std.testing.expect(!try re_z.isMatch("abc\n"));
    }
    // Regex non-bounded-literal NFA path
    {
        var re_Z = try Regex.compile(allocator, "[a-z]+\\Z");
        defer re_Z.deinit();
        try std.testing.expect(try re_Z.isMatch("abc"));
        try std.testing.expect(try re_Z.isMatch("abc\n"));
        try std.testing.expect(!try re_Z.isMatch("abc\n\n"));
    }
    // Backtracking engine path
    {
        var re_Z = try Regex.compile(allocator, "(a)\\1\\Z");
        defer re_Z.deinit();
        try std.testing.expect(try re_Z.isMatch("aa"));
        try std.testing.expect(try re_Z.isMatch("aa\n"));
        try std.testing.expect(!try re_Z.isMatch("aa\n\n"));
    }
    // bt.Program path
    {
        var prog = try bt.Program.compile(allocator, "abc\\Z", .{ .bytes = true });
        defer prog.deinit(allocator);
        var scratch = try bt.Scratch.init(allocator, &prog);
        defer scratch.deinit(allocator);
        try std.testing.expect((try prog.find(&scratch, "abc")) != null);
        try std.testing.expect((try prog.find(&scratch, "abc\n")) != null);
        try std.testing.expect((try prog.find(&scratch, "abc\n\n")) == null);
    }
    // program.Program cleanly declines \Z (1-byte lookahead DFA cannot check pos+1==len)
    {
        try std.testing.expectError(error.UnsupportedByProgram, program_mod.Program.compile(allocator, "abc\\Z", .{ .bytes = true }));
    }
}

test "regression: ECMAScript lazy bounded repeat priority and negated ASCII class UTF-8 codepoints" {
    const allocator = std.testing.allocator;

    // Nested optional copies under ECMAScript preserve lazy {0,2}? priority:
    // copy1='a' + copy2='a' + 'b' ("aab") beats copy1='aab' + 'b' ("aabb").
    {
        var re = try Regex.compileWithFlags(allocator, "(?:a|aab){0,2}?b", .{ .ecmascript = true });
        defer re.deinit();
        const m = (try re.find("aabb")) orelse return error.TestExpectedMatch;
        try std.testing.expectEqualStrings("aab", m.slice);
    }

    // Negated ASCII classes ([^a], \D, \W) in UTF-8 mode must match the whole
    // multi-byte code point "é" (2 bytes), not just its lead byte 0xC3.
    for ([_][]const u8{ "[^a]", "\\D", "\\W" }) |pat| {
        var re = try Regex.compile(allocator, pat);
        defer re.deinit();
        const m = (try re.find("é")) orelse return error.TestExpectedMatch;
        try std.testing.expectEqual(@as(usize, 0), m.start);
        try std.testing.expectEqual(@as(usize, 2), m.end);
        try std.testing.expectEqualStrings("é", m.slice);
    }

    // In bytes mode, [^a] still matches a single raw byte (0..1).
    {
        var re = try Regex.compileWithFlags(allocator, "[^a]", .{ .bytes = true });
        defer re.deinit();
        const m = (try re.find("é")) orelse return error.TestExpectedMatch;
        try std.testing.expectEqual(@as(usize, 0), m.start);
        try std.testing.expectEqual(@as(usize, 1), m.end);
    }
}

test "regression: >64 literal alternation uses AhoCorasick for leftmost-longest and ECMAScript leftmost-first" {
    const allocator = std.testing.allocator;
    var pat_buf = std.ArrayList(u8).empty;
    defer pat_buf.deinit(allocator);
    // 70 literals including overlapping prefix pair ("kw01" before "kw01long")
    try pat_buf.appendSlice(allocator, "kw01|kw01long");
    for (2..70) |i| {
        try pat_buf.append(allocator, '|');
        var tmp: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "tok{d:0>3}", .{i}) catch unreachable;
        try pat_buf.appendSlice(allocator, s);
    }
    const hay = "prefix kw01long middle tok069 end";

    // Standard (leftmost-longest): matches "kw01long" then "tok069"
    {
        var re = try Regex.compile(allocator, pat_buf.items);
        defer re.deinit();
        try std.testing.expect(try re.isMatch(hay));
        const m = (try re.find(hay)) orelse return error.TestExpectedMatch;
        try std.testing.expectEqualStrings("kw01long", m.slice);
        try std.testing.expectEqual(@as(usize, 2), try re.count(hay));
        const all = try re.findAll(allocator, hay);
        defer {
            for (all) |*hit| hit.deinit(allocator);
            allocator.free(all);
        }
        try std.testing.expectEqual(@as(usize, 2), all.len);
        try std.testing.expectEqualStrings("kw01long", all[0].slice);
        try std.testing.expectEqualStrings("tok069", all[1].slice);
    }

    // ECMAScript (leftmost-first): "kw01" comes before "kw01long", so matches "kw01"
    {
        var re = try Regex.compileWithFlags(allocator, pat_buf.items, .{ .ecmascript = true });
        defer re.deinit();
        const m = (try re.find(hay)) orelse return error.TestExpectedMatch;
        try std.testing.expectEqualStrings("kw01", m.slice);
    }

    // Case-insensitive >64 literals
    {
        var re = try Regex.compileWithFlags(allocator, pat_buf.items, .{ .case_insensitive = true });
        defer re.deinit();
        const m = (try re.find("xxx TOK069 yyy")) orelse return error.TestExpectedMatch;
        try std.testing.expectEqualStrings("TOK069", m.slice);
    }
}

test "regression: SIMD RepeatMatcher variants across long buffers" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { pat: []const u8, ci: bool, input: []const u8, want: []const u8 }{
        .{ .pat = "z+", .ci = false, .input = "................................zzzzzzzzzzzzzzzzzzzzzz...", .want = "zzzzzzzzzzzzzzzzzzzzzz" },
        .{ .pat = "[^\\n]+", .ci = false, .input = "\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\nhello world across 16 bytes\n", .want = "hello world across 16 bytes" },
        .{ .pat = "a+", .ci = true, .input = "........................aAaAaAaAaAaAaAaAaAaA...", .want = "aAaAaAaAaAaAaAaAaAaA" },
        .{ .pat = "[0-9]+", .ci = false, .input = "........................01234567890123456789...", .want = "01234567890123456789" },
        .{ .pat = "\\w+", .ci = false, .input = "------------------------ident_1234567890_XYZ---", .want = "ident_1234567890_XYZ" },
    };
    for (cases) |c| {
        var re = try Regex.compileWithFlags(allocator, c.pat, .{ .case_insensitive = c.ci });
        defer re.deinit();
        try std.testing.expect(try re.isMatch(c.input));
        const m = (try re.find(c.input)) orelse return error.TestExpectedMatch;
        try std.testing.expectEqualStrings(c.want, m.slice);
        try std.testing.expectEqual(@as(usize, 1), try re.count(c.input));
    }
}
