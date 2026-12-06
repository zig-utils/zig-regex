const std = @import("std");
const builtin = @import("builtin");
const Regex = @import("regex").Regex;

fn monotonicNs() u64 {
    const clk: std.c.clockid_t = switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos, .visionos => .UPTIME_RAW,
        else => .MONOTONIC,
    };
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(clk, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub fn benchmark(
    allocator: std.mem.Allocator,
    name: []const u8,
    pattern: []const u8,
    input: []const u8,
    iterations: usize,
) !void {
    var regex = try Regex.compile(allocator, pattern);
    defer regex.deinit();

    const start = monotonicNs();

    for (0..iterations) |_| {
        const result = try regex.find(input);
        if (result) |match| {
            var mut_match = match;
            mut_match.deinit(allocator);
        }
    }

    const end = monotonicNs();
    const elapsed_ns = end -| start;
    const avg_ns = if (iterations > 0) elapsed_ns / iterations else 0;
    const avg_us = avg_ns / 1000;

    std.debug.print("{s}: {d} iterations, avg {d}μs per match\n", .{ name, iterations, avg_us });
}

pub fn benchmarkCompile(
    allocator: std.mem.Allocator,
    name: []const u8,
    pattern: []const u8,
    iterations: usize,
) !void {
    const start = monotonicNs();

    for (0..iterations) |_| {
        var regex = try Regex.compile(allocator, pattern);
        regex.deinit();
    }

    const end = monotonicNs();
    const elapsed_ns = end -| start;
    const avg_ns = if (iterations > 0) elapsed_ns / iterations else 0;
    const avg_us = avg_ns / 1000;

    std.debug.print("{s}: {d} compilations, avg {d}μs per compile\n", .{ name, iterations, avg_us });
}

test "benchmark handles zero iterations safely" {
    try benchmark(std.testing.allocator, "zero", "abc", "abc", 0);
    try benchmarkCompile(std.testing.allocator, "zero", "abc", 0);
}
