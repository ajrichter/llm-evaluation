// Custom assertion library for Phantom tests.
//
// Extends std.testing with domain-specific assertions for:
// - Terminal screen state
// - Cell attributes
// - VT parser actions
// - Agent tool calls
// - File diffs

const std = @import("std");
const testing = std.testing;

// ─── Screen Assertions ──────────────────────────────────────────────────

/// Assert that a screen row contains the expected text at a given column offset.
pub fn expectScreenText(
    screen_row: []const u32, // array of codepoints
    col: usize,
    expected: []const u8,
) !void {
    if (col + expected.len > screen_row.len) {
        std.debug.print("expectScreenText: col {d} + len {d} exceeds row length {d}\n", .{ col, expected.len, screen_row.len });
        return error.TestExpectedEqual;
    }
    for (expected, 0..) |expected_byte, i| {
        const actual = screen_row[col + i];
        if (actual != expected_byte) {
            std.debug.print(
                "expectScreenText: mismatch at col {d}: expected '{c}' (0x{x}), got 0x{x}\n",
                .{ col + i, expected_byte, expected_byte, actual },
            );
            return error.TestExpectedEqual;
        }
    }
}

/// Assert that a screen cell has the expected foreground color.
pub fn expectCellFg(actual_r: u8, actual_g: u8, actual_b: u8, exp_r: u8, exp_g: u8, exp_b: u8) !void {
    if (actual_r != exp_r or actual_g != exp_g or actual_b != exp_b) {
        std.debug.print(
            "expectCellFg: expected ({d},{d},{d}), got ({d},{d},{d})\n",
            .{ exp_r, exp_g, exp_b, actual_r, actual_g, actual_b },
        );
        return error.TestExpectedEqual;
    }
}

/// Assert that a string contains a substring.
pub fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print(
            "expectContains: '{s}' not found in string of length {d}\n",
            .{ needle, haystack.len },
        );
        return error.TestExpectedEqual;
    }
}

/// Assert that a string does NOT contain a substring.
pub fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) {
        std.debug.print(
            "expectNotContains: '{s}' was found but should not be present\n",
            .{needle},
        );
        return error.TestExpectedEqual;
    }
}

/// Assert a value is within a range [min, max] inclusive.
pub fn expectInRange(comptime T: type, actual: T, min: T, max: T) !void {
    if (actual < min or actual > max) {
        std.debug.print(
            "expectInRange: {d} not in [{d}, {d}]\n",
            .{ actual, min, max },
        );
        return error.TestExpectedEqual;
    }
}

/// Assert two byte slices are equal with a readable diff on failure.
pub fn expectEqualWithDiff(expected: []const u8, actual: []const u8) !void {
    if (std.mem.eql(u8, expected, actual)) return;

    // Find first difference
    const min_len = @min(expected.len, actual.len);
    var diff_pos: usize = 0;
    while (diff_pos < min_len) : (diff_pos += 1) {
        if (expected[diff_pos] != actual[diff_pos]) break;
    }

    std.debug.print(
        "expectEqualWithDiff: first difference at byte {d}\n" ++
            "  expected len={d}, actual len={d}\n",
        .{ diff_pos, expected.len, actual.len },
    );

    // Show context around the difference
    const ctx_start = if (diff_pos > 20) diff_pos - 20 else 0;
    const ctx_end_exp = @min(diff_pos + 20, expected.len);
    const ctx_end_act = @min(diff_pos + 20, actual.len);

    std.debug.print("  expected[{d}..{d}]: \"{s}\"\n", .{ ctx_start, ctx_end_exp, expected[ctx_start..ctx_end_exp] });
    std.debug.print("  actual  [{d}..{d}]: \"{s}\"\n", .{ ctx_start, ctx_end_act, actual[ctx_start..ctx_end_act] });

    return error.TestExpectedEqual;
}

// ─── Timing Assertions ──────────────────────────────────────────────────

/// Assert that a duration (in nanoseconds) is below a threshold.
pub fn expectDurationBelow(duration_ns: u64, threshold_ms: u64) !void {
    const duration_ms = duration_ns / std.time.ns_per_ms;
    if (duration_ms > threshold_ms) {
        std.debug.print(
            "expectDurationBelow: {d}ms exceeds threshold of {d}ms\n",
            .{ duration_ms, threshold_ms },
        );
        return error.TestExpectedEqual;
    }
}

// ─── Self-Tests ─────────────────────────────────────────────────────────

test "expectContains finds substring" {
    try expectContains("hello world", "world");
    try expectContains("abcdef", "abc");
    try expectContains("abcdef", "def");
}

test "expectContains fails on missing substring" {
    const result = expectContains("hello", "xyz");
    try testing.expectError(error.TestExpectedEqual, result);
}

test "expectNotContains passes on missing" {
    try expectNotContains("hello", "xyz");
}

test "expectNotContains fails when present" {
    const result = expectNotContains("hello world", "world");
    try testing.expectError(error.TestExpectedEqual, result);
}

test "expectInRange passes within bounds" {
    try expectInRange(u32, 5, 0, 10);
    try expectInRange(u32, 0, 0, 10);
    try expectInRange(u32, 10, 0, 10);
}

test "expectInRange fails outside bounds" {
    const result = expectInRange(u32, 11, 0, 10);
    try testing.expectError(error.TestExpectedEqual, result);
}

test "expectEqualWithDiff passes on equal" {
    try expectEqualWithDiff("hello", "hello");
}

test "expectEqualWithDiff fails with context" {
    const result = expectEqualWithDiff("hello", "hallo");
    try testing.expectError(error.TestExpectedEqual, result);
}

test "expectScreenText matches codepoints" {
    const row = [_]u32{ 'H', 'i', '!', ' ' };
    try expectScreenText(&row, 0, "Hi!");
}
