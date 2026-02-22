// Performance Benchmarks — microbenchmarks per subsystem.
//
// Run with: zig build bench
//
// Each benchmark reports:
// - Name
// - Iterations
// - Time per iteration (ns)
// - Throughput where applicable (MB/s, ops/s)

const std = @import("std");
const Parser = @import("../../../src/terminal/parser.zig").Parser;
const Screen = @import("../../../src/terminal/screen.zig").Screen;
const ConfigParser = @import("../../../src/config/parser.zig").ConfigParser;

const BENCH_ITERATIONS = 10000;

fn formatDuration(ns: u64) struct { value: f64, unit: []const u8 } {
    if (ns < 1000) return .{ .value = @floatFromInt(ns), .unit = "ns" };
    if (ns < 1_000_000) return .{ .value = @as(f64, @floatFromInt(ns)) / 1000.0, .unit = "us" };
    if (ns < 1_000_000_000) return .{ .value = @as(f64, @floatFromInt(ns)) / 1_000_000.0, .unit = "ms" };
    return .{ .value = @as(f64, @floatFromInt(ns)) / 1_000_000_000.0, .unit = "s" };
}

fn runBench(name: []const u8, iterations: usize, comptime func: fn () void) void {
    const stdout = std.io.getStdOut().writer();

    // Warmup
    var warmup: usize = 0;
    while (warmup < 100) : (warmup += 1) {
        func();
    }

    // Benchmark
    const start = std.time.nanoTimestamp();
    var i: usize = 0;
    while (i < iterations) : (i += 1) {
        func();
    }
    const end = std.time.nanoTimestamp();

    const total_ns: u64 = @intCast(end - start);
    const per_iter_ns = total_ns / iterations;
    const dur = formatDuration(per_iter_ns);

    stdout.print("  {s:<30} {d:>10} iters  {d:>8.2} {s}/iter\n", .{
        name,
        iterations,
        dur.value,
        dur.unit,
    }) catch {};
}

// ─── VT Parser Benchmarks ───────────────────────────────────────────

var vt_parser_state: Parser = undefined;

fn benchVtParserAscii() void {
    // Parse 1KB of pure ASCII text
    const data = "The quick brown fox jumps over the lazy dog. " ** 22; // ~1012 bytes
    vt_parser_state = Parser.init();
    for (data) |byte| {
        _ = vt_parser_state.feed(byte);
    }
}

fn benchVtParserEscapes() void {
    // Parse a mix of text and escape sequences
    const data = "\x1b[1mBold\x1b[0m \x1b[38;2;255;0;0mRed\x1b[0m \x1b[4mUnderline\x1b[0m" ** 20;
    vt_parser_state = Parser.init();
    for (data) |byte| {
        _ = vt_parser_state.feed(byte);
    }
}

fn benchVtScanAscii() void {
    const data = "Hello World! This is a test of ASCII scanning performance." ** 17;
    _ = Parser.scanAsciiRun(data);
}

// ─── Screen Buffer Benchmarks ───────────────────────────────────────

fn benchScreenWriteChar() void {
    // This benchmark creates and destroys a screen each iteration.
    // In a real benchmark we'd amortize the allocation cost.
    var screen = Screen.init(std.heap.page_allocator, 80, 24) catch return;
    defer screen.deinit();

    var i: usize = 0;
    while (i < 80 * 24) : (i += 1) {
        screen.writeChar('X');
    }
}

fn benchScreenScrollUp() void {
    var screen = Screen.init(std.heap.page_allocator, 80, 24) catch return;
    defer screen.deinit();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        screen.scrollUp(1);
    }
}

// ─── Config Parser Benchmarks ───────────────────────────────────────

fn benchConfigParse() void {
    var parser = ConfigParser.init(std.heap.page_allocator);
    defer parser.deinit();

    const config =
        \\model = claude-sonnet-4-5-20250929
        \\font-size = 14
        \\theme = phantom-dark
        \\auto-compact = true
        \\compact-threshold = 150000
        \\background-opacity = 0.95
        \\default-permission = ask
        \\allow-bash = project
    ;

    parser.parse(config) catch {};
}

// ─── Main ───────────────────────────────────────────────────────────

pub fn main() !void {
    const stdout = std.io.getStdOut().writer();

    try stdout.writeAll("\n=== Phantom Performance Benchmarks ===\n\n");

    try stdout.writeAll("VT Parser:\n");
    runBench("ASCII text (1KB)", BENCH_ITERATIONS, benchVtParserAscii);
    runBench("Mixed text + escapes", BENCH_ITERATIONS, benchVtParserEscapes);
    runBench("ASCII scan (1KB)", BENCH_ITERATIONS * 10, benchVtScanAscii);

    try stdout.writeAll("\nScreen Buffer:\n");
    runBench("Write 80x24 chars", 1000, benchScreenWriteChar);
    runBench("Scroll up 100 lines", 1000, benchScreenScrollUp);

    try stdout.writeAll("\nConfig Parser:\n");
    runBench("Parse 8 entries", BENCH_ITERATIONS, benchConfigParse);

    try stdout.writeAll("\n=== Benchmarks Complete ===\n");
}
