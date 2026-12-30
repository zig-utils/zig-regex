const std = @import("std");
const Regex = @import("regex").Regex;
const RegexError = @import("regex").RegexError;
const common = @import("regex").common;

// =============================================================================
// Parser and compiler edge cases - invalid patterns, boundary syntax, etc.
// =============================================================================

// --- Invalid pattern rejection ---

test "parser: quantifier ? at start is rejected" {
    const allocator = std.testing.allocator;
    const result = Regex.compile(allocator, "?abc");
    try std.testing.expectError(RegexError.UnexpectedCharacter, result);
}

test "parser: nested empty groups" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "(())");
    defer regex.deinit();
    // Should compile without error
    try std.testing.expect(try regex.isMatch(""));
}

test "parser: deeply nested groups" {
    const allocator = std.testing.allocator;
    // 20 levels of nesting - should be within limits
    var regex = try Regex.compile(allocator, "((((((((((((((((((((a))))))))))))))))))))");
    defer regex.deinit();
    try std.testing.expect(try regex.isMatch("a"));
}

test "parser: consecutive quantifiers rejected" {
    const allocator = std.testing.allocator;
    const result = Regex.compile(allocator, "a**");
    try std.testing.expectError(RegexError.InvalidQuantifier, result);
}

test "parser: quantifier on quantifier rejected" {
    const allocator = std.testing.allocator;
    const result = Regex.compile(allocator, "a+*");
    try std.testing.expectError(RegexError.InvalidQuantifier, result);
}

test "parser: bounded quantifier on quantifier rejected" {
    const allocator = std.testing.allocator;
    const result = Regex.compile(allocator, "x{1,2}{1}");
    try std.testing.expectError(RegexError.InvalidQuantifier, result);
}

test "parser: empty alternation branch is valid" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "a|");
    defer regex.deinit();
    // "a|" means "a or empty string" - should match empty
    try std.testing.expect(try regex.isMatch("a"));
    try std.testing.expect(try regex.isMatch(""));
}

test "parser: leading pipe alternation" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "|a");
    defer regex.deinit();
    // "|a" means "empty string or a"
    try std.testing.expect(try regex.isMatch(""));
    try std.testing.expect(try regex.isMatch("a"));
}

// --- Quantifier syntax edge cases ---

test "parser: {0} means zero occurrences" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^a{0}b$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("b"));
    try std.testing.expect(!try regex.isMatch("ab"));
}

test "parser: {1} means exactly once" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^a{1}$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("a"));
    try std.testing.expect(!try regex.isMatch("aa"));
    try std.testing.expect(!try regex.isMatch(""));
}

test "parser: large but valid quantifier" {
    const allocator = std.testing.allocator;
    // {0,100} should be valid
    var regex = try Regex.compile(allocator, "a{0,100}");
    defer regex.deinit();
    try std.testing.expect(try regex.isMatch(""));
}

// --- Character class syntax edge cases ---

test "parser: character class with escaped ]" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "[\\]]");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("]"));
    try std.testing.expect(!try regex.isMatch("a"));
}

test "parser: character class with hyphen between ranges" {
    const allocator = std.testing.allocator;
    // Hyphen at start is literal, not range
    var regex = try Regex.compile(allocator, "[-az]");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("-"));
    try std.testing.expect(try regex.isMatch("a"));
    try std.testing.expect(try regex.isMatch("z"));
    try std.testing.expect(!try regex.isMatch("m"));
}

test "parser: negated class with range" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^[^0-9]+$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("abc"));
    try std.testing.expect(!try regex.isMatch("abc123"));
    try std.testing.expect(!try regex.isMatch("1"));
}

// --- Escape sequence edge cases ---

test "parser: tab and newline escapes" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\t");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("\t"));
    try std.testing.expect(!try regex.isMatch("t"));
}

test "parser: carriage return escape" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\r\\n");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("\r\n"));
}

test "parser: escaped caret and dollar" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\^\\$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("^$"));
    try std.testing.expect(!try regex.isMatch("ab"));
}

test "parser: unicode mode rejects Annex B escape fallbacks" {
    const allocator = std.testing.allocator;
    const flags = common.CompileFlags{ .unicode = true };

    try std.testing.expectError(RegexError.InvalidBackreference, Regex.compileWithFlags(allocator, "\\1", flags));
    try std.testing.expectError(RegexError.InvalidBackreference, Regex.compileWithFlags(allocator, "\\9", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "\\00", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "\\c", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "\\c_", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "\\q", flags));

    var nul = try Regex.compileWithFlags(allocator, "\\0", flags);
    defer nul.deinit();
    try std.testing.expect(try nul.isMatch("\x00"));

    var backref = try Regex.compileWithFlags(allocator, "(a)\\1", flags);
    defer backref.deinit();
    try std.testing.expect(try backref.isMatch("aa"));
}

test "parser: unicode character class rejects invalid escapes and class ranges" {
    const allocator = std.testing.allocator;
    const flags = common.CompileFlags{ .unicode = true };

    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "[\\1]", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "[\\00]", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "[\\c]", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "[\\c_]", flags));
    try std.testing.expectError(RegexError.InvalidEscapeSequence, Regex.compileWithFlags(allocator, "[\\u{110000}]", flags));
    try std.testing.expectError(RegexError.InvalidCharacterClass, Regex.compileWithFlags(allocator, "[\\d-a]", flags));
    try std.testing.expectError(RegexError.InvalidCharacterClass, Regex.compileWithFlags(allocator, "[a-\\d]", flags));
    try std.testing.expectError(RegexError.InvalidCharacterClass, Regex.compileWithFlags(allocator, "[\\d-\\d]", flags));

    var control = try Regex.compileWithFlags(allocator, "[\\cA]", flags);
    defer control.deinit();
    try std.testing.expect(try control.isMatch("\x01"));
}

test "parser: annex b decimal escapes fall back to legacy octal or identity" {
    const allocator = std.testing.allocator;

    var single = try Regex.compile(allocator, "\\7");
    defer single.deinit();
    try std.testing.expect(try single.isMatch("\x07"));

    var bounded = try Regex.compile(allocator, "\\400");
    defer bounded.deinit();
    if (try bounded.find("\x200")) |match| {
        var owned = match;
        defer owned.deinit(allocator);
        try std.testing.expectEqualStrings("\x200", match.slice);
    } else return error.TestExpectedMatch;

    var three_digits = try Regex.compile(allocator, "\\0111");
    defer three_digits.deinit();
    if (try three_digits.find("\x091")) |match| {
        var owned = match;
        defer owned.deinit(allocator);
        try std.testing.expectEqualStrings("\x091", match.slice);
    } else return error.TestExpectedMatch;

    var high = try Regex.compile(allocator, "\\300");
    defer high.deinit();
    if (try high.find("\u{c0}")) |match| {
        var owned = match;
        defer owned.deinit(allocator);
        try std.testing.expectEqualStrings("\u{c0}", match.slice);
    } else return error.TestExpectedMatch;

    var identity = try Regex.compile(allocator, "7\\89");
    defer identity.deinit();
    try std.testing.expect(try identity.isMatch("789"));

    var backref = try Regex.compile(allocator, "(.)\\1");
    defer backref.deinit();
    try std.testing.expect(try backref.isMatch("aa"));
    try std.testing.expect(!try backref.isMatch("a\x01"));
}

