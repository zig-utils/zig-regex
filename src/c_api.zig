const std = @import("std");
const Regex = @import("regex.zig").Regex;
const Match = @import("regex.zig").Match;

/// C FFI for the Zig regex library
///
/// This module provides a C-compatible API for using the regex library
/// from other languages (C, C++, Python via ctypes, etc.)
///
/// Example usage from C:
/// ```c
/// #include "zig_regex.h"
///
/// ZigRegex* regex = zig_regex_compile("\\d+");
/// if (regex) {
///     int matches = zig_regex_is_match(regex, "test 123");
///     printf("Matches: %d\n", matches);
///     zig_regex_free(regex);
/// }
/// ```
/// Opaque handle to a compiled regex
pub const ZigRegex = opaque {};

/// Opaque handle to a match result
pub const ZigMatch = opaque {};

/// Error codes
pub const ZigRegexError = enum(c_int) {
    ok = 0,
    compile_error = -1,
    invalid_pattern = -2,
    out_of_memory = -3,
    no_match = -4,
    null_pointer = -5,
};

// Global allocator for C API (uses C allocator)
const c_allocator = std.heap.c_allocator;

/// C-owned match wrapper holding a null-terminated copy of the matched text so
/// `zig_match_get_text` never overreads past `match.slice` or dangles if the
/// caller frees `input`.
const CMatch = struct {
    match: Match,
    text_z: [:0]u8,
};

/// Compile a regex pattern
///
/// Returns NULL on error or NULL pattern.
/// The returned regex must be freed with zig_regex_free().
export fn zig_regex_compile(pattern: ?[*:0]const u8) ?*ZigRegex {
    const pat = pattern orelse return null;
    const pattern_slice = std.mem.span(pat);

    const regex_ptr = c_allocator.create(Regex) catch return null;
    regex_ptr.* = Regex.compile(c_allocator, pattern_slice) catch {
        c_allocator.destroy(regex_ptr);
        return null;
    };

    return @ptrCast(regex_ptr);
}

/// Free a compiled regex
export fn zig_regex_free(regex: ?*ZigRegex) void {
    if (regex) |r| {
        const regex_ptr: *Regex = @ptrCast(@alignCast(r));
        regex_ptr.deinit();
        c_allocator.destroy(regex_ptr);
    }
}

/// Check if a pattern matches a string
///
/// Returns 1 if matches, 0 if no match, negative ZigRegexError on error.
export fn zig_regex_is_match(regex: ?*const ZigRegex, input: ?[*:0]const u8) c_int {
    const r = regex orelse return @backingInt(ZigRegexError.null_pointer);
    const inp = input orelse return @backingInt(ZigRegexError.null_pointer);

    const regex_ptr: *const Regex = @ptrCast(@alignCast(r));
    const input_slice = std.mem.span(inp);

    const result = regex_ptr.isMatch(input_slice) catch |err| return switch (err) {
        error.OutOfMemory => @backingInt(ZigRegexError.out_of_memory),
        else => @backingInt(ZigRegexError.compile_error),
    };
    return if (result) 1 else 0;
}

/// Find the first match in a string
///
/// Returns NULL if no match or on error.
/// The returned match must be freed with zig_match_free().
export fn zig_regex_find(regex: ?*const ZigRegex, input: ?[*:0]const u8) ?*ZigMatch {
    const r = regex orelse return null;
    const inp = input orelse return null;

    const regex_ptr: *const Regex = @ptrCast(@alignCast(r));
    const input_slice = std.mem.span(inp);

    const maybe_match = regex_ptr.find(input_slice) catch return null;
    if (maybe_match) |match| {
        var mut_match = match;
        const text_z = c_allocator.dupeSentinel(u8, match.slice, 0) catch {
            mut_match.deinit(c_allocator);
            return null;
        };
        const match_ptr = c_allocator.create(CMatch) catch {
            c_allocator.free(text_z);
            mut_match.deinit(c_allocator);
            return null;
        };
        match_ptr.* = .{ .match = match, .text_z = text_z };
        return @ptrCast(match_ptr);
    }

    return null;
}

/// Get the matched substring (null-terminated, owned by the match).
///
/// Returns NULL if match is NULL.
export fn zig_match_get_text(match: ?*const ZigMatch) ?[*:0]const u8 {
    const m = match orelse return null;
    const match_ptr: *const CMatch = @ptrCast(@alignCast(m));
    return match_ptr.text_z.ptr;
}

/// Get the start position of a match (-1 on null or overflow)
export fn zig_match_get_start(match: ?*const ZigMatch) c_int {
    const m = match orelse return -1;
    const match_ptr: *const CMatch = @ptrCast(@alignCast(m));
    if (match_ptr.match.start > std.math.maxInt(c_int)) return -1;
    return @intCast(match_ptr.match.start);
}

