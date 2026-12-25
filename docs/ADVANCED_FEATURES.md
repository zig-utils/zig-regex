# Advanced Features

This document describes the advanced features available in the zig-regex library.

## Table of Contents

- [Regex Macros & Composition](#regex-macros--composition)
- [Type-Safe Builder API](#type-safe-builder-api)
- [C FFI](#c-ffi)
- [WASM Support](#wasm-support)
- [Regex Lint & Analysis](#regex-lint--analysis)
- [Performance Features](#performance-features)

## Regex Macros & Composition

The macro system allows you to define reusable pattern components and compose them into larger patterns.

### Basic Usage

```zig
const std = @import("std");
const macros = @import("regex").macros;

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Create a macro registry
    var registry = macros.MacroRegistry.init(allocator);
    defer registry.deinit();

    // Define macros
    try registry.define("digit", "[0-9]");
    try registry.define("word", "[a-zA-Z]+");
    try registry.define("email_local", "[a-zA-Z0-9._%+-]+");
    try registry.define("email_domain", "[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}");

    // Expand macros in patterns
    const phone_pattern = try registry.expand("\\(?${digit}{3}\\)?[-. ]?${digit}{3}[-. ]?${digit}{4}");
    defer allocator.free(phone_pattern);

    const email_pattern = try registry.expand("${email_local}@${email_domain}");
    defer allocator.free(email_pattern);

    std.debug.print("Phone pattern: {s}\n", .{phone_pattern});
    std.debug.print("Email pattern: {s}\n", .{email_pattern});
}
```

### Common Predefined Macros

```zig
const macros = @import("regex").macros;

// Load all common macros
var registry = macros.MacroRegistry.init(allocator);
try macros.CommonMacros.loadInto(&registry);

// Available macros:
// - digit: [0-9]
// - word: [a-zA-Z]
// - word_char: [a-zA-Z0-9_]
// - whitespace: [ \t\r\n]
// - alpha: [a-zA-Z]
// - alnum: [a-zA-Z0-9]
// - hex: [0-9a-fA-F]
// - lower: [a-z]
// - upper: [A-Z]
// - email_local: [a-zA-Z0-9._%+-]+
// - email_domain: [a-zA-Z0-9.-]+\.[a-zA-Z]{2,}
// - ipv4_octet: (?:25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)
// - url_scheme: https?
```

## Type-Safe Builder API

The builder API provides a fluent interface for constructing regex patterns programmatically, reducing errors and improving readability.

### Basic Example

```zig
const std = @import("std");
const Builder = @import("regex").Builder;

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Create a builder
    var builder = Builder.init(allocator);
    defer builder.deinit();

    // Build a pattern: ^\d{3}-\d{4}$ (every call can fail to allocate)
    _ = try builder.startOfLine();
    _ = try (try builder.digit()).repeatExact(3);
    _ = try builder.literal("-");
    _ = try (try builder.digit()).repeatExact(4);
    _ = try builder.endOfLine();

    // Compile the pattern
    var regex = try builder.compile();
    defer regex.deinit();

    // Use it
    if (try regex.isMatch("123-4567")) {
        std.debug.print("Valid phone number!\n", .{});
    }
}
```

### Builder Methods

```zig
// Literals and character classes
.literal("text")        // Escaped literal text
.any()                  // Match any character (.)
.digit()                // Match digit (\d)
.word()                 // Match word character (\w)
.whitespace()           // Match whitespace (\s)
.charClass("abc")       // Custom character class [abc]
.notCharClass("abc")    // Negated class [^abc]
.charRange('a', 'z')    // Character range [a-z]

// Quantifiers
.oneOrMore()            // + (greedy)
.zeroOrMore()           // * (greedy)
.optional()             // ? (greedy)
.repeatExact(n)         // {n}
.repeatAtLeast(n)       // {n,}
.repeatRange(min, max)  // {min,max}

// Anchors and boundaries
.startOfLine()          // ^
.endOfLine()            // $
.wordBoundary()         // \b

// Groups and alternation
.startGroup()           // (
.endGroup()             // )
.startNonCapturingGroup() // (?:
.or_()                  // |
```

### Predefined Patterns

```zig
const Patterns = @import("regex").Patterns;

// Email validation
const email_pattern = try Patterns.email(allocator);
defer allocator.free(email_pattern);

// Available patterns:
// - email(allocator)
// - url(allocator)
// - ipv4(allocator)
// - phoneUS(allocator)
// - dateISO(allocator)  // YYYY-MM-DD
// - time24(allocator)   // HH:MM or HH:MM:SS
// - hexColor(allocator) // #RGB or #RRGGBB
// - creditCard(allocator)
// - uuid(allocator)
// - integer(allocator)
// - decimal(allocator)
// - identifier(allocator) // Variable names
```

### Pattern Composition

```zig
const Composer = @import("regex").Composer;

var composer = Composer.init(allocator);
defer composer.deinit();

// Add patterns
_ = try composer.add("foo");
_ = try composer.add("bar");
_ = try composer.add("baz");

// Compose with alternation: foo|bar|baz
const alt_pattern = try composer.alternatives();
defer allocator.free(alt_pattern);

// Compose with concatenation: foobarbaz
const seq_pattern = try composer.sequence();
defer allocator.free(seq_pattern);

// Wrap in a group: (foo|bar|baz)
const grouped = try composer.group();
defer allocator.free(grouped);
```

## C FFI

`zig build lib` builds a static and a shared library and installs their header:

```text
zig-out/include/zig_regex.h
zig-out/lib/libzig_regex.a
zig-out/lib/libzig_regex.so   (.dylib on macOS, .dll on Windows)
```

[`src/zig_regex.h`](../src/zig_regex.h) documents every function.

### C Usage Example

```c
#include <stdio.h>
#include <string.h>
#include "zig_regex.h"

int main(void) {
    const char *pattern = "(\\d{3})-(\\d{4})";
    const char *input = "Call 555-1234 or 555-9876";
    size_t len = strlen(input), start, end = 0;
    int error;

    ZigRegex *regex = zig_regex_compile_with_flags(pattern, strlen(pattern),
                                                   ZIG_REGEX_CASE_INSENSITIVE, &error);
    if (!regex) {
        fprintf(stderr, "invalid pattern: %d\n", error);
        return 1;
    }

    /* Every match, and its first group. */
    ZigMatch *match;
    while ((match = zig_regex_find_at(regex, input, len, end, &error))) {
        zig_match_get_capture(match, 1, &start, &end);
        printf("%s, area %.*s\n", zig_match_get_text(match), (int)(end - start), input + start);
        zig_match_get_capture(match, 0, &start, &end);
        zig_match_free(match);
    }

    zig_regex_free(regex);
    return error == ZIG_REGEX_NO_MATCH ? 0 : 1;
}
```

```bash
zig build lib && cc example.c -Izig-out/include zig-out/lib/libzig_regex.a -o example
```

### Python FFI Example

```python
import ctypes

lib = ctypes.CDLL("./zig-out/lib/libzig_regex.so")
lib.zig_regex_compile.argtypes = [ctypes.c_char_p]
lib.zig_regex_compile.restype = ctypes.c_void_p
lib.zig_regex_count.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
lib.zig_regex_count.restype = ctypes.c_ssize_t
lib.zig_regex_free.argtypes = [ctypes.c_void_p]

regex = lib.zig_regex_compile(rb"\d+")
if regex:
    text = b"1 and 23"
    print(lib.zig_regex_count(regex, text, len(text)))  # 2
    lib.zig_regex_free(regex)
```

## WASM Support

`zig build wasm` builds the same functions as `zig-out/lib/zig_regex.wasm`. See
[WASM.md](WASM.md).

## Regex Lint & Analysis

The linter analyzes regex patterns and provides warnings about potential issues.

### Basic Usage

```zig
const std = @import("std");
const Lint = @import("regex").Lint;

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var lint = Lint.init(allocator, "(a+)+");
    defer lint.deinit();
    try lint.analyze();

    for (lint.getWarnings()) |warning| {
        std.debug.print("{f}", .{warning});
    }
}
```

Each warning has a `level`, a `type`, a `position`, a `message` and often a
`suggestion`. The types are `catastrophic_backtracking`, `excessive_nesting`,
`empty_alternation`, `redundant_quantifier`, `inefficient_pattern`,
`ambiguous_pattern`, `complexity_warning` and `optimization_opportunity`.

`analyzePattern` rates the risk of a pattern, and `ComplexityAnalyzer.analyze`
scores its structure.

## Performance Features

### Hybrid Engine Architecture

The library automatically chooses between two engines:

- **Thompson NFA**: O(n*m) performance for basic patterns
- **Backtracking Engine**: Supports what is not regular (backreferences, general lookaround, atomic groups)

```zig
// This uses Thompson NFA (fast)
var regex1 = try Regex.compile(allocator, "\\d+[a-z]+");

// This uses backtracking (a backreference is not regular)
var regex2 = try Regex.compile(allocator, "(\\w)\\1");
```

### Optimization Features

- **Literal Prefix Optimization**: Patterns starting with literals use `indexOf` for fast scanning
- **Anchored Optimization**: Patterns anchored at start/end avoid unnecessary scanning
- **Min/Max Length Calculation**: Quickly reject inputs that are too short/long

### Benchmarking

`zig build bench` runs the suite behind [BENCHMARKS.md](BENCHMARKS.md).

## Thread Safety

A compiled `Regex` may be searched from any number of threads at once when its
allocator is thread-safe. `SharedRegex` counts references for a regex whose
owner is not the last to use it:

```zig
const SharedRegex = @import("regex").SharedRegex;

const shared = try SharedRegex.init(allocator, "\\d+");
defer shared.deinit();

// In each thread
const reference = shared.acquire();
defer reference.release();
const found = try reference.regex().isMatch("123");
```

`RegexCache` compiles each pattern once and keeps it. It is not synchronized:
give each thread its own.

For the hot path, compile a [`Program`](../README.md#allocation-free-matching-program-and-scratch)
once and give each thread a `Scratch`; matching then allocates nothing.

## Profiling

A `Profiler` collects the timings and counters you report to it:

```zig
const Profiler = @import("regex").Profiler;

var profiler = Profiler.init(allocator, true);

profiler.startCompilation();
var regex = try Regex.compile(allocator, "a+b+c+");
profiler.endCompilation();
defer regex.deinit();

profiler.startMatch();
_ = try regex.isMatch("aaabbbccc");
profiler.endMatch();

const metrics = profiler.getMetrics();
std.debug.print("{d} matches in {d} ns\n", .{ metrics.match_count, metrics.match_time_ns });
```

`zig build profiling-example` runs a complete program.