test "parser: annex b character class escapes and shorthand ranges" {
    const allocator = std.testing.allocator;

    var outside = try Regex.compile(allocator, "\\c0");
    defer outside.deinit();
    try std.testing.expect(!try outside.isMatch("\x10"));
    try std.testing.expect(try outside.isMatch("\\c0"));

    var invalid_control = try Regex.compile(allocator, "\\c\u{0410}");
    defer invalid_control.deinit();
    try std.testing.expect(!try invalid_control.isMatch("c\u{0410}"));
    try std.testing.expect(try invalid_control.isMatch("\\c\u{0410}"));

    var control_digit = try Regex.compile(allocator, "[\\c0]");
    defer control_digit.deinit();
    try std.testing.expect(try control_digit.isMatch("\x10"));

    var control_underscore = try Regex.compile(allocator, "[\\c_]");
    defer control_underscore.deinit();
    try std.testing.expect(try control_underscore.isMatch("\x1f"));

    var invalid_control_class = try Regex.compile(allocator, "[\\c!]");
    defer invalid_control_class.deinit();
    try std.testing.expect(try invalid_control_class.isMatch("\\"));
    try std.testing.expect(try invalid_control_class.isMatch("c"));
    try std.testing.expect(try invalid_control_class.isMatch("!"));
    try std.testing.expect(!try invalid_control_class.isMatch("\x03"));

    var caret_literal = try Regex.compile(allocator, "[0-9A-Za-z_\\$(|)\\[\\]\\/\\\\^]");
    defer caret_literal.deinit();
    try std.testing.expect(try caret_literal.isMatch("^"));

    var decimal_range = try Regex.compile(allocator, "[\\d][\\12-\\14]{1,}[^\\d]");
    defer decimal_range.deinit();
    if (try decimal_range.find("line1\n\n\n\n\nline2")) |match| {
        var owned = match;
        defer owned.deinit(allocator);
        try std.testing.expectEqualStrings("1\n\n\n\n\nl", match.slice);
    } else return error.TestExpectedMatch;

    var range_left_shorthand = try Regex.compile(allocator, "[\\d-a]+");
    defer range_left_shorthand.deinit();
    if (try range_left_shorthand.find(":a0123456789-:")) |match| {
        var owned = match;
        defer owned.deinit(allocator);
        try std.testing.expectEqualStrings("a0123456789-", match.slice);
    } else return error.TestExpectedMatch;

    var range_right_shorthand = try Regex.compile(allocator, "[%-\\d]+");
    defer range_right_shorthand.deinit();
    if (try range_right_shorthand.find("&%0123456789-&")) |match| {
        var owned = match;
        defer owned.deinit(allocator);
        try std.testing.expectEqualStrings("%0123456789-", match.slice);
    } else return error.TestExpectedMatch;
}

test "parser: ordinary character classes allow an unescaped opening bracket" {
    const allocator = std.testing.allocator;

    var legacy = try Regex.compile(allocator, "^[\\s[]?shapgvba");
    defer legacy.deinit();
    try std.testing.expect(try legacy.isMatch("shapgvba"));
    try std.testing.expect(try legacy.isMatch("[shapgvba"));
    try std.testing.expect(try legacy.isMatch("\tshapgvba"));
    try std.testing.expect(!try legacy.isMatch("xshapgvba"));

    var unicode_mode = try Regex.compileWithFlags(allocator, "[[]", .{ .unicode = true });
    defer unicode_mode.deinit();
    try std.testing.expect(try unicode_mode.isMatch("["));

    try std.testing.expectError(
        RegexError.InvalidCharacterClass,
        Regex.compileWithFlags(allocator, "[[]", .{ .unicode_sets = true }),
    );
}

test "parser: annex b extended pattern characters are literals" {
    const allocator = std.testing.allocator;

    var bracket = try Regex.compile(allocator, "]");
    defer bracket.deinit();
    try std.testing.expect(try bracket.isMatch(" ]{}"));

    var left_brace = try Regex.compile(allocator, "{");
    defer left_brace.deinit();
    try std.testing.expect(try left_brace.isMatch(" ]{}"));

    var right_brace = try Regex.compile(allocator, "}");
    defer right_brace.deinit();
    try std.testing.expect(try right_brace.isMatch(" ]{}"));

    var braced_literal = try Regex.compile(allocator, "x{o}x");
    defer braced_literal.deinit();
    try std.testing.expect(try braced_literal.isMatch("x{o}x"));
}

// --- Complex pattern compilation ---

test "compiler: alternation with quantifiers" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^(ab+|cd*)e$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("abe"));
    try std.testing.expect(try regex.isMatch("abbbe"));
    try std.testing.expect(try regex.isMatch("ce"));
    try std.testing.expect(try regex.isMatch("cdddde"));
    try std.testing.expect(!try regex.isMatch("ae"));
    try std.testing.expect(!try regex.isMatch("de"));
}

test "compiler: character class in alternation" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^([0-9]+|[a-z]+)$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("123"));
    try std.testing.expect(try regex.isMatch("abc"));
    try std.testing.expect(!try regex.isMatch("abc123"));
    try std.testing.expect(!try regex.isMatch("ABC"));
}

test "compiler: optional group" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^colou?r$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("color"));
    try std.testing.expect(try regex.isMatch("colour"));
    try std.testing.expect(!try regex.isMatch("colouur"));
}

test "compiler: optional group with parentheses" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^(un)?happy$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("happy"));
    try std.testing.expect(try regex.isMatch("unhappy"));
    try std.testing.expect(!try regex.isMatch("unununhappy"));
}

test "compiler: multiple capture groups" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "(\\d{4})-(\\d{2})-(\\d{2})");
    defer regex.deinit();

    if (try regex.find("Today is 2024-01-15!")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqualStrings("2024-01-15", match.slice);
        try std.testing.expect(match.captures.len >= 3);
        try std.testing.expectEqualStrings("2024", match.captures[0]);
        try std.testing.expectEqualStrings("01", match.captures[1]);
        try std.testing.expectEqualStrings("15", match.captures[2]);
    } else {
        return error.TestExpectedMatch;
    }
}

// --- Anchored optimization edge cases ---

test "compiler: anchored pattern only tries position 0" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^abc");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("abcdef"));
    try std.testing.expect(!try regex.isMatch("xabc"));
    try std.testing.expect(!try regex.isMatch(""));
}

