const std = @import("std");

/// All possible errors that can occur when compiling or executing regex patterns
pub const RegexError = error{
    // Parsing errors
    InvalidPattern,
    UnexpectedCharacter,
    UnexpectedEndOfPattern,
    InvalidEscapeSequence,
    InvalidCharacterClass,
    InvalidCharacterRange,
    InvalidQuantifier,
    InvalidRepetitionRange,
    UnmatchedParenthesis,
    UnmatchedBracket,
    EmptyPattern,
    EmptyGroup,
    EmptyCharacterClass,
    InvalidGroupName,
    InvalidBackreference,
    DuplicateGroupName,
    NestingTooDeep,
    /// A construct defined over code points (`\p{..}`, `\u`, the `unicode`,
    /// `unicode_sets` or `ecmascript` flag) was used with `bytes` mode.
    UnsupportedInBytesMode,

    // Compilation errors
    CompilationFailed,
    TooManyStates,
    TooManyCaptures,
    TooManyAlternations,
    PatternTooComplex,
    StackOverflow,

    // Runtime errors
    MatchFailed,
    OutOfMemory,
    InputTooLong,
    Timeout,

    // General errors
    InvalidArgument,
    NotImplemented,
};

/// Precise parse reason for callers that need to render engine-specific
/// diagnostics while preserving the stable, coarse `RegexError` categories.
/// Set only when compilation fails and the parser knows the exact reason.
pub const CompileErrorReason = enum {
    missing_closing_parenthesis,
    missing_character_class_terminator,
    quantifier_numbers_out_of_order,
    nothing_to_repeat,
    trailing_backslash,
    invalid_group_specifier_name,
    range_out_of_order_in_character_class,
    duplicate_group_specifier_name,
    invalid_named_backreference,
    invalid_property_expression,
    invalid_escaped_character_for_unicode_pattern,
    invalid_unicode_escape,
    invalid_unicode_code_point_escape,
    invalid_octal_escape_for_unicode_pattern,
    invalid_range_in_character_class_for_unicode_pattern,
    invalid_backreference_for_unicode_pattern,
    unrecognized_character_after_group_start,
    unmatched_parentheses,
    /// A quantifier on an assertion that no mode allows to carry one -- a
    /// lookbehind. (Annex B lets a lookahead take one outside unicode mode;
    /// every other assertion reports `nothing_to_repeat`.)
    invalid_quantifier,
    /// Unicode mode: `{` that opens a quantifier the pattern never closes.
    /// Outside unicode mode Annex B makes it a literal `{`.
    incomplete_quantifier_for_unicode_pattern,
    /// Unicode mode: a `]` or `}` with nothing to close. Outside unicode mode
    /// Annex B makes it a literal.
    unmatched_bracket_for_unicode_pattern,
};

/// Error context for better error reporting
pub const ErrorContext = struct {
    error_type: RegexError,
    position: usize,
    pattern: []const u8,
    message: []const u8,
    /// Optional inline formatted detail (used by ErrorHelper when formatting dynamic
    /// arguments without heap allocation or dangling stack pointers).
    detail_buf: [128]u8 = undefined,
    detail_len: usize = 0,
    hint: ?[]const u8 = null,
    recovery_suggestion: ?[]const u8 = null,

    pub fn init(error_type: RegexError, position: usize, pattern: []const u8, message: []const u8) ErrorContext {
        return .{
            .error_type = error_type,
            .position = position,
            .pattern = pattern,
            .message = message,
        };
    }

    pub fn messageSlice(self: *const ErrorContext) []const u8 {
        return if (self.detail_len > 0) self.detail_buf[0..self.detail_len] else self.message;
    }

    pub fn withHint(self: ErrorContext, hint: []const u8) ErrorContext {
        var ctx = self;
        ctx.hint = hint;
        return ctx;
    }

    pub fn withRecoverySuggestion(self: ErrorContext, suggestion: []const u8) ErrorContext {
        var ctx = self;
        ctx.recovery_suggestion = suggestion;
        return ctx;
    }

    pub fn format(
        self: ErrorContext,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("\n❌ Regex Error: {s}\n", .{@errorName(self.error_type)});
        try writer.print("Position: {d}\n", .{self.position});
        try writer.print("Message: {s}\n\n", .{self.messageSlice()});

        // Show pattern with error marker
        try writer.print("Pattern: {s}\n", .{self.pattern});
        try writer.writeAll("         ");
        var i: usize = 0;
        while (i < self.position) : (i += 1) {
            try writer.writeByte(' ');
        }
        try writer.writeAll("^\n");

        // Show hint if available
        if (self.hint) |hint| {
            try writer.print("\n💡 Hint: {s}\n", .{hint});
        }

        // Show recovery suggestion if available
        if (self.recovery_suggestion) |suggestion| {
            try writer.print("🔧 Suggestion: {s}\n", .{suggestion});
        }

        try writer.writeByte('\n');
    }
};

