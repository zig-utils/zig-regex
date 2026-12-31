const std = @import("std");
const Regex = @import("regex").Regex;
const common = @import("regex").common;

test "case insensitive: simple literal" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "hello", .{ .case_insensitive = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("hello"));
    try std.testing.expect(try regex.isMatch("HELLO"));
    try std.testing.expect(try regex.isMatch("Hello"));
    try std.testing.expect(try regex.isMatch("HeLLo"));
    try std.testing.expect(!try regex.isMatch("helo"));
}

test "case insensitive: with quantifiers" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "a+b*", .{ .case_insensitive = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("aaa"));
    try std.testing.expect(try regex.isMatch("AAA"));
    try std.testing.expect(try regex.isMatch("AaA"));
    try std.testing.expect(try regex.isMatch("aaabbb"));
    try std.testing.expect(try regex.isMatch("AAABBB"));
    try std.testing.expect(try regex.isMatch("AaaBbB"));
}

test "case insensitive: mixed with alternation" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "cat|dog", .{ .case_insensitive = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("cat"));
    try std.testing.expect(try regex.isMatch("CAT"));
    try std.testing.expect(try regex.isMatch("Cat"));
    try std.testing.expect(try regex.isMatch("dog"));
    try std.testing.expect(try regex.isMatch("DOG"));
    try std.testing.expect(try regex.isMatch("Dog"));
}

test "case insensitive: find in text" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "hello", .{ .case_insensitive = true });
    defer regex.deinit();

    if (try regex.find("Say HELLO world")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("HELLO", match.slice);
    } else {
        try std.testing.expect(false);
    }
}

test "case insensitive: with anchors" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "^hello$", .{ .case_insensitive = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("hello"));
    try std.testing.expect(try regex.isMatch("HELLO"));
    try std.testing.expect(try regex.isMatch("Hello"));
    try std.testing.expect(!try regex.isMatch("hello world"));
    try std.testing.expect(!try regex.isMatch("say hello"));
}

test "case insensitive: replace" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "hello", .{ .case_insensitive = true });
    defer regex.deinit();

    const result = try regex.replace(allocator, "Say HELLO world", "hi");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("Say hi world", result);
}

test "case insensitive: replaceAll" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "a", .{ .case_insensitive = true });
    defer regex.deinit();

    const result = try regex.replaceAll(allocator, "AaAa", "X");
    defer allocator.free(result);

    try std.testing.expectEqualStrings("XXXX", result);
}

test "case insensitive: disabled by default" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "hello");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("hello"));
    try std.testing.expect(!try regex.isMatch("HELLO"));
    try std.testing.expect(!try regex.isMatch("Hello"));
}

test "case insensitive: with numbers and special chars" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "test123", .{ .case_insensitive = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("test123"));
    try std.testing.expect(try regex.isMatch("TEST123"));
    try std.testing.expect(try regex.isMatch("Test123"));
    try std.testing.expect(!try regex.isMatch("test124"));
}

test "case-insensitive exact-literal fast path: find/findAll/count/isMatch" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "hello", .{ .case_insensitive = true });
    defer re.deinit();

    const text = "HELLO hello HeLLo world hELLO";

    try std.testing.expect(try re.isMatch(text));
    try std.testing.expect(!try re.isMatch("nope"));

    try std.testing.expectEqual(@as(usize, 4), try re.count(text));

    var m = (try re.find(text)).?;
    defer m.deinit(allocator);
    try std.testing.expectEqualStrings("HELLO", m.slice);
    try std.testing.expectEqual(@as(usize, 0), m.start);

    const all = try re.findAll(allocator, text);
    defer {
        for (all) |*x| x.deinit(allocator);
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, 4), all.len);
    try std.testing.expectEqualStrings("HeLLo", all[2].slice);

    // No false positives across case-folding of non-matching letters.
    try std.testing.expectEqual(@as(usize, 0), try re.count("help hell oh hallo"));
}