test "compiler: end-anchored pattern" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "abc$");
    defer regex.deinit();

    if (try regex.find("xyzabc")) |match| {
        var mut_match = match;
        defer mut_match.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 3), match.start);
    } else {
        return error.TestExpectedMatch;
    }
}

test "compiler: both anchors" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^exact$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("exact"));
    try std.testing.expect(!try regex.isMatch("not exact"));
    try std.testing.expect(!try regex.isMatch("exact not"));
    try std.testing.expect(!try regex.isMatch(""));
}

// --- Complex real-world patterns ---

test "compiler: password strength check" {
    const allocator = std.testing.allocator;
    var has_digit = try Regex.compile(allocator, "\\d");
    defer has_digit.deinit();
    var has_lower = try Regex.compile(allocator, "[a-z]");
    defer has_lower.deinit();
    var has_upper = try Regex.compile(allocator, "[A-Z]");
    defer has_upper.deinit();
    var min_length = try Regex.compile(allocator, ".{8,}");
    defer min_length.deinit();

    const password = "MyP4ssword";
    try std.testing.expect(try has_digit.isMatch(password));
    try std.testing.expect(try has_lower.isMatch(password));
    try std.testing.expect(try has_upper.isMatch(password));
    try std.testing.expect(try min_length.isMatch(password));

    const weak = "weak";
    try std.testing.expect(!try has_digit.isMatch(weak));
    try std.testing.expect(!try has_upper.isMatch(weak));
    try std.testing.expect(!try min_length.isMatch(weak));
}

test "compiler: CSV field extraction" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "[^,]+");
    defer regex.deinit();

    const matches = try regex.findAll(allocator, "foo,bar,baz");
    defer {
        for (matches) |*m| {
            var mut_m = m;
            mut_m.deinit(allocator);
        }
        allocator.free(matches);
    }

    try std.testing.expectEqual(@as(usize, 3), matches.len);
    try std.testing.expectEqualStrings("foo", matches[0].slice);
    try std.testing.expectEqualStrings("bar", matches[1].slice);
    try std.testing.expectEqualStrings("baz", matches[2].slice);
}

test "compiler: whitespace normalization via replaceAll" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "\\s+");
    defer regex.deinit();

    const result = try regex.replaceAll(allocator, "  hello   world  ", " ");
    defer allocator.free(result);
    try std.testing.expectEqualStrings(" hello world ", result);
}

// --- Edge: pattern with only anchors ---

test "compiler: pattern with only ^ anchor" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^");
    defer regex.deinit();

    // ^ matches at position 0 of any string (matches zero-width)
    try std.testing.expect(try regex.isMatch("anything"));
    try std.testing.expect(try regex.isMatch(""));
}

test "compiler: pattern with only $ anchor" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "$");
    defer regex.deinit();

    // $ matches at end of any string (zero-width)
    try std.testing.expect(try regex.isMatch("anything"));
    try std.testing.expect(try regex.isMatch(""));
}

// --- Dot with quantifiers ---

test "compiler: dot plus" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^.+$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("a"));
    try std.testing.expect(try regex.isMatch("abc"));
    try std.testing.expect(!try regex.isMatch(""));
}

test "compiler: dot question" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^.?$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch(""));
    try std.testing.expect(try regex.isMatch("a"));
    try std.testing.expect(!try regex.isMatch("ab"));
}

test "compiler: dot repeat" {
    const allocator = std.testing.allocator;
    var regex = try Regex.compile(allocator, "^.{3}$");
    defer regex.deinit();

    try std.testing.expect(try regex.isMatch("abc"));
    try std.testing.expect(try regex.isMatch("123"));
    try std.testing.expect(!try regex.isMatch("ab"));
    try std.testing.expect(!try regex.isMatch("abcd"));
}

test "parser: escaped hyphens stay class atoms rather than range operators" {
    const allocator = std.testing.allocator;
    const cases = .{
        .{ "[+\\-!]", "+-!", "\"#$%&'()*" },
        .{ "[a\\-z]", "a-z", "bcmny" },
        .{ "[a\\x2dz]", "a-z", "bcmny" },
        .{ "[a\\u002dz]", "a-z", "bcmny" },
        .{ "[!\\-+]", "!-+", "\"#$%&'()*" },
        .{ "[a-c]", "abc", "-dz" },
        .{ "[\\--\\/]", "-./", "+0a" },
    };
    inline for (cases) |case| {
        inline for (.{ common.CompileFlags{}, common.CompileFlags{ .ecmascript = true }, common.CompileFlags{ .ecmascript = true, .unicode = true }, common.CompileFlags{ .ecmascript = true, .unicode = true, .unicode_sets = true } }) |flags| {
            var re = try Regex.compileWithFlags(allocator, case[0], flags);
            defer re.deinit();
            for (case[1]) |c| try std.testing.expect(try re.isMatch(&.{c}));
            for (case[2]) |c| try std.testing.expect(!try re.isMatch(&.{c}));
        }
    }
}

test "backtrack: exhausted budget is an error across public searches" {
    const allocator = std.testing.allocator;
    const input = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaX";
    var re = try Regex.compileWithFlags(allocator, "^(?!.+X)", .{ .ecmascript = true });
    defer re.deinit();
    try std.testing.expect(re.backtrack_engine != null);
    re.backtrack_engine.?.max_steps = 25;
    try std.testing.expectError(error.Timeout, re.isMatch(input));
    try std.testing.expectError(error.Timeout, re.find(input));
    try std.testing.expectError(error.Timeout, re.findFrom(input, 0));
    try std.testing.expectError(error.Timeout, re.findAll(allocator, input));
    try std.testing.expectError(error.Timeout, re.count(input));
    try std.testing.expectError(error.Timeout, re.countMatchingLines(input));
    var matcher = re.matcher();
    defer matcher.deinit();
    try std.testing.expectError(error.Timeout, matcher.isMatch(input));
    try std.testing.expectError(error.Timeout, matcher.find(input));
    try std.testing.expectError(error.Timeout, matcher.findAll(allocator, input));
    try std.testing.expectError(error.Timeout, matcher.count(input));
    try std.testing.expectError(error.Timeout, re.replace(allocator, input, "BAD"));
    try std.testing.expectError(error.Timeout, re.replaceAll(allocator, input, "BAD"));
    try std.testing.expectError(error.Timeout, re.split(allocator, input));
    var iter = re.iterator(input);
    try std.testing.expectError(error.Timeout, iter.next(allocator));

    re.backtrack_engine.?.max_steps = 10000;
    try std.testing.expect(!try re.isMatch(input));
    try std.testing.expect((try re.find(input)) == null);
    iter.reset();
    try std.testing.expect((try iter.next(allocator)) == null);
    try std.testing.expect(try re.isMatch("aaaa"));
}

