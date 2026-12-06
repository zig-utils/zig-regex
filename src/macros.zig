const std = @import("std");

/// Regex macro system for pattern composition and reusability
/// Allows defining named patterns that can be referenced in other patterns
///
/// Example:
///   var macros = MacroRegistry.init(allocator);
///   try macros.define("digit", "[0-9]");
///   try macros.define("word", "[a-zA-Z]+");
///   const expanded = try macros.expand("${word} ${digit}+"); // -> "[a-zA-Z]+ [0-9]+"
pub const MacroRegistry = struct {
    allocator: std.mem.Allocator,
    macros: std.StringHashMap([]const u8),

    pub fn init(allocator: std.mem.Allocator) MacroRegistry {
        return .{
            .allocator = allocator,
            .macros = std.StringHashMap([]const u8).init(allocator),
        };
    }

    pub fn deinit(self: *MacroRegistry) void {
        var it = self.macros.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.macros.deinit();
    }

    /// Define a macro pattern (atomically replaces any existing definition)
    pub fn define(self: *MacroRegistry, name: []const u8, pattern: []const u8) !void {
        const pattern_copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(pattern_copy);

        const gop = try self.macros.getOrPut(name);
        if (gop.found_existing) {
            self.allocator.free(gop.value_ptr.*);
            gop.value_ptr.* = pattern_copy;
        } else {
            errdefer _ = self.macros.remove(name);
            const name_copy = try self.allocator.dupe(u8, name);
            gop.key_ptr.* = name_copy;
            gop.value_ptr.* = pattern_copy;
        }
    }

    fn hasTopLevelPipe(p: []const u8) bool {
        var depth: usize = 0;
        var in_class = false;
        var i: usize = 0;
        while (i < p.len) : (i += 1) {
            const c = p[i];
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (in_class) {
                if (c == ']') in_class = false;
                continue;
            }
            if (c == '[') {
                in_class = true;
            } else if (c == '(') {
                depth += 1;
            } else if (c == ')') {
                if (depth > 0) depth -= 1;
            } else if (c == '|' and depth == 0) {
                return true;
            }
        }
        return false;
    }

    /// Expand macros in a pattern string
    /// Macros are referenced as ${name}; escaped `\${...}` is preserved literally.
    pub fn expand(self: *MacroRegistry, pattern: []const u8) ![]u8 {
        var result: std.ArrayList(u8) = .empty;
        defer result.deinit(self.allocator);

        var i: usize = 0;
        while (i < pattern.len) {
            // Preserve backslash escape pairs (`\\`, `\$`, etc.) without
            // mistaking `\${2}` for a macro reference.
            if (pattern[i] == '\\' and i + 1 < pattern.len) {
                try result.append(self.allocator, pattern[i]);
                try result.append(self.allocator, pattern[i + 1]);
                i += 2;
                continue;
            }

            // Check for macro reference
            if (i + 1 < pattern.len and pattern[i] == '$' and pattern[i + 1] == '{') {
                // Find closing brace
                var j = i + 2;
                while (j < pattern.len and pattern[j] != '}') : (j += 1) {}
                if (j >= pattern.len) return error.UnclosedMacro;

                const macro_name = pattern[i + 2 .. j];

                // Look up macro
                if (self.macros.get(macro_name)) |macro_pattern| {
                    if (hasTopLevelPipe(macro_pattern)) {
                        try result.appendSlice(self.allocator, "(?:");
                        try result.appendSlice(self.allocator, macro_pattern);
                        try result.append(self.allocator, ')');
                    } else {
                        try result.appendSlice(self.allocator, macro_pattern);
                    }
                    i = j + 1;
                    continue;
                } else {
                    // Macro not found, return error
                    return error.UndefinedMacro;
                }
            }

            // Regular character
            try result.append(self.allocator, pattern[i]);
            i += 1;
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Check if a macro is defined
    pub fn isDefined(self: *MacroRegistry, name: []const u8) bool {
        return self.macros.contains(name);
    }

    /// Get a macro's pattern (returns null if not defined)
    pub fn get(self: *MacroRegistry, name: []const u8) ?[]const u8 {
        return self.macros.get(name);
    }
};

/// Common predefined macros for convenience
pub const CommonMacros = struct {
    pub const digit = "[0-9]";
    pub const word = "[a-zA-Z]";
    pub const word_char = "[a-zA-Z0-9_]";
    pub const whitespace = "[ \\t\\r\\n]";
    pub const alpha = "[a-zA-Z]";
    pub const alnum = "[a-zA-Z0-9]";
    pub const hex = "[0-9a-fA-F]";
    pub const lower = "[a-z]";
    pub const upper = "[A-Z]";
    pub const email_local = "[a-zA-Z0-9._%+-]+";
    pub const email_domain = "[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}";
    pub const ipv4_octet = "(?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)";
    pub const url_scheme = "https?";

    /// Load all common macros into a registry
    pub fn loadInto(registry: *MacroRegistry) !void {
        try registry.define("digit", digit);
        try registry.define("word", word);
        try registry.define("word_char", word_char);
        try registry.define("whitespace", whitespace);
        try registry.define("alpha", alpha);
        try registry.define("alnum", alnum);
        try registry.define("hex", hex);
        try registry.define("lower", lower);
        try registry.define("upper", upper);
        try registry.define("email_local", email_local);
        try registry.define("email_domain", email_domain);
        try registry.define("ipv4_octet", ipv4_octet);
        try registry.define("url_scheme", url_scheme);
    }
};

test "macros: basic define and expand" {
    const allocator = std.testing.allocator;
    var registry = MacroRegistry.init(allocator);
    defer registry.deinit();

    try registry.define("digit", "[0-9]");
    try registry.define("word", "[a-z]+");

    const expanded = try registry.expand("${digit}+ ${word}");
    defer allocator.free(expanded);

    try std.testing.expectEqualStrings("[0-9]+ [a-z]+", expanded);
}

test "macros: nested expansion" {
    const allocator = std.testing.allocator;
    var registry = MacroRegistry.init(allocator);
    defer registry.deinit();

    try registry.define("d", "[0-9]");
    try registry.define("num", "${d}+");

    // First expand
    const expanded1 = try registry.expand("${num}");
    defer allocator.free(expanded1);
    try std.testing.expectEqualStrings("${d}+", expanded1);

    // Need to expand again for nested
    const expanded2 = try registry.expand(expanded1);
    defer allocator.free(expanded2);
    try std.testing.expectEqualStrings("[0-9]+", expanded2);
}

test "macros: common macros" {
    const allocator = std.testing.allocator;
    var registry = MacroRegistry.init(allocator);
    defer registry.deinit();

    try CommonMacros.loadInto(&registry);

    const email_pattern = try registry.expand("${email_local}@${email_domain}");
    defer allocator.free(email_pattern);

    try std.testing.expect(email_pattern.len > 0);
}

test "macros: undefined macro error" {
    const allocator = std.testing.allocator;
    var registry = MacroRegistry.init(allocator);
    defer registry.deinit();

    const result = registry.expand("${undefined}");
    try std.testing.expectError(error.UndefinedMacro, result);
}

test "macros: redefine existing" {
    const allocator = std.testing.allocator;
    var registry = MacroRegistry.init(allocator);
    defer registry.deinit();

    try registry.define("x", "old");
    try registry.define("x", "new");

    const expanded = try registry.expand("${x}");
    defer allocator.free(expanded);

    try std.testing.expectEqualStrings("new", expanded);
}

test "macros: escaped dollar, unclosed macro error, and alternation precedence" {
    const allocator = std.testing.allocator;
    var registry = MacroRegistry.init(allocator);
    defer registry.deinit();

    try registry.define("alt", "foo|bar");

    // Escaped \${2} is preserved literally (not treated as an undefined macro).
    const lit = try registry.expand("\\${2}");
    defer allocator.free(lit);
    try std.testing.expectEqualStrings("\\${2}", lit);

    // Unclosed ${ is rejected explicitly.
    try std.testing.expectError(error.UnclosedMacro, registry.expand("${alt"));

    // Top-level alternation macro is wrapped in (?:...) to preserve precedence.
    const grouped = try registry.expand("^${alt}$");
    defer allocator.free(grouped);
    try std.testing.expectEqualStrings("^(?:foo|bar)$", grouped);
}
