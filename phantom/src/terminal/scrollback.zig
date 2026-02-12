// Scrollback Buffer — PageList-based scrollback for bounded memory usage.
//
// Inspired by Ghostty's PageList: uses fixed-size pages rather than a
// single growable array. This keeps memory bounded and cache-friendly.

const std = @import("std");
const Cell = @import("screen.zig").Cell;

const PAGE_SIZE = 256; // lines per page
const MAX_PAGES = 40; // 40 * 256 = 10,240 lines max scrollback

const Page = struct {
    lines: [PAGE_SIZE]?[]Cell,
    count: usize,

    fn init() Page {
        return .{
            .lines = [_]?[]Cell{null} ** PAGE_SIZE,
            .count = 0,
        };
    }
};

pub const Scrollback = struct {
    allocator: std.mem.Allocator,
    pages: std.ArrayList(*Page),
    total_lines: usize,
    max_lines: usize,

    pub fn init(allocator: std.mem.Allocator) Scrollback {
        return .{
            .allocator = allocator,
            .pages = std.ArrayList(*Page).init(allocator),
            .total_lines = 0,
            .max_lines = MAX_PAGES * PAGE_SIZE,
        };
    }

    pub fn deinit(self: *Scrollback) void {
        for (self.pages.items) |page| {
            for (page.lines[0..page.count]) |line_opt| {
                if (line_opt) |line| {
                    self.allocator.free(line);
                }
            }
            self.allocator.destroy(page);
        }
        self.pages.deinit();
    }

    /// Push a line into the scrollback buffer
    pub fn pushLine(self: *Scrollback, cells: []const Cell) !void {
        // Get or create current page
        var current_page: *Page = blk: {
            if (self.pages.items.len == 0 or self.pages.items[self.pages.items.len - 1].count >= PAGE_SIZE) {
                // Need a new page
                if (self.pages.items.len >= MAX_PAGES) {
                    // Evict oldest page
                    const old_page = self.pages.orderedRemove(0);
                    for (old_page.lines[0..old_page.count]) |line_opt| {
                        if (line_opt) |line| {
                            self.allocator.free(line);
                            self.total_lines -= 1;
                        }
                    }
                    self.allocator.destroy(old_page);
                }
                const new_page = try self.allocator.create(Page);
                new_page.* = Page.init();
                try self.pages.append(new_page);
                break :blk new_page;
            }
            break :blk self.pages.items[self.pages.items.len - 1];
        };

        // Copy the line
        const line_copy = try self.allocator.alloc(Cell, cells.len);
        @memcpy(line_copy, cells);

        current_page.lines[current_page.count] = line_copy;
        current_page.count += 1;
        self.total_lines += 1;
    }

    /// Get a line from the scrollback (0 = oldest)
    pub fn getLine(self: *const Scrollback, index: usize) ?[]const Cell {
        if (index >= self.total_lines) return null;

        var remaining = index;
        for (self.pages.items) |page| {
            if (remaining < page.count) {
                return page.lines[remaining];
            }
            remaining -= page.count;
        }
        return null;
    }

    /// Get total number of lines in scrollback
    pub fn lineCount(self: *const Scrollback) usize {
        return self.total_lines;
    }

    /// Clear all scrollback
    pub fn clear(self: *Scrollback) void {
        for (self.pages.items) |page| {
            for (page.lines[0..page.count]) |line_opt| {
                if (line_opt) |line| {
                    self.allocator.free(line);
                }
            }
            self.allocator.destroy(page);
        }
        self.pages.clearRetainingCapacity();
        self.total_lines = 0;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "Scrollback push and retrieve" {
    const allocator = std.testing.allocator;
    var sb = Scrollback.init(allocator);
    defer sb.deinit();

    const line1 = [_]Cell{
        .{ .char = 'H' },
        .{ .char = 'i' },
    };
    try sb.pushLine(&line1);

    try std.testing.expectEqual(@as(usize, 1), sb.lineCount());
    const retrieved = sb.getLine(0).?;
    try std.testing.expectEqual(@as(u21, 'H'), retrieved[0].char);
    try std.testing.expectEqual(@as(u21, 'i'), retrieved[1].char);
}

test "Scrollback multiple lines" {
    const allocator = std.testing.allocator;
    var sb = Scrollback.init(allocator);
    defer sb.deinit();

    var i: u21 = 0;
    while (i < 10) : (i += 1) {
        const line = [_]Cell{.{ .char = 'A' + i }};
        try sb.pushLine(&line);
    }

    try std.testing.expectEqual(@as(usize, 10), sb.lineCount());
    try std.testing.expectEqual(@as(u21, 'A'), sb.getLine(0).?[0].char);
    try std.testing.expectEqual(@as(u21, 'J'), sb.getLine(9).?[0].char);
}

test "Scrollback out-of-bounds returns null" {
    const allocator = std.testing.allocator;
    var sb = Scrollback.init(allocator);
    defer sb.deinit();

    try std.testing.expect(sb.getLine(0) == null);
    try std.testing.expect(sb.getLine(100) == null);
}

test "Scrollback clear" {
    const allocator = std.testing.allocator;
    var sb = Scrollback.init(allocator);
    defer sb.deinit();

    const line = [_]Cell{.{ .char = 'X' }};
    try sb.pushLine(&line);
    try std.testing.expectEqual(@as(usize, 1), sb.lineCount());

    sb.clear();
    try std.testing.expectEqual(@as(usize, 0), sb.lineCount());
}
