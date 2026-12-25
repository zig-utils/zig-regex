const std = @import("std");
const unicode = @import("unicode.zig");

/// Character type used throughout the library
pub const Char = u8;

/// Position in the input string
pub const Position = usize;

/// Represents a range of characters (for character classes)
pub const CharRange = struct {
    start: Char,
    end: Char,

    pub fn contains(self: CharRange, c: Char) bool {
        return c >= self.start and c <= self.end;
    }

    pub fn init(start: Char, end: Char) CharRange {
        return .{ .start = start, .end = end };
    }
};

/// Character class - represents a set of characters
pub const CharClass = struct {
    ranges: []const CharRange,
    negated: bool = false,

    pub fn matches(self: CharClass, c: Char) bool {
        var found = false;
        for (self.ranges) |range| {
            if (range.contains(c)) {
                found = true;
                break;
            }
        }
        return if (self.negated) !found else found;
    }

    /// Case-insensitive membership test. Folding is applied to the *membership*
    /// decision (testing the character and its ASCII case variants), and only
    /// then is negation applied — so a negated class like `[^a]` under `i`
    /// correctly rejects both `a` and `A`.
    pub fn matchesCI(self: CharClass, c: Char) bool {
        const lo = std.ascii.toLower(c);
        const up = std.ascii.toUpper(c);
        var found = false;
        if (lo == up) {
            for (self.ranges) |range| {
                if (range.contains(c)) {
                    found = true;
                    break;
                }
            }
        } else {
            for (self.ranges) |range| {
                if (range.contains(lo) or range.contains(up)) {
                    found = true;
                    break;
                }
            }
        }
        return if (self.negated) !found else found;
    }
};

/// Comptime lookup table for ASCII `\w` (`[0-9A-Za-z_]`).
pub const ascii_word_table: [256]bool = blk: {
    var t: [256]bool = @splat(false);
    for (0..256) |b| {
        const c: u8 = @intCast(b);
        t[b] = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
    }
    break :blk t;
};

pub inline fn isWordByte(c: u8) bool {
    return ascii_word_table[c];
}

/// Regex compilation flags
pub const CompileFlags = packed struct {
    case_insensitive: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    extended: bool = false,
    unicode: bool = false,
    /// The `v` (unicodeSets) flag: character classes use set notation.
    unicode_sets: bool = false,
    /// ECMAScript-conformance mode. Parsing: disable PCRE/Perl extensions
    /// ECMAScript lacks (standalone inline modifiers `(?ims)`, unicode-escaped
    /// modifier flags). Matching: leftmost-first captures and match ends with
    /// RepeatMatcher's iteration rules, CR/U+2028/U+2029 as multiline line
    /// terminators, and Canonicalize for ignoreCase backreferences. Without it
    /// the Thompson engines stay leftmost-longest, which is also wrong for
    /// PCRE/Perl (leftmost-first backtrackers) but is left as it was.
    ecmascript: bool = false,
    /// Byte mode: the pattern and the input are raw bytes, not UTF-8 text.
    /// `\xHH` (one or two hex digits, or `\x{H..}` up to `FF`) is one byte,
    /// `.` matches any single byte (any byte but `\n` without `dot_all`),
    /// a raw byte of the pattern is one atom, character classes are byte sets
    /// and `\s`/`\S` are their ASCII forms. Case-insensitive matching folds
    /// ASCII letters only. Unicode property escapes and `\u` escapes are
    /// rejected with `error.UnsupportedInBytesMode`, as are the `unicode`,
    /// `unicode_sets` and `ecmascript` flags, whose semantics are defined over
    /// code points.
    bytes: bool = false,
};

pub fn isEcmaLineTerminator(cp: unicode.Codepoint) bool {
    return cp == '\n' or cp == '\r' or cp == 0x2028 or cp == 0x2029;
}