test "backtrack: budget exhaustion preserves partial cleanup and offset searches" {
    const allocator = std.testing.allocator;
    const input = "zaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaX";
    var re = try Regex.compileWithFlags(allocator, "(z)|(?!.+X)", .{ .ecmascript = true });
    defer re.deinit();
    re.backtrack_engine.?.max_steps = 25;
    // A capture-bearing first match must be freed when a later search times out.
    try std.testing.expectError(error.Timeout, re.findAll(allocator, input));
    try std.testing.expectError(error.Timeout, re.findFrom(input, 1));
    var matcher = re.matcher();
    defer matcher.deinit();
    try std.testing.expectError(error.Timeout, matcher.findFrom(input, 1));

    var positive = try Regex.compileWithFlags(allocator, "(?=a+X)", .{ .ecmascript = true });
    defer positive.deinit();
    positive.backtrack_engine.?.max_steps = 25;
    try std.testing.expectError(error.Timeout, positive.isMatch(input));
    positive.backtrack_engine.?.max_steps = 10000;
    try std.testing.expect(try positive.isMatch(input));
}

test "backtrack: exact budget succeeds and iterator initializes its own input" {
    const allocator = std.testing.allocator;
    // A fixed literal lookaround now runs on the NFA, so these use an
    // alternation inside the assertion to stay on the backtracker.
    var re = try Regex.compileWithFlags(allocator, "(?!a|c)", .{ .ecmascript = true });
    defer re.deinit();
    try std.testing.expect(try re.isMatch("b"));
    const needed = (try re.searchSteps("b")).?;
    try std.testing.expect(needed > 0);
    re.backtrack_engine.?.max_steps = needed;
    try std.testing.expect(try re.isMatch("b"));
    try std.testing.expectEqual(needed, (try re.searchSteps("b")).?);
    re.backtrack_engine.?.max_steps = needed - 1;
    try std.testing.expectError(error.Timeout, re.isMatch("b"));

    var capture = try Regex.compileWithFlags(allocator, "(a)(?=b|c)", .{ .ecmascript = true });
    defer capture.deinit();
    var prior = (try capture.find("ab")).?;
    prior.deinit(allocator);
    var iter = capture.iterator("zab");
    var hit = (try iter.next(allocator)).?;
    defer hit.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), hit.start);
    try std.testing.expectEqual(@as(usize, 2), hit.end);
    try std.testing.expectEqualStrings("a", hit.slice);
    try std.testing.expectEqualStrings("a", hit.captures[0]);
    try std.testing.expect((try iter.next(allocator)) == null);
}

test "backtrack: critical patterns compile for ECMAScript only" {
    inline for (.{ "(a+)+\\1", "(a*)*\\1" }) |pattern| {
        var re = try Regex.compileWithFlags(std.testing.allocator, pattern, .{ .ecmascript = true });
        re.deinit();
        try std.testing.expectError(error.PatternTooComplex, Regex.compile(std.testing.allocator, pattern));
    }
}

test "backtrack: a single required repetition preserves inner choices" {
    const allocator = std.testing.allocator;
    var negative = try Regex.compileWithFlags(allocator, "^(?!(?:a?){1}a$)", .{ .ecmascript = true });
    defer negative.deinit();
    try std.testing.expect(!try negative.isMatch("a"));
    var positive = try Regex.compileWithFlags(allocator, "^(?=(?:a?){1}a$)", .{ .ecmascript = true });
    defer positive.deinit();
    try std.testing.expect(try positive.isMatch("a"));
}

test "backtrack: single repeats preserve reverse captures and modifier scopes" {
    const allocator = std.testing.allocator;
    const Case = struct { pattern: []const u8, input: []const u8, index: usize, captures: []const []const u8 };
    const cases = [_]Case{
        .{ .pattern = "^(?=(a?){1}(a)$)", .input = "a", .index = 0, .captures = &.{ "", "a" } },
        .{ .pattern = "^(?=(aa|a){1}?(a)$)", .input = "aa", .index = 0, .captures = &.{ "a", "a" } },
        .{ .pattern = "(?<=a(a?){1})$", .input = "a", .index = 1, .captures = &.{""} },
        .{ .pattern = "(?<=a(a??){1})$", .input = "a", .index = 1, .captures = &.{""} },
        .{ .pattern = "(?<=a(aa|a){1})$", .input = "aa", .index = 2, .captures = &.{"a"} },
        .{ .pattern = "^(a?){1}a\\1$", .input = "a", .index = 0, .captures = &.{""} },
        .{ .pattern = "^(?=(?i:a?){1}a$)", .input = "Aa", .index = 0, .captures = &.{} },
        .{ .pattern = "(?<=a(?i:a?){1})$", .input = "aA", .index = 2, .captures = &.{} },
    };
    for (cases) |case| {
        inline for (.{ false, true }) |unicode| {
            var re = try Regex.compileWithFlags(allocator, case.pattern, .{ .ecmascript = true, .unicode = unicode });
            defer re.deinit();
            var hit = (try re.find(case.input)).?;
            defer hit.deinit(allocator);
            try std.testing.expectEqual(case.index, hit.start);
            try std.testing.expectEqual(case.captures.len, hit.captures.len);
            for (case.captures, 0..) |expected, i| {
                try std.testing.expect(hit.captures_present[i]);
                try std.testing.expectEqualStrings(expected, hit.captures[i]);
            }
        }
    }
}

test "backtrack: fixed required repeats retain noncapturing choices" {
    const allocator = std.testing.allocator;
    const cases = .{
        .{ "^(?!(?:a?){2}a{2}$)", "aa", false },
        .{ "^(?=(?:a?){2}a{2}$)", "aa", true },
        .{ "^(?=(?:aa|a){2}a$)", "aaa", true },
        .{ "(?<=^a(?:a?){2})$", "a", true },
        .{ "(?<!^a(?:a?){2})$", "a", false },
        .{ "(?:(?=a)(?:aa|a)){2}", "aa", true },
        .{ "(?<=(?:(?:aa|a)(?<=a)){2})$", "aa", true },
    };
    inline for (cases) |case| {
        var re = try Regex.compileWithFlags(allocator, case[0], .{ .ecmascript = true });
        defer re.deinit();
        try std.testing.expectEqual(case[2], try re.isMatch(case[1]));
    }
}

test "backtrack: fixed choices report allocation failure and reset search state" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "^(?=(?:a?){2}a{2}$)", .{ .ecmascript = true });
    defer re.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    re.backtrack_engine.?.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, re.isMatch("aa"));
    re.backtrack_engine.?.allocator = allocator;
    try std.testing.expect(try re.isMatch("aa"));
    try std.testing.expect(re.backtrack_engine.?.match_error == null);
}

test "backtrack: fixed empty iterations still consume the search budget" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "(?=(?:a{0}){1000000}b?)", .{ .ecmascript = true });
    defer re.deinit();
    re.backtrack_engine.?.max_steps = 50;
    try std.testing.expectError(error.Timeout, re.isMatch(""));
}

