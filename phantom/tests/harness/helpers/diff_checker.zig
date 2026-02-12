// Diff Checker Helper — verify file edit correctness.
//
// Used to validate that the Edit tool produces correct modifications.

const std = @import("std");

pub const DiffResult = struct {
    matches: bool,
    first_diff_line: ?usize,
    expected_line: ?[]const u8,
    actual_line: ?[]const u8,
};

/// Compare two strings line by line and report the first difference
pub fn compareContent(expected: []const u8, actual: []const u8) DiffResult {
    var exp_lines = std.mem.splitScalar(u8, expected, '\n');
    var act_lines = std.mem.splitScalar(u8, actual, '\n');

    var line_num: usize = 0;
    while (true) {
        const exp_line = exp_lines.next();
        const act_line = act_lines.next();

        if (exp_line == null and act_line == null) break;

        line_num += 1;

        if (exp_line == null) {
            return .{
                .matches = false,
                .first_diff_line = line_num,
                .expected_line = null,
                .actual_line = act_line,
            };
        }

        if (act_line == null) {
            return .{
                .matches = false,
                .first_diff_line = line_num,
                .expected_line = exp_line,
                .actual_line = null,
            };
        }

        if (!std.mem.eql(u8, exp_line.?, act_line.?)) {
            return .{
                .matches = false,
                .first_diff_line = line_num,
                .expected_line = exp_line,
                .actual_line = act_line,
            };
        }
    }

    return .{
        .matches = true,
        .first_diff_line = null,
        .expected_line = null,
        .actual_line = null,
    };
}

/// Apply a simple string replacement edit (like the Edit tool)
pub fn applyStringReplacement(
    allocator: std.mem.Allocator,
    original: []const u8,
    old_string: []const u8,
    new_string: []const u8,
) ![]u8 {
    const pos = std.mem.indexOf(u8, original, old_string) orelse return error.PatternNotFound;

    const result_len = original.len - old_string.len + new_string.len;
    const result = try allocator.alloc(u8, result_len);

    @memcpy(result[0..pos], original[0..pos]);
    @memcpy(result[pos..][0..new_string.len], new_string);
    @memcpy(result[pos + new_string.len ..], original[pos + old_string.len ..]);

    return result;
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "compareContent: identical" {
    const result = compareContent("line 1\nline 2\nline 3", "line 1\nline 2\nline 3");
    try std.testing.expect(result.matches);
}

test "compareContent: difference on line 2" {
    const result = compareContent("line 1\nline 2\nline 3", "line 1\nchanged\nline 3");
    try std.testing.expect(!result.matches);
    try std.testing.expectEqual(@as(usize, 2), result.first_diff_line.?);
    try std.testing.expectEqualStrings("line 2", result.expected_line.?);
    try std.testing.expectEqualStrings("changed", result.actual_line.?);
}

test "compareContent: extra line" {
    const result = compareContent("a\nb", "a\nb\nc");
    try std.testing.expect(!result.matches);
}

test "applyStringReplacement: basic" {
    const allocator = std.testing.allocator;
    const original = "Hello, World!";
    const result = try applyStringReplacement(allocator, original, "World", "Phantom");
    defer allocator.free(result);
    try std.testing.expectEqualStrings("Hello, Phantom!", result);
}

test "applyStringReplacement: multiline" {
    const allocator = std.testing.allocator;
    const original = "def main():\n    print('old')\n    return 0";
    const result = try applyStringReplacement(
        allocator,
        original,
        "    print('old')",
        "    print('new')\n    print('extra')",
    );
    defer allocator.free(result);

    const expected = "def main():\n    print('new')\n    print('extra')\n    return 0";
    try std.testing.expectEqualStrings(expected, result);
}

test "applyStringReplacement: pattern not found" {
    const allocator = std.testing.allocator;
    const result = applyStringReplacement(allocator, "hello", "xyz", "abc");
    try std.testing.expectError(error.PatternNotFound, result);
}