/// Helper to create common error contexts
pub const ErrorHelper = struct {
    /// Create error context for unmatched parenthesis
    pub fn unmatchedParen(position: usize, pattern: []const u8) ErrorContext {
        return ErrorContext.init(
            RegexError.UnmatchedParenthesis,
            position,
            pattern,
            "Unmatched opening parenthesis '('",
        ).withHint("Every '(' must have a matching ')'").withRecoverySuggestion("Add a closing ')' or remove the opening '('");
    }

    /// Create error context for unmatched bracket
    pub fn unmatchedBracket(position: usize, pattern: []const u8) ErrorContext {
        return ErrorContext.init(
            RegexError.UnmatchedBracket,
            position,
            pattern,
            "Unmatched opening bracket '['",
        ).withHint("Every '[' must have a matching ']'").withRecoverySuggestion("Add a closing ']' or remove the opening '['");
    }

    /// Create error context for invalid escape sequence
    pub fn invalidEscape(position: usize, pattern: []const u8, char: u8) ErrorContext {
        var ctx = ErrorContext.init(
            RegexError.InvalidEscapeSequence,
            position,
            pattern,
            "Invalid escape sequence",
        ).withHint("Valid escapes: \\d \\w \\s \\n \\t \\r or use \\\\ for literal backslash");
        if (std.fmt.bufPrint(&ctx.detail_buf, "Invalid escape sequence '\\{c}'", .{char})) |written| {
            ctx.detail_len = written.len;
        } else |_| {}
        return ctx;
    }

    /// Create error context for invalid quantifier
    pub fn invalidQuantifier(position: usize, pattern: []const u8) ErrorContext {
        return ErrorContext.init(
            RegexError.InvalidQuantifier,
            position,
            pattern,
            "Quantifier without preceding element",
        ).withHint("Quantifiers (+, *, ?, {n,m}) must follow a character, group, or class").withRecoverySuggestion("Add a character or group before the quantifier");
    }

    /// Create error context for invalid character range
    pub fn invalidCharRange(position: usize, pattern: []const u8, start: u8, end: u8) ErrorContext {
        var ctx = ErrorContext.init(
            RegexError.InvalidCharacterRange,
            position,
            pattern,
            "Invalid character range",
        ).withHint("Range end must be greater than or equal to range start");
        if (std.fmt.bufPrint(&ctx.detail_buf, "Invalid character range '{c}-{c}'", .{ start, end })) |written| {
            ctx.detail_len = written.len;
        } else |_| {}
        return ctx;
    }

    /// Create error context for too many captures
    pub fn tooManyCaptures(position: usize, pattern: []const u8, max: usize) ErrorContext {
        var ctx = ErrorContext.init(
            RegexError.TooManyCaptures,
            position,
            pattern,
            "Too many capture groups",
        ).withRecoverySuggestion("Use non-capturing groups (?:...) where captures aren't needed");
        if (std.fmt.bufPrint(&ctx.detail_buf, "Too many capture groups (maximum: {d})", .{max})) |written| {
            ctx.detail_len = written.len;
        } else |_| {}
        return ctx;
    }

    /// Create error context for pattern too complex
    pub fn patternTooComplex(position: usize, pattern: []const u8) ErrorContext {
        return ErrorContext.init(
            RegexError.PatternTooComplex,
            position,
            pattern,
            "Pattern is too complex and may cause performance issues",
        ).withHint("Consider simplifying the pattern or breaking it into multiple regexes").withRecoverySuggestion("Avoid deeply nested groups and excessive alternations");
    }
};

test "error context formatting" {
    const ctx = ErrorContext.init(
        RegexError.UnmatchedBracket,
        5,
        "abc[def",
        "Unmatched bracket",
    ).withHint("Add closing bracket").withRecoverySuggestion("Use \\[ to match literal bracket");

    var buf: [1024]u8 = undefined;
    const result = try std.fmt.bufPrint(&buf, "{f}", .{ctx});
    try std.testing.expect(result.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, result, "UnmatchedBracket") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "Unmatched bracket") != null);
}

test "error helper functions" {
    const pattern = "abc(def";
    const ctx = ErrorHelper.unmatchedParen(3, pattern);
    try std.testing.expectEqual(RegexError.UnmatchedParenthesis, ctx.error_type);
    try std.testing.expectEqual(@as(usize, 3), ctx.position);
    try std.testing.expect(ctx.hint != null);
    try std.testing.expect(ctx.recovery_suggestion != null);

    // Dynamic helpers must not return dangling stack pointers.
    const esc = ErrorHelper.invalidEscape(1, "\\q", 'q');
    try std.testing.expectEqualStrings("Invalid escape sequence '\\q'", esc.messageSlice());
    const rng = ErrorHelper.invalidCharRange(1, "[z-a]", 'z', 'a');
    try std.testing.expectEqualStrings("Invalid character range 'z-a'", rng.messageSlice());
    const cap = ErrorHelper.tooManyCaptures(0, "(a)", 99);
    try std.testing.expectEqualStrings("Too many capture groups (maximum: 99)", cap.messageSlice());
}