/// Whether U+2028 or U+2029 (WTF-8 `E2 80 A8` / `E2 80 A9`) starts at `i`.
pub fn isLsPsAt(input: []const u8, i: usize) bool {
    return i + 2 < input.len and input[i] == 0xE2 and input[i + 1] == 0x80 and
        (input[i + 2] == 0xA8 or input[i + 2] == 0xA9);
}

/// Multiline `^` holds at `pos` when the character before it is a line
/// terminator (ECMA-262 22.2.2.4 CompileAssertion). ECMAScript's
/// LineTerminator (12.3) is LF, CR, U+2028 and U+2029; other dialects keep
/// the LF-only rule.
pub fn lineTerminatorBefore(input: []const u8, pos: usize, flags: CompileFlags) bool {
    if (pos == 0 or pos > input.len) return false;
    const b = input[pos - 1];
    if (b == '\n') return true;
    if (!flags.ecmascript) return false;
    return b == '\r' or ((b == 0xA8 or b == 0xA9) and pos >= 3 and isLsPsAt(input, pos - 3));
}

/// Multiline `$` holds at `pos` when the character at it is a line
/// terminator; see `lineTerminatorBefore`.
pub fn lineTerminatorAt(input: []const u8, pos: usize, flags: CompileFlags) bool {
    if (pos >= input.len) return false;
    const b = input[pos];
    if (b == '\n') return true;
    if (!flags.ecmascript) return false;
    return b == '\r' or isLsPsAt(input, pos);
}

pub fn isHighSurrogate(cp: unicode.Codepoint) bool {
    return cp >= 0xD800 and cp <= 0xDBFF;
}

pub fn isLowSurrogate(cp: unicode.Codepoint) bool {
    return cp >= 0xDC00 and cp <= 0xDFFF;
}

pub fn ecmaCodePointLen(input: []const u8, pos: usize) ?usize {
    if (pos >= input.len) return null;
    const first = unicode.decodeUtf8Lenient(input[pos..]) orelse return null;
    if (isHighSurrogate(first.codepoint)) {
        const next = pos + first.len;
        if (next < input.len) {
            if (unicode.decodeUtf8Lenient(input[next..])) |second| {
                if (isLowSurrogate(second.codepoint)) return first.len + second.len;
            }
        }
    }
    return first.len;
}

/// Whether a match may start at `pos`. In UTF-8 mode a position inside a
/// character's encoding is not one: `\B` between the two bytes of `é` is not a
/// match, and `[^b]` does not take the tail of one. Under `/u` and `/v` the
/// second half of a surrogate pair encoded as WTF-8 is not one either. A stray
/// continuation byte that belongs to no character stands on its own. Always
/// true in byte mode.
pub fn isMatchStart(input: []const u8, pos: usize, flags: CompileFlags) bool {
    if (flags.bytes or pos == 0 or pos >= input.len or input[pos] < 0x80) return true;
    if (input[pos] & 0xC0 == 0x80) {
        var lead = pos;
        while (lead > 0 and pos - lead < 3) {
            lead -= 1;
            if (input[lead] & 0xC0 == 0x80) continue;
            const dec = unicode.decodeUtf8Lenient(input[lead..]) orelse return true;
            return lead + dec.len <= pos;
        }
        return true;
    }
    if (!flags.unicode and !flags.unicode_sets) return true;
    if (input[pos] != 0xED or pos < 3) return true;
    const low = unicode.decodeUtf8Lenient(input[pos..]) orelse return true;
    const high = unicode.decodeUtf8Lenient(input[pos - 3 ..]) orelse return true;
    return !(isLowSurrogate(low.codepoint) and isHighSurrogate(high.codepoint));
}

/// The first position at or after `pos` where a match may start.
pub fn matchStartAtOrAfter(input: []const u8, pos: usize, flags: CompileFlags) usize {
    var p = pos;
    while (!isMatchStart(input, p, flags)) p += 1;
    return p;
}

