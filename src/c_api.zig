//! C API of the regex library, for C, C++, Python's ctypes and the like.
//! `zig build lib` builds it as a static and a shared library, `zig build wasm`
//! as a WebAssembly module; `src/zig_regex.h` declares and documents it.
//!
//! ```c
//! #include "zig_regex.h"
//!
//! ZigRegex* regex = zig_regex_compile("\\d+");
//! if (regex) {
//!     int matches = zig_regex_is_match(regex, "test 123");
//!     printf("Matches: %d\n", matches);
//!     zig_regex_free(regex);
//! }
//! ```

const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const Regex = @import("regex.zig").Regex;
const Match = @import("regex.zig").Match;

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
    match_error = -6,
    timeout = -7,
};

/// malloc where libc is linked, else what the target has: WebAssembly modules
/// are built without libc.
const c_allocator = if (builtin.link_libc)
    std.heap.c_allocator
else if (builtin.target.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.smp_allocator;

fn asRegex(regex: *const ZigRegex) *const Regex {
    return @ptrCast(@alignCast(regex));
}

fn asMatch(match: *const ZigMatch) *const CMatch {
    return @ptrCast(@alignCast(match));
}

fn setError(out: ?*c_int, code: ZigRegexError) void {
    if (out) |o| o.* = @backingInt(code);
}

/// The code of an error met while searching a compiled pattern.
fn searchError(err: anyerror) ZigRegexError {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Timeout => .timeout,
        else => .match_error,
    };
}

/// The input as a slice; NULL is allowed for an empty one.
fn inputSlice(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (ptr) |p| return p[0..len];
    return if (len == 0) "" else null;
}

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

/// `CompileFlags` from the `ZIG_REGEX_*` bits of the header, or null when a bit
/// that no flag has is set.
fn decodeFlags(bits: u32) ?common.CompileFlags {
    if (bits >= 1 << 8) return null;
    return .{
        .case_insensitive = bits & (1 << 0) != 0,
        .multiline = bits & (1 << 1) != 0,
        .dot_all = bits & (1 << 2) != 0,
        .extended = bits & (1 << 3) != 0,
        .unicode = bits & (1 << 4) != 0,
        .unicode_sets = bits & (1 << 5) != 0,
        .ecmascript = bits & (1 << 6) != 0,
        .bytes = bits & (1 << 7) != 0,
    };
}

/// Compile `pattern_len` bytes of pattern under `flags` (`ZIG_REGEX_*` bits).
///
/// Returns NULL on error, with the reason in `error_code` unless that is NULL.
export fn zig_regex_compile_with_flags(pattern: ?[*]const u8, pattern_len: usize, flags: u32, error_code: ?*c_int) ?*ZigRegex {
    const source = inputSlice(pattern, pattern_len) orelse {
        setError(error_code, .null_pointer);
        return null;
    };
    const compile_flags = decodeFlags(flags) orelse {
        setError(error_code, .compile_error);
        return null;
    };
    const regex_ptr = c_allocator.create(Regex) catch {
        setError(error_code, .out_of_memory);
        return null;
    };
    regex_ptr.* = Regex.compileWithFlags(c_allocator, source, compile_flags) catch |err| {
        c_allocator.destroy(regex_ptr);
        setError(error_code, switch (err) {
            error.OutOfMemory => .out_of_memory,
            // Valid, but over a limit of the engine.
            error.PatternTooComplex, error.NestingTooDeep, error.TooManyStates, error.TooManyCaptures => .compile_error,
            else => .invalid_pattern,
        });
        return null;
    };
    setError(error_code, .ok);
    return @ptrCast(regex_ptr);
}

/// The number of capture groups in the pattern, the whole match not included.
export fn zig_regex_capture_count(regex: ?*const ZigRegex) usize {
    return asRegex(regex orelse return 0).capture_count;
}

/// The number of the capture group called `name`, 0 when there is none.
export fn zig_regex_capture_index(regex: ?*const ZigRegex, name: ?[*:0]const u8) usize {
    const r = regex orelse return 0;
    return asRegex(r).getCaptureIndex(std.mem.span(name orelse return 0)) orelse 0;
}

/// Limit the steps one search may take on the backtracking engine; a search
/// that runs out reports a timeout.
export fn zig_regex_set_step_budget(regex: ?*ZigRegex, steps: usize) void {
    const r: *Regex = @ptrCast(@alignCast(regex orelse return));
    r.setStepBudget(steps);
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

    const text = std.mem.span(inp);
    return zig_regex_is_match_n(r, text.ptr, text.len);
}

/// `zig_regex_is_match` over `input_len` bytes, which may contain NUL.
export fn zig_regex_is_match_n(regex: ?*const ZigRegex, input: ?[*]const u8, input_len: usize) c_int {
    const r = regex orelse return @backingInt(ZigRegexError.null_pointer);
    const slice = inputSlice(input, input_len) orelse return @backingInt(ZigRegexError.null_pointer);
    const matched = asRegex(r).isMatch(slice) catch |err| return @backingInt(searchError(err));
    return @intFromBool(matched);
}