test "case-insensitive repeated-atom fast path folds the class" {
    const allocator = std.testing.allocator;

    // [a-z]+ with the i flag must match uppercase runs too.
    var re = try Regex.compileWithFlags(allocator, "[a-z]+", .{ .case_insensitive = true });
    defer re.deinit();

    const text = "ABC def GhI 123 jkL";
    try std.testing.expectEqual(@as(usize, 4), try re.count(text));

    const all = try re.findAll(allocator, text);
    defer {
        for (all) |*x| x.deinit(allocator);
        allocator.free(all);
    }
    try std.testing.expectEqual(@as(usize, 4), all.len);
    try std.testing.expectEqualStrings("ABC", all[0].slice);
    try std.testing.expectEqualStrings("def", all[1].slice);
    try std.testing.expectEqualStrings("GhI", all[2].slice);
    try std.testing.expectEqualStrings("jkL", all[3].slice);

    var m = (try re.find("999 XyZ")).?;
    defer m.deinit(allocator);
    try std.testing.expectEqualStrings("XyZ", m.slice);
}

test "case insensitive unicode literal uses ECMAScript simple folding" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compileWithFlags(allocator, "\\u212a", .{ .unicode = true, .case_insensitive = true, .ecmascript = true });
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("k"));
    try std.testing.expect(try regex.isMatch("K"));
    try std.testing.expect(try regex.isMatch("\u{212A}"));
}

test "case insensitive ascii unicode literal matches non-ascii folds" {
    const allocator = std.testing.allocator;
    const flags = @import("regex").common.CompileFlags{ .unicode = true, .case_insensitive = true, .ecmascript = true };

    var kelvin = try Regex.compileWithFlags(allocator, "K+", flags);
    defer kelvin.deinit();
    try std.testing.expect(try kelvin.isMatch("Kk\u{212A}"));

    var long_s = try Regex.compileWithFlags(allocator, "s+", flags);
    defer long_s.deinit();
    try std.testing.expect(try long_s.isMatch("Ss\u{017F}"));
}

test "case insensitive search skips to the first letters without missing a match" {
    const allocator = std.testing.allocator;
    const Case = struct { pattern: []const u8, input: []const u8, start: ?usize, unicode: bool = false };
    for ([_]Case{
        .{ .pattern = "<script\\b[^>]*>([\\s\\S]*?)</script>", .input = "<scripts><p><SCRipt a>x</Script>", .start = 12 },
        .{ .pattern = "<script\\b[^>]*>([\\s\\S]*?)</script>", .input = "<scrip><s <\u{e9}<\u{1F600}<", .start = null },
        .{ .pattern = "Ab(.*?)c", .input = "a\u{e9}abc ABxC", .start = 3 },
        .{ .pattern = "Ab(.*?)c", .input = "aab", .start = null },
        // Only with the u flag do a Kelvin sign and a long s match k and s.
        .{ .pattern = "<skip(.*?)>", .input = "<\u{17F}\u{212A}ip>", .start = 0, .unicode = true },
        .{ .pattern = "<skip(.*?)>", .input = "<\u{17F}\u{212A}ip><SKIP>", .start = 9 },
        .{ .pattern = "(?-i:aB)(.*?)c", .input = "ab.c Ab.c aB.C", .start = 10 },
        .{ .pattern = "^ab(.*?)c", .input = "xabc", .start = null },
    }) |case| {
        errdefer std.debug.print("/{s}/i\n", .{case.pattern});
        var regex = try Regex.compileWithFlags(allocator, case.pattern, .{ .case_insensitive = true, .ecmascript = true, .unicode = case.unicode });
        defer regex.deinit();
        var found = try regex.find(case.input);
        defer if (found) |*match| match.deinit(allocator);
        try std.testing.expectEqual(case.start, if (found) |match| match.start else null);
    }
}