/// The next position after `pos` where a match may start, `input.len + 1` when
/// `pos` is the end of the input.
pub fn nextMatchStart(input: []const u8, pos: usize, flags: CompileFlags) usize {
    if (pos >= input.len) return input.len + 1;
    if (flags.bytes) return pos + 1;
    if (flags.unicode or flags.unicode_sets) return pos + (ecmaCodePointLen(input, pos) orelse 1);
    const dec = unicode.decodeUtf8Lenient(input[pos..]) orelse return pos + 1;
    return pos + dec.len;
}

pub fn dotMatchLen(input: []const u8, pos: usize, flags: CompileFlags) ?usize {
    if (pos >= input.len) return null;
    // Byte mode: `.` is one byte, any byte but `\n` unless `dot_all`.
    if (flags.bytes) return if (!flags.dot_all and input[pos] == '\n') null else 1;

    const dec = unicode.decodeUtf8Lenient(input[pos..]) orelse {
        const b = input[pos];
        if (!flags.dot_all and (b == '\n' or b == '\r')) return null;
        return 1;
    };

    if (!flags.dot_all and isEcmaLineTerminator(dec.codepoint)) return null;
    const is_unicode = flags.unicode or flags.unicode_sets;
    if (!is_unicode and dec.codepoint > 0xFFFF) return null;
    if (is_unicode and dec.codepoint >= 0xD800 and dec.codepoint <= 0xDBFF) {
        const next = pos + dec.len;
        if (next < input.len) {
            if (unicode.decodeUtf8Lenient(input[next..])) |second| {
                if (second.codepoint >= 0xDC00 and second.codepoint <= 0xDFFF) {
                    return @as(usize, dec.len) + second.len;
                }
            }
        }
    }
    return dec.len;
}

/// Span in the source pattern (for error reporting)
pub const Span = struct {
    start: Position,
    end: Position,

    pub fn init(start: Position, end: Position) Span {
        return .{ .start = start, .end = end };
    }

    pub fn len(self: Span) usize {
        return self.end - self.start;
    }
};

