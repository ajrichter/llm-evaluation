// Screen Buffer — primary/alternate screen + cell grid management.
//
// The screen holds a 2D grid of cells representing the visible terminal
// content. It supports:
// - Primary and alternate screen buffers (DECSET 1049)
// - Cursor positioning and movement
// - Line wrapping, insertion, deletion
// - SGR attributes per cell
// - Scrolling regions (DECSTBM)

const std = @import("std");
const Scrollback = @import("scrollback.zig").Scrollback;

/// Colors that a cell can have
pub const Color = union(enum) {
    default: void,
    indexed: u8, // 0-255 palette
    rgb: struct { r: u8, g: u8, b: u8 },
};

/// SGR attributes for a cell
pub const Attributes = packed struct {
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    inverse: bool = false,
    hidden: bool = false,
    strikethrough: bool = false,

    pub fn reset() Attributes {
        return .{};
    }
};

/// A single cell in the terminal grid
pub const Cell = struct {
    /// The Unicode codepoint displayed in this cell (0 = empty)
    char: u21 = ' ',
    /// Foreground color
    fg: Color = .{ .default = {} },
    /// Background color
    bg: Color = .{ .default = {} },
    /// Text attributes
    attrs: Attributes = .{},
    /// Width of this cell (1 = normal, 2 = wide char, 0 = continuation of wide)
    width: u2 = 1,

    pub fn clear() Cell {
        return .{};
    }
};

/// Cursor state
pub const Cursor = struct {
    row: u16 = 0,
    col: u16 = 0,
    /// Current attributes applied to new characters
    attrs: Attributes = .{},
    fg: Color = .{ .default = {} },
    bg: Color = .{ .default = {} },
    /// Whether cursor wrapping is pending (at end of line)
    wrap_pending: bool = false,
    /// Whether origin mode is enabled (cursor relative to scroll region)
    origin_mode: bool = false,
};