test "backtrack: direct fixed repeats preserve child priority and outer captures" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "((?:(?=a)(?:a|aa)){2})", .{ .ecmascript = true });
    defer re.deinit();
    var hit = (try re.find("aaaa")).?;
    defer hit.deinit(allocator);
    try std.testing.expectEqualStrings("aa", hit.slice);
    try std.testing.expectEqualStrings("aa", hit.captures[0]);
    try std.testing.expect(hit.captures_present[0]);
}

test "backtrack: exact repeats backtrack while preserving final captures" {
    const allocator = std.testing.allocator;
    var positive = try Regex.compileWithFlags(allocator, "^(?=(a?){2}a{2}$)", .{ .ecmascript = true });
    defer positive.deinit();
    const found = try positive.find("aa");
    try std.testing.expect(found != null);
    var hit = found.?;
    defer hit.deinit(allocator);
    try std.testing.expect(hit.captures_present[0]);
    try std.testing.expectEqualStrings("", hit.captures[0]);
    var negative = try Regex.compileWithFlags(allocator, "^(?!(a?){2}a{2}$)", .{ .ecmascript = true });
    defer negative.deinit();
    try std.testing.expect(!try negative.isMatch("aa"));
}

test "backtrack: failed alternatives do not leak captured strings" {
    const allocator = std.testing.allocator;
    inline for (.{ "^(?=(a)c|(a)$)", "^(?=((a)c|(a)){2}$)" }, .{ "a", "aca" }) |pattern, input| {
        var re = try Regex.compileWithFlags(allocator, pattern, .{ .ecmascript = true });
        defer re.deinit();
        const found = try re.find(input);
        try std.testing.expect(found != null);
        var hit = found.?;
        defer hit.deinit(allocator);
        const failed_capture: usize = if (hit.captures.len == 2) 0 else 1;
        try std.testing.expect(!hit.captures_present[failed_capture]);
        try std.testing.expectEqualStrings("a", hit.captures[hit.captures.len - 1]);
    }
}

test "backtrack: capturing fixed repeats retain resource failure and recover" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "^(?=(a?){2}a{2}$)", .{ .ecmascript = true });
    defer re.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    re.backtrack_engine.?.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, re.find("aa"));
    re.backtrack_engine.?.allocator = allocator;
    var hit = (try re.find("aa")).?;
    defer hit.deinit(allocator);
    try std.testing.expect(hit.captures_present[0]);
    try std.testing.expectEqualStrings("", hit.captures[0]);

    var empty = try Regex.compileWithFlags(allocator, "(?=(()?){1000000}b?)", .{ .ecmascript = true });
    defer empty.deinit();
    empty.backtrack_engine.?.max_steps = 50;
    try std.testing.expectError(error.Timeout, empty.isMatch(""));
}

test "backtrack: fixed capture reconstruction respects greediness and nesting" {
    const allocator = std.testing.allocator;
    const Case = struct { pattern: []const u8, input: []const u8, index: ?usize, captures: []const ?[]const u8 };
    const cases = [_]Case{
        .{ .pattern = "^(?=(a?){2}$)", .input = "a", .index = 0, .captures = &.{""} },
        .{ .pattern = "^(?=(a??){2}$)", .input = "a", .index = 0, .captures = &.{"a"} },
        .{ .pattern = "(?<=^(a?){2})$", .input = "a", .index = 1, .captures = &.{""} },
        .{ .pattern = "(?<=^(a??){2})$", .input = "a", .index = 1, .captures = &.{"a"} },
        .{ .pattern = "^(?=((a)?b){2}$)", .input = "abb", .index = 0, .captures = &.{ "b", null } },
        .{ .pattern = "^(?=((a)|(b)){2}$)", .input = "ab", .index = 0, .captures = &.{ "b", null, "b" } },
        .{ .pattern = "^(?=(?<part>a??){2}$)", .input = "a", .index = 0, .captures = &.{"a"} },
        .{ .pattern = "(?<=^a(?i:(a??)){2})$", .input = "aA", .index = 2, .captures = &.{"A"} },
        .{ .pattern = "(?<=^a(?i:(a??)){2})$", .input = "Aa", .index = null, .captures = &.{} },
        .{ .pattern = "^(?=(()?){2}$)", .input = "", .index = 0, .captures = &.{ "", null } },
    };
    for (cases) |case| {
        inline for (.{ false, true }) |unicode| {
            var re = try Regex.compileWithFlags(allocator, case.pattern, .{ .ecmascript = true, .unicode = unicode });
            defer re.deinit();
            const found = try re.find(case.input);
            if (case.index) |index| {
                try std.testing.expect(found != null);
                var hit = found.?;
                defer hit.deinit(allocator);
                try std.testing.expectEqual(index, hit.start);
                try std.testing.expectEqual(case.captures.len, hit.captures.len);
                for (case.captures, 0..) |expected, i| {
                    if (expected) |text| {
                        try std.testing.expect(hit.captures_present[i]);
                        try std.testing.expectEqualStrings(text, hit.captures[i]);
                    } else try std.testing.expect(!hit.captures_present[i]);
                }
            } else try std.testing.expect(found == null);
        }
    }
}

test "backtrack: bounded required repeats preserve ordered alternatives" {
    const allocator = std.testing.allocator;
    const cases = .{
        .{ "^(?=(?:a?){2,3}a{2}$)", "aa", true },
        .{ "^(?!(?:a?){2,3}a{2}$)", "aa", false },
        .{ "^(?=(a?){2,3}a{2}$)", "aa", true },
        .{ "(?<=^a(?:a?){2,3})$", "a", true },
    };
    inline for (cases) |case| {
        var re = try Regex.compileWithFlags(allocator, case[0], .{ .ecmascript = true });
        defer re.deinit();
        try std.testing.expectEqual(case[2], try re.isMatch(case[1]));
    }
}

