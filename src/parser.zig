const std = @import("std");
const ast = @import("ast.zig");
const common = @import("common.zig");
const unicode = @import("unicode.zig");
const prop_data = @import("unicode_prop_data.zig");
const rgi_data = @import("rgi_emoji_data.zig");
const RegexError = @import("errors.zig").RegexError;
const CompileErrorReason = @import("errors.zig").CompileErrorReason;
const ErrorContext = @import("errors.zig").ErrorContext;

const MAX_SAFE_QUANTIFIER: u64 = 9_007_199_254_740_991;

/// Token types for lexical analysis
pub const TokenType = enum {
    literal,
    dot, // .
    star, // *
    plus, // +
    question, // ?
    pipe, // |
    lparen, // (
    rparen, // )
    lbracket, // [
    rbracket, // ]
    lbrace, // {
    rbrace, // }
    caret, // ^
    dollar, // $
    backslash, // \
    escape_d, // \d
    escape_D, // \D
    escape_w, // \w
    escape_W, // \W
    escape_s, // \s
    escape_S, // \S
    escape_b, // \b
    escape_B, // \B
    escape_A, // \A - start of text
    escape_z, // \z - end of text
    escape_Z, // \Z - end of text (before final newline)
    escape_char, // \n, \t, etc.
    backref, // \1, \2, etc.
    escape_p, // \p{...} — Unicode property (value = @intFromEnum(property))
    escape_P, // \P{...} — negated Unicode property
    eof,
};

pub const Token = struct {
    token_type: TokenType,
    value: u8 = 0,
    index: usize = 0,
    name: ?[]const u8 = null,
    /// For `escape_p`/`escape_P`: either a resolved code-point property operand
    /// or, for `/v` properties of strings, a raw property name in `name`.
    prop: ?unicode.PropSpec = null,
    span: common.Span,
};

fn isStringPropertyName(name: []const u8) bool {
    return std.mem.eql(u8, name, "Emoji_Keycap_Sequence") or
        std.mem.eql(u8, name, "RGI_Emoji_Tag_Sequence") or
        std.mem.eql(u8, name, "RGI_Emoji_Modifier_Sequence") or
        std.mem.eql(u8, name, "RGI_Emoji_Flag_Sequence") or
        std.mem.eql(u8, name, "RGI_Emoji_ZWJ_Sequence") or
        std.mem.eql(u8, name, "RGI_Emoji") or
        std.mem.eql(u8, name, "Basic_Emoji");
}