/// Get the end position of a match (-1 on null or overflow)
export fn zig_match_get_end(match: ?*const ZigMatch) c_int {
    const m = match orelse return -1;
    const match_ptr: *const CMatch = @ptrCast(@alignCast(m));
    if (match_ptr.match.end > std.math.maxInt(c_int)) return -1;
    return @intCast(match_ptr.match.end);
}

/// Free a match result
export fn zig_match_free(match: ?*ZigMatch) void {
    if (match) |m| {
        const match_ptr: *CMatch = @ptrCast(@alignCast(m));
        c_allocator.free(match_ptr.text_z);
        match_ptr.match.deinit(c_allocator);
        c_allocator.destroy(match_ptr);
    }
}

/// Get version string
export fn zig_regex_version() [*:0]const u8 {
    return @import("build_options").version;
}

// Header file generator (for documentation)
pub fn generateHeader(writer: anytype) !void {
    try writer.writeAll(
        \\#ifndef ZIG_REGEX_H
        \\#define ZIG_REGEX_H
        \\
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
        \\#include <stddef.h>
        \\#include <stdbool.h>
        \\
        \\/* Opaque types */
        \\typedef struct ZigRegex ZigRegex;
        \\typedef struct ZigMatch ZigMatch;
        \\
        \\/* Error codes */
        \\typedef enum {
        \\    ZIG_REGEX_OK = 0,
        \\    ZIG_REGEX_COMPILE_ERROR = -1,
        \\    ZIG_REGEX_INVALID_PATTERN = -2,
        \\    ZIG_REGEX_OUT_OF_MEMORY = -3,
        \\    ZIG_REGEX_NO_MATCH = -4,
        \\    ZIG_REGEX_NULL_POINTER = -5,
        \\} ZigRegexError;
        \\
        \\/* Compile a regex pattern */
        \\ZigRegex* zig_regex_compile(const char* pattern);
        \\
        \\/* Free a compiled regex */
        \\void zig_regex_free(ZigRegex* regex);
        \\
        \\/* Check if pattern matches string (returns 1=match, 0=no match, < 0=error code) */
        \\int zig_regex_is_match(const ZigRegex* regex, const char* input);
        \\
        \\/* Find first match in string (returns NULL if no match) */
        \\ZigMatch* zig_regex_find(const ZigRegex* regex, const char* input);
        \\
        \\/* Get matched text from match result */
        \\const char* zig_match_get_text(const ZigMatch* match);
        \\
        \\/* Get start position of match */
        \\int zig_match_get_start(const ZigMatch* match);
        \\
        \\/* Get end position of match */
        \\int zig_match_get_end(const ZigMatch* match);
        \\
        \\/* Free a match result */
        \\void zig_match_free(ZigMatch* match);
        \\
        \\/* Get library version */
        \\const char* zig_regex_version(void);
        \\
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
        \\#endif /* ZIG_REGEX_H */
        \\
    );
}

test "C API header generation" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    try generateHeader(&aw.writer);
    var result = aw.toArrayList();
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.items.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, result.items, "ZIG_REGEX_H") != null);
}

test "C API reports the package version" {
    const reported = try std.SemanticVersion.parse(std.mem.span(zig_regex_version()));
    try std.testing.expectEqual(std.math.Order.eq, reported.order(@import("root.zig").version));
}

test "C API null safety and owned null-terminated match text" {
    try std.testing.expect(zig_regex_compile(null) == null);
    try std.testing.expectEqual(@backingInt(ZigRegexError.null_pointer), zig_regex_is_match(null, "abc"));

    const re = zig_regex_compile("\\d+") orelse return error.TestExpectedMatch;
    defer zig_regex_free(re);
    try std.testing.expectEqual(@backingInt(ZigRegexError.null_pointer), zig_regex_is_match(re, null));
    try std.testing.expect(zig_regex_find(re, null) == null);

    // Match text must be null-terminated at the match boundary and survive input free.
    const dyn_input = try std.testing.allocator.dupeSentinel(u8, "abc123def", 0);
    const m = zig_regex_find(re, dyn_input.ptr) orelse return error.TestExpectedMatch;
    defer zig_match_free(m);
    std.testing.allocator.free(dyn_input);

    const txt = zig_match_get_text(m) orelse return error.TestExpectedMatch;
    try std.testing.expectEqualStrings("123", std.mem.span(txt));
    try std.testing.expectEqual(@as(c_int, 3), zig_match_get_start(m));
    try std.testing.expectEqual(@as(c_int, 6), zig_match_get_end(m));
}