test "backtrack: bounded repeats preserve depth first priority and final spans" {
    const allocator = std.testing.allocator;
    const Case = struct { pattern: []const u8, input: []const u8, index: usize = 0, text: []const u8 = "", captures: []const ?[]const u8, spans: []const ?[2]usize };
    const cases = [_]Case{
        .{ .pattern = "(abc|a|bcXYZ){1,3}(?=)", .input = "abcXYZ", .text = "abc", .captures = &.{"abc"}, .spans = &.{.{ 0, 3 }} },
        .{ .pattern = "^(a|aa){1,3}?$", .input = "aaa", .text = "aaa", .captures = &.{"a"}, .spans = &.{.{ 2, 3 }} },
        .{ .pattern = "^(a?){0,2}$", .input = "a", .text = "a", .captures = &.{"a"}, .spans = &.{.{ 0, 1 }} },
        .{ .pattern = "(?<=a(?:(a)|(b)){0,2})$", .input = "aa", .index = 2, .captures = &.{ "a", null }, .spans = &.{ .{ 1, 2 }, null } },
        .{ .pattern = "^(?=((a)?b){1,3}$)", .input = "abb", .captures = &.{ "b", null }, .spans = &.{ .{ 2, 3 }, null } },
        .{ .pattern = "^(a??){0,2}?", .input = "", .captures = &.{null}, .spans = &.{null} },
        .{ .pattern = "^(a?){2,3}$", .input = "", .captures = &.{""}, .spans = &.{.{ 0, 0 }} },
        .{ .pattern = "^(?=(?i:(a?)){1,3}aa$)", .input = "AAaa", .captures = &.{"A"}, .spans = &.{.{ 1, 2 }} },
        .{ .pattern = "(?<=^a(?i:(a??)){1,3})$", .input = "aAA", .index = 3, .captures = &.{"A"}, .spans = &.{.{ 1, 2 }} },
    };
    for (cases) |case| {
        inline for (.{ false, true }) |unicode| {
            var re = try Regex.compileWithFlags(allocator, case.pattern, .{ .ecmascript = true, .unicode = unicode });
            defer re.deinit();
            const found = try re.find(case.input);
            try std.testing.expect(found != null);
            var hit = found.?;
            defer hit.deinit(allocator);
            try std.testing.expectEqual(case.index, hit.start);
            try std.testing.expectEqualStrings(case.text, hit.slice);
            try std.testing.expectEqual(case.captures.len, hit.captures.len);
            for (case.captures, case.spans, 0..) |expected, span, i| {
                if (expected) |text| {
                    try std.testing.expect(hit.captures_present[i]);
                    try std.testing.expectEqualStrings(text, hit.captures[i]);
                    try std.testing.expectEqual(span.?, hit.capture_spans[i]);
                } else try std.testing.expect(!hit.captures_present[i]);
            }
        }
    }
}

test "backtrack: bounded repeat failures clean up and preserve resource errors" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "^(?=(a?){2,3}a{2}$)", .{ .ecmascript = true });
    defer re.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    re.backtrack_engine.?.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, re.find("aa"));
    re.backtrack_engine.?.allocator = allocator;
    const found = try re.find("aa");
    try std.testing.expect(found != null);
    var hit = found.?;
    defer hit.deinit(allocator);
    try std.testing.expect(hit.captures_present[0]);
    try std.testing.expectEqualStrings("", hit.captures[0]);
    inline for (.{ "(?=(()?){1000000,1000001}b?)", "(?<=(()?){1000000,1000001})" }) |pattern| {
        var empty = try Regex.compileWithFlags(allocator, pattern, .{ .ecmascript = true });
        defer empty.deinit();
        empty.backtrack_engine.?.max_steps = 50;
        try std.testing.expectError(error.Timeout, empty.isMatch(""));
    }
}

test "backtrack: bounded repeats match long input within an unchanged budget" {
    const allocator = std.testing.allocator;
    const input: [200]u8 = @splat('a');
    var re = try Regex.compileWithFlags(allocator, "(a|aa){1,1000}(?=)", .{ .ecmascript = true });
    defer re.deinit();
    re.backtrack_engine.?.max_steps = 5000;
    const found = try re.find(&input);
    try std.testing.expect(found != null);
    var hit = found.?;
    defer hit.deinit(allocator);
    try std.testing.expectEqualStrings(&input, hit.slice);
    try std.testing.expectEqualStrings("a", hit.captures[0]);
}

test "backtrack: continuations retain distinct captures at equal endpoints" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "^(a|aa){2}\\1$", .{ .ecmascript = true });
    defer re.deinit();
    const found = try re.find("aaaa");
    try std.testing.expect(found != null);
    var hit = found.?;
    defer hit.deinit(allocator);
    try std.testing.expectEqualStrings("aaaa", hit.slice);
    try std.testing.expectEqualStrings("a", hit.captures[0]);
    try std.testing.expectEqual([2]usize{ 2, 3 }, hit.capture_spans[0]);
}

test "backtrack: continuation allocation failures are reported and cleaned up" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var re = try Regex.compileWithFlags(std.testing.allocator, "^((a)|(a)){2}\\3$", .{ .ecmascript = true });
            defer re.deinit();
            re.backtrack_engine.?.allocator = allocator;
            defer re.backtrack_engine.?.allocator = std.testing.allocator;
            const found = try re.find("aaa");
            try std.testing.expect(found != null);
            var hit = found.?;
            defer hit.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("a", hit.captures[2]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "backtrack: continuations preserve empty backrefs and atomic assertions" {
    const allocator = std.testing.allocator;
    const Case = struct { pattern: []const u8, input: []const u8, index: ?usize = 0, text: []const u8 = "", captures: []const ?[]const u8 = &.{} };
    const cases = [_]Case{
        .{ .pattern = "^(a|aa){0,2}\\1$", .input = "", .captures = &.{null} },
        .{ .pattern = "(a)?\\1", .input = "a", .captures = &.{null} },
        .{ .pattern = "(?=(a+))a*b\\1", .input = "baabac", .index = 2, .text = "aba", .captures = &.{"a"} },
        .{ .pattern = "(?=(a|aa))\\1a", .input = "aaa", .text = "aa", .captures = &.{"a"} },
        .{ .pattern = "(?!(a))\\1b", .input = "b", .text = "b", .captures = &.{null} },
        .{ .pattern = "(?<=(a)\\1)$", .input = "aa", .index = 2, .captures = &.{"a"} },
        .{ .pattern = "(?<=\\1(a))$", .input = "aa", .index = 2, .captures = &.{"a"} },
        .{ .pattern = "(?:(?i:(a))b|(A))\\1\\2", .input = "AA", .text = "AA", .captures = &.{ null, "A" } },
        .{ .pattern = "(?:(?i:(a))b|(A))\\1\\2", .input = "Aa", .index = null },
    };
    for (cases) |case| {
        inline for (.{ false, true }) |unicode| {
            var re = try Regex.compileWithFlags(allocator, case.pattern, .{ .ecmascript = true, .unicode = unicode });
            defer re.deinit();
            const found = try re.find(case.input);
            if (case.index) |index| {
                try std.testing.expect(found != null);
                var hit = found.?;
                defer hit.deinit(allocator);
                try std.testing.expectEqual(index, hit.start);
                try std.testing.expectEqualStrings(case.text, hit.slice);
                try std.testing.expectEqual(case.captures.len, hit.captures.len);
                for (case.captures, 0..) |expected, i| {
                    if (expected) |text| {
                        try std.testing.expect(hit.captures_present[i]);
                        try std.testing.expectEqualStrings(text, hit.captures[i]);
                    } else try std.testing.expect(!hit.captures_present[i]);
                }
            } else try std.testing.expect(found == null);
        }
    }
}

test "backtrack: continuations preserve exhaustion errors and search recovery" {
    const allocator = std.testing.allocator;
    inline for (.{ "(?=(()?){1000000}\\1)", "(?!(a?){1000000}\\1)", "(?<=(()?){1000000}\\1)" }) |pattern| {
        var re = try Regex.compileWithFlags(allocator, pattern, .{ .ecmascript = true });
        defer re.deinit();
        re.backtrack_engine.?.max_steps = 50;
        try std.testing.expectError(error.Timeout, re.isMatch(""));
        try std.testing.expectError(error.Timeout, re.find(""));
        try std.testing.expectError(error.Timeout, re.findAll(allocator, ""));
        try std.testing.expectError(error.Timeout, re.count(""));
    }
    var re = try Regex.compileWithFlags(allocator, "^(a|aa){2}\\1$", .{ .ecmascript = true });
    defer re.deinit();
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    re.backtrack_engine.?.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, re.find("aaaa"));
    re.backtrack_engine.?.allocator = allocator;
    re.backtrack_engine.?.max_steps = 1;
    try std.testing.expectError(error.Timeout, re.find("aaaa"));
    re.backtrack_engine.?.max_steps = 10000;
    try std.testing.expect(try re.isMatch("aaaa"));
}