/// The number of matches in `input_len` bytes, or a negative error code.
export fn zig_regex_count(regex: ?*const ZigRegex, input: ?[*]const u8, input_len: usize) isize {
    const r = regex orelse return @backingInt(ZigRegexError.null_pointer);
    const slice = inputSlice(input, input_len) orelse return @backingInt(ZigRegexError.null_pointer);
    const n = asRegex(r).count(slice) catch |err| return @backingInt(searchError(err));
    return std.math.cast(isize, n) orelse std.math.maxInt(isize);
}

/// Wrap `match`, which this takes over, with a NUL-terminated copy of its text.
fn createMatch(match: Match) error{OutOfMemory}!*ZigMatch {
    var owned = match;
    errdefer owned.deinit(c_allocator);
    const text_z = try c_allocator.dupeSentinel(u8, match.slice, 0);
    errdefer c_allocator.free(text_z);
    const match_ptr = try c_allocator.create(CMatch);
    match_ptr.* = .{ .match = match, .text_z = text_z };
    return @ptrCast(match_ptr);
}

/// Find the first match at or after byte `start` of `input_len` bytes. `^`,
/// `\b` and lookbehind see the bytes before `start`.
///
/// Returns NULL without a match (`error_code` is no_match) or on an error.
export fn zig_regex_find_at(regex: ?*const ZigRegex, input: ?[*]const u8, input_len: usize, start: usize, error_code: ?*c_int) ?*ZigMatch {
    const slice = inputSlice(input, input_len);
    if (regex == null or slice == null) {
        setError(error_code, .null_pointer);
        return null;
    }
    const found = if (start > input_len) null else asRegex(regex.?).findFrom(slice.?, start) catch |err| {
        setError(error_code, searchError(err));
        return null;
    };
    const match = found orelse {
        setError(error_code, .no_match);
        return null;
    };
    const result = createMatch(match) catch {
        setError(error_code, .out_of_memory);
        return null;
    };
    setError(error_code, .ok);
    return result;
}

/// Replace the first match, or every match when `all` is not 0. `$1`, `${name}`
/// and `$&` in the replacement stand for what the groups matched.
///
/// Returns a NUL-terminated string to free with `zig_regex_string_free`, its
/// length in `result_len` unless that is NULL; NULL on an error.
export fn zig_regex_replace(
    regex: ?*const ZigRegex,
    input: ?[*]const u8,
    input_len: usize,
    replacement: ?[*]const u8,
    replacement_len: usize,
    all: c_int,
    result_len: ?*usize,
    error_code: ?*c_int,
) ?[*:0]u8 {
    const text = inputSlice(input, input_len);
    const with = inputSlice(replacement, replacement_len);
    if (regex == null or text == null or with == null) {
        setError(error_code, .null_pointer);
        return null;
    }
    const r = asRegex(regex.?);
    const replaced = (if (all != 0)
        r.replaceAll(c_allocator, text.?, with.?)
    else
        r.replace(c_allocator, text.?, with.?)) catch |err| {
        setError(error_code, searchError(err));
        return null;
    };
    defer c_allocator.free(replaced);
    const result = c_allocator.dupeSentinel(u8, replaced, 0) catch {
        setError(error_code, .out_of_memory);
        return null;
    };
    if (result_len) |len| len.* = result.len;
    setError(error_code, .ok);
    return result.ptr;
}