pub const Screen = struct {
    allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,

    /// Primary screen cell grid (row-major)
    primary: []Cell,
    /// Alternate screen cell grid
    alternate: ?[]Cell,
    /// Which buffer is active
    using_alternate: bool,

    /// Cursor state
    cursor: Cursor,
    /// Saved cursor (for DECSC/DECRC)
    saved_cursor: ?Cursor,

    /// Scroll region (top row, bottom row, inclusive)
    scroll_top: u16,
    scroll_bottom: u16,

    /// Scrollback buffer
    scrollback: Scrollback,

    /// Modes
    auto_wrap: bool,
    bracketed_paste: bool,
    application_cursor: bool,
    application_keypad: bool,
    mouse_tracking: MouseMode,

    pub const MouseMode = enum {
        none,
        x10,
        normal,
        button,
        any,
        sgr,
    };

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16) !Screen {
        const total = @as(usize, cols) * @as(usize, rows);
        const cells = try allocator.alloc(Cell, total);
        for (cells) |*cell| {
            cell.* = Cell.clear();
        }

        return .{
            .allocator = allocator,
            .cols = cols,
            .rows = rows,
            .primary = cells,
            .alternate = null,
            .using_alternate = false,
            .cursor = .{},
            .saved_cursor = null,
            .scroll_top = 0,
            .scroll_bottom = rows - 1,
            .scrollback = Scrollback.init(allocator),
            .auto_wrap = true,
            .bracketed_paste = false,
            .application_cursor = false,
            .application_keypad = false,
            .mouse_tracking = .none,
        };
    }

    pub fn deinit(self: *Screen) void {
        self.allocator.free(self.primary);
        if (self.alternate) |alt| {
            self.allocator.free(alt);
        }
        self.scrollback.deinit();
    }

    /// Get the active cell grid
    fn activeGrid(self: *Screen) []Cell {
        if (self.using_alternate) {
            return self.alternate.?;
        }
        return self.primary;
    }

    fn activeGridConst(self: *const Screen) []const Cell {
        if (self.using_alternate) {
            return self.alternate.?;
        }
        return self.primary;
    }

    /// Get a cell at (row, col)
    pub fn getCell(self: *const Screen, row: u16, col: u16) Cell {
        if (row >= self.rows or col >= self.cols) return Cell.clear();
        const idx = @as(usize, row) * @as(usize, self.cols) + @as(usize, col);
        return self.activeGridConst()[idx];
    }

    /// Set a cell at (row, col)
    pub fn setCell(self: *Screen, row: u16, col: u16, cell: Cell) void {
        if (row >= self.rows or col >= self.cols) return;
        const idx = @as(usize, row) * @as(usize, self.cols) + @as(usize, col);
        self.activeGrid()[idx] = cell;
    }

    /// Write a character at the cursor position, advancing the cursor
    pub fn writeChar(self: *Screen, char: u21) void {
        if (self.cursor.wrap_pending and self.auto_wrap) {
            self.cursor.col = 0;
            self.cursor.wrap_pending = false;
            if (self.cursor.row >= self.scroll_bottom) {
                self.scrollUp(1);
            } else {
                self.cursor.row += 1;
            }
        }

        self.setCell(self.cursor.row, self.cursor.col, .{
            .char = char,
            .fg = self.cursor.fg,
            .bg = self.cursor.bg,
            .attrs = self.cursor.attrs,
            .width = 1,
        });

        if (self.cursor.col + 1 >= self.cols) {
            self.cursor.wrap_pending = true;
        } else {
            self.cursor.col += 1;
        }
    }

    /// Move cursor to position (row, col), clamping to screen bounds
    pub fn setCursorPos(self: *Screen, row: u16, col: u16) void {
        self.cursor.row = @min(row, self.rows -| 1);
        self.cursor.col = @min(col, self.cols -| 1);
        self.cursor.wrap_pending = false;
    }

    /// Move cursor up by n rows
    pub fn cursorUp(self: *Screen, n: u16) void {
        const amount = @min(n, self.cursor.row);
        self.cursor.row -= amount;
        self.cursor.wrap_pending = false;
    }

    /// Move cursor down by n rows
    pub fn cursorDown(self: *Screen, n: u16) void {
        self.cursor.row = @min(self.cursor.row + n, self.rows -| 1);
        self.cursor.wrap_pending = false;
    }

    /// Move cursor forward by n columns
    pub fn cursorForward(self: *Screen, n: u16) void {
        self.cursor.col = @min(self.cursor.col + n, self.cols -| 1);
        self.cursor.wrap_pending = false;
    }

    /// Move cursor backward by n columns
    pub fn cursorBackward(self: *Screen, n: u16) void {
        const amount = @min(n, self.cursor.col);
        self.cursor.col -= amount;
        self.cursor.wrap_pending = false;
    }

    /// Scroll the scroll region up by n lines (content moves up, new blank lines at bottom)
    pub fn scrollUp(self: *Screen, n: u16) void {
        const grid = self.activeGrid();
        const actual_n = @min(n, self.scroll_bottom - self.scroll_top + 1);

        // Push scrolled-out lines to scrollback (only if using primary screen)
        if (!self.using_alternate and self.scroll_top == 0) {
            var i: u16 = 0;
            while (i < actual_n) : (i += 1) {
                const line_start = @as(usize, i) * @as(usize, self.cols);
                const line_end = line_start + @as(usize, self.cols);
                self.scrollback.pushLine(grid[line_start..line_end]) catch {};
            }
        }

        // Shift lines up
        var row = self.scroll_top;
        while (row + actual_n <= self.scroll_bottom) : (row += 1) {
            const dst_start = @as(usize, row) * @as(usize, self.cols);
            const src_start = @as(usize, row + actual_n) * @as(usize, self.cols);
            const len = @as(usize, self.cols);
            @memcpy(grid[dst_start..][0..len], grid[src_start..][0..len]);
        }

        // Clear the new lines at the bottom
        while (row <= self.scroll_bottom) : (row += 1) {
            const start = @as(usize, row) * @as(usize, self.cols);
            for (grid[start..][0..self.cols]) |*cell| {
                cell.* = Cell.clear();
            }
        }
    }

    /// Scroll the scroll region down by n lines
    pub fn scrollDown(self: *Screen, n: u16) void {
        const grid = self.activeGrid();
        const actual_n = @min(n, self.scroll_bottom - self.scroll_top + 1);

        // Shift lines down (iterate in reverse)
        var row = self.scroll_bottom;
        while (row >= self.scroll_top + actual_n) : (row -= 1) {
            const dst_start = @as(usize, row) * @as(usize, self.cols);
            const src_start = @as(usize, row - actual_n) * @as(usize, self.cols);
            const len = @as(usize, self.cols);
            @memcpy(grid[dst_start..][0..len], grid[src_start..][0..len]);
            if (row == self.scroll_top + actual_n) break;
        }

        // Clear the new lines at the top
        var clear_row = self.scroll_top;
        while (clear_row < self.scroll_top + actual_n) : (clear_row += 1) {
            const start = @as(usize, clear_row) * @as(usize, self.cols);
            for (grid[start..][0..self.cols]) |*cell| {
                cell.* = Cell.clear();
            }
        }
    }

    /// Erase from cursor to end of line
    pub fn eraseToEndOfLine(self: *Screen) void {
        var col = self.cursor.col;
        while (col < self.cols) : (col += 1) {
            self.setCell(self.cursor.row, col, Cell.clear());
        }
    }

    /// Erase from beginning of line to cursor
    pub fn eraseToStartOfLine(self: *Screen) void {
        var col: u16 = 0;
        while (col <= self.cursor.col) : (col += 1) {
            self.setCell(self.cursor.row, col, Cell.clear());
        }
    }

    /// Erase entire line
    pub fn eraseLine(self: *Screen) void {
        var col: u16 = 0;
        while (col < self.cols) : (col += 1) {
            self.setCell(self.cursor.row, col, Cell.clear());
        }
    }

    /// Erase from cursor to end of screen
    pub fn eraseToEndOfScreen(self: *Screen) void {
        self.eraseToEndOfLine();
        var row = self.cursor.row + 1;
        while (row < self.rows) : (row += 1) {
            var col: u16 = 0;
            while (col < self.cols) : (col += 1) {
                self.setCell(row, col, Cell.clear());
            }
        }
    }

    /// Erase entire screen
    pub fn eraseScreen(self: *Screen) void {
        const grid = self.activeGrid();
        for (grid) |*cell| {
            cell.* = Cell.clear();
        }
    }

    /// Switch to alternate screen buffer
    pub fn switchToAlternate(self: *Screen) !void {
        if (self.alternate == null) {
            const total = @as(usize, self.cols) * @as(usize, self.rows);
            self.alternate = try self.allocator.alloc(Cell, total);
            for (self.alternate.?) |*cell| {
                cell.* = Cell.clear();
            }
        }
        self.using_alternate = true;
        self.saved_cursor = self.cursor;
    }

    /// Switch back to primary screen buffer
    pub fn switchToPrimary(self: *Screen) void {
        self.using_alternate = false;
        if (self.saved_cursor) |saved| {
            self.cursor = saved;
            self.saved_cursor = null;
        }
    }

    /// Resize the screen
    pub fn resize(self: *Screen, new_cols: u16, new_rows: u16) !void {
        const new_total = @as(usize, new_cols) * @as(usize, new_rows);
        const new_cells = try self.allocator.alloc(Cell, new_total);
        for (new_cells) |*cell| {
            cell.* = Cell.clear();
        }

        // Copy existing content (up to the new dimensions)
        const copy_rows = @min(self.rows, new_rows);
        const copy_cols = @min(self.cols, new_cols);
        var row: u16 = 0;
        while (row < copy_rows) : (row += 1) {
            var col: u16 = 0;
            while (col < copy_cols) : (col += 1) {
                const old_idx = @as(usize, row) * @as(usize, self.cols) + @as(usize, col);
                const new_idx = @as(usize, row) * @as(usize, new_cols) + @as(usize, col);
                new_cells[new_idx] = self.primary[old_idx];
            }
        }

        self.allocator.free(self.primary);
        self.primary = new_cells;
        self.cols = new_cols;
        self.rows = new_rows;
        self.scroll_bottom = new_rows - 1;

        // Clamp cursor
        self.cursor.row = @min(self.cursor.row, new_rows -| 1);
        self.cursor.col = @min(self.cursor.col, new_cols -| 1);
    }

    /// Set scroll region (1-indexed, as per VT convention)
    pub fn setScrollRegion(self: *Screen, top: u16, bottom: u16) void {
        const t = if (top > 0) top - 1 else 0;
        const b = if (bottom > 0) @min(bottom - 1, self.rows - 1) else self.rows - 1;
        if (t < b) {
            self.scroll_top = t;
            self.scroll_bottom = b;
        }
    }

    /// Get a row as a string (for testing/debugging)
    pub fn rowToString(self: *const Screen, allocator: std.mem.Allocator, row: u16) ![]u8 {
        if (row >= self.rows) return try allocator.alloc(u8, 0);

        var buf = std.ArrayList(u8).init(allocator);
        var col: u16 = 0;
        while (col < self.cols) : (col += 1) {
            const cell = self.getCell(row, col);
            if (cell.char > 0 and cell.char < 128) {
                try buf.append(@intCast(cell.char));
            } else if (cell.char >= 128) {
                var utf8_buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(@intCast(cell.char), &utf8_buf) catch 0;
                try buf.appendSlice(utf8_buf[0..len]);
            } else {
                try buf.append(' ');
            }
        }

        // Trim trailing spaces
        var end = buf.items.len;
        while (end > 0 and buf.items[end - 1] == ' ') {
            end -= 1;
        }
        buf.shrinkRetainingCapacity(end);
        return try buf.toOwnedSlice();
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "Screen init creates blank grid" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 80, 24);
    defer screen.deinit();

    try std.testing.expectEqual(@as(u16, 80), screen.cols);
    try std.testing.expectEqual(@as(u16, 24), screen.rows);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor.col);

    const cell = screen.getCell(0, 0);
    try std.testing.expectEqual(@as(u21, ' '), cell.char);
}