/// Lexer for tokenizing regex patterns
pub const Lexer = struct {
    input: []const u8,
    pos: usize,
    start_pos: usize,
    /// UTF-8 continuation bytes queued by a multi-byte escape (`\u{...}`,
    /// `\uHHHH`): the engine matches byte-by-byte over UTF-8 input, so a code
    /// point above U+007F is emitted as its UTF-8 byte sequence — the first byte
    /// is returned immediately and the rest are drained here on later `next()`s.
    pending: [3]u8 = undefined,
    pending_len: u8 = 0,
    pending_pos: u8 = 0,
    /// `x` (extended/verbose) mode: unescaped whitespace and `#`-to-end-of-line
    /// comments are ignored outside character classes. Toggled by the parser
    /// for global flags and scoped `(?x:...)` groups.
    extended: bool = false,
    /// Whether the lexer is currently between `[` and `]`. In `x` mode
    /// whitespace inside a class is literal, so skipping is suppressed here.
    in_class: bool = false,
    /// ECMAScript `u`/`v` mode forbids Annex B identity/octal escape fallbacks.
    unicode_strict: bool = false,
    /// Whether the pattern contains at least one named capture group `(?<name>…)`
    /// — the `[+NamedCaptureGroups]` grammar parameter (pre-scanned by the
    /// parser). When set (or in `u`/`v` mode) `\k` must be a `\k<name>` named
    /// backreference; otherwise a lone `\k` is the identity escape (Annex B).
    has_named_groups: bool = false,
    /// ECMAScript without `u`/`v` has no property escapes: `\p{L}` is the
    /// text "p{L}" (Annex B), whatever else the pattern holds.
    identity_property: bool = false,
    /// Byte mode (`CompileFlags.bytes`): `\xHH` is one byte and code-point
    /// escapes are rejected.
    bytes: bool = false,
    diagnostic: ?*?CompileErrorReason = null,

    pub fn init(input: []const u8) Lexer {
        return .{
            .input = input,
            .pos = 0,
            .start_pos = 0,
        };
    }

    pub fn initWithDiagnostic(input: []const u8, diagnostic: *?CompileErrorReason) Lexer {
        var lexer = init(input);
        lexer.diagnostic = diagnostic;
        return lexer;
    }

    fn fail(self: *Lexer, err: RegexError, reason: CompileErrorReason) RegexError {
        if (self.diagnostic) |diagnostic| diagnostic.* = reason;
        return err;
    }

    /// In `x` mode, advance past unescaped whitespace and `#` line comments.
    fn skipExtended(self: *Lexer) void {
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            switch (c) {
                ' ', '\t', '\n', '\r', 0x0B, 0x0C => self.pos += 1,
                '#' => {
                    // Comment runs to the next newline (or end of input).
                    while (self.pos < self.input.len and self.input[self.pos] != '\n') {
                        self.pos += 1;
                    }
                },
                else => return,
            }
        }
    }

    fn peek(self: *Lexer) ?u8 {
        if (self.pos >= self.input.len) return null;
        return self.input[self.pos];
    }

    fn advance(self: *Lexer) ?u8 {
        if (self.pos >= self.input.len) return null;
        const c = self.input[self.pos];
        self.pos += 1;
        return c;
    }

    fn makeToken(self: *Lexer, token_type: TokenType, value: u8) Token {
        return .{
            .token_type = token_type,
            .value = value,
            .span = common.Span.init(self.start_pos, self.pos),
        };
    }

    fn literalWithPending(self: *Lexer, first: u8, rest: []const u8) Token {
        self.pending_len = 0;
        self.pending_pos = 0;
        for (rest) |b| {
            self.pending[self.pending_len] = b;
            self.pending_len += 1;
        }
        return self.makeToken(.literal, first);
    }

    fn parseEscape(self: *Lexer) !Token {
        // We've already consumed the backslash
        const c = self.advance() orelse return self.fail(RegexError.UnexpectedEndOfPattern, .trailing_backslash);

        return switch (c) {
            'd' => self.makeToken(.escape_d, 0),
            'D' => self.makeToken(.escape_D, 0),
            'w' => self.makeToken(.escape_w, 0),
            'W' => self.makeToken(.escape_W, 0),
            's' => self.makeToken(.escape_s, 0),
            'S' => self.makeToken(.escape_S, 0),
            'b' => self.makeToken(.escape_b, 0),
            'B' => if (self.in_class and !self.unicode_strict) self.makeToken(.literal, 'B') else self.makeToken(.escape_B, 0),
            'A' => if (self.unicode_strict) RegexError.InvalidEscapeSequence else if (self.in_class) self.makeToken(.literal, 'A') else self.makeToken(.escape_A, 0),
            'z' => if (self.unicode_strict) RegexError.InvalidEscapeSequence else if (self.in_class) self.makeToken(.literal, 'z') else self.makeToken(.escape_z, 0),
            'Z' => if (self.unicode_strict) RegexError.InvalidEscapeSequence else if (self.in_class) self.makeToken(.literal, 'Z') else self.makeToken(.escape_Z, 0),
            'n' => self.makeToken(.escape_char, '\n'),
            't' => self.makeToken(.escape_char, '\t'),
            'r' => self.makeToken(.escape_char, '\r'),
            '1', '2', '3', '4', '5', '6', '7', '8', '9' => {
                // DecimalEscape: collect the whole decimal integer so `\10`
                // can resolve to capture group 10 when enough groups exist.
                var index: usize = c - '0';
                while (self.peek()) |p| {
                    if (!std.ascii.isDigit(p)) break;
                    _ = self.advance();
                    index = index *| 10 +| (p - '0');
                }
                var tok = self.makeToken(.backref, 0);
                tok.index = index;
                return tok;
            },
            'k' => {
                // ECMAScript named backreference `\k<name>` — recognized only outside
                // character classes with `[+NamedCaptureGroups]` or in `u`/`v` mode;
                // otherwise a lone `\k` is the identity escape (literal `k`) under Annex B.
                if (!self.in_class and (self.has_named_groups or self.unicode_strict)) {
                    if (self.peek() != '<') return self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
                    _ = self.advance();
                    const name_start = self.pos;
                    while (self.peek()) |p| {
                        if (p == '>') {
                            const name = self.input[name_start..self.pos];
                            _ = self.advance();
                            if (name.len == 0) return self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
                            var tok = self.makeToken(.backref, 0);
                            tok.name = name;
                            return tok;
                        }
                        _ = self.advance();
                    }
                    return self.fail(RegexError.UnexpectedEndOfPattern, .invalid_escaped_character_for_unicode_pattern);
                }
                if (self.unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
                return self.makeToken(.literal, 'k');
            },
            'f' => self.makeToken(.escape_char, 0x0C), // form feed
            'v' => self.makeToken(.escape_char, 0x0B), // vertical tab
            '0' => {
                // `\0` is valid in Unicode mode only when it is not followed by
                // another decimal digit. `\00` etc. are legacy octal escapes.
                if (self.unicode_strict) if (self.peek()) |following| {
                    if (std.ascii.isDigit(following)) return self.fail(RegexError.InvalidEscapeSequence, .invalid_octal_escape_for_unicode_pattern);
                };
                var value: u8 = 0;
                if (!self.unicode_strict) {
                    var consumed: usize = 1;
                    while (consumed < 3) : (consumed += 1) {
                        const d = self.peek() orelse break;
                        if (d < '0' or d > '7') break;
                        _ = self.advance();
                        value = value * 8 + (d - '0');
                    }
                }
                return self.emitCodepoint(value);
            },
            'x' => try self.parseHexEscape(), // \xHH → one byte
            'c' => blk: {
                // \cX control escape: the control letter's code mod 32.
                const x = self.peek() orelse {
                    if (self.unicode_strict) break :blk self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
                    break :blk self.literalWithPending('\\', "c");
                };
                if (std.ascii.isAlphabetic(x)) {
                    _ = self.advance();
                    break :blk self.makeToken(.escape_char, x % 32);
                }
                if (self.in_class and !self.unicode_strict and (std.ascii.isDigit(x) or x == '_')) {
                    _ = self.advance();
                    break :blk self.makeToken(.escape_char, x % 32);
                }
                if (self.unicode_strict) break :blk self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
                break :blk self.literalWithPending('\\', "c"); // Annex B: invalid \c is literal "\c"
            },
            'u' => if (self.bytes) RegexError.UnsupportedInBytesMode else try self.parseUnicodeEscape(), // \uHHHH or \u{...} → UTF-8 byte(s)
            'p' => if (self.bytes) (if (self.peek() == '{') RegexError.UnsupportedInBytesMode else self.makeToken(.literal, 'p')) else self.parsePropertyEscape(false),
            'P' => if (self.bytes) (if (self.peek() == '{') RegexError.UnsupportedInBytesMode else self.makeToken(.literal, 'P')) else self.parsePropertyEscape(true),
            '\\', '.', '*', '+', '?', '|', '(', ')', '[', ']', '{', '}', '^', '$', '/' => {
                // Literal escape of special characters
                return self.makeToken(.literal, c);
            },
            // IdentityEscape (Annex B / non-Unicode): an unrecognized `\X` matches
            // the literal `X` rather than being a syntax error, matching how web
            // JavaScript engines treat e.g. `\-`, `\ `, `\<`.
            else => {
                if (self.unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
                return self.makeToken(.literal, c);
            },
        };
    }

    /// `\xHH`: two hex digits → that code point's UTF-8 bytes (`\x` with fewer
    /// than two hex digits is an IdentityEscape of `x`, per Annex B).
    /// `\p{Name}` / `\P{Name}` — a Unicode property escape. Resolves a
    /// General_Category name (short or long, optionally `gc=Name`) to the
    /// `UnicodeProperty` enum and emits its ordinal in the token value. Without a
    /// `{...}` body, `\p` is an IdentityEscape of `p` (non-Unicode mode). An
    /// unknown / unsupported property name is a syntax error.
    fn parsePropertyEscape(self: *Lexer, negated: bool) !Token {
        if (self.identity_property or self.peek() != '{') {
            if (self.unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
            return self.makeToken(.literal, if (negated) 'P' else 'p');
        }
        _ = self.advance(); // consume '{'
        const start = self.pos;
        while (self.peek()) |c| {
            if (c == '}') break;
            _ = self.advance();
        }
        if (self.peek() != '}') return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        const body = self.input[start..self.pos];
        _ = self.advance(); // consume '}'
        // `\p{Name}` is a lone binary-property/General_Category value;
        // `\p{lhs=rhs}` selects gc/General_Category, sc/Script, or
        // scx/Script_Extensions.
        var lhs: ?[]const u8 = null;
        var name = body;
        var complement = negated;
        if (std.mem.indexOfScalar(u8, body, '=')) |eq_i| {
            lhs = body[0..eq_i];
            name = body[eq_i + 1 ..];
        }
        if (lhs == null and name.len > 0 and name[0] == '^') {
            complement = !complement;
            name = name[1..];
            if (name.len == 0) return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        }
        var tok = self.makeToken(if (complement) .escape_P else .escape_p, 0);
        if (unicode.resolveProperty(lhs, name, self.unicode_strict)) |spec| {
            tok.prop = spec;
        } else if (lhs == null and !complement and isStringPropertyName(name)) {
            tok.name = name;
        } else {
            return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        }
        return tok;
    }

    fn parseHexEscape(self: *Lexer) !Token {
        if (self.bytes) return self.parseByteHexEscape();
        const save = self.pos;
        const h1 = self.peekHex(0);
        const h2 = self.peekHex(1);
        if (h1 != null and h2 != null) {
            self.pos += 2;
            return self.emitCodepoint(h1.? * 16 + h2.?);
        }
        self.pos = save;
        if (self.unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_escaped_character_for_unicode_pattern);
        return self.makeToken(.literal, 'x');
    }

    /// Byte mode `\x`, with PCRE's rules: up to two hex digits (none is NUL)
    /// or a braced `\x{H..}` whose value fits a byte. Either way the result is
    /// that one byte, never a UTF-8 encoding.
    fn parseByteHexEscape(self: *Lexer) !Token {
        if (self.peek() == '{') {
            self.pos += 1; // consume '{'
            var value: u32 = 0;
            var digits: usize = 0;
            while (self.peekHex(0)) |d| {
                value = value * 16 + d;
                self.pos += 1;
                digits += 1;
                if (value > 0xFF) return RegexError.InvalidEscapeSequence;
            }
            if (digits == 0 or self.peek() != '}') return RegexError.InvalidEscapeSequence;
            self.pos += 1; // consume '}'
            return self.makeToken(.literal, @intCast(value));
        }
        var value: u8 = 0;
        var digits: usize = 0;
        while (digits < 2) : (digits += 1) {
            const d = self.peekHex(0) orelse break;
            value = value * 16 + d;
            self.pos += 1;
        }
        return self.makeToken(.literal, value);
    }

    /// `\uHHHH` or `\u{H...}`: a code point, emitted as its UTF-8 bytes (the
    /// first byte is returned; continuation bytes are queued in `pending`). A
    /// malformed escape is an IdentityEscape of `u`.
    fn parseUnicodeEscape(self: *Lexer) !Token {
        const save = self.pos;
        var cp: u32 = 0;
        var braced = false;
        if (self.peek() == '{') {
            if (!self.unicode_strict) {
                self.pos = save;
                return self.makeToken(.literal, 'u');
            }
            braced = true;
            self.pos += 1; // consume '{'
            var n: usize = 0;
            while (self.peekHex(0)) |d| {
                cp = cp * 16 + d;
                self.pos += 1;
                n += 1;
                if (cp > 0x10FFFF) break;
            }
            if (n == 0 or self.peek() != '}' or cp > 0x10FFFF) {
                self.pos = save;
                if (self.unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_unicode_code_point_escape);
                return self.makeToken(.literal, 'u');
            }
            self.pos += 1; // consume '}'
        } else {
            var i: usize = 0;
            while (i < 4) : (i += 1) {
                const d = self.peekHex(i) orelse {
                    self.pos = save;
                    if (self.unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_unicode_escape);
                    return self.makeToken(.literal, 'u');
                };
                cp = cp * 16 + d;
            }
            self.pos += 4;
        }
        if (self.unicode_strict and !braced and cp >= 0xD800 and cp <= 0xDBFF) {
            if (self.peekSurrogatePairLow()) |lo| {
                self.pos += 6;
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            }
        }
        return self.emitCodepoint(@intCast(cp));
    }

    fn peekSurrogatePairLow(self: *Lexer) ?u32 {
        if (self.pos + 6 > self.input.len) return null;
        if (self.input[self.pos] != '\\' or self.input[self.pos + 1] != 'u') return null;
        var cp: u32 = 0;
        var i: usize = 0;
        while (i < 4) : (i += 1) {
            const d = self.peekHex(2 + i) orelse return null;
            cp = cp * 16 + d;
        }
        return if (cp >= 0xDC00 and cp <= 0xDFFF) cp else null;
    }

    /// The hex value of the digit at `self.pos + offset`, or null.
    fn peekHex(self: *Lexer, offset: usize) ?u8 {
        if (self.pos + offset >= self.input.len) return null;
        return switch (self.input[self.pos + offset]) {
            '0'...'9' => |d| d - '0',
            'a'...'f' => |d| d - 'a' + 10,
            'A'...'F' => |d| d - 'A' + 10,
            else => null,
        };
    }

    /// Encode `cp` to UTF-8/WTF-8, return its first byte as a literal token, and
    /// queue any continuation bytes (drained by subsequent `next()` calls).
    fn emitCodepoint(self: *Lexer, cp: u21) Token {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch n: {
            if (cp >= 0xD800 and cp <= 0xDFFF) {
                buf[0] = @intCast(0xE0 | (cp >> 12));
                buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
                buf[2] = @intCast(0x80 | (cp & 0x3F));
                break :n 3;
            }
            return self.makeToken(.literal, 'u');
        };
        self.pending_len = 0;
        self.pending_pos = 0;
        var i: usize = 1;
        while (i < n) : (i += 1) {
            self.pending[self.pending_len] = buf[i];
            self.pending_len += 1;
        }
        return self.makeToken(.literal, buf[0]);
    }

    pub fn next(self: *Lexer) !Token {
        // Drain any queued UTF-8 continuation bytes from a multi-byte escape.
        if (self.pending_pos < self.pending_len) {
            const b = self.pending[self.pending_pos];
            self.pending_pos += 1;
            return Token{ .token_type = .literal, .value = b, .span = common.Span.init(self.start_pos, self.pos) };
        }
        // In `x` mode, ignore unescaped whitespace and `#` comments — but never
        // inside a character class, where whitespace is literal.
        if (self.extended and !self.in_class) self.skipExtended();
        self.start_pos = self.pos;

        const c = self.advance() orelse {
            return self.makeToken(.eof, 0);
        };

        return switch (c) {
            '.' => self.makeToken(.dot, 0),
            '*' => self.makeToken(.star, 0),
            '+' => self.makeToken(.plus, 0),
            '?' => self.makeToken(.question, 0),
            '|' => self.makeToken(.pipe, 0),
            '(' => self.makeToken(.lparen, 0),
            ')' => self.makeToken(.rparen, 0),
            '[' => blk: {
                self.in_class = true;
                break :blk self.makeToken(.lbracket, 0);
            },
            ']' => blk: {
                self.in_class = false;
                break :blk self.makeToken(.rbracket, 0);
            },
            '{' => self.makeToken(.lbrace, 0),
            '}' => self.makeToken(.rbrace, 0),
            '^' => self.makeToken(.caret, 0),
            '$' => self.makeToken(.dollar, 0),
            '\\' => try self.parseEscape(),
            else => self.makeToken(.literal, c),
        };
    }

    pub fn reset(self: *Lexer) void {
        self.pos = 0;
        self.start_pos = 0;
        self.pending_len = 0;
        self.pending_pos = 0;
        self.in_class = false;
    }
};

/// Whether `c` can begin an inline-modifier flag run after `(?` — one of the
/// recognized flag letters (i/m/s plus local x/U) or the `-` that starts the
/// unset group. ECMAScript inline modifiers do not include `u`.
fn isInlineFlagStart(c: u8) bool {
    return switch (c) {
        'i', 'm', 's', 'x', 'U', '-' => true,
        else => false,
    };
}

/// Parser for regex patterns
pub const Parser = struct {
    lexer: Lexer,
    allocator: std.mem.Allocator,
    current_token: Token,
    capture_count: usize,
    total_capture_count: usize,
    nesting_depth: usize,
    /// The `v` flag: parse character classes with set notation.
    unicode_sets: bool = false,
    /// The `u` flag: ordinary character classes match code points instead of
    /// bytes, while keeping non-`v` class syntax.
    unicode: bool = false,
    /// The global `i` flag. Scoped `(?i:...)` modifiers are handled at match
    /// time, but the top-level flag can affect how Unicode literals are parsed.
    case_insensitive: bool = false,
    /// Current `x` (extended/verbose) state. Kept in sync with `lexer.extended`;
    /// pushed/popped around `(?x:...)` / `(?-x:...)` scopes.
    extended: bool = false,
    /// Current `U` state: when set, quantifier greediness is swapped (so `a+`
    /// is lazy and `a+?` is greedy) for the duration of the scope.
    swap_greedy: bool = false,
    /// What standalone `(?flags)` directives set for the rest of the
    /// enclosing group: as in PCRE and Perl, that includes the alternatives
    /// after the one holding the directive (`(a(?i)b|c)` matches `C`). Reset
    /// on entry to every group and restored on exit by `parseAlternation`.
    scope_mod: ?ast.Node.FlagDelta = null,
    scope_extended: ?bool = null,
    scope_swap_greedy: ?bool = null,
    /// ECMAScript-conformance mode (the engine is hosting a JS RegExp). Disables
    /// the PCRE/Perl extensions ECMAScript does not have: standalone inline
    /// modifiers `(?ims)` (only the scoped `(?ims:…)` / `(?ims-i:…)` colon form
    /// is valid), and modifier flags spelled with unicode escapes `(?i:…)`.
    ecmascript: bool = false,
    /// Byte mode (`CompileFlags.bytes`): every pattern byte is its own atom,
    /// classes are byte sets and `\s`/`\S` are ASCII.
    bytes: bool = false,

    /// Maximum nesting depth to prevent stack overflow from patterns like (((((...
    pub const MAX_NESTING_DEPTH: usize = 512;

    /// Skip a POSIX `[:name:]` class atom when already positioned at `[` inside `[...]`.
    fn skipPosixInClass(pattern: []const u8, pos: usize) ?usize {
        if (pos + 2 >= pattern.len or pattern[pos] != '[' or pattern[pos + 1] != ':') return null;
        var j = pos + 2;
        const limit = @min(pattern.len, pos + 2 + 16);
        while (j + 1 < pattern.len and j < limit) : (j += 1) {
            if (pattern[j] == ':' and pattern[j + 1] == ']') return j + 1;
            if (!std.ascii.isLower(pattern[j])) return null;
        }
        return null;
    }

    /// Pre-scan for `(?<name>…)` (the `[+NamedCaptureGroups]` decision), skipping
    /// `\`-escapes, character classes (including POSIX `[:...:]`), and `(?<=`/`(?<!`.
    fn scanForNamedGroups(pattern: []const u8) bool {
        var i: usize = 0;
        var in_class = false;
        while (i < pattern.len) : (i += 1) {
            const c = pattern[i];
            if (c == '\\') {
                i += 1; // skip the escaped character
                continue;
            }
            if (in_class) {
                if (c == '[') {
                    if (skipPosixInClass(pattern, i)) |end_idx| {
                        i = end_idx;
                        continue;
                    }
                }
                if (c == ']') in_class = false;
                continue;
            }
            if (c == '[') {
                in_class = true;
            } else if (c == '(' and i + 2 < pattern.len and pattern[i + 1] == '?' and pattern[i + 2] == '<') {
                const after = if (i + 3 < pattern.len) pattern[i + 3] else 0;
                if (after != '=' and after != '!') return true; // not a lookbehind
            } else if (c == '(' and i + 3 < pattern.len and pattern[i + 1] == '?' and pattern[i + 2] == 'P' and
                (pattern[i + 3] == '<' or pattern[i + 3] == '='))
            {
                // Python/PCRE spellings (?P<name>...) and (?P=name).
                return true;
            }
        }
        return false;
    }

    fn countCaptures(pattern: []const u8) usize {
        var count: usize = 0;
        var i: usize = 0;
        var in_class = false;
        while (i < pattern.len) : (i += 1) {
            const c = pattern[i];
            if (c == '\\') {
                i += 1;
                continue;
            }
            if (in_class) {
                if (c == '[') {
                    if (skipPosixInClass(pattern, i)) |end_idx| {
                        i = end_idx;
                        continue;
                    }
                }
                if (c == ']') in_class = false;
                continue;
            }
            if (c == '[') {
                in_class = true;
                continue;
            }
            if (c != '(') continue;

            if (i + 1 >= pattern.len or pattern[i + 1] != '?') {
                count += 1;
                continue;
            }
            if (i + 2 >= pattern.len) continue;
            const marker = pattern[i + 2];
            if (marker == '<') {
                const after = if (i + 3 < pattern.len) pattern[i + 3] else 0;
                if (after != '=' and after != '!') count += 1;
            } else if (marker == 'P' and i + 3 < pattern.len and pattern[i + 3] == '<') {
                count += 1;
            }
        }
        return count;
    }

    pub fn init(allocator: std.mem.Allocator, pattern: []const u8) !Parser {
        return initWithDiagnostic(allocator, pattern, null);
    }

    pub fn initWithDiagnostic(allocator: std.mem.Allocator, pattern: []const u8, diagnostic: ?*?CompileErrorReason) !Parser {
        return initWithLexer(allocator, if (diagnostic) |out| Lexer.initWithDiagnostic(pattern, out) else Lexer.init(pattern));
    }

    /// Starts from a lexer whose modes are already set, since they decide
    /// what the first token is.
    pub fn initWithLexer(allocator: std.mem.Allocator, configured: Lexer) !Parser {
        var lexer = configured;
        const pattern = lexer.input;
        lexer.has_named_groups = scanForNamedGroups(pattern);
        const first_token = try lexer.next();
        return .{
            .lexer = lexer,
            .allocator = allocator,
            .current_token = first_token,
            .capture_count = 0,
            .total_capture_count = countCaptures(pattern),
            .nesting_depth = 0,
        };
    }

    fn fail(self: *Parser, err: RegexError, reason: CompileErrorReason) RegexError {
        return self.lexer.fail(err, reason);
    }

    fn expectWithReason(self: *Parser, expected: TokenType, reason: CompileErrorReason) RegexError!void {
        if (self.current_token.token_type != expected) return self.fail(RegexError.UnexpectedCharacter, reason);
        try self.advance();
    }

    fn advance(self: *Parser) !void {
        self.current_token = try self.lexer.next();
    }

    fn peek(self: *Parser) TokenType {
        return self.current_token.token_type;
    }

    fn expect(self: *Parser, expected: TokenType) !void {
        if (self.current_token.token_type != expected) {
            return RegexError.UnexpectedCharacter;
        }
        try self.advance();
    }

    /// Parse the entire regex pattern
    pub fn parse(self: *Parser) !ast.AST {
        const root = try self.parseAlternation();
        errdefer root.destroy(self.allocator);

        // Verify all input was consumed
        if (self.peek() != .eof) {
            return switch (self.peek()) {
                .rparen => self.fail(RegexError.UnmatchedParenthesis, .unmatched_parentheses),
                .rbracket => RegexError.UnmatchedBracket,
                else => RegexError.UnexpectedCharacter,
            };
        }
        if (self.unicode or self.unicode_sets) try self.validateUnicodeBackrefs(root);
        // A `\k<name>` named backreference must resolve to a defined group when
        // the pattern has named groups or is in `u`/`v` mode.
        if (self.lexer.has_named_groups or self.unicode or self.unicode_sets)
            try self.validateNamedBackrefs(root);
        try self.validateDuplicateGroupNames(root);

        return ast.AST.init(self.allocator, root, self.capture_count);
    }

    fn validateDuplicateGroupNames(self: *Parser, root: *ast.Node) !void {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        var added: std.ArrayList([]const u8) = .empty;
        defer added.deinit(self.allocator);
        try self.validateDuplicateGroupNamesBranch(root, &names, &added);
    }

    /// Check `node` against the names already defined on its path. Each
    /// alternative restores `names` via the shared `added` undo stack, avoiding
    /// O(K * M) map cloning on wide alternations.
    fn validateDuplicateGroupNamesBranch(
        self: *Parser,
        root: *ast.Node,
        names: *std.StringHashMapUnmanaged(void),
        added: *std.ArrayList([]const u8),
    ) RegexError!void {
        var node = root;
        while (true) {
            switch (node.data) {
                .group => |group| {
                    if (group.name) |name| {
                        if (names.contains(name)) return self.fail(RegexError.DuplicateGroupName, .duplicate_group_specifier_name);
                        try names.put(self.allocator, name, {});
                        try added.append(self.allocator, name);
                    }
                    node = group.child;
                },
                .concat => |concat| {
                    try self.validateDuplicateGroupNamesBranch(concat.left, names, added);
                    node = concat.right;
                },
                .alternation => |alt| {
                    try self.validateAlternative(alt.right, names, added);
                    if (alt.left.node_type != .alternation) return self.validateAlternative(alt.left, names, added);
                    node = alt.left;
                },
                .star, .plus, .optional => |quant| node = quant.child,
                .repeat => |repeat| node = repeat.child,
                .lookahead, .lookbehind => |assertion| node = assertion.child,
                else => return,
            }
        }
    }

    /// Validate one alternative and roll back only the names added within it.
    fn validateAlternative(
        self: *Parser,
        node: *ast.Node,
        names: *std.StringHashMapUnmanaged(void),
        added: *std.ArrayList([]const u8),
    ) RegexError!void {
        const mark = added.items.len;
        defer {
            while (added.items.len > mark) {
                const name = added.pop() orelse unreachable;
                _ = names.remove(name);
            }
        }
        try self.validateDuplicateGroupNamesBranch(node, names, added);
    }

    /// The node a validator walks next after `node`, and the child it visits
    /// by recursion (the element or branch beside a spine, see `ast.spine`).
    fn walkStep(node: *ast.Node) struct { ?*ast.Node, ?*ast.Node } {
        return switch (node.node_type) {
            .concat, .alternation => blk: {
                const step = ast.spine(node);
                break :blk .{ step.next, step.side };
            },
            else => .{ ast.onlyChild(node), null },
        };
    }

    /// Collect every defined capture-group name from the AST into `names`.
    fn collectGroupNames(
        self: *Parser,
        root: *ast.Node,
        names: *std.StringHashMapUnmanaged(void),
    ) std.mem.Allocator.Error!void {
        var current: ?*ast.Node = root;
        while (current) |node| {
            if (node.data == .group) {
                if (node.data.group.name) |name| try names.put(self.allocator, name, {});
            }
            current, const other = walkStep(node);
            if (other) |o| try self.collectGroupNames(o, names);
        }
    }

    fn validateNamedBackrefs(self: *Parser, root: *ast.Node) !void {
        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(self.allocator);
        try self.collectGroupNames(root, &names);
        try self.checkNamedBackrefs(root, &names);
    }

    fn checkNamedBackrefs(
        self: *Parser,
        root: *ast.Node,
        names: *const std.StringHashMapUnmanaged(void),
    ) RegexError!void {
        var current: ?*ast.Node = root;
        while (current) |node| {
            if (node.data == .backref) {
                if (node.data.backref.name) |nm| {
                    if (!names.contains(nm)) return self.fail(RegexError.InvalidBackreference, .invalid_named_backreference);
                }
            }
            current, const other = walkStep(node);
            if (other) |o| try self.checkNamedBackrefs(o, names);
        }
    }

    fn validateUnicodeBackrefs(self: *Parser, root: *ast.Node) RegexError!void {
        var current: ?*ast.Node = root;
        while (current) |node| {
            if (node.data == .backref) {
                const backref = node.data.backref;
                if (backref.name == null and (backref.index == 0 or backref.index > self.capture_count))
                    return self.fail(RegexError.InvalidBackreference, .invalid_backreference_for_unicode_pattern);
            }
            current, const other = walkStep(node);
            if (other) |o| try self.validateUnicodeBackrefs(o);
        }
    }

    /// Parse alternation (lowest precedence)
    fn parseAlternation(self: *Parser) !*ast.Node {
        // A group starts with no standalone directive in force; the ones
        // found in it apply to its later alternatives and end with it.
        const saved_scope = .{ self.scope_mod, self.scope_extended, self.scope_swap_greedy };
        const entry_extended = self.extended;
        const entry_swap_greedy = self.swap_greedy;
        const entry_case_insensitive = self.case_insensitive;
        self.scope_mod = null;
        self.scope_extended = null;
        self.scope_swap_greedy = null;
        defer {
            self.scope_mod, self.scope_extended, self.scope_swap_greedy = saved_scope;
            self.setParseFlags(entry_extended, entry_swap_greedy);
            self.case_insensitive = entry_case_insensitive;
        }

        var left = try self.parseConcat();
        errdefer left.destroy(self.allocator);

        while (self.peek() == .pipe) {
            const start = self.current_token.span.start;
            // Directives from earlier alternatives: parse-time flags before
            // the next token is lexed, match-time ones as a group around it.
            const branch_mod = self.scope_mod;
            self.setParseFlags(self.scope_extended orelse entry_extended, self.scope_swap_greedy orelse entry_swap_greedy);
            if (branch_mod) |mod| {
                if (mod.i) |ci| self.case_insensitive = ci;
            }
            try self.advance(); // consume |
            var right = try self.parseConcat();
            const span = common.Span.init(start, self.current_token.span.end);
            if (branch_mod) |mod| {
                const wrapped = ast.Node.createGroup(self.allocator, right, null, right.span) catch |err| {
                    right.destroy(self.allocator);
                    return err;
                };
                wrapped.data.group.mod = mod;
                right = wrapped;
            }
            left = ast.Node.createAlternation(self.allocator, left, right, span) catch |err| {
                right.destroy(self.allocator);
                return err;
            };
        }

        return left;
    }

    /// Parse concatenation
    fn parseConcat(self: *Parser) !*ast.Node {
        var nodes: std.ArrayList(*ast.Node) = .empty;
        defer nodes.deinit(self.allocator);
        errdefer {
            for (nodes.items) |n| {
                n.destroy(self.allocator);
            }
        }

        while (true) {
            const token_type = self.peek();
            if (token_type == .pipe or token_type == .rparen or token_type == .eof) {
                break;
            }

            const node = try self.parseRepeat();
            nodes.append(self.allocator, node) catch |err| {
                node.destroy(self.allocator);
                return err;
            };
        }

        if (nodes.items.len == 0) {
            return ast.Node.createEmpty(self.allocator, common.Span.init(self.lexer.pos, self.lexer.pos));
        }

        if (nodes.items.len == 1) {
            return nodes.items[0];
        }

        // Build right-associative concatenation tree
        var result = nodes.pop().?;
        errdefer result.destroy(self.allocator);
        while (nodes.pop()) |left| {
            const span = common.Span.init(left.span.start, result.span.end);
            result = ast.Node.createConcat(self.allocator, left, result, span) catch |err| {
                left.destroy(self.allocator);
                return err;
            };
        }

        return result;
    }

    /// Set the parse-time flag state (`x` extended, `U` swap-greedy), keeping
    /// the lexer's view of extended mode in sync. Used to push and restore the
    /// flag scope around `(?x:...)` / `(?U:...)` and their standalone forms.
    fn setParseFlags(self: *Parser, extended: bool, swap_greedy: bool) void {
        self.extended = extended;
        self.lexer.extended = extended;
        self.swap_greedy = swap_greedy;
    }

    /// Determine a quantifier's greediness, consuming a trailing lazy `?` if
    /// present. Under `U` (swap-greedy) the default and lazy senses are flipped.
    fn quantifierGreedy(self: *Parser) !bool {
        const explicit_lazy = self.peek() == .question;
        if (explicit_lazy) try self.advance();
        return if (self.swap_greedy) explicit_lazy else !explicit_lazy;
    }

    fn isQuantifierNode(node: *ast.Node) bool {
        return switch (node.node_type) {
            .star, .plus, .optional, .repeat => true,
            else => false,
        };
    }

    fn checkQuantifierTarget(self: *Parser, node: *ast.Node) RegexError!void {
        if (isQuantifierNode(node)) return self.fail(RegexError.InvalidQuantifier, .nothing_to_repeat);
        // Lookbehind is never a QuantifiableAssertion in any mode; lookahead is
        // only quantifiable in Annex B (non-unicode) web-compat mode. Every
        // other assertion -- `^`, `$`, `\b`, `\B` -- is an Assertion and not a
        // Term that a Quantifier can follow (22.2.1), so ECMAScript rejects
        // `^*` outright; other dialects keep accepting it.
        switch (node.node_type) {
            .lookbehind => return self.fail(RegexError.InvalidQuantifier, .invalid_quantifier),
            .lookahead => if (self.unicode or self.unicode_sets)
                return self.fail(RegexError.InvalidQuantifier, .nothing_to_repeat),
            .anchor => if (self.ecmascript)
                return self.fail(RegexError.InvalidQuantifier, .nothing_to_repeat),
            else => {},
        }
    }

    /// Whether the `{` at the current token starts a braced quantifier:
    /// `{n}`, `{n,}`, `{n,m}`, and outside ECMAScript also `{,m}`, which
    /// Perl 5.34, PCRE2 10.43 and later, and YARA read as `{0,m}` (#51). An
    /// ECMAScript pattern keeps `{,m}` literal (Annex B), as did PCRE2 before
    /// 10.43. `{,}` is literal everywhere.
    fn validBoundedQuantifierAhead(self: *Parser) bool {
        var i = self.current_token.span.start + 1;
        const input = self.lexer.input;
        if (!self.ecmascript and i + 1 < input.len and input[i] == ',' and std.ascii.isDigit(input[i + 1])) {
            i += 1;
            while (i < input.len and std.ascii.isDigit(input[i])) : (i += 1) {}
            return i < input.len and input[i] == '}';
        }
        if (i >= input.len or !std.ascii.isDigit(input[i])) return false;
        while (i < input.len and std.ascii.isDigit(input[i])) : (i += 1) {}
        if (i < input.len and input[i] == ',') {
            i += 1;
            while (i < input.len and std.ascii.isDigit(input[i])) : (i += 1) {}
        }
        return i < input.len and input[i] == '}';
    }

    /// Parse repetition operators (*, +, ?, {m,n})
    fn parseRepeat(self: *Parser) !*ast.Node {
        var node = try self.parsePrimary();
        errdefer node.destroy(self.allocator);
        const start = node.span.start;

        while (true) {
            const token_type = self.peek();
            const span = common.Span.init(start, self.current_token.span.end);

            switch (token_type) {
                .star => {
                    try self.checkQuantifierTarget(node);
                    try self.advance();
                    // Check for lazy quantifier (? after *)
                    const greedy = try self.quantifierGreedy();
                    node = try ast.Node.createStar(self.allocator, node, greedy, span);
                },
                .plus => {
                    try self.checkQuantifierTarget(node);
                    try self.advance();
                    // Check for lazy quantifier (? after +)
                    const greedy = try self.quantifierGreedy();
                    node = try ast.Node.createPlus(self.allocator, node, greedy, span);
                },
                .question => {
                    try self.checkQuantifierTarget(node);
                    try self.advance();
                    // Check for lazy quantifier (? after ?)
                    const greedy = try self.quantifierGreedy();
                    node = try ast.Node.createOptional(self.allocator, node, greedy, span);
                },
                .lbrace => {
                    if (!self.validBoundedQuantifierAhead()) {
                        if (self.unicode or self.unicode_sets)
                            return self.fail(RegexError.InvalidQuantifier, .incomplete_quantifier_for_unicode_pattern);
                        break;
                    }
                    try self.checkQuantifierTarget(node);
                    try self.advance(); // consume {

                    // Parse minimum with overflow protection
                    var min: usize = 0;
                    while (self.peek() == .literal and self.current_token.value >= '0' and self.current_token.value <= '9') {
                        const digit: usize = self.current_token.value - '0';

                        // Check for multiplication/addition overflow before computing
                        if (min > (std.math.maxInt(usize) - digit) / 10) return RegexError.InvalidQuantifier;

                        const new_min = min * 10 + digit;

                        if (new_min > MAX_SAFE_QUANTIFIER) {
                            return RegexError.InvalidQuantifier;
                        }

                        min = new_min;
                        try self.advance();
                    }

                    var max: ?usize = min; // Default: exactly min times

                    // Check for comma (range syntax)
                    if (self.peek() == .literal and self.current_token.value == ',') {
                        try self.advance(); // consume ,

                        // Check if there's a max value
                        if (self.peek() == .literal and self.current_token.value >= '0' and self.current_token.value <= '9') {
                            max = 0;
                            while (self.peek() == .literal and self.current_token.value >= '0' and self.current_token.value <= '9') {
                                const digit: usize = self.current_token.value - '0';

                                // Check for multiplication/addition overflow
                                if (max.? > (std.math.maxInt(usize) - digit) / 10) {
                                    return RegexError.InvalidQuantifier;
                                }

                                const new_max = max.? * 10 + digit;

                                if (new_max > MAX_SAFE_QUANTIFIER) {
                                    return RegexError.InvalidQuantifier;
                                }

                                max = new_max;
                                try self.advance();
                            }
                        } else {
                            // {m,} means m or more (unbounded)
                            max = null;
                        }
                    }

                    try self.expect(.rbrace);

                    // Validate min <= max
                    if (max) |max_val| {
                        if (min > max_val)
                            return self.fail(RegexError.InvalidQuantifier, .quantifier_numbers_out_of_order);
                    }

                    const bounds = ast.RepeatBounds.init(min, max);
                    // Check for lazy quantifier (? after {m,n})
                    const greedy = try self.quantifierGreedy();
                    node = try ast.Node.createRepeat(self.allocator, node, bounds, greedy, span);
                },
                else => break,
            }
        }

        return node;
    }

    fn literalSequenceFromParts(self: *Parser, head: []const u8, tail: []const u8, span: common.Span) RegexError!*ast.Node {
        if (head.len == 0 and tail.len == 0) return ast.Node.createEmpty(self.allocator, span);
        const first_byte = if (head.len > 0) head[0] else tail[0];
        var node = try ast.Node.createLiteral(self.allocator, first_byte, span);
        errdefer node.destroy(self.allocator);
        const head_rest = if (head.len > 0) head[1..] else head;
        const tail_rest = if (head.len > 0) tail else tail[1..];
        for (head_rest) |b| {
            const next = try ast.Node.createLiteral(self.allocator, b, span);
            errdefer next.destroy(self.allocator);
            node = try ast.Node.createConcat(self.allocator, node, next, span);
        }
        for (tail_rest) |b| {
            const next = try ast.Node.createLiteral(self.allocator, b, span);
            errdefer next.destroy(self.allocator);
            node = try ast.Node.createConcat(self.allocator, node, next, span);
        }
        return node;
    }

    const DecimalFallback = struct {
        head: [4]u8 = undefined,
        head_len: usize = 0,
        tail: []const u8 = &.{},
    };

    fn decimalEscapeFallback(self: *Parser, token: Token) DecimalFallback {
        var res = DecimalFallback{};
        if (token.name != null) return res;
        const digits = self.lexer.input[token.span.start + 1 .. token.span.end];
        if (digits.len == 0 or digits[0] < '0' or digits[0] > '9') return res;
        if (digits[0] == '8' or digits[0] == '9') {
            res.head[0] = digits[0];
            res.head_len = 1;
            res.tail = digits[1..];
            return res;
        }

        var value: u8 = digits[0] - '0';
        var used: usize = 1;
        if (digits.len > 1 and digits[1] >= '0' and digits[1] <= '7') {
            value = value * 8 + (digits[1] - '0');
            used = 2;
            if (digits[0] <= '3' and digits.len > 2 and digits[2] >= '0' and digits[2] <= '7') {
                value = value * 8 + (digits[2] - '0');
                used = 3;
            }
        }
        if (self.bytes) {
            res.head[0] = value;
            res.head_len = 1;
        } else {
            const encoded_len = std.unicode.utf8Encode(value, res.head[0..4]) catch 1;
            if (encoded_len == 1 and value >= 0x80) res.head[0] = value;
            res.head_len = encoded_len;
        }
        res.tail = digits[used..];
        return res;
    }

    /// True when the raw input starting at `start` (the byte just after a `{`)
    /// forms a well-formed braced quantifier body — `DecimalDigits`, then either
    /// `}`, or `,` optionally followed by `DecimalDigits` then `}` (`{n}`, `{n,}`,
    /// `{n,m}`). Used to detect Annex B InvalidBracedQuantifier: such a `{` at an
    /// Atom position (no preceding atom) is a SyntaxError in ECMAScript, taking
    /// precedence over the ExtendedPatternCharacter literal-`{` interpretation.
    fn bracedQuantifierBodyAt(self: *Parser, start: usize) bool {
        const input = self.lexer.input;
        var i = start;
        const digits_start = i;
        while (i < input.len and input[i] >= '0' and input[i] <= '9') i += 1;
        if (i == digits_start) return false; // requires at least one digit
        if (i < input.len and input[i] == '}') return true; // {n}
        if (i < input.len and input[i] == ',') {
            i += 1;
            while (i < input.len and input[i] >= '0' and input[i] <= '9') i += 1;
            if (i < input.len and input[i] == '}') return true; // {n,} / {n,m}
        }
        return false;
    }

    /// Parse primary expressions (literals, groups, character classes)
    fn parsePrimary(self: *Parser) RegexError!*ast.Node {
        const token = self.current_token;
        const span = token.span;

        switch (token.token_type) {
            .literal => {
                try self.advance();
                // A multi-byte UTF-8/WTF-8 code unit is a SINGLE atom: group its
                // lead + continuation byte literals so a following quantifier
                // binds to the whole character/code unit, not just its last byte.
                // The matcher is byte-based, so the grouped concat matches the
                // same bytes; only quantifier binding changes.
                if (token.value >= 0xC0 and !self.bytes) {
                    var bytes: [4]u8 = undefined;
                    bytes[0] = token.value;
                    const expected_len: usize = unicode.utf8ByteSequenceLength(token.value);
                    var len: usize = 1;
                    while (len < expected_len and self.current_token.token_type == .literal and
                        self.current_token.value >= 0x80 and self.current_token.value < 0xC0)
                    {
                        bytes[len] = self.current_token.value;
                        len += 1;
                        try self.advance();
                    }
                    if (self.case_insensitive) {
                        if (unicode.decodeUtf8Lenient(bytes[0..len])) |dec| {
                            if (dec.len == len) return self.createSingletonClassSet(dec.codepoint, span);
                        }
                    }
                    var node = try ast.Node.createLiteral(self.allocator, bytes[0], span);
                    errdefer node.destroy(self.allocator);
                    for (bytes[1..len]) |b| {
                        const cont = try ast.Node.createLiteral(self.allocator, b, span);
                        errdefer cont.destroy(self.allocator);
                        node = try ast.Node.createConcat(self.allocator, node, cont, span);
                    }
                    return node;
                }
                if ((self.unicode or self.unicode_sets) and self.case_insensitive)
                    return self.createSingletonClassSet(token.value, span);
                return ast.Node.createLiteral(self.allocator, token.value, span);
            },
            .dot => {
                try self.advance();
                return ast.Node.createAny(self.allocator, span);
            },
            .caret => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .start_line, span);
            },
            .dollar => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .end_line, span);
            },
            .escape_d => {
                try self.advance();
                if (self.unicode or self.unicode_sets) return self.createBuiltinClassSet('d', span);
                return self.createOwnedCharClass(common.CharClasses.digit, span);
            },
            .escape_D => {
                try self.advance();
                if (self.unicode or self.unicode_sets) return self.createBuiltinClassSet('D', span);
                return self.createOwnedCharClass(common.CharClasses.non_digit, span);
            },
            .escape_w => {
                try self.advance();
                if (self.unicode or self.unicode_sets) return self.createBuiltinClassSet('w', span);
                return self.createOwnedCharClass(common.CharClasses.word, span);
            },
            .escape_W => {
                try self.advance();
                if (self.unicode or self.unicode_sets) return self.createBuiltinClassSet('W', span);
                return self.createOwnedCharClass(common.CharClasses.non_word, span);
            },
            .escape_s => {
                try self.advance();
                if (self.bytes) return self.createOwnedCharClass(common.CharClasses.whitespace, span);
                return self.createBuiltinClassSet('s', span);
            },
            .escape_S => {
                try self.advance();
                if (self.bytes) return self.createOwnedCharClass(common.CharClasses.non_whitespace, span);
                return self.createBuiltinClassSet('S', span);
            },
            .escape_b => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .word_boundary, span);
            },
            .escape_B => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .non_word_boundary, span);
            },
            .escape_A => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .start_text, span);
            },
            .escape_z => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .end_text, span);
            },
            .escape_Z => {
                try self.advance();
                return ast.Node.createAnchor(self.allocator, .end_text_before_newline, span);
            },
            .escape_char => {
                try self.advance();
                return ast.Node.createLiteral(self.allocator, token.value, span);
            },
            .backref => {
                try self.advance();
                const name = if (token.name) |n| self.normalizeGroupName(n) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    return self.fail(err, .invalid_escaped_character_for_unicode_pattern);
                } else null;
                errdefer if (name) |n| self.allocator.free(n);
                const index = token.index; // 1-based capture group index; 0 for named-only references
                if (name == null and index > self.total_capture_count and !(self.unicode or self.unicode_sets)) {
                    const fb = self.decimalEscapeFallback(token);
                    return self.literalSequenceFromParts(fb.head[0..fb.head_len], fb.tail, span);
                }
                return ast.Node.createBackreference(self.allocator, index, name, span);
            },
            .escape_p, .escape_P => {
                try self.advance();
                if (token.prop) |prop| {
                    return ast.Node.createUnicodeProperty(self.allocator, prop, token.token_type == .escape_P, span);
                }
                if (token.token_type == .escape_P) return RegexError.UnexpectedCharacter;
                if (!self.unicode_sets) return RegexError.InvalidEscapeSequence;
                const name = token.name orelse return RegexError.InvalidEscapeSequence;
                return self.stringPropertyNode(name, span);
            },
            .lparen => {
                // SECURITY: Check nesting depth to prevent stack overflow
                self.nesting_depth += 1;
                if (self.nesting_depth > MAX_NESTING_DEPTH) {
                    return RegexError.NestingTooDeep;
                }
                defer self.nesting_depth -= 1;

                try self.advance(); // consume (

                // Check for group extensions (?...)
                var capture_index: ?usize = null;
                var group_name: ?[]const u8 = null;
                // `parseGroupName` returns an owned normalized spelling before
                // the child/group node exists. Any later parse or allocation
                // failure must release it; successful node construction takes
                // ownership and cancels this error-only cleanup.
                errdefer if (group_name) |name| self.allocator.free(name);
                // Inline-modifier groups early-return below; regular/named/`(?:`
                // groups carry no flag delta.
                const group_mod: ?ast.Node.FlagDelta = null;

                if (self.current_token.token_type == .question) {
                    const q_end = self.current_token.span.end;
                    try self.advance(); // consume ?

                    // Group introducers must be an unescaped raw ASCII byte
                    // immediately following `?` (reject `(?\:a)` and `(? :a)` under /x).
                    const adjacent_raw = self.current_token.token_type == .literal and
                        self.current_token.span.start == q_end and
                        self.current_token.span.end == q_end + 1;

                    // Check what follows the ?
                    if (adjacent_raw) {
                        if (self.current_token.value == ':') {
                            // Non-capturing group (?:...)
                            try self.advance(); // consume :
                            // capture_index remains null
                        } else if (self.current_token.value == '=') {
                            // Positive lookahead (?=...)
                            try self.advance(); // consume =
                            const child = try self.parseAlternation();
                            errdefer child.destroy(self.allocator);
                            try self.expectWithReason(.rparen, .missing_closing_parenthesis);
                            return ast.Node.createLookahead(self.allocator, child, true, span);
                        } else if (self.current_token.value == '!') {
                            // Negative lookahead (?!...)
                            try self.advance(); // consume !
                            const child = try self.parseAlternation();
                            errdefer child.destroy(self.allocator);
                            try self.expectWithReason(.rparen, .missing_closing_parenthesis);
                            return ast.Node.createLookahead(self.allocator, child, false, span);
                        } else if (self.current_token.value == '>' and !self.ecmascript) {
                            // Atomic group (?>...) (PCRE, Perl): the body's first
                            // match is final; later failure does not retry it.
                            try self.advance(); // consume >
                            const child = try self.parseAlternation();
                            errdefer child.destroy(self.allocator);
                            try self.expectWithReason(.rparen, .missing_closing_parenthesis);
                            const node = try ast.Node.createGroup(self.allocator, child, null, span);
                            node.data.group.atomic = true;
                            return node;
                        } else if (self.current_token.value == 'P') {
                            // Python-style named group (?P<name>...). ECMAScript
                            // has no such form: after `(?` it allows only `:`,
                            // `=`, `!` and `<`, so `P` is a syntax error there.
                            if (self.ecmascript)
                                return self.fail(RegexError.UnexpectedCharacter, .unrecognized_character_after_group_start);
                            const p_end = self.current_token.span.end;
                            try self.advance(); // consume P
                            const p_adj = self.current_token.token_type == .literal and
                                self.current_token.span.start == p_end and
                                self.current_token.span.end == p_end + 1;
                            if (p_adj and self.current_token.value == '=') {
                                // Python/PCRE named backreference (?P=name), the
                                // same as \k<name>.
                                const name_start = self.current_token.span.start + 1;
                                var name_end = name_start;
                                const input = self.lexer.input;
                                while (name_end < input.len and input[name_end] != ')') : (name_end += 1) {}
                                if (name_end >= input.len) return self.fail(RegexError.UnexpectedEndOfPattern, .missing_closing_parenthesis);
                                const name = self.normalizeGroupName(input[name_start..name_end]) catch |err| {
                                    if (err == error.OutOfMemory) return error.OutOfMemory;
                                    return self.fail(err, .invalid_group_specifier_name);
                                };
                                errdefer self.allocator.free(name);
                                self.lexer.pos = name_end + 1;
                                self.lexer.pending_len = 0;
                                self.lexer.pending_pos = 0;
                                try self.advance();
                                return ast.Node.createBackreference(self.allocator, 0, name, span);
                            }
                            if (!p_adj or self.current_token.value != '<') {
                                return self.fail(RegexError.UnexpectedCharacter, .unrecognized_character_after_group_start);
                            }
                            try self.advance(); // consume <
                            group_name = try self.parseGroupName();
                            self.capture_count += 1;
                            capture_index = self.capture_count;
                        } else if (self.current_token.value == '<') {
                            // Check if it's lookbehind or named group
                            // Need to peek ahead to distinguish (?<=...) from (?<name>...)
                            const lt_end = self.current_token.span.end;
                            const saved_pos = self.lexer.pos;
                            const saved_token = self.current_token;
                            try self.advance(); // consume <
                            const lt_adj = self.current_token.token_type == .literal and
                                self.current_token.span.start == lt_end and
                                self.current_token.span.end == lt_end + 1;

                            if (lt_adj and self.current_token.value == '=') {
                                // Positive lookbehind (?<=...)
                                try self.advance(); // consume =
                                const child = try self.parseAlternation();
                                errdefer child.destroy(self.allocator);
                                try self.expectWithReason(.rparen, .missing_closing_parenthesis);
                                return ast.Node.createLookbehind(self.allocator, child, true, span);
                            } else if (lt_adj and self.current_token.value == '!') {
                                // Negative lookbehind (?<!...)
                                try self.advance(); // consume !
                                const child = try self.parseAlternation();
                                errdefer child.destroy(self.allocator);
                                try self.expectWithReason(.rparen, .missing_closing_parenthesis);
                                return ast.Node.createLookbehind(self.allocator, child, false, span);
                            } else {
                                // .NET/Perl-style named group (?<name>...)
                                // Restore position to re-parse the name.
                                self.lexer.pos = saved_pos;
                                self.current_token = saved_token;
                                try self.advance(); // consume <
                                group_name = self.parseGroupName() catch |err| {
                                    if (err == error.OutOfMemory) return error.OutOfMemory;
                                    return self.fail(err, .invalid_group_specifier_name);
                                };
                                self.capture_count += 1;
                                capture_index = self.capture_count;
                            }
                        } else if (isInlineFlagStart(self.current_token.value)) {
                            // Inline modifiers: `(?imsxU-imsxU:...)` scopes a
                            // group body; `(?imsxU-imsxU)` (no body) scopes the
                            // rest of the enclosing sequence. The ECMAScript
                            // match-time flags i/m/s become a FlagDelta on the
                            // group; local parse-time flags x (extended) and U
                            // (swap-greedy) are applied to the parser/lexer.
                            var mod = ast.Node.FlagDelta{};
                            var new_extended = self.extended;
                            var new_swap_greedy = self.swap_greedy;
                            var removing = false;
                            var standalone = false;
                            // Early errors: a flag may not repeat within, or appear
                            // in both, the add and remove groups (and only the
                            // recognized flags i/m/s/x/U are permitted — any
                            // other code point is a syntax error).
                            var add_mask: u5 = 0;
                            var remove_mask: u5 = 0;
                            while (true) {
                                if (self.peek() == .rparen) {
                                    standalone = true;
                                    break;
                                }
                                if (self.current_token.token_type != .literal) return RegexError.UnexpectedCharacter;
                                // ECMAScript: a modifier flag must be a literal
                                // source character, not a `\u…` escape that
                                // resolves to "i"/"m"/"s".
                                if (self.ecmascript and self.current_token.span.start < self.lexer.input.len and
                                    self.lexer.input[self.current_token.span.start] == '\\')
                                    return RegexError.UnexpectedCharacter;
                                const v = self.current_token.value;
                                if (v == ':') {
                                    // Stop here WITHOUT consuming `:` — the parse-
                                    // time flags are applied below so the first body
                                    // token lexes under them.
                                    break;
                                } else if (v == '-') {
                                    if (removing) return RegexError.UnexpectedCharacter;
                                    removing = true;
                                    try self.advance();
                                } else {
                                    const bit: u5 = switch (v) {
                                        'i' => 1 << 0,
                                        'm' => 1 << 1,
                                        's' => 1 << 2,
                                        'x' => if (self.ecmascript) return RegexError.UnexpectedCharacter else 1 << 3,
                                        'U' => if (self.ecmascript) return RegexError.UnexpectedCharacter else 1 << 4,
                                        else => return RegexError.UnexpectedCharacter,
                                    };
                                    const side = if (removing) &remove_mask else &add_mask;
                                    if (side.* & bit != 0) return RegexError.UnexpectedCharacter; // repeated flag
                                    side.* |= bit;
                                    if (add_mask & remove_mask != 0) return RegexError.UnexpectedCharacter; // added and removed
                                    const on = !removing;
                                    switch (v) {
                                        'i' => mod.i = on,
                                        'm' => mod.m = on,
                                        's' => mod.s = on,
                                        'x' => new_extended = on,
                                        'U' => new_swap_greedy = on,
                                        else => unreachable,
                                    }
                                    try self.advance();
                                }
                            }
                            if (removing and add_mask == 0 and remove_mask == 0) return RegexError.UnexpectedCharacter;

                            // Push the parse-time flag scope; restore on all exits.
                            const saved_extended = self.extended;
                            const saved_swap_greedy = self.swap_greedy;
                            const saved_ci = self.case_insensitive;
                            self.setParseFlags(new_extended, new_swap_greedy);
                            if (mod.i) |on| self.case_insensitive = on;

                            if (standalone) {
                                // ECMAScript has no standalone `(?ims)` directive —
                                // only the scoped `(?ims:…)` / `(?ims-i:…)` colon
                                // form. A modifier group without a colon body is a
                                // syntax error.
                                if (self.ecmascript) {
                                    self.case_insensitive = saved_ci;
                                    self.setParseFlags(saved_extended, saved_swap_greedy);
                                    return self.fail(RegexError.UnexpectedCharacter, .unrecognized_character_after_group_start);
                                }
                                // `(?...)` directive: close its paren, then wrap the
                                // remainder of the current alternative. Parse-time
                                // flags apply to that remainder, then are restored
                                // so siblings of the enclosing group are unaffected.
                                self.expect(.rparen) catch |e| {
                                    self.case_insensitive = saved_ci;
                                    self.setParseFlags(saved_extended, saved_swap_greedy);
                                    return e;
                                };
                                // The directive also covers the enclosing
                                // group's later alternatives. Recorded before
                                // the rest is parsed, so a later directive in
                                // it overrides this one.
                                if (mod.any()) {
                                    var merged = self.scope_mod orelse ast.Node.FlagDelta{};
                                    if (mod.i) |on| merged.i = on;
                                    if (mod.m) |on| merged.m = on;
                                    if (mod.s) |on| merged.s = on;
                                    self.scope_mod = merged;
                                }
                                if (new_extended != saved_extended) self.scope_extended = new_extended;
                                if (new_swap_greedy != saved_swap_greedy) self.scope_swap_greedy = new_swap_greedy;
                                const body = self.parseConcat() catch |e| {
                                    self.case_insensitive = saved_ci;
                                    self.setParseFlags(saved_extended, saved_swap_greedy);
                                    return e;
                                };
                                self.case_insensitive = saved_ci;
                                self.setParseFlags(saved_extended, saved_swap_greedy);
                                errdefer body.destroy(self.allocator);
                                const node = try ast.Node.createGroup(self.allocator, body, null, span);
                                if (mod.any()) node.data.group.mod = mod;
                                return node;
                            }

                            // Scoped group `(?...:body)`: consume `:` (now under the
                            // new lexer.extended), parse the body, restore, close.
                            self.advance() catch |e| {
                                self.case_insensitive = saved_ci;
                                self.setParseFlags(saved_extended, saved_swap_greedy);
                                return e;
                            };
                            const body = self.parseAlternation() catch |e| {
                                self.case_insensitive = saved_ci;
                                self.setParseFlags(saved_extended, saved_swap_greedy);
                                return e;
                            };
                            self.case_insensitive = saved_ci;
                            self.setParseFlags(saved_extended, saved_swap_greedy);
                            errdefer body.destroy(self.allocator);
                            try self.expectWithReason(.rparen, .missing_closing_parenthesis);
                            const node = try ast.Node.createGroup(self.allocator, body, null, span);
                            if (mod.any()) node.data.group.mod = mod;
                            return node;
                        } else {
                            // Unknown group extension
                            return self.fail(RegexError.UnexpectedCharacter, .unrecognized_character_after_group_start);
                        }
                    } else {
                        // Invalid syntax after (?
                        return self.fail(RegexError.UnexpectedCharacter, .unrecognized_character_after_group_start);
                    }
                } else {
                    // Regular capturing group - assign capture index BEFORE parsing child
                    self.capture_count += 1;
                    capture_index = self.capture_count;
                }

                const child = try self.parseAlternation();
                errdefer child.destroy(self.allocator);
                try self.expectWithReason(.rparen, .missing_closing_parenthesis);

                if (group_name) |name| {
                    return ast.Node.createNamedGroup(self.allocator, child, capture_index, name, span);
                } else {
                    const node = try ast.Node.createGroup(self.allocator, child, capture_index, span);
                    node.data.group.mod = group_mod;
                    return node;
                }
            },
            .lbracket => {
                return try self.parseCharClass();
            },
            .rbracket, .rbrace => {
                if (self.unicode or self.unicode_sets)
                    return self.fail(RegexError.UnexpectedCharacter, .unmatched_bracket_for_unicode_pattern);
                try self.advance();
                return ast.Node.createLiteral(self.allocator, if (token.token_type == .rbracket) ']' else '}', span);
            },
            .lbrace => {
                if (self.unicode or self.unicode_sets)
                    return self.fail(RegexError.UnexpectedCharacter, .incomplete_quantifier_for_unicode_pattern);
                // Annex B InvalidBracedQuantifier: a `{` that begins a well-formed
                // braced quantifier ({n}, {n,}, {n,m}) but has no atom to bind to is
                // a SyntaxError in ECMAScript, not a literal `{`.
                if (self.ecmascript and self.bracedQuantifierBodyAt(span.start + 1))
                    return self.fail(RegexError.UnexpectedCharacter, .nothing_to_repeat);
                try self.advance();
                return ast.Node.createLiteral(self.allocator, '{', span);
            },
            .star, .plus, .question => {
                return self.fail(RegexError.UnexpectedCharacter, .nothing_to_repeat);
            },
            else => {
                return RegexError.UnexpectedCharacter;
            },
        }
    }

    fn createOwnedCharClass(self: *Parser, class: common.CharClass, span: common.Span) RegexError!*ast.Node {
        // Static built-in ranges become AST-owned. If node allocation fails,
        // roll the duplicate back rather than orphaning it in the caller's
        // freeable allocator.
        const ranges = try self.allocator.dupe(common.CharRange, class.ranges);
        errdefer self.allocator.free(ranges);
        return ast.Node.createCharClass(self.allocator, .{
            .ranges = ranges,
            .negated = class.negated,
        }, span);
    }

    fn createSingletonClassSet(self: *Parser, cp: u21, span: common.Span) RegexError!*ast.Node {
        var items: std.ArrayList(ast.Node.ClassItem) = .empty;
        defer items.deinit(self.allocator);
        try items.append(self.allocator, .{ .range = .{ .lo = cp, .hi = cp } });
        return self.createClassSetNode(try self.finishClassSet(&items, .union_, false), span);
    }

    fn finishClassSet(
        self: *Parser,
        items: *std.ArrayList(ast.Node.ClassItem),
        op: ast.Node.ClassOp,
        negated: bool,
    ) RegexError!*ast.Node.ClassSet {
        const owned_items = try items.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_items) |item| self.destroyClassItem(item);
            self.allocator.free(owned_items);
        }
        const set = try self.allocator.create(ast.Node.ClassSet);
        set.* = .{
            .op = op,
            .negated = negated,
            .items = owned_items,
        };
        return set;
    }

    fn createClassSetNode(self: *Parser, set: *ast.Node.ClassSet, span: common.Span) RegexError!*ast.Node {
        errdefer self.destroyClassSet(set);
        return ast.Node.createClassSet(self.allocator, set, span);
    }

    /// Parse group name from (?P<name>...) or (?<name>...)
    /// Expects current token to be first character of name
    /// Consumes tokens until > is found
    fn parseGroupName(self: *Parser) ![]const u8 {
        const start = self.current_token.span.start;
        var end = start;
        while (end < self.lexer.input.len and self.lexer.input[end] != '>') : (end += 1) {}
        if (end >= self.lexer.input.len) return RegexError.UnexpectedEndOfPattern;

        const name = try self.normalizeGroupName(self.lexer.input[start..end]);
        errdefer self.allocator.free(name);
        self.lexer.pos = end + 1;
        self.lexer.pending_len = 0;
        self.lexer.pending_pos = 0;
        try self.advance();
        return name;
    }

    fn normalizeGroupName(self: *Parser, raw: []const u8) ![]const u8 {
        if (raw.len == 0) return RegexError.InvalidCharacterClass;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        var i: usize = 0;
        var first = true;
        while (i < raw.len) {
            const cp = try readGroupNameCodepoint(raw, &i);
            if (first) {
                if (!unicode.isIdentifierStart(cp)) return RegexError.InvalidCharacterClass;
                first = false;
            } else if (!unicode.isIdentifierContinue(cp)) {
                return RegexError.InvalidCharacterClass;
            }

            var buf: [4]u8 = undefined;
            const len = unicode.encodeUtf8(cp, &buf) catch return RegexError.InvalidCharacterClass;
            try out.appendSlice(self.allocator, buf[0..len]);
        }

        if (first) return RegexError.InvalidCharacterClass;
        return out.toOwnedSlice(self.allocator);
    }

    fn readGroupNameCodepoint(raw: []const u8, i: *usize) !unicode.Codepoint {
        if (raw[i.*] == '\\') return readGroupNameEscape(raw, i);
        const dec = unicode.decodeUtf8Lenient(raw[i.*..]) orelse return RegexError.InvalidCharacterClass;
        i.* += dec.len;
        if (dec.codepoint >= 0xD800 and dec.codepoint <= 0xDBFF) {
            const save = i.*;
            const lo = if (i.* < raw.len and raw[i.*] == '\\')
                readGroupNameEscape(raw, i) catch blk: {
                    i.* = save;
                    break :blk 0;
                }
            else if (i.* < raw.len) blk: {
                const next = unicode.decodeUtf8Lenient(raw[i.*..]) orelse break :blk 0;
                i.* += next.len;
                break :blk next.codepoint;
            } else 0;

            if (lo >= 0xDC00 and lo <= 0xDFFF)
                return @intCast(0x10000 + ((dec.codepoint - 0xD800) << 10) + (lo - 0xDC00));
            i.* = save;
        }
        if (dec.codepoint >= 0xD800 and dec.codepoint <= 0xDFFF) return RegexError.InvalidEscapeSequence;
        return dec.codepoint;
    }

    fn readGroupNameEscape(raw: []const u8, i: *usize) !unicode.Codepoint {
        if (i.* + 1 >= raw.len or raw[i.* + 1] != 'u') return RegexError.InvalidEscapeSequence;
        i.* += 2;
        const cp = try readUnicodeEscapeCodepoint(raw, i);
        if (cp >= 0xD800 and cp <= 0xDBFF) {
            const save = i.*;
            if (i.* + 2 <= raw.len and raw[i.*] == '\\' and raw[i.* + 1] == 'u') {
                i.* += 2;
                const lo = try readUnicodeEscapeCodepoint(raw, i);
                if (lo >= 0xDC00 and lo <= 0xDFFF) {
                    return @intCast(0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00));
                }
            }
            i.* = save;
        }
        if (cp >= 0xD800 and cp <= 0xDFFF) return RegexError.InvalidEscapeSequence;
        return @intCast(cp);
    }

    fn readUnicodeEscapeCodepoint(raw: []const u8, i: *usize) !u32 {
        var cp: u32 = 0;
        if (i.* < raw.len and raw[i.*] == '{') {
            i.* += 1;
            var n: usize = 0;
            while (i.* < raw.len) : (i.* += 1) {
                const d = hexValue(raw[i.*]) orelse break;
                cp = cp * 16 + d;
                n += 1;
                if (cp > 0x10FFFF) return RegexError.InvalidEscapeSequence;
            }
            if (n == 0 or i.* >= raw.len or raw[i.*] != '}') return RegexError.InvalidEscapeSequence;
            i.* += 1;
            return cp;
        }

        var n: usize = 0;
        while (n < 4) : (n += 1) {
            if (i.* + n >= raw.len) return RegexError.InvalidEscapeSequence;
            const d = hexValue(raw[i.* + n]) orelse return RegexError.InvalidEscapeSequence;
            cp = cp * 16 + d;
        }
        i.* += 4;
        return cp;
    }

    fn hexValue(c: u8) ?u8 {
        return switch (c) {
            '0'...'9' => |d| d - '0',
            'a'...'f' => |d| d - 'a' + 10,
            'A'...'F' => |d| d - 'A' + 10,
            else => null,
        };
    }

    /// Get POSIX character class by name
    fn getPosixClass(self: *Parser, name: []const u8) !common.CharClass {
        _ = self;
        if (std.mem.eql(u8, name, "alnum")) return common.CharClasses.posix_alnum;
        if (std.mem.eql(u8, name, "alpha")) return common.CharClasses.posix_alpha;
        if (std.mem.eql(u8, name, "blank")) return common.CharClasses.posix_blank;
        if (std.mem.eql(u8, name, "cntrl")) return common.CharClasses.posix_cntrl;
        if (std.mem.eql(u8, name, "digit")) return common.CharClasses.posix_digit;
        if (std.mem.eql(u8, name, "graph")) return common.CharClasses.posix_graph;
        if (std.mem.eql(u8, name, "lower")) return common.CharClasses.posix_lower;
        if (std.mem.eql(u8, name, "print")) return common.CharClasses.posix_print;
        if (std.mem.eql(u8, name, "punct")) return common.CharClasses.posix_punct;
        if (std.mem.eql(u8, name, "space")) return common.CharClasses.posix_space;
        if (std.mem.eql(u8, name, "upper")) return common.CharClasses.posix_upper;
        if (std.mem.eql(u8, name, "xdigit")) return common.CharClasses.posix_xdigit;
        return RegexError.InvalidCharacterClass;
    }

    /// Get literal character from token (special chars are literal inside [...])
    fn getCharClassChar(self: *Parser) ?u8 {
        return switch (self.current_token.token_type) {
            .literal => self.current_token.value,
            .escape_char => self.current_token.value,
            // Inside character class, special chars are treated as literals
            .dot => '.',
            .star => '*',
            .plus => '+',
            .question => '?',
            .pipe => '|',
            .lparen => '(',
            .rparen => ')',
            .lbrace => '{',
            .rbrace => '}',
            .dollar => '$',
            .caret => '^',
            .lbracket => '[', // Allow [ as literal (for non-POSIX cases)
            .escape_b => 0x08, // Inside a class, \b is backspace, not a word boundary.
            .backref => blk: {
                if (self.unicode or self.unicode_sets) break :blk null;
                if (self.current_token.name != null) break :blk null;
                const fb = self.decimalEscapeFallback(self.current_token);
                break :blk if (fb.head_len == 0) null else fb.head[0];
            },
            // These should not appear here
            .rbracket, .backslash, .escape_d, .escape_D, .escape_w, .escape_W, .escape_s, .escape_S, .escape_B, .escape_A, .escape_z, .escape_Z, .escape_p, .escape_P, .eof => null,
        };
    }

    /// Parse character class [...]
    /// Append a shorthand class's ranges into a character-class range list. A
    /// non-negated class contributes its ranges directly; a negated one (`\D`,
    /// `\S`, `\W`) contributes the complement over the byte range [0, 255].
    fn appendClassRanges(self: *Parser, ranges: *std.ArrayList(common.CharRange), cc: common.CharClass) !void {
        if (!cc.negated) {
            for (cc.ranges) |r| try ranges.append(self.allocator, r);
            return;
        }
        // Sort a copy of the source ranges, then emit the gaps over [0, 255].
        var tmp: [16]common.CharRange = undefined;
        const n = @min(cc.ranges.len, tmp.len);
        @memcpy(tmp[0..n], cc.ranges[0..n]);
        std.mem.sort(common.CharRange, tmp[0..n], {}, struct {
            fn lt(_: void, a: common.CharRange, b: common.CharRange) bool {
                return a.start < b.start;
            }
        }.lt);
        var next: u16 = 0;
        for (tmp[0..n]) |r| {
            if (r.start > next) try ranges.append(self.allocator, common.CharRange.init(@intCast(next), @intCast(r.start - 1)));
            if (@as(u16, r.end) + 1 > next) next = @as(u16, r.end) + 1;
        }
        if (next <= 255) try ranges.append(self.allocator, common.CharRange.init(@intCast(next), 255));
    }

    // ===== `/v` (unicodeSets) character classes ============================
    // Parsed directly from raw input so code-point operands and the set
    // operators `&&`/`--` are representable. Supports ranges, \d\w\s and their
    // negations, \p{...}/\P{...}, nested [...] classes, union, intersection and
    // difference. `\q{...}` string literals and string-valued properties are not
    // handled (those patterns raise a syntax error).

    fn classHex(input: []const u8, i: *usize, n: usize) ?u21 {
        if (i.* + n > input.len) return null;
        var cp: u21 = 0;
        var k: usize = 0;
        while (k < n) : (k += 1) {
            const d = std.fmt.charToDigit(input[i.* + k], 16) catch return null;
            cp = cp * 16 + d;
        }
        i.* += n;
        return cp;
    }

    /// Read one code point at `i`, resolving escapes. Returns null if the next
    /// token isn't a plain character (i.e. it's `]`, `[`, or a class escape that
    /// the operand parser handles).
    fn isClassIdentityEscape(c: u8, unicode_sets: bool) bool {
        if (unicode_sets) {
            switch (c) {
                '&', '!', '#', '%', ',', ':', ';', '<', '=', '>', '@', '`', '~' => return true,
                else => {},
            }
        }
        return switch (c) {
            '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/', '-' => true,
            else => false,
        };
    }

    fn readClassCp(input: []const u8, i: *usize, unicode_strict: bool, unicode_sets: bool) RegexError!?u21 {
        if (i.* >= input.len) return null;
        const c = input[i.*];
        if (c == ']' or c == '[') return null;
        if (c == '\\') {
            if (i.* + 1 >= input.len) return RegexError.InvalidEscapeSequence;
            const e = input[i.* + 1];
            switch (e) {
                'd', 'D', 'w', 'W', 's', 'S', 'p', 'P', 'q' => return null, // operand-level escapes
                'n' => {
                    i.* += 2;
                    return '\n';
                },
                'r' => {
                    i.* += 2;
                    return '\r';
                },
                't' => {
                    i.* += 2;
                    return '\t';
                },
                'f' => {
                    i.* += 2;
                    return 0x0C;
                },
                'v' => {
                    i.* += 2;
                    return 0x0B;
                },
                '0'...'7' => {
                    if (unicode_strict) {
                        if (e != '0' or (i.* + 2 < input.len and std.ascii.isDigit(input[i.* + 2])))
                            return RegexError.InvalidEscapeSequence;
                        i.* += 2;
                        return 0;
                    }
                    // Annex B LegacyOctalEscapeSequence inside [...]: up to 3
                    // octal digits with value <= 0xFF.
                    var val: u21 = e - '0';
                    i.* += 2;
                    if (i.* < input.len and input[i.*] >= '0' and input[i.*] <= '7') {
                        val = val * 8 + (input[i.*] - '0');
                        i.* += 1;
                        if (e <= '3' and i.* < input.len and input[i.*] >= '0' and input[i.*] <= '7') {
                            val = val * 8 + (input[i.*] - '0');
                            i.* += 1;
                        }
                    }
                    return val;
                },
                '8', '9' => {
                    if (unicode_strict) return RegexError.InvalidEscapeSequence;
                    i.* += 2;
                    return e;
                },
                'b' => {
                    i.* += 2;
                    return 0x08;
                },
                'c' => {
                    if (i.* + 2 < input.len and (std.ascii.isAlphabetic(input[i.* + 2]) or (!unicode_strict and (std.ascii.isDigit(input[i.* + 2]) or input[i.* + 2] == '_')))) {
                        const x = input[i.* + 2];
                        i.* += 3;
                        return x % 32;
                    }
                    if (unicode_strict) return RegexError.InvalidEscapeSequence;
                    i.* += 2;
                    return 'c';
                },
                'x' => {
                    i.* += 2;
                    if (classHex(input, i, 2)) |cp| return cp;
                    if (unicode_strict) return RegexError.InvalidEscapeSequence;
                    return 'x';
                },
                'u' => {
                    i.* += 2;
                    if (unicode_strict and i.* < input.len and input[i.*] == '{') {
                        i.* += 1;
                        var cp: u32 = 0;
                        var any = false;
                        while (i.* < input.len and input[i.*] != '}') : (i.* += 1) {
                            const d = std.fmt.charToDigit(input[i.*], 16) catch return RegexError.InvalidEscapeSequence;
                            cp = cp * 16 + d;
                            if (cp > 0x10FFFF) return RegexError.InvalidEscapeSequence;
                            any = true;
                        }
                        if (!any or i.* >= input.len) return RegexError.InvalidEscapeSequence;
                        i.* += 1; // consume }
                        return @intCast(cp);
                    }
                    const cp = classHex(input, i, 4) orelse {
                        if (unicode_strict) return RegexError.InvalidEscapeSequence;
                        return 'u';
                    };
                    // In Unicode mode a `\uLEAD\uTRAIL` surrogate pair combines
                    // into one astral code point (UTF16Decode) — e.g. the class
                    // `[𝌆]` is the single code point U+1D306.
                    if (unicode_strict and cp >= 0xD800 and cp <= 0xDBFF and
                        i.* + 1 < input.len and input[i.*] == '\\' and input[i.* + 1] == 'u')
                    {
                        const save = i.*;
                        i.* += 2;
                        if (classHex(input, i, 4)) |lo| {
                            if (lo >= 0xDC00 and lo <= 0xDFFF)
                                return @intCast(0x10000 + ((@as(u32, cp) - 0xD800) << 10) + (@as(u32, lo) - 0xDC00));
                        }
                        i.* = save; // the next `\u` is not a trail — keep the lead as-is
                    }
                    return cp;
                },
                else => {
                    // Identity escape of a syntax character.
                    if (unicode_strict and !isClassIdentityEscape(e, unicode_sets))
                        return RegexError.InvalidEscapeSequence;
                    i.* += 2;
                    return e;
                },
            }
        }
        const dec = unicode.decodeUtf8Lenient(input[i.*..]) orelse {
            i.* += 1;
            return c;
        };
        i.* += dec.len;
        return dec.codepoint;
    }

    fn appendEcmaWhitespaceItems(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) !void {
        for ([_]ast.Node.CpRange{
            .{ .lo = 0x0009, .hi = 0x000D },
            .{ .lo = 0x0020, .hi = 0x0020 },
            .{ .lo = 0x00A0, .hi = 0x00A0 },
            .{ .lo = 0x1680, .hi = 0x1680 },
            .{ .lo = 0x2000, .hi = 0x200A },
            .{ .lo = 0x2028, .hi = 0x2029 },
            .{ .lo = 0x202F, .hi = 0x202F },
            .{ .lo = 0x205F, .hi = 0x205F },
            .{ .lo = 0x3000, .hi = 0x3000 },
            .{ .lo = 0xFEFF, .hi = 0xFEFF },
        }) |range| {
            try items.append(self.allocator, .{ .range = range });
        }
    }

    fn buildBuiltinClassSet(self: *Parser, kind: u8) RegexError!*ast.Node.ClassSet {
        var items: std.ArrayList(ast.Node.ClassItem) = .empty;
        defer items.deinit(self.allocator);

        const lower = std.ascii.toLower(kind);
        const negated = std.ascii.isUpper(kind);
        if (lower == 'd') {
            try items.append(self.allocator, .{ .range = .{ .lo = '0', .hi = '9' } });
        } else if (lower == 'w') {
            try items.append(self.allocator, .{ .range = .{ .lo = '0', .hi = '9' } });
            try items.append(self.allocator, .{ .range = .{ .lo = 'A', .hi = 'Z' } });
            try items.append(self.allocator, .{ .range = .{ .lo = 'a', .hi = 'z' } });
            try items.append(self.allocator, .{ .range = .{ .lo = '_', .hi = '_' } });
        } else { // 's'
            try self.appendEcmaWhitespaceItems(&items);
        }

        return self.finishClassSet(&items, .union_, negated);
    }

    fn createBuiltinClassSet(self: *Parser, kind: u8, span: common.Span) RegexError!*ast.Node {
        return self.createClassSetNode(try self.buildBuiltinClassSet(kind), span);
    }

    /// A `\d\w\s` (and negations) shorthand as a nested set of code-point ranges.
    fn builtinClassItem(self: *Parser, kind: u8) RegexError!ast.Node.ClassItem {
        const set = try self.buildBuiltinClassSet(kind);
        return .{ .nested = set };
    }

    fn byteClassItem(self: *Parser, cc: common.CharClass) RegexError!ast.Node.ClassItem {
        var items: std.ArrayList(ast.Node.ClassItem) = .empty;
        defer items.deinit(self.allocator);
        for (cc.ranges) |r| {
            try items.append(self.allocator, .{ .range = .{ .lo = r.start, .hi = r.end } });
        }
        return .{ .nested = try self.finishClassSet(&items, .union_, cc.negated) };
    }

    fn destroyClassSet(self: *Parser, set: *ast.Node.ClassSet) void {
        for (set.items) |item| self.destroyClassItem(item);
        self.allocator.free(set.items);
        self.allocator.destroy(set);
    }

    fn destroyClassItem(self: *Parser, item: ast.Node.ClassItem) void {
        switch (item) {
            .nested => |set| self.destroyClassSet(set),
            .string => |s| self.allocator.free(s),
            .range, .property => {},
        }
    }

    fn appendOwnedClassItem(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem), item: ast.Node.ClassItem) RegexError!void {
        errdefer self.destroyClassItem(item);
        try items.append(self.allocator, item);
    }

    /// The set of strings for a `/v` property-of-strings, or null for an ordinary
    /// (code-point) property. Compact rule-derived string properties live here;
    /// full RGI_Emoji/ZWJ needs a dedicated generated sequence table.
    fn stringPropertyItem(self: *Parser, name: []const u8) RegexError!?ast.Node.ClassItem {
        var items: std.ArrayList(ast.Node.ClassItem) = .empty;
        errdefer {
            for (items.items) |item| self.destroyClassItem(item);
            items.deinit(self.allocator);
        }
        if (std.mem.eql(u8, name, "Emoji_Keycap_Sequence")) {
            try self.appendKeycapStrings(&items);
        } else if (std.mem.eql(u8, name, "RGI_Emoji_Tag_Sequence")) {
            try self.appendStringItem(&items, &.{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0065, 0xE006E, 0xE0067, 0xE007F });
            try self.appendStringItem(&items, &.{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0073, 0xE0063, 0xE0074, 0xE007F });
            try self.appendStringItem(&items, &.{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0077, 0xE006C, 0xE0073, 0xE007F });
        } else if (std.mem.eql(u8, name, "RGI_Emoji_Modifier_Sequence")) {
            try self.appendModifierSequenceStrings(&items);
        } else if (std.mem.eql(u8, name, "RGI_Emoji_Flag_Sequence")) {
            try self.appendFlagSequenceStrings(&items);
        } else if (std.mem.eql(u8, name, "RGI_Emoji_ZWJ_Sequence")) {
            try self.appendZwjSequenceStrings(&items);
        } else if (std.mem.eql(u8, name, "RGI_Emoji")) {
            try self.appendRgiEmojiStrings(&items);
        } else if (std.mem.eql(u8, name, "Basic_Emoji")) {
            try self.appendBasicEmojiStrings(&items);
        } else {
            return null;
        }
        return .{ .nested = try self.finishClassSet(&items, .union_, false) };
    }

    fn appendStringItem(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem), cps: []const u21) RegexError!void {
        const s = try self.allocator.dupe(u21, cps);
        errdefer self.allocator.free(s);
        try items.append(self.allocator, .{ .string = s });
    }

    fn appendKeycapStrings(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) RegexError!void {
        for ([_]u21{ '#', '*', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' }) |b| {
            try self.appendStringItem(items, &.{ b, 0xFE0F, 0x20E3 });
        }
    }

    fn appendModifierSequenceStrings(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) RegexError!void {
        for (prop_data.binaryRanges(.Emoji_Modifier_Base)) |r| {
            var cp: u21 = r.lo;
            while (cp <= r.hi) : (cp += 1) {
                var modifier: u21 = 0x1F3FB;
                while (modifier <= 0x1F3FF) : (modifier += 1) {
                    try self.appendStringItem(items, &.{ cp, modifier });
                }
            }
        }
    }

    fn appendFlagSequenceStrings(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) RegexError!void {
        const regions = [_][2]u8{
            .{ 'A', 'C' }, .{ 'A', 'D' }, .{ 'A', 'E' }, .{ 'A', 'F' }, .{ 'A', 'G' }, .{ 'A', 'I' }, .{ 'A', 'L' }, .{ 'A', 'M' }, .{ 'A', 'O' }, .{ 'A', 'Q' }, .{ 'A', 'R' }, .{ 'A', 'S' },
            .{ 'A', 'T' }, .{ 'A', 'U' }, .{ 'A', 'W' }, .{ 'A', 'X' }, .{ 'A', 'Z' }, .{ 'B', 'A' }, .{ 'B', 'B' }, .{ 'B', 'D' }, .{ 'B', 'E' }, .{ 'B', 'F' }, .{ 'B', 'G' }, .{ 'B', 'H' },
            .{ 'B', 'I' }, .{ 'B', 'J' }, .{ 'B', 'L' }, .{ 'B', 'M' }, .{ 'B', 'N' }, .{ 'B', 'O' }, .{ 'B', 'Q' }, .{ 'B', 'R' }, .{ 'B', 'S' }, .{ 'B', 'T' }, .{ 'B', 'V' }, .{ 'B', 'W' },
            .{ 'B', 'Y' }, .{ 'B', 'Z' }, .{ 'C', 'A' }, .{ 'C', 'C' }, .{ 'C', 'D' }, .{ 'C', 'F' }, .{ 'C', 'G' }, .{ 'C', 'H' }, .{ 'C', 'I' }, .{ 'C', 'K' }, .{ 'C', 'L' }, .{ 'C', 'M' },
            .{ 'C', 'N' }, .{ 'C', 'O' }, .{ 'C', 'P' }, .{ 'C', 'Q' }, .{ 'C', 'R' }, .{ 'C', 'U' }, .{ 'C', 'V' }, .{ 'C', 'W' }, .{ 'C', 'X' }, .{ 'C', 'Y' }, .{ 'C', 'Z' }, .{ 'D', 'E' },
            .{ 'D', 'G' }, .{ 'D', 'J' }, .{ 'D', 'K' }, .{ 'D', 'M' }, .{ 'D', 'O' }, .{ 'D', 'Z' }, .{ 'E', 'A' }, .{ 'E', 'C' }, .{ 'E', 'E' }, .{ 'E', 'G' }, .{ 'E', 'H' }, .{ 'E', 'R' },
            .{ 'E', 'S' }, .{ 'E', 'T' }, .{ 'E', 'U' }, .{ 'F', 'I' }, .{ 'F', 'J' }, .{ 'F', 'K' }, .{ 'F', 'M' }, .{ 'F', 'O' }, .{ 'F', 'R' }, .{ 'G', 'A' }, .{ 'G', 'B' }, .{ 'G', 'D' },
            .{ 'G', 'E' }, .{ 'G', 'F' }, .{ 'G', 'G' }, .{ 'G', 'H' }, .{ 'G', 'I' }, .{ 'G', 'L' }, .{ 'G', 'M' }, .{ 'G', 'N' }, .{ 'G', 'P' }, .{ 'G', 'Q' }, .{ 'G', 'R' }, .{ 'G', 'S' },
            .{ 'G', 'T' }, .{ 'G', 'U' }, .{ 'G', 'W' }, .{ 'G', 'Y' }, .{ 'H', 'K' }, .{ 'H', 'M' }, .{ 'H', 'N' }, .{ 'H', 'R' }, .{ 'H', 'T' }, .{ 'H', 'U' }, .{ 'I', 'C' }, .{ 'I', 'D' },
            .{ 'I', 'E' }, .{ 'I', 'L' }, .{ 'I', 'M' }, .{ 'I', 'N' }, .{ 'I', 'O' }, .{ 'I', 'Q' }, .{ 'I', 'R' }, .{ 'I', 'S' }, .{ 'I', 'T' }, .{ 'J', 'E' }, .{ 'J', 'M' }, .{ 'J', 'O' },
            .{ 'J', 'P' }, .{ 'K', 'E' }, .{ 'K', 'G' }, .{ 'K', 'H' }, .{ 'K', 'I' }, .{ 'K', 'M' }, .{ 'K', 'N' }, .{ 'K', 'P' }, .{ 'K', 'R' }, .{ 'K', 'W' }, .{ 'K', 'Y' }, .{ 'K', 'Z' },
            .{ 'L', 'A' }, .{ 'L', 'B' }, .{ 'L', 'C' }, .{ 'L', 'I' }, .{ 'L', 'K' }, .{ 'L', 'R' }, .{ 'L', 'S' }, .{ 'L', 'T' }, .{ 'L', 'U' }, .{ 'L', 'V' }, .{ 'L', 'Y' }, .{ 'M', 'A' },
            .{ 'M', 'C' }, .{ 'M', 'D' }, .{ 'M', 'E' }, .{ 'M', 'F' }, .{ 'M', 'G' }, .{ 'M', 'H' }, .{ 'M', 'K' }, .{ 'M', 'L' }, .{ 'M', 'M' }, .{ 'M', 'N' }, .{ 'M', 'O' }, .{ 'M', 'P' },
            .{ 'M', 'Q' }, .{ 'M', 'R' }, .{ 'M', 'S' }, .{ 'M', 'T' }, .{ 'M', 'U' }, .{ 'M', 'V' }, .{ 'M', 'W' }, .{ 'M', 'X' }, .{ 'M', 'Y' }, .{ 'M', 'Z' }, .{ 'N', 'A' }, .{ 'N', 'C' },
            .{ 'N', 'E' }, .{ 'N', 'F' }, .{ 'N', 'G' }, .{ 'N', 'I' }, .{ 'N', 'L' }, .{ 'N', 'O' }, .{ 'N', 'P' }, .{ 'N', 'R' }, .{ 'N', 'U' }, .{ 'N', 'Z' }, .{ 'O', 'M' }, .{ 'P', 'A' },
            .{ 'P', 'E' }, .{ 'P', 'F' }, .{ 'P', 'G' }, .{ 'P', 'H' }, .{ 'P', 'K' }, .{ 'P', 'L' }, .{ 'P', 'M' }, .{ 'P', 'N' }, .{ 'P', 'R' }, .{ 'P', 'S' }, .{ 'P', 'T' }, .{ 'P', 'W' },
            .{ 'P', 'Y' }, .{ 'Q', 'A' }, .{ 'R', 'E' }, .{ 'R', 'O' }, .{ 'R', 'S' }, .{ 'R', 'U' }, .{ 'R', 'W' }, .{ 'S', 'A' }, .{ 'S', 'B' }, .{ 'S', 'C' }, .{ 'S', 'D' }, .{ 'S', 'E' },
            .{ 'S', 'G' }, .{ 'S', 'H' }, .{ 'S', 'I' }, .{ 'S', 'J' }, .{ 'S', 'K' }, .{ 'S', 'L' }, .{ 'S', 'M' }, .{ 'S', 'N' }, .{ 'S', 'O' }, .{ 'S', 'R' }, .{ 'S', 'S' }, .{ 'S', 'T' },
            .{ 'S', 'V' }, .{ 'S', 'X' }, .{ 'S', 'Y' }, .{ 'S', 'Z' }, .{ 'T', 'A' }, .{ 'T', 'C' }, .{ 'T', 'D' }, .{ 'T', 'F' }, .{ 'T', 'G' }, .{ 'T', 'H' }, .{ 'T', 'J' }, .{ 'T', 'K' },
            .{ 'T', 'L' }, .{ 'T', 'M' }, .{ 'T', 'N' }, .{ 'T', 'O' }, .{ 'T', 'R' }, .{ 'T', 'T' }, .{ 'T', 'V' }, .{ 'T', 'W' }, .{ 'T', 'Z' }, .{ 'U', 'A' }, .{ 'U', 'G' }, .{ 'U', 'M' },
            .{ 'U', 'N' }, .{ 'U', 'S' }, .{ 'U', 'Y' }, .{ 'U', 'Z' }, .{ 'V', 'A' }, .{ 'V', 'C' }, .{ 'V', 'E' }, .{ 'V', 'G' }, .{ 'V', 'I' }, .{ 'V', 'N' }, .{ 'V', 'U' }, .{ 'W', 'F' },
            .{ 'W', 'S' }, .{ 'X', 'K' }, .{ 'Y', 'E' }, .{ 'Y', 'T' }, .{ 'Z', 'A' }, .{ 'Z', 'M' }, .{ 'Z', 'W' },
        };
        for (regions) |region| {
            try self.appendStringItem(items, &.{
                0x1F1E6 + @as(u21, region[0] - 'A'),
                0x1F1E6 + @as(u21, region[1] - 'A'),
            });
        }
    }

    fn appendZwjSequenceStrings(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) RegexError!void {
        for (rgi_data.zwj_sequences) |seq| {
            try self.appendStringItem(items, seq);
        }
    }

    fn appendRgiEmojiStrings(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) RegexError!void {
        try self.appendBasicEmojiStrings(items);
        try self.appendKeycapStrings(items);
        try self.appendModifierSequenceStrings(items);
        try self.appendFlagSequenceStrings(items);
        try self.appendStringItem(items, &.{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0065, 0xE006E, 0xE0067, 0xE007F });
        try self.appendStringItem(items, &.{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0073, 0xE0063, 0xE0074, 0xE007F });
        try self.appendStringItem(items, &.{ 0x1F3F4, 0xE0067, 0xE0062, 0xE0077, 0xE006C, 0xE0073, 0xE007F });
        try self.appendZwjSequenceStrings(items);
    }

    fn appendBasicEmojiStrings(self: *Parser, items: *std.ArrayList(ast.Node.ClassItem)) RegexError!void {
        for (prop_data.binaryRanges(.Emoji_Presentation)) |r| {
            var cp: u21 = r.lo;
            while (cp <= r.hi) : (cp += 1) {
                try self.appendStringItem(items, &.{cp});
            }
        }
        for (prop_data.binaryRanges(.Emoji)) |r| {
            var cp: u21 = r.lo;
            while (cp <= r.hi) : (cp += 1) {
                if (unicode.matchesSpec(cp, .{ .binary = .Emoji_Presentation })) continue;
                try self.appendStringItem(items, &.{ cp, 0xFE0F });
            }
        }
    }

    fn stringPropertyNode(self: *Parser, name: []const u8, span: common.Span) RegexError!*ast.Node {
        const item = (try self.stringPropertyItem(name)) orelse return RegexError.InvalidEscapeSequence;
        const set = switch (item) {
            .nested => |nested| nested,
            else => blk: {
                var items: std.ArrayList(ast.Node.ClassItem) = .empty;
                errdefer {
                    for (items.items) |owned_item| self.destroyClassItem(owned_item);
                    items.deinit(self.allocator);
                }
                try self.appendOwnedClassItem(&items, item);
                break :blk try self.finishClassSet(&items, .union_, false);
            },
        };
        return self.createClassSetNode(set, span);
    }

    /// Parse one `\p{...}`/`\P{...}` property escape as a class item.
    fn propertyClassItem(self: *Parser, input: []const u8, i: *usize) RegexError!ast.Node.ClassItem {
        var neg = input[i.* + 1] == 'P';
        i.* += 2; // consume \p
        if (i.* >= input.len or input[i.*] != '{') return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        i.* += 1;
        const begin = i.*;
        while (i.* < input.len and input[i.*] != '}') i.* += 1;
        if (i.* >= input.len) return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        const body = input[begin..i.*];
        i.* += 1; // consume }
        var lhs: ?[]const u8 = null;
        var name = body;
        if (std.mem.indexOfScalar(u8, body, '=')) |eq| {
            lhs = body[0..eq];
            name = body[eq + 1 ..];
        }
        if (lhs == null and name.len > 0 and name[0] == '^') {
            neg = !neg;
            name = name[1..];
            if (name.len == 0) return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        }
        if (self.unicode_sets and lhs == null and isStringPropertyName(name)) {
            // A property of strings can't be complemented (`\P{...}`).
            // Check `neg` BEFORE materializing the string set so `\P{RGI_Emoji}`
            // never leaks thousands of allocations.
            if (neg) return RegexError.UnexpectedCharacter;
            return (try self.stringPropertyItem(name)).?;
        }
        const spec = unicode.resolveProperty(lhs, name, self.unicode or self.unicode_sets) orelse return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
        return .{ .property = .{ .spec = spec, .negated = neg } };
    }

    /// Parse a `\q{a|bc|...}` string disjunction into a union of string items.
    fn parseQItem(self: *Parser, input: []const u8, i: *usize) RegexError!ast.Node.ClassItem {
        i.* += 2; // consume \q
        if (i.* >= input.len or input[i.*] != '{') return RegexError.InvalidEscapeSequence;
        i.* += 1; // consume {
        var alts: std.ArrayList(ast.Node.ClassItem) = .empty;
        errdefer {
            for (alts.items) |item| self.destroyClassItem(item);
            alts.deinit(self.allocator);
        }
        while (true) {
            var cps: std.ArrayList(u21) = .empty;
            defer cps.deinit(self.allocator);
            while (i.* < input.len and input[i.*] != '|' and input[i.*] != '}') {
                const cp = (try readClassCp(input, i, true, true)) orelse return RegexError.UnexpectedCharacter;
                try cps.append(self.allocator, cp);
            }
            try self.appendOwnedClassItem(&alts, .{ .string = try cps.toOwnedSlice(self.allocator) });
            if (i.* >= input.len) return RegexError.InvalidCharacterClass;
            if (input[i.*] == '}') {
                i.* += 1; // consume }
                break;
            }
            i.* += 1; // consume |
        }
        return .{ .nested = try self.finishClassSet(&alts, .union_, false) };
    }

    /// Parse one operand of a set expression (a range/char, escape, property, or
    /// nested class).
    fn isClassSetSyntaxChar(c: u8) bool {
        return switch (c) {
            '(', ')', '{', '}', '/', '-', '|' => true,
            else => false,
        };
    }

    fn isClassSetReservedDoublePunctuator(c: u8) bool {
        return switch (c) {
            '!', '#', '$', '%', '&', '*', '+', ',', '.', ':', ';', '<', '=', '>', '?', '@', '`', '~', '^' => true,
            else => false,
        };
    }

    fn classItemMayContainString(item: ast.Node.ClassItem) bool {
        return switch (item) {
            .string => |s| s.len != 1,
            .nested => |set| classSetMayContainString(set),
            .range, .property => false,
        };
    }

    fn itemsMayContainString(items: []const ast.Node.ClassItem, op: ast.Node.ClassOp) bool {
        if (items.len == 0) return false;
        return switch (op) {
            .union_ => blk: {
                for (items) |item| {
                    if (classItemMayContainString(item)) break :blk true;
                }
                break :blk false;
            },
            .intersection => blk: {
                for (items) |item| {
                    if (!classItemMayContainString(item)) break :blk false;
                }
                break :blk true;
            },
            .difference => classItemMayContainString(items[0]),
        };
    }

    fn classSetMayContainString(set: *const ast.Node.ClassSet) bool {
        if (set.negated) return false;
        return itemsMayContainString(set.items, set.op);
    }

    /// One ClassSetOperand, or in a ClassUnion a ClassSetRange; `was_range`
    /// reports which, because a range written `a-a` is still a range.
    fn parseSetOperand(self: *Parser, input: []const u8, i: *usize, was_range: *bool) RegexError!ast.Node.ClassItem {
        was_range.* = false;
        if (i.* >= input.len) return self.fail(RegexError.InvalidCharacterClass, .missing_character_class_terminator);
        const c = input[i.*];
        if (c == '[') {
            self.nesting_depth += 1;
            if (self.nesting_depth > MAX_NESTING_DEPTH) return RegexError.NestingTooDeep;
            defer self.nesting_depth -= 1;
            i.* += 1;
            const nested = try self.parseSetExpr(input, i);
            errdefer self.destroyClassSet(nested);
            if (i.* >= input.len or input[i.*] != ']') return self.fail(RegexError.InvalidCharacterClass, .missing_character_class_terminator);
            i.* += 1; // consume ]
            return .{ .nested = nested };
        }
        if (c == '\\' and i.* + 1 < input.len) {
            const e = input[i.* + 1];
            switch (e) {
                'd', 'D', 'w', 'W', 's', 'S' => {
                    i.* += 2;
                    return self.builtinClassItem(e);
                },
                'p', 'P' => return self.propertyClassItem(input, i),
                'q' => return self.parseQItem(input, i),
                else => {},
            }
        }
        if (isClassSetSyntaxChar(c)) return RegexError.UnexpectedCharacter;
        if (i.* + 1 < input.len and input[i.* + 1] == c and isClassSetReservedDoublePunctuator(c))
            return RegexError.UnexpectedCharacter;
        const lo = (try readClassCp(input, i, true, true)) orelse return RegexError.InvalidCharacterClass;
        // A range `lo-hi`, but only when `-` is followed by a real character (a
        // double `-` is the difference operator, a trailing `-` is a literal).
        if (i.* < input.len and input[i.*] == '-' and i.* + 1 < input.len and
            input[i.* + 1] != '-' and input[i.* + 1] != ']')
        {
            i.* += 1; // consume -
            if (i.* >= input.len) return RegexError.InvalidCharacterClass;
            const hc = input[i.*];
            if (isClassSetSyntaxChar(hc)) return RegexError.UnexpectedCharacter;
            if (i.* + 1 < input.len and input[i.* + 1] == hc and isClassSetReservedDoublePunctuator(hc))
                return RegexError.UnexpectedCharacter;
            const hi = (try readClassCp(input, i, true, true)) orelse return RegexError.InvalidCharacterClass;
            if (hi < lo) return RegexError.InvalidCharacterClass;
            was_range.* = true;
            return .{ .range = .{ .lo = lo, .hi = hi } };
        }
        return .{ .range = .{ .lo = lo, .hi = lo } };
    }

    fn parseSetExpr(self: *Parser, input: []const u8, i: *usize) RegexError!*ast.Node.ClassSet {
        var negated = false;
        if (i.* < input.len and input[i.*] == '^') {
            negated = true;
            i.* += 1;
        }
        var items: std.ArrayList(ast.Node.ClassItem) = .empty;
        errdefer {
            for (items.items) |item| self.destroyClassItem(item);
            items.deinit(self.allocator);
        }
        var op: ast.Node.ClassOp = .union_;
        if (i.* < input.len and input[i.*] == ']') {
            return self.finishClassSet(&items, .union_, negated);
        }
        var first_was_range = false;
        const first = try self.parseSetOperand(input, i, &first_was_range);
        try self.appendOwnedClassItem(&items, first);

        // Determine the operator from what follows the first operand.
        if (i.* + 1 < input.len and input[i.*] == '&' and input[i.* + 1] == '&') {
            op = .intersection;
        } else if (i.* + 1 < input.len and input[i.*] == '-' and input[i.* + 1] == '-') {
            op = .difference;
        }

        var was_range = false;
        if (op == .union_) {
            while (i.* < input.len and input[i.*] != ']') {
                try self.appendOwnedClassItem(&items, try self.parseSetOperand(input, i, &was_range));
            }
        } else {
            // ClassIntersection and ClassSubtraction take ClassSetOperands:
            // a nested class, a \q{...} disjunction or a single character.
            // A ClassSetRange belongs only to a ClassUnion (ECMA-262
            // 22.2.1), so /[a-z--b]/v and /[a--b-c]/v are SyntaxErrors.
            if (first_was_range) return RegexError.InvalidCharacterClass;
            const sep: u8 = if (op == .intersection) '&' else '-';
            while (i.* + 1 < input.len and input[i.*] == sep and input[i.* + 1] == sep) {
                i.* += 2; // consume operator
                try self.appendOwnedClassItem(&items, try self.parseSetOperand(input, i, &was_range));
                if (was_range) return RegexError.InvalidCharacterClass;
            }
        }

        if (negated and itemsMayContainString(items.items, op)) {
            return RegexError.UnexpectedCharacter;
        }

        return self.finishClassSet(&items, op, negated);
    }

    fn parseClassSetV(self: *Parser) RegexError!*ast.Node {
        const input = self.lexer.input;
        const open = self.current_token.span.start; // position of '['
        var i: usize = open + 1;
        const set = try self.parseSetExpr(input, &i);
        errdefer self.destroyClassSet(set);
        if (i >= input.len or input[i] != ']') return self.fail(RegexError.InvalidCharacterClass, .missing_character_class_terminator);
        i += 1; // consume ]
        // Resync the lexer to just past the class and re-read the next token.
        self.lexer.pos = i;
        self.lexer.in_class = false;
        self.lexer.pending_len = 0;
        self.lexer.pending_pos = 0;
        self.current_token = try self.lexer.next();
        return ast.Node.createClassSet(self.allocator, set, common.Span.init(open, i));
    }

    fn parseUnicodeClassAtom(self: *Parser, input: []const u8, i: *usize, unicode_strict: bool) RegexError!ast.Node.ClassItem {
        if (!self.ecmascript and i.* + 1 < input.len and input[i.*] == '[' and input[i.* + 1] == ':') {
            if (skipPosixInClass(input, i.*)) |end_bracket| {
                const name = input[i.* + 2 .. end_bracket - 1];
                const item = try self.byteClassItem(try self.getPosixClass(name));
                i.* = end_bracket + 1;
                return item;
            }
        }

        // ClassAtomNoDash permits an unescaped `[` in ordinary character
        // classes. Only the `v` grammar reserves it for nested ClassSetCharacter
        // operands, and that mode is parsed by parseClassSetV instead.
        if (i.* < input.len and input[i.*] == '[') {
            i.* += 1;
            return .{ .range = .{ .lo = '[', .hi = '[' } };
        }

        if (i.* < input.len and input[i.*] == '\\' and i.* + 1 < input.len) {
            const e = input[i.* + 1];
            switch (e) {
                'd', 'D', 'w', 'W', 's', 'S' => {
                    i.* += 2;
                    return self.builtinClassItem(e);
                },
                'p', 'P' => {
                    if (!self.lexer.identity_property and i.* + 2 < input.len and input[i.* + 2] == '{') return self.propertyClassItem(input, i);
                    if (unicode_strict) return self.fail(RegexError.InvalidEscapeSequence, .invalid_property_expression);
                    i.* += 2;
                    return .{ .range = .{ .lo = e, .hi = e } };
                },
                else => {},
            }
        }

        const cp = (try readClassCp(input, i, unicode_strict, false)) orelse return RegexError.InvalidCharacterClass;
        return .{ .range = .{ .lo = cp, .hi = cp } };
    }

    fn parseUnicodeCharClass(self: *Parser) RegexError!*ast.Node {
        const input = self.lexer.input;
        const open = self.current_token.span.start;
        var i: usize = open + 1;

        var negated = false;
        if (i < input.len and input[i] == '^') {
            negated = true;
            i += 1;
        }

        var items: std.ArrayList(ast.Node.ClassItem) = .empty;
        errdefer {
            for (items.items) |item| self.destroyClassItem(item);
            items.deinit(self.allocator);
        }

        const unicode_strict = self.unicode or self.unicode_sets;
        while (i < input.len and input[i] != ']') {
            const item = try self.parseUnicodeClassAtom(input, &i, unicode_strict);
            if (i < input.len and input[i] == '-' and i + 1 < input.len and input[i + 1] != ']') {
                switch (item) {
                    .range => |lo| if (lo.lo == lo.hi) {
                        i += 1;
                        const hi_item = try self.parseUnicodeClassAtom(input, &i, unicode_strict);
                        switch (hi_item) {
                            .range => |hi| if (hi.lo == hi.hi) {
                                if (hi.lo < lo.lo) return self.fail(RegexError.InvalidCharacterClass, .range_out_of_order_in_character_class);
                                try items.append(self.allocator, .{ .range = .{ .lo = lo.lo, .hi = hi.lo } });
                                continue;
                            } else if (!unicode_strict) {
                                try items.append(self.allocator, item);
                                try items.append(self.allocator, .{ .range = .{ .lo = '-', .hi = '-' } });
                                try self.appendOwnedClassItem(&items, hi_item);
                                continue;
                            } else return self.fail(RegexError.InvalidCharacterClass, .invalid_range_in_character_class_for_unicode_pattern),
                            else => {
                                if (!unicode_strict) {
                                    errdefer self.destroyClassItem(hi_item);
                                    try items.append(self.allocator, item);
                                    try items.append(self.allocator, .{ .range = .{ .lo = '-', .hi = '-' } });
                                    try self.appendOwnedClassItem(&items, hi_item);
                                    continue;
                                }
                                self.destroyClassItem(hi_item);
                                return self.fail(RegexError.InvalidCharacterClass, .invalid_range_in_character_class_for_unicode_pattern);
                            },
                        }
                    } else if (unicode_strict) {
                        return self.fail(RegexError.InvalidCharacterClass, .invalid_range_in_character_class_for_unicode_pattern);
                    },
                    else => {
                        if (unicode_strict) {
                            self.destroyClassItem(item);
                            return self.fail(RegexError.InvalidCharacterClass, .invalid_range_in_character_class_for_unicode_pattern);
                        }
                    },
                }
            }
            try self.appendOwnedClassItem(&items, item);
        }

        if (i >= input.len or input[i] != ']') return self.fail(RegexError.InvalidCharacterClass, .missing_character_class_terminator);
        i += 1;

        const set = try self.finishClassSet(&items, .union_, negated);
        const node = try self.createClassSetNode(set, common.Span.init(open, i));
        errdefer node.destroy(self.allocator);

        self.lexer.pos = i;
        self.lexer.in_class = false;
        self.lexer.pending_len = 0;
        self.lexer.pending_pos = 0;
        self.current_token = try self.lexer.next();
        return node;
    }

    fn currentClassContainsPropertyEscape(self: *Parser) bool {
        const input = self.lexer.input;
        var i = self.current_token.span.start + 1;
        while (i < input.len and input[i] != ']') : (i += 1) {
            if (input[i] == '\\' and i + 1 < input.len) {
                const e = input[i + 1];
                if ((e == 'p' or e == 'P') and i + 2 < input.len and input[i + 2] == '{') return true;
                i += 1;
            }
        }
        return false;
    }

    fn currentClassNeedsCodepoints(self: *Parser) bool {
        const input = self.lexer.input;
        var i = self.current_token.span.start + 1;
        while (i < input.len) : (i += 1) {
            if (input[i] == ']') return false;
            if (input[i] >= 0x80) return true;
            if (input[i] == '\\' and i + 1 < input.len) {
                const e = input[i + 1];
                if (e == 's' or e == 'S') return true;
                // A negated shorthand holds every character outside ASCII,
                // which a byte set would take one byte at a time.
                if (e == 'D' or e == 'W') return true;
                if (e == 'u' or e == 'x') return true;
                i += 1;
            }
        }
        return false;
    }

    fn parseCharClass(self: *Parser) !*ast.Node {
        // With the `v` flag, classes use set notation; parse from the raw input
        // (the byte-token stream can't represent code-point operands/operators).
        if (self.bytes) {
            // Byte mode: the class is a byte set, so the byte parser below
            // handles every member; a property escape has no byte meaning.
            if (self.currentClassContainsPropertyEscape()) return RegexError.UnsupportedInBytesMode;
        } else {
            if (self.unicode_sets) return self.parseClassSetV();
            if (self.unicode) return self.parseUnicodeCharClass();
            if (self.currentClassContainsPropertyEscape()) return self.parseUnicodeCharClass();
            if (self.currentClassNeedsCodepoints()) return self.parseUnicodeCharClass();
        }
        const start = self.current_token.span.start;
        try self.advance(); // consume [

        var negated = false;
        if (self.peek() == .caret) {
            negated = true;
            try self.advance();
        }

        var ranges: std.ArrayList(common.CharRange) = .empty;
        defer ranges.deinit(self.allocator);

        while (self.peek() != .rbracket and self.peek() != .eof) {
            // A `\d`/`\D`/`\w`/`\W`/`\s`/`\S` shorthand inside a class expands to
            // its character ranges (a negated shorthand contributes the complement
            // over the byte range).
            const shorthand: ?common.CharClass = switch (self.peek()) {
                .escape_d => common.CharClasses.digit,
                .escape_D => common.CharClasses.non_digit,
                .escape_w => common.CharClasses.word,
                .escape_W => common.CharClasses.non_word,
                .escape_s => common.CharClasses.whitespace,
                .escape_S => common.CharClasses.non_whitespace,
                else => null,
            };
            if (shorthand) |cc| {
                try self.appendClassRanges(&ranges, cc);
                try self.advance();
                continue;
            }
            // Check for POSIX character class [:name:]
            // We need to look ahead in the raw input, not the tokenized stream
            const current_pos = self.current_token.span.start;

            if (!self.ecmascript and current_pos + 1 < self.lexer.input.len and
                self.lexer.input[current_pos] == '[' and
                self.lexer.input[current_pos + 1] == ':')
            {
                if (skipPosixInClass(self.lexer.input, current_pos)) |end_bracket| {
                    const class_name = self.lexer.input[current_pos + 2 .. end_bracket - 1];
                    self.lexer.pos = end_bracket + 1;
                    self.current_token = try self.lexer.next();

                    const posix_class = try self.getPosixClass(class_name);
                    for (posix_class.ranges) |range| {
                        try ranges.append(self.allocator, range);
                    }
                    continue;
                }
                // Not a complete POSIX class, fall through to treat [ as literal
            }

            const first_char: u8 = blk: {
                if (self.peek() == .backref and !self.unicode and !self.unicode_sets and self.current_token.name == null) {
                    const fb = self.decimalEscapeFallback(self.current_token);
                    if (fb.head_len == 0) return RegexError.InvalidCharacterClass;
                    const total = fb.head_len + fb.tail.len;
                    for (0..total - 1) |k| {
                        const b = if (k < fb.head_len) fb.head[k] else fb.tail[k - fb.head_len];
                        try ranges.append(self.allocator, common.CharRange.init(b, b));
                    }
                    break :blk if (fb.tail.len > 0) fb.tail[fb.tail.len - 1] else fb.head[fb.head_len - 1];
                }
                break :blk self.getCharClassChar() orelse return RegexError.InvalidCharacterClass;
            };
            try self.advance();

            // Check for range (a-z)
            // '-' is only a range operator if there's a character after it
            // NonemptyClassRanges uses a source `-` separator. An escape that
            // decodes to '-' is still an atom, not a range operator.
            if (self.peek() == .literal and self.current_token.value == '-' and
                self.lexer.input[self.current_token.span.start] == '-')
            {
                try self.advance(); // consume -

                if (self.peek() == .rbracket or self.peek() == .eof) {
                    // '-' at end of class, treat both first_char and '-' as literals
                    try ranges.append(self.allocator, common.CharRange.init(first_char, first_char));
                    try ranges.append(self.allocator, common.CharRange.init('-', '-'));
                } else {
                    // It's a range
                    var trailing_fb: ?DecimalFallback = null;
                    const second_char: u8 = blk: {
                        if (self.peek() == .backref and !self.unicode and !self.unicode_sets and self.current_token.name == null) {
                            const fb = self.decimalEscapeFallback(self.current_token);
                            if (fb.head_len == 0) {
                                try ranges.append(self.allocator, common.CharRange.init(first_char, first_char));
                                try ranges.append(self.allocator, common.CharRange.init('-', '-'));
                                continue;
                            }
                            trailing_fb = fb;
                            break :blk fb.head[0];
                        }
                        break :blk self.getCharClassChar() orelse {
                            // Not a single char (e.g. shorthand `\d`): keep `-` as literal;
                            // `self.current_token` is already the token after `-`.
                            try ranges.append(self.allocator, common.CharRange.init(first_char, first_char));
                            try ranges.append(self.allocator, common.CharRange.init('-', '-'));
                            continue;
                        };
                    };
                    try self.advance();

                    // NonemptyClassRanges: a range whose start code point is
                    // greater than its end (e.g. `[d-G]`/`[z-a]`) is a SyntaxError
                    // in every mode (not an Annex B exception). This parser is
                    // byte-based, so a `\u`/multibyte escape expands to several
                    // bytes whose individual order is not the code-point order —
                    // only flag ranges whose BOTH bounds are single ASCII bytes
                    // (< 0x80), where byte order is code-point order. (A reversed
                    // multibyte range is rare and unreliable to detect by byte.)
                    if ((self.bytes or (first_char < 0x80 and second_char < 0x80)) and first_char > second_char)
                        return self.fail(RegexError.InvalidCharacterClass, .range_out_of_order_in_character_class);
                    try ranges.append(self.allocator, common.CharRange.init(first_char, second_char));
                    if (trailing_fb) |fb| {
                        for (fb.head[1..fb.head_len]) |b| try ranges.append(self.allocator, common.CharRange.init(b, b));
                        for (fb.tail) |b| try ranges.append(self.allocator, common.CharRange.init(b, b));
                    }
                }
            } else {
                // Single character
                try ranges.append(self.allocator, common.CharRange.init(first_char, first_char));
            }
        }

        if (self.peek() != .rbracket)
            return self.fail(RegexError.UnexpectedCharacter, .missing_character_class_terminator);
        try self.advance();

        const char_class = common.CharClass{
            .ranges = try ranges.toOwnedSlice(self.allocator),
            .negated = negated,
        };

        const span = common.Span.init(start, self.current_token.span.end);
        return ast.Node.createCharClass(self.allocator, char_class, span) catch |err| {
            self.allocator.free(char_class.ranges);
            return err;
        };
    }
};