test "backtrack: literal prefilter skips impossible starts without spending match budget" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 4096);
    defer allocator.free(input);
    @memset(input, 'x');
    var re = try Regex.compileWithFlags(allocator, "==(.+?)==", .{ .ecmascript = true });
    defer re.deinit();
    re.backtrack_engine.?.max_steps = 100;
    try std.testing.expect((try re.find(input)) == null);
    @memcpy(input[4000..4007], "==yes==");
    input[4007] = '\n';
    var found = (try re.find(input)).?;
    defer found.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 4000), found.start);
    try std.testing.expectEqualStrings("yes", found.captures[0]);
    try std.testing.expect((try re.findFrom(input, 4001)) == null);
}

test "backtrack: literal prefilter preserves scoped flags assertions and capture choices" {
    const allocator = std.testing.allocator;
    const cases = .{
        .{ "(?i:ab)(.+?)!", "xxABok!", @as(usize, 2), "ok" },
        .{ "ab(?i:cd)(.+?)!", "xxabCDok!", @as(usize, 2), "ok" },
        .{ "ab(.+?)!", "xxABok!", @as(usize, 2), "ok" },
        .{ "(?<=x)ab(.+?)!", "yabno!xabok!", @as(usize, 7), "ok" },
        .{ "ab(a|aa){2}\\1", "xxabaaaa", @as(usize, 2), "a" },
        .{ "ab(.+?)!|CD(.+?)!", "xxCDok!", @as(usize, 2), "" },
        .{ "é(.+?)!", "xxéok!", @as(usize, 2), "ok" },
    };
    inline for (cases, 0..) |c, i| {
        var re = try Regex.compileWithFlags(allocator, c[0], .{ .ecmascript = true, .unicode = true, .case_insensitive = i == 2 });
        defer re.deinit();
        var found = (try re.find(c[1])).?;
        defer found.deinit(allocator);
        try std.testing.expectEqual(c[2], found.start);
        try std.testing.expectEqualStrings(c[3], found.captures[0]);
    }
}

// Every start has a small share of its own, so that a long text is not taken
// for a runaway match. What a start takes beyond it adds up over the search.
test "backtrack: literal prefilter retains one budget across candidate starts" {
    const allocator = std.testing.allocator;
    var re = try Regex.compileWithFlags(allocator, "==(.+?)==", .{ .ecmascript = true });
    defer re.deinit();
    re.backtrack_engine.?.max_steps = 100;
    re.backtrack_engine.?.steps_per_start = 2;
    try std.testing.expectError(error.Timeout, re.find("==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n==x\n"));
    var found = (try re.find("==yes==")).?;
    defer found.deinit(allocator);
    try std.testing.expectEqualStrings("yes", found.captures[0]);
}

test "backtrack: lazy captures try the continuation before enumerating the tail" {
    const allocator = std.testing.allocator;
    const input = try allocator.alloc(u8, 4096);
    defer allocator.free(input);
    @memset(input, 'x');
    @memcpy(input[0..7], "==yes==");
    var re = try Regex.compileWithFlags(allocator, "==(.+?)==", .{ .ecmascript = true });
    defer re.deinit();
    re.backtrack_engine.?.max_steps = 100;
    var found = (try re.find(input)).?;
    defer found.deinit(allocator);
    try std.testing.expectEqualStrings("==yes==", found.slice);
    try std.testing.expectEqualStrings("yes", found.captures[0]);
}

