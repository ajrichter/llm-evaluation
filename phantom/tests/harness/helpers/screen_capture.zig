// Screen Capture Helper — extract terminal screen state for assertions.
//
// Used by integration and conformance tests to verify rendered output.

const std = @import("std");
const Screen = @import("../../../src/terminal/screen.zig").Screen;

pub const CapturedScreen = struct {
    allocator: std.mem.Allocator,
    rows: [][]const u8,
    cols: u16,
    row_count: u16,
    cursor_row: u16,
    cursor_col: u16,

    pub fn deinit(self: *CapturedScreen) void {
        for (self.rows) |row| {
            self.allocator.free(row);
        }
        self.allocator.free(self.rows);
    }

    /// Check if any row contains the given text
    pub fn containsText(self: *const CapturedScreen, needle: []const u8) bool {
        for (self.rows) |row| {
            if (std.mem.indexOf(u8, row, needle) != null) return true;
        }
        return false;
    }

    /// Check if a specific line contains the given text
    pub fn lineContains(self: *const CapturedScreen, line: u16, needle: []const u8) bool {
        if (line >= self.row_count) return false;
        return std.mem.indexOf(u8, self.rows[line], needle) != null;
    }

    /// Get the text of a specific line
    pub fn getLine(self: *const CapturedScreen, line: u16) ?[]const u8 {
        if (line >= self.row_count) return null;
        return self.rows[line];
    }

    /// Compare against a snapshot file
    pub fn assertMatchesSnapshot(self: *const CapturedScreen, allocator: std.mem.Allocator, expected: []const u8) !void {
        var expected_lines = std.mem.splitScalar(u8, expected, '\n');
        var line_idx: u16 = 0;
        while (expected_lines.next()) |exp_line| {
            if (line_idx >= self.row_count) {
                std.debug.print("Snapshot has more lines than screen ({d} vs {d})\n", .{ line_idx + 1, self.row_count });
                return error.TestExpectedEqual;
            }
            const actual_line = self.rows[line_idx];
            if (!std.mem.eql(u8, std.mem.trim(u8, exp_line, " \t\r"), std.mem.trim(u8, actual_line, " \t\r"))) {
                std.debug.print("Line {d} mismatch:\n  expected: \"{s}\"\n  actual:   \"{s}\"\n", .{ line_idx, exp_line, actual_line });
                return error.TestExpectedEqual;
            }
            line_idx += 1;
        }
        _ = allocator;
    }
};

/// Capture the current state of a Screen as strings
pub fn capture(allocator: std.mem.Allocator, screen: *const Screen) !CapturedScreen {
    var rows = try allocator.alloc([]const u8, screen.rows);
    var i: u16 = 0;
    while (i < screen.rows) : (i += 1) {
        rows[i] = try screen.rowToString(allocator, i);
    }

    return .{
        .allocator = allocator,
        .rows = rows,
        .cols = screen.cols,
        .row_count = screen.rows,
        .cursor_row = screen.cursor.row,
        .cursor_col = screen.cursor.col,
    };
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "screen capture basic" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 20, 5);
    defer screen.deinit();

    for ("Hello") |ch| screen.writeChar(ch);

    var cap = try capture(allocator, &screen);
    defer cap.deinit();

    try std.testing.expect(cap.containsText("Hello"));
    try std.testing.expect(cap.lineContains(0, "Hello"));
    try std.testing.expect(!cap.containsText("World"));
}

test "screen capture getLine" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 20, 5);
    defer screen.deinit();

    screen.setCursorPos(1, 0);
    for ("Test") |ch| screen.writeChar(ch);

    var cap = try capture(allocator, &screen);
    defer cap.deinit();

    const line = cap.getLine(1).?;
    try std.testing.expectEqualStrings("Test", line);
}