test "lexer basic tokens" {
    var lexer = Lexer.init("a*b+c?");

    const t1 = try lexer.next();
    try std.testing.expectEqual(TokenType.literal, t1.token_type);
    try std.testing.expectEqual(@as(u8, 'a'), t1.value);

    const t2 = try lexer.next();
    try std.testing.expectEqual(TokenType.star, t2.token_type);

    const t3 = try lexer.next();
    try std.testing.expectEqual(TokenType.literal, t3.token_type);
    try std.testing.expectEqual(@as(u8, 'b'), t3.value);

    const t4 = try lexer.next();
    try std.testing.expectEqual(TokenType.plus, t4.token_type);

    const t5 = try lexer.next();
    try std.testing.expectEqual(TokenType.literal, t5.token_type);

    const t6 = try lexer.next();
    try std.testing.expectEqual(TokenType.question, t6.token_type);
}

test "lexer escape sequences" {
    var lexer = Lexer.init("\\d\\w\\s\\n");

    const t1 = try lexer.next();
    try std.testing.expectEqual(TokenType.escape_d, t1.token_type);

    const t2 = try lexer.next();
    try std.testing.expectEqual(TokenType.escape_w, t2.token_type);

    const t3 = try lexer.next();
    try std.testing.expectEqual(TokenType.escape_s, t3.token_type);

    const t4 = try lexer.next();
    try std.testing.expectEqual(TokenType.escape_char, t4.token_type);
    try std.testing.expectEqual(@as(u8, '\n'), t4.value);
}