/// Predefined character classes
pub const CharClasses = struct {
    /// Digits: [0-9]
    pub const digit = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('0', '9'),
        },
        .negated = false,
    };

    /// Non-digits: [^0-9]
    pub const non_digit = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('0', '9'),
        },
        .negated = true,
    };

    /// Word characters: [a-zA-Z0-9_]
    pub const word = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('a', 'z'),
            CharRange.init('A', 'Z'),
            CharRange.init('0', '9'),
            CharRange.init('_', '_'),
        },
        .negated = false,
    };

    /// Non-word characters: [^a-zA-Z0-9_]
    pub const non_word = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('a', 'z'),
            CharRange.init('A', 'Z'),
            CharRange.init('0', '9'),
            CharRange.init('_', '_'),
        },
        .negated = true,
    };

    /// Whitespace: [ \t\n\r\f\v]
    pub const whitespace = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(' ', ' '),
            CharRange.init('\t', '\t'),
            CharRange.init('\n', '\n'),
            CharRange.init('\r', '\r'),
            CharRange.init(0x0C, 0x0C), // \f
            CharRange.init(0x0B, 0x0B), // \v
        },
        .negated = false,
    };

    /// Non-whitespace: [^ \t\n\r\f\v]
    pub const non_whitespace = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(' ', ' '),
            CharRange.init('\t', '\t'),
            CharRange.init('\n', '\n'),
            CharRange.init('\r', '\r'),
            CharRange.init(0x0C, 0x0C), // \f
            CharRange.init(0x0B, 0x0B), // \v
        },
        .negated = true,
    };

    // POSIX Character Classes
    // These follow the POSIX standard for character class names

    /// POSIX [:alnum:] - Alphanumeric characters [a-zA-Z0-9]
    pub const posix_alnum = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('a', 'z'),
            CharRange.init('A', 'Z'),
            CharRange.init('0', '9'),
        },
        .negated = false,
    };

    /// POSIX [:alpha:] - Alphabetic characters [a-zA-Z]
    pub const posix_alpha = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('a', 'z'),
            CharRange.init('A', 'Z'),
        },
        .negated = false,
    };

    /// POSIX [:blank:] - Space and tab [ \t]
    pub const posix_blank = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(' ', ' '),
            CharRange.init('\t', '\t'),
        },
        .negated = false,
    };

    /// POSIX [:cntrl:] - Control characters [\x00-\x1F\x7F]
    pub const posix_cntrl = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(0x00, 0x1F),
            CharRange.init(0x7F, 0x7F),
        },
        .negated = false,
    };

    /// POSIX [:digit:] - Digits [0-9]
    pub const posix_digit = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('0', '9'),
        },
        .negated = false,
    };

    /// POSIX [:graph:] - Visible characters [\x21-\x7E]
    pub const posix_graph = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(0x21, 0x7E),
        },
        .negated = false,
    };

    /// POSIX [:lower:] - Lowercase letters [a-z]
    pub const posix_lower = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('a', 'z'),
        },
        .negated = false,
    };

    /// POSIX [:print:] - Printable characters [\x20-\x7E]
    pub const posix_print = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(0x20, 0x7E),
        },
        .negated = false,
    };

    /// POSIX [:punct:] - Punctuation characters [!-/:-@\[-`{-~]
    pub const posix_punct = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('!', '/'),
            CharRange.init(':', '@'),
            CharRange.init('[', '`'),
            CharRange.init('{', '~'),
        },
        .negated = false,
    };

    /// POSIX [:space:] - Whitespace characters [ \t\n\r\f\v]
    pub const posix_space = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init(' ', ' '),
            CharRange.init('\t', '\t'),
            CharRange.init('\n', '\n'),
            CharRange.init('\r', '\r'),
            CharRange.init(0x0C, 0x0C), // \f
            CharRange.init(0x0B, 0x0B), // \v
        },
        .negated = false,
    };

    /// POSIX [:upper:] - Uppercase letters [A-Z]
    pub const posix_upper = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('A', 'Z'),
        },
        .negated = false,
    };

    /// POSIX [:xdigit:] - Hexadecimal digits [0-9A-Fa-f]
    pub const posix_xdigit = CharClass{
        .ranges = &[_]CharRange{
            CharRange.init('0', '9'),
            CharRange.init('A', 'F'),
            CharRange.init('a', 'f'),
        },
        .negated = false,
    };
};

test "char range contains" {
    const range = CharRange.init('a', 'z');
    try std.testing.expect(range.contains('a'));
    try std.testing.expect(range.contains('m'));
    try std.testing.expect(range.contains('z'));
    try std.testing.expect(!range.contains('A'));
    try std.testing.expect(!range.contains('0'));
}

test "char class matches" {
    const digit_class = CharClasses.digit;
    try std.testing.expect(digit_class.matches('0'));
    try std.testing.expect(digit_class.matches('5'));
    try std.testing.expect(digit_class.matches('9'));
    try std.testing.expect(!digit_class.matches('a'));

    const non_digit_class = CharClasses.non_digit;
    try std.testing.expect(!non_digit_class.matches('0'));
    try std.testing.expect(non_digit_class.matches('a'));
}

test "word char class" {
    const word_class = CharClasses.word;
    try std.testing.expect(word_class.matches('a'));
    try std.testing.expect(word_class.matches('Z'));
    try std.testing.expect(word_class.matches('5'));
    try std.testing.expect(word_class.matches('_'));
    try std.testing.expect(!word_class.matches(' '));
    try std.testing.expect(!word_class.matches('-'));
}

test "whitespace char class" {
    const ws_class = CharClasses.whitespace;
    try std.testing.expect(ws_class.matches(' '));
    try std.testing.expect(ws_class.matches('\t'));
    try std.testing.expect(ws_class.matches('\n'));
    try std.testing.expect(!ws_class.matches('a'));
}