test "Screen writeChar and getCell" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 80, 24);
    defer screen.deinit();

    screen.writeChar('H');
    screen.writeChar('i');

    try std.testing.expectEqual(@as(u21, 'H'), screen.getCell(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'i'), screen.getCell(0, 1).char);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.col);
}

test "Screen cursor movement" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 80, 24);
    defer screen.deinit();

    screen.setCursorPos(5, 10);
    try std.testing.expectEqual(@as(u16, 5), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 10), screen.cursor.col);

    screen.cursorUp(3);
    try std.testing.expectEqual(@as(u16, 2), screen.cursor.row);

    screen.cursorDown(10);
    try std.testing.expectEqual(@as(u16, 12), screen.cursor.row);

    screen.cursorForward(5);
    try std.testing.expectEqual(@as(u16, 15), screen.cursor.col);

    screen.cursorBackward(3);
    try std.testing.expectEqual(@as(u16, 12), screen.cursor.col);
}

test "Screen cursor clamps to bounds" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 10, 5);
    defer screen.deinit();

    screen.setCursorPos(100, 100);
    try std.testing.expectEqual(@as(u16, 4), screen.cursor.row);
    try std.testing.expectEqual(@as(u16, 9), screen.cursor.col);

    screen.cursorUp(100);
    try std.testing.expectEqual(@as(u16, 0), screen.cursor.row);
}

