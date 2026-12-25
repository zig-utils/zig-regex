const std = @import("std");
const Io = std.Io;
const regex = @import("regex");

const usage_text =
    \\Usage: regex [options] [--] <pattern> [input]
    \\
    \\A fast regex matching tool built with Zig.
    \\
    \\Arguments:
    \\  <pattern>    Regular expression pattern
    \\  [input]      Input text (reads from stdin if omitted)
    \\
    \\Options:
    \\  -g           Find all matches (global)
    \\  -i           Case-insensitive matching
    \\  -m           Multiline mode (^ and $ match line boundaries)
    \\  -s           Dot-all mode (. matches a newline too)
    \\  -x           Extended mode (ignore whitespace and # comments in the pattern)
    \\  -L           Print lines that match the pattern
    \\  -c           Print count of lines that match the pattern
    \\  -r <repl>    Replace matches with <repl> ($0/$& = full match, $1-$9 = captures)
    \\  --           End of options
    \\  -v           Print version
    \\  -h           Print this help
    \\
    \\Short options combine: -gi is -g -i, and -gr <repl> is -g -r <repl>.
    \\
    \\Exit status: 0 when something matched, 1 when nothing did, 2 on an error.
    \\
;

/// Exit status of an error, told apart from "no match" (1) as grep does.
const exit_error = 2;

fn fail(stderr: *Io.Writer, comptime format: []const u8, args: anytype) !noreturn {
    try stderr.print("error: " ++ format ++ "\n", args);
    try stderr.flush();
    std.process.exit(exit_error);
}

pub fn main(init: std.process.Init) !void {
    // Release-grade thread-safe allocator: `init.gpa` is a debug/locking
    // allocator that would serialize the parallel matcher's per-thread DFA
    // allocations (and slow single-threaded matching too).
    const allocator = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(arena);

    var case_insensitive = false;
    var multiline = false;
    var dot_all = false;
    var extended = false;
    var global = false;
    var line_grep = false;
    var line_count_only = false;
    var replacement: ?[]const u8 = null;
    var pattern_str: ?[]const u8 = null;
    var input_str: ?[]const u8 = null;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_w.interface;

    var stderr_buf: [4096]u8 = undefined;
    var stderr_w = Io.File.stderr().writer(io, &stderr_buf);
    const stderr = &stderr_w.interface;

    var end_of_options = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!end_of_options and arg.len > 0 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--")) {
                end_of_options = true;
            } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
                try stdout.print("regex {d}.{d}.{d}\n", .{ regex.version.major, regex.version.minor, regex.version.patch });
                try stdout.flush();
                return;
            } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                try stdout.writeAll(usage_text);
                try stdout.flush();
                return;
            } else {
                // Short options, on their own or combined (`-gi`).
                for (arg[1..]) |option| switch (option) {
                    'i' => case_insensitive = true,
                    'm' => multiline = true,
                    's' => dot_all = true,
                    'x' => extended = true,
                    'g' => global = true,
                    'L' => line_grep = true,
                    'c' => {
                        line_grep = true;
                        line_count_only = true;
                    },
                    'r' => {
                        // The next argument, wherever `r` stands in the group.
                        i += 1;
                        if (i >= args.len) try fail(stderr, "-r requires a replacement string", .{});
                        replacement = args[i];
                    },
                    else => try fail(stderr, "unknown option: {s}", .{arg}),
                };
                if (arg.len == 1) try fail(stderr, "unknown option: {s}", .{arg});
            }
        } else if (pattern_str == null) {
            pattern_str = arg;
        } else if (input_str == null) {
            input_str = arg;
        } else {
            try fail(stderr, "unexpected argument: {s}", .{arg});
        }
    }

    if (line_grep and replacement != null) {
        try fail(stderr, "-r cannot be combined with -L or -c", .{});
    }

    const pattern = pattern_str orelse {
        try stdout.writeAll(usage_text);
        try stdout.flush();
        return;
    };

    // Compile the pattern before reading stdin so syntax errors fail immediately.
    var re = regex.Regex.compileWithFlags(allocator, pattern, .{
        .case_insensitive = case_insensitive,
        .multiline = multiline,
        .dot_all = dot_all,
        .extended = extended,
    }) catch |err| {
        try fail(stderr, "invalid pattern: {s}", .{@errorName(err)});
    };
    defer re.deinit();

    // Read input from stdin if not provided as argument
    var stdin_alloc: ?[]u8 = null;
    defer if (stdin_alloc) |buf| allocator.free(buf);

    const input: []const u8 = if (input_str) |s| s else blk: {
        var stdin_read_buf: [64 * 1024]u8 = undefined;
        var reader = Io.File.stdin().reader(io, &stdin_read_buf);
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        var chunk: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&chunk);
            if (n == 0) break;
            try result.appendSlice(allocator, chunk[0..n]);
        }
        stdin_alloc = try result.toOwnedSlice(allocator);
        break :blk stdin_alloc.?;
    };

    if (line_count_only) {
        // Count matching lines (the `grep -c` workload). Uses the whole-buffer
        // literal fast path when applicable, else single-pass isMatch per line.
        const n = re.countMatchingLinesParallel(input) catch |err| {
            try fail(stderr, "match failed: {s}", .{@errorName(err)});
        };
        try stdout.print("{d}\n", .{n});
        try stdout.flush();
        if (n == 0) std.process.exit(1);
        return;
    }
    if (line_grep) {
        // Line-oriented grep: report the lines that match. Drives the engine's
        // whole-buffer matching-line scan (the same path `zg` uses), which reuses
        // the SIMD literal / required-literal prefilters and single-pass line DFA
        // instead of dispatching isMatch per line — non-matching lines are skipped
        // via memchr rather than stepped.
        const Sink = struct {
            w: @TypeOf(stdout),
            input: []const u8,
            n: usize = 0,
            fn emit(self: *@This(), ls: usize, le: usize) anyerror!void {
                self.n += 1;
                try self.w.writeAll(self.input[ls..le]);
                try self.w.writeAll("\n");
            }
        };
        var sink = Sink{ .w = stdout, .input = input };
        re.forMatchingLines(input, &sink, Sink.emit) catch |err| {
            try fail(stderr, "match failed: {s}", .{@errorName(err)});
        };
        try stdout.flush();
        if (sink.n == 0) std.process.exit(1);
        return;
    }

    if (replacement) |repl| {
        const result = if (global)
            re.replaceAll(allocator, input, repl) catch |err| {
                try fail(stderr, "replace failed: {s}", .{@errorName(err)});
            }
        else
            re.replace(allocator, input, repl) catch |err| {
                try fail(stderr, "replace failed: {s}", .{@errorName(err)});
            };
        defer allocator.free(result);
        try stdout.writeAll(result);
        if (input_str != null or result.len == 0 or result[result.len - 1] != '\n') {
            try stdout.writeAll("\n");
        }
        try stdout.flush();
    } else if (global) {
        const matches = re.findAll(allocator, input) catch |err| {
            try fail(stderr, "match failed: {s}", .{@errorName(err)});
        };
        defer {
            for (matches) |*m| {
                var mut_m = m;
                mut_m.deinit(allocator);
            }
            allocator.free(matches);
        }
        if (matches.len == 0) std.process.exit(1);
        for (matches) |match| {
            try stdout.writeAll(match.slice);
            try stdout.writeAll("\n");
        }
        try stdout.flush();
    } else {
        if (re.find(input) catch |err| {
            try fail(stderr, "match failed: {s}", .{@errorName(err)});
        }) |match| {
            var mut_match = match;
            defer mut_match.deinit(allocator);
            try stdout.writeAll(match.slice);
            try stdout.writeAll("\n");
            try stdout.flush();
        } else {
            std.process.exit(1);
        }
    }
}