test "parser simple literal" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator, "abc");
    var result = try parser.parse();
    defer result.deinit();

    try std.testing.expectEqual(ast.NodeType.concat, result.root.node_type);
}

test "parser alternation" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator, "a|b");
    var result = try parser.parse();
    defer result.deinit();

    try std.testing.expectEqual(ast.NodeType.alternation, result.root.node_type);
}

test "parser star" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator, "a*");
    var result = try parser.parse();
    defer result.deinit();

    try std.testing.expectEqual(ast.NodeType.star, result.root.node_type);
}

test "parser group" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator, "(ab)");
    var result = try parser.parse();
    defer result.deinit();

    try std.testing.expectEqual(ast.NodeType.group, result.root.node_type);
    try std.testing.expectEqual(@as(usize, 1), result.capture_count);
}

// Temporarily disabled - POSIX parsing needs redesign
// test "POSIX character class parsing" {
//     const allocator = std.testing.allocator;
//     var parser = try Parser.init(allocator, "[[:alpha:]]");
//     var tree = try parser.parse();
//     defer tree.deinit();
//
//     try std.testing.expectEqual(ast.NodeType.char_class, tree.root.node_type);
// }

test "parser: nesting depth limit" {
    const allocator = std.testing.allocator;

    // Create a pattern with 513 levels of nesting (exceeds MAX_NESTING_DEPTH of 512)
    var pattern_buf: [1100]u8 = undefined;
    var pos: usize = 0;

    // Write 513 opening parens
    for (0..513) |_| {
        pattern_buf[pos] = '(';
        pos += 1;
    }

    // Write 'a' in the middle
    pattern_buf[pos] = 'a';
    pos += 1;

    // Write 513 closing parens
    for (0..513) |_| {
        pattern_buf[pos] = ')';
        pos += 1;
    }

    const pattern = pattern_buf[0..pos];
    var parser = try Parser.init(allocator, pattern);
    const result = parser.parse();

    try std.testing.expectError(RegexError.NestingTooDeep, result);
}