test "Screen line wrapping" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 5, 3);
    defer screen.deinit();

    // Write "Hello!" — 'o' fills col 4, then wrap_pending, '!' wraps
    for ("Hello!") |ch| {
        screen.writeChar(ch);
    }

    try std.testing.expectEqual(@as(u21, 'H'), screen.getCell(0, 0).char);
    try std.testing.expectEqual(@as(u21, 'o'), screen.getCell(0, 4).char);
    try std.testing.expectEqual(@as(u21, '!'), screen.getCell(1, 0).char);
}

test "Screen scrollUp" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 5, 3);
    defer screen.deinit();

    // Fill rows
    screen.setCursorPos(0, 0);
    for ("Row0.") |ch| screen.writeChar(ch);
    screen.setCursorPos(1, 0);
    for ("Row1.") |ch| screen.writeChar(ch);
    screen.setCursorPos(2, 0);
    for ("Row2.") |ch| screen.writeChar(ch);

    screen.scrollUp(1);

    // Row1 should now be at row 0
    try std.testing.expectEqual(@as(u21, 'R'), screen.getCell(0, 0).char);
    const row0 = try screen.rowToString(allocator, 0);
    defer allocator.free(row0);
    try std.testing.expectEqualStrings("Row1.", row0);

    // Last row should be blank
    const row2 = try screen.rowToString(allocator, 2);
    defer allocator.free(row2);
    try std.testing.expectEqualStrings("", row2);
}

test "Screen erase operations" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 10, 3);
    defer screen.deinit();

    screen.setCursorPos(0, 0);
    for ("0123456789") |ch| screen.writeChar(ch);
    screen.setCursorPos(0, 5);

    screen.eraseToEndOfLine();
    try std.testing.expectEqual(@as(u21, '4'), screen.getCell(0, 4).char);
    try std.testing.expectEqual(@as(u21, ' '), screen.getCell(0, 5).char);
}

test "Screen alternate buffer" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 10, 5);
    defer screen.deinit();

    screen.writeChar('A');
    try screen.switchToAlternate();

    // Alternate should be blank
    try std.testing.expectEqual(@as(u21, ' '), screen.getCell(0, 0).char);
    screen.writeChar('B');

    screen.switchToPrimary();
    // Primary should still have 'A'
    try std.testing.expectEqual(@as(u21, 'A'), screen.getCell(0, 0).char);
}

test "Screen resize" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 10, 5);
    defer screen.deinit();

    screen.writeChar('X');
    try screen.resize(20, 10);

    try std.testing.expectEqual(@as(u16, 20), screen.cols);
    try std.testing.expectEqual(@as(u16, 10), screen.rows);
    // Content should be preserved
    try std.testing.expectEqual(@as(u21, 'X'), screen.getCell(0, 0).char);
}

test "Screen rowToString" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 20, 5);
    defer screen.deinit();

    screen.setCursorPos(0, 0);
    for ("Hello, World!") |ch| screen.writeChar(ch);

    const row = try screen.rowToString(allocator, 0);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("Hello, World!", row);
}

test "Screen setScrollRegion" {
    const allocator = std.testing.allocator;
    var screen = try Screen.init(allocator, 80, 24);
    defer screen.deinit();

    screen.setScrollRegion(5, 20);
    try std.testing.expectEqual(@as(u16, 4), screen.scroll_top);
    try std.testing.expectEqual(@as(u16, 19), screen.scroll_bottom);
}