// A literal written out longhand is a sequence one node deep per byte. The
// post-parse validators and the compile-time analyses walk it along its spine;
// they used to recurse into both children of every node and overflowed the
// stack at about 20,000 bytes (#48).
test "parser: long flat patterns compile on every path" {
    const allocator = std.testing.allocator;
    const regex = @import("regex");
    const n = 60_000;
    const text = try allocator.alloc(u8, n);
    defer allocator.free(text);
    for (text, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    const Shape = struct { prefix: []const u8, suffix: []const u8 };
    const shapes = [_]Shape{
        .{ .prefix = "", .suffix = "" },
        .{ .prefix = "(", .suffix = ")" },
        .{ .prefix = "(?<long>", .suffix = ")" },
        .{ .prefix = "(?:", .suffix = ")+" },
        .{ .prefix = "\\b", .suffix = "z*\\b" },
    };
    for (shapes) |shape| {
        const p = try std.mem.concat(allocator, u8, &.{ shape.prefix, text, shape.suffix });
        defer allocator.free(p);
        var re = try Regex.compile(allocator, p);
        defer re.deinit();
        try std.testing.expect(try re.isMatch(text));
        try std.testing.expect(!try re.isMatch(text[1..]));

        var bytes = try Regex.compileWithFlags(allocator, p, .{ .bytes = true, .case_insensitive = true });
        defer bytes.deinit();
        try std.testing.expect(try bytes.isMatch(text));

        var program = try regex.Program.compile(allocator, p, .{ .bytes = true });
        defer program.deinit(allocator);
        var scratch = try regex.Scratch.init(allocator, &program);
        defer scratch.deinit(allocator);
        const span = (try program.find(&scratch, text)).?;
        try std.testing.expectEqual(@as(usize, 0), span.start);
        try std.testing.expectEqual(@as(usize, n), span.end);

        var factors = (try regex.requiredFactors(allocator, p, .{}, .{})).?;
        factors.deinit(allocator);
    }
}

// `{,n}` is `{0,n}` in Perl 5.34+, PCRE2 10.43+ and YARA, and literal text
// in ECMAScript (Annex B) and older PCRE2. zig-regex's default dialect
// follows PCRE2 and YARA; `{,}` stays literal everywhere (#51).
test "parser: {,n} is {0,n} outside ECMAScript" {
    const allocator = std.testing.allocator;
    const regex = @import("regex");
    const Case = struct { pattern: []const u8, input: []const u8, default: ?[2]usize, ecma: ?[2]usize };
    const cases = [_]Case{
        .{ .pattern = "xa{,2}y", .input = "xaay", .default = .{ 0, 4 }, .ecma = null },
        .{ .pattern = "xa{,2}y", .input = "xaaay", .default = null, .ecma = null },
        .{ .pattern = "xa{,2}y", .input = "xa{,2}y", .default = null, .ecma = .{ 0, 7 } },
        .{ .pattern = "xa{,0}y", .input = "xy", .default = .{ 0, 2 }, .ecma = null },
        .{ .pattern = "xa{,2}?", .input = "xaa", .default = .{ 0, 1 }, .ecma = null },
        .{ .pattern = "xa{,}y", .input = "xa{,}y", .default = .{ 0, 6 }, .ecma = .{ 0, 6 } },
        .{ .pattern = "x{,2", .input = "x{,2", .default = .{ 0, 4 }, .ecma = .{ 0, 4 } },
        .{ .pattern = "\\/gate\\.php\\?token=.{,10}&host=", .input = "GET /gate.php?token=abc&host=x", .default = .{ 4, 29 }, .ecma = null },
    };
    for (cases) |c| {
        for ([_]common.CompileFlags{ .{}, .{ .bytes = true }, .{ .ecmascript = true } }) |flags| {
            var re = try Regex.compileWithFlags(allocator, c.pattern, flags);
            defer re.deinit();
            const want = if (flags.ecmascript) c.ecma else c.default;
            var found = try re.find(c.input);
            defer if (found) |*m| m.deinit(allocator);
            errdefer std.debug.print("{s} flags {any}\n", .{ c.pattern, flags });
            if (want) |w| {
                try std.testing.expectEqual(w[0], found.?.start);
                try std.testing.expectEqual(w[1], found.?.end);
            } else try std.testing.expect(found == null);
        }
    }
    // The same in a byte-mode program, both match kinds.
    var program = try regex.Program.compileWithOptions(allocator, "MZ.{,4}PE", .{ .bytes = true, .dot_all = true }, .{ .match_kind = .leftmost_first });
    defer program.deinit(allocator);
    var scratch = try regex.Scratch.init(allocator, &program);
    defer scratch.deinit(allocator);
    try std.testing.expect(try program.isMatch(&scratch, "MZ\x90\x00PE"));
    try std.testing.expect(!try program.isMatch(&scratch, "MZ\x90\x00\x00\x00\x00PE"));
    try std.testing.expectError(RegexError.InvalidQuantifier, Regex.compile(allocator, "a{,3}{,2}"));
}

// PCRE's and Python's `(?P=name)` is a named backreference, like `\k<name>`;
// `(?P<name>...)` enables `\k<name>` as `(?<name>...)` does (#51).
test "parser: (?P=name) is a named backreference" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "(?P<n>ab)c(?P=n)", "(?P<n>ab)c\\k<n>", "(?<n>ab)c(?P=n)" }) |pattern| {
        var re = try Regex.compileWithFlags(allocator, pattern, .{ .bytes = true });
        defer re.deinit();
        var m = (try re.find("xabcabd")).?;
        defer m.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), m.start);
        try std.testing.expectEqual(@as(usize, 6), m.end);
        try std.testing.expect(try re.find("abcaa") == null);
    }
    try std.testing.expectError(RegexError.InvalidBackreference, Regex.compile(allocator, "(?P<n>x)(?P=m)"));
    try std.testing.expectError(RegexError.InvalidBackreference, Regex.compile(allocator, "(?P=m)"));
    try std.testing.expectError(RegexError.UnexpectedCharacter, Regex.compileWithFlags(allocator, "(?<n>x)(?P=n)", .{ .ecmascript = true }));
}

// Atomic groups (PCRE, Perl): once the body matches, later failure does not
// retry it. Results checked against PCRE2 10.49.
test "regex: atomic groups" {
    const allocator = std.testing.allocator;
    const regex = @import("regex");
    const Case = struct { pattern: []const u8, input: []const u8, want: ?[2]usize };
    const cases = [_]Case{
        .{ .pattern = "(?>a+)a", .input = "aaaa", .want = null },
        .{ .pattern = "(?>a+)b", .input = "aaab", .want = .{ 0, 4 } },
        .{ .pattern = "(?>ab|a)c", .input = "abc", .want = .{ 0, 3 } },
        .{ .pattern = "(?>a|ab)c", .input = "abc", .want = null },
        .{ .pattern = "(?>.*)x", .input = "abx", .want = null },
        .{ .pattern = "a(?>b*?)c", .input = "abbc", .want = null },
        .{ .pattern = "(?>(a)\\1)+", .input = "aabb aaaa", .want = .{ 0, 2 } },
        .{ .pattern = "x(?>abc)y", .input = "xabcy", .want = .{ 0, 5 } },
    };
    for (cases) |c| {
        var re = try Regex.compileWithFlags(allocator, c.pattern, .{ .bytes = true });
        defer re.deinit();
        var found = try re.find(c.input);
        defer if (found) |*m| m.deinit(allocator);
        errdefer std.debug.print("{s} on {s}\n", .{ c.pattern, c.input });
        if (c.want) |w| {
            try std.testing.expectEqual(w[0], found.?.start);
            try std.testing.expectEqual(w[1], found.?.end);
        } else try std.testing.expect(found == null);
    }
    // One match length means one end: the linear engines take it as a plain
    // group; anything else needs a backtracker.
    var fixed = try regex.Program.compile(allocator, "x(?>abc|d[ef]g)y", .{ .bytes = true });
    defer fixed.deinit(allocator);
    try std.testing.expectError(error.UnsupportedByProgram, regex.Program.compile(allocator, "(?>a+)b", .{ .bytes = true }));
    try std.testing.expectError(RegexError.UnexpectedCharacter, Regex.compileWithFlags(allocator, "(?>a)", .{ .ecmascript = true }));
}

test "parser: an escaped hyphen in a class is not a range (#22)" {
    const allocator = std.testing.allocator;
    const flag_sets = [_]common.CompileFlags{ .{}, .{ .ecmascript = true }, .{ .unicode = true }, .{ .unicode_sets = true }, .{ .bytes = true } };
    for (flag_sets) |flags| for ([_][]const u8{ "[a\\-c]", "[ac\\-]", "[\\-ac]" }) |pattern| {
        var regex = try Regex.compileWithFlags(allocator, pattern, flags);
        defer regex.deinit();
        try std.testing.expect(try regex.isMatch("a"));
        try std.testing.expect(try regex.isMatch("-"));
        try std.testing.expect(try regex.isMatch("c"));
        try std.testing.expect(!try regex.isMatch("b"));
    };
}