/// Free a string `zig_regex_replace` returned, given its length.
export fn zig_regex_string_free(string: ?[*:0]u8, len: usize) void {
    if (string) |s| c_allocator.free(s[0..len :0]);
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
    return createMatch(maybe_match orelse return null) catch null;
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

/// The number of capture groups, whether they took part in the match or not.
export fn zig_match_capture_count(match: ?*const ZigMatch) usize {
    return asMatch(match orelse return 0).match.captures.len;
}

/// Where group `index` matched; 0 is the whole match, 1 the first group.
///
/// Returns 1 and sets `start` and `end`, or 0 when the group took no part in
/// the match or does not exist. Either pointer may be NULL.
export fn zig_match_get_capture(match: ?*const ZigMatch, index: usize, start: ?*usize, end: ?*usize) c_int {
    const m = &asMatch(match orelse return 0).match;
    const span: [2]usize = if (index == 0) .{ m.start, m.end } else span: {
        if (index > m.capture_spans.len) return 0;
        if (index <= m.captures_present.len and !m.captures_present[index - 1]) return 0;
        break :span m.capture_spans[index - 1];
    };
    if (start) |s| s.* = span[0];
    if (end) |e| e.* = span[1];
    return 1;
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

comptime {
    // A WebAssembly host has no other way to get memory to pass strings in.
    if (builtin.target.cpu.arch.isWasm()) {
        @export(&wasmAlloc, .{ .name = "zig_regex_alloc" });
        @export(&wasmDealloc, .{ .name = "zig_regex_dealloc" });
    }
}

fn wasmAlloc(len: usize) callconv(.c) ?[*]u8 {
    const memory = c_allocator.alloc(u8, len) catch return null;
    return memory.ptr;
}

fn wasmDealloc(ptr: ?[*]u8, len: usize) callconv(.c) void {
    if (ptr) |p| c_allocator.free(p[0..len]);
}

/// Get version string
export fn zig_regex_version() [*:0]const u8 {
    return @import("build_options").version;
}

/// Write the C header, `src/zig_regex.h`.
pub fn generateHeader(writer: anytype) !void {
    try writer.writeAll(@embedFile("zig_regex.h"));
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

test "C API compile errors carry a code" {
    var code: c_int = 1;
    try std.testing.expect(zig_regex_compile_with_flags("(", 1, 0, &code) == null);
    try std.testing.expectEqual(@backingInt(ZigRegexError.invalid_pattern), code);
    try std.testing.expect(zig_regex_compile_with_flags("a", 1, 1 << 31, &code) == null);
    try std.testing.expectEqual(@backingInt(ZigRegexError.compile_error), code);
    try std.testing.expect(zig_regex_compile_with_flags(null, 1, 0, &code) == null);
    try std.testing.expectEqual(@backingInt(ZigRegexError.null_pointer), code);
}

test "C API searches sized input and reports groups" {
    var code: c_int = 1;
    const pattern = "(?<key>[a-z]+)=(\\d+)?";
    const re = zig_regex_compile_with_flags(pattern, pattern.len, 1 << 0, &code) orelse return error.TestUnexpectedResult;
    defer zig_regex_free(re);
    try std.testing.expectEqual(@as(c_int, 0), code);
    try std.testing.expectEqual(@as(usize, 2), zig_regex_capture_count(re));
    try std.testing.expectEqual(@as(usize, 1), zig_regex_capture_index(re, "key"));
    try std.testing.expectEqual(@as(usize, 0), zig_regex_capture_index(re, "other"));

    const input = "\x00AB=12\x00cd=";
    try std.testing.expectEqual(@as(c_int, 1), zig_regex_is_match_n(re, input, input.len));
    try std.testing.expectEqual(@as(c_int, 0), zig_regex_is_match_n(re, null, 0));
    try std.testing.expectEqual(@as(isize, 2), zig_regex_count(re, input, input.len));

    const first = zig_regex_find_at(re, input, input.len, 0, &code) orelse return error.TestUnexpectedResult;
    defer zig_match_free(first);
    try std.testing.expectEqualStrings("AB=12", std.mem.span(zig_match_get_text(first).?));
    try std.testing.expectEqual(@as(usize, 2), zig_match_capture_count(first));
    var start: usize = 0;
    var end: usize = 0;
    try std.testing.expectEqual(@as(c_int, 1), zig_match_get_capture(first, 2, &start, &end));
    try std.testing.expectEqualStrings("12", input[start..end]);

    const second = zig_regex_find_at(re, input, input.len, end, &code) orelse return error.TestUnexpectedResult;
    defer zig_match_free(second);
    try std.testing.expectEqual(@as(c_int, 1), zig_match_get_capture(second, 0, &start, &end));
    try std.testing.expectEqualStrings("cd=", input[start..end]);
    try std.testing.expectEqual(@as(c_int, 0), zig_match_get_capture(second, 2, null, null));
    try std.testing.expectEqual(@as(c_int, 0), zig_match_get_capture(second, 3, null, null));

    try std.testing.expect(zig_regex_find_at(re, input, input.len, end, &code) == null);
    try std.testing.expectEqual(@backingInt(ZigRegexError.no_match), code);
    try std.testing.expect(zig_regex_find_at(re, input, input.len, input.len + 1, &code) == null);
    try std.testing.expectEqual(@backingInt(ZigRegexError.no_match), code);
}

test "C API replaces and reports a timeout" {
    const re = zig_regex_compile("(\\w+)@(\\w+)") orelse return error.TestUnexpectedResult;
    defer zig_regex_free(re);
    const input = "a@b c@d";
    var len: usize = 0;
    const one = zig_regex_replace(re, input, input.len, "$2", 2, 0, &len, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("b c@d", one[0..len :0]);
    zig_regex_string_free(one, len);
    const every = zig_regex_replace(re, input, input.len, "$2", 2, 1, &len, null) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("b d", every[0..len :0]);
    zig_regex_string_free(every, len);

    // Under the ECMAScript flag this lookahead runs on the backtracker.
    const slow = zig_regex_compile_with_flags("(?=a+X)", 7, 1 << 6, null) orelse return error.TestUnexpectedResult;
    defer zig_regex_free(slow);
    zig_regex_set_step_budget(slow, 25);
    try std.testing.expectEqual(@backingInt(ZigRegexError.timeout), zig_regex_is_match(slow, "zaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaX"));
}