test "parser: acceptable nesting depth" {
    const allocator = std.testing.allocator;

    // Create a pattern with 200 levels of nesting (well within MAX_NESTING_DEPTH of 512)
    var pattern_buf: [500]u8 = undefined;
    var pos: usize = 0;

    // Write 200 opening parens
    for (0..200) |_| {
        pattern_buf[pos] = '(';
        pos += 1;
    }

    // Write 'a' in the middle
    pattern_buf[pos] = 'a';
    pos += 1;

    // Write 200 closing parens
    for (0..200) |_| {
        pattern_buf[pos] = ')';
        pos += 1;
    }

    const pattern = pattern_buf[0..pos];
    var parser = try Parser.init(allocator, pattern);
    var result = try parser.parse();
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 200), result.capture_count);
}

test "parser tree ownership is exhaustive-allocation-failure safe" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator) !void {
            var parser = try Parser.init(allocator, "^alpha-(beta|gamma)-[a-z]+$");
            var result = try parser.parse();
            defer result.deinit();
        }
    }.run, .{});
}

test "parser: /v string property complement does not leak, /v punctuators & MayContainStrings, Annex B escapes" {
    const allocator = std.testing.allocator;

    // 1. \P{RGI_Emoji} under /v must fail without leaking string allocations.
    {
        var p = try Parser.init(allocator, "[\\P{RGI_Emoji}]");
        p.unicode_sets = true;
        p.ecmascript = true;
        try std.testing.expectError(RegexError.UnexpectedCharacter, p.parse());
    }

    // 2. /v ClassSetReservedPunctuator identity escapes (&, ~, !, etc.)
    {
        var p = try Parser.init(allocator, "[\\&\\~\\!]");
        p.unicode_sets = true;
        p.ecmascript = true;
        var tree = try p.parse();
        defer tree.deinit();
        try std.testing.expect(tree.root.data.class_set.matches('&', false));
        try std.testing.expect(tree.root.data.class_set.matches('~', false));
        try std.testing.expect(tree.root.data.class_set.matches('!', false));
    }

    // 3. /v MayContainStrings: single-cp \q{a}, intersection & difference complements.
    {
        for ([_][]const u8{ "[^\\q{a}]", "[^[\\q{ab}]&&[a-z]]", "[^[a-z]--[\\q{ab}]]" }) |pat| {
            var p = try Parser.init(allocator, pat);
            p.unicode_sets = true;
            p.ecmascript = true;
            var tree = try p.parse();
            defer tree.deinit();
        }
        var p_bad = try Parser.init(allocator, "[^\\q{ab}]");
        p_bad.unicode_sets = true;
        p_bad.ecmascript = true;
        try std.testing.expectError(RegexError.UnexpectedCharacter, p_bad.parse());
    }

    // 4. /iv negated property folds before complementing: [\P{Ll}]/iv rejects both 'a' and 'A'.
    {
        var p = try Parser.init(allocator, "[\\P{Ll}]");
        p.unicode_sets = true;
        p.case_insensitive = true;
        p.ecmascript = true;
        var tree = try p.parse();
        defer tree.deinit();
        try std.testing.expect(!tree.root.data.class_set.matchesMode('a', .unicode_sets));
        try std.testing.expect(!tree.root.data.class_set.matchesMode('A', .unicode_sets));
        try std.testing.expect(tree.root.data.class_set.matchesMode('1', .unicode_sets));
    }

    // 5. Annex B class escapes: [\89], [\k\A\z\Z\B], [\p], [a-\s]
    {
        var p = try Parser.init(allocator, "[\\89]");
        var tree = try p.parse();
        defer tree.deinit();
        try std.testing.expect(tree.root.data.char_class.matches('8'));
        try std.testing.expect(tree.root.data.char_class.matches('9'));
    }
    {
        var p = try Parser.init(allocator, "[\\k\\A\\z\\Z\\B\\p]");
        var tree = try p.parse();
        defer tree.deinit();
        for ("kAzZBp") |ch| try std.testing.expect(tree.root.data.char_class.matches(ch));
    }
    {
        var p = try Parser.init(allocator, "[a-\\s]");
        var tree = try p.parse();
        defer tree.deinit();
        try std.testing.expect(tree.root.data.class_set.matches('a', false));
        try std.testing.expect(tree.root.data.class_set.matches('-', false));
        try std.testing.expect(tree.root.data.class_set.matches(' ', false));
    }

    // 6. Escaped group introducer (?\:a) must be rejected.
    {
        var p = try Parser.init(allocator, "(?\\:a)");
        try std.testing.expectError(RegexError.UnexpectedCharacter, p.parse());
    }

    // 7. scanForNamedGroups/countCaptures ignore parens inside POSIX classes.
    try std.testing.expectEqual(@as(usize, 0), Parser.countCaptures("[[:alpha:](x)]"));
}
