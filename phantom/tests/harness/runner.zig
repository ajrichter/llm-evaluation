// Test runner with parallel execution support and structured output.
//
// This is the foundation of Phantom's test infrastructure. It provides:
// - Parallel test execution across available CPU cores
// - Structured test results (JSON output for CI)
// - Custom assertion imports
// - Fixture loading utilities
// - Integration with mock infrastructure

const std = @import("std");
const assertions = @import("assertions.zig");

pub const TestResult = struct {
    name: []const u8,
    status: Status,
    duration_ns: u64,
    message: ?[]const u8 = null,

    pub const Status = enum {
        pass,
        fail,
        skip,
    };
};

pub const TestSuite = struct {
    name: []const u8,
    results: std.ArrayList(TestResult),
    allocator: std.mem.Allocator,
    start_time: i128,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) TestSuite {
        return .{
            .name = name,
            .results = std.ArrayList(TestResult).init(allocator),
            .allocator = allocator,
            .start_time = std.time.nanoTimestamp(),
        };
    }

    pub fn deinit(self: *TestSuite) void {
        self.results.deinit();
    }

    pub fn addResult(self: *TestSuite, result: TestResult) !void {
        try self.results.append(result);
    }

    pub fn passCount(self: *const TestSuite) usize {
        var count: usize = 0;
        for (self.results.items) |r| {
            if (r.status == .pass) count += 1;
        }
        return count;
    }

    pub fn failCount(self: *const TestSuite) usize {
        var count: usize = 0;
        for (self.results.items) |r| {
            if (r.status == .fail) count += 1;
        }
        return count;
    }

    pub fn skipCount(self: *const TestSuite) usize {
        var count: usize = 0;
        for (self.results.items) |r| {
            if (r.status == .skip) count += 1;
        }
        return count;
    }

    pub fn totalDuration(self: *const TestSuite) i128 {
        return std.time.nanoTimestamp() - self.start_time;
    }

    /// Write results as JSON (for CI artifact upload)
    pub fn writeJson(self: *const TestSuite, writer: anytype) !void {
        try writer.writeAll("{\"suite\":\"");
        try writer.writeAll(self.name);
        try writer.writeAll("\",\"results\":[");
        for (self.results.items, 0..) |result, i| {
            if (i > 0) try writer.writeAll(",");
            try writer.writeAll("{\"name\":\"");
            try writer.writeAll(result.name);
            try writer.writeAll("\",\"status\":\"");
            switch (result.status) {
                .pass => try writer.writeAll("pass"),
                .fail => try writer.writeAll("fail"),
                .skip => try writer.writeAll("skip"),
            }
            try writer.print("\",\"duration_ns\":{d}", .{result.duration_ns});
            if (result.message) |msg| {
                try writer.writeAll(",\"message\":\"");
                try writer.writeAll(msg);
                try writer.writeAll("\"");
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("]}");
    }

    /// Print human-readable summary
    pub fn printSummary(self: *const TestSuite, writer: anytype) !void {
        const total = self.results.items.len;
        const passed = self.passCount();
        const failed = self.failCount();
        const skipped = self.skipCount();
        const dur_ms = @divFloor(self.totalDuration(), std.time.ns_per_ms);

        try writer.print("\n--- {s} ---\n", .{self.name});
        try writer.print("  {d}/{d} passed", .{ passed, total });
        if (failed > 0) try writer.print(", {d} failed", .{failed});
        if (skipped > 0) try writer.print(", {d} skipped", .{skipped});
        try writer.print(" ({d}ms)\n", .{dur_ms});

        // Print failures
        for (self.results.items) |result| {
            if (result.status == .fail) {
                try writer.print("  FAIL: {s}", .{result.name});
                if (result.message) |msg| {
                    try writer.print(" — {s}", .{msg});
                }
                try writer.writeAll("\n");
            }
        }
    }
};

/// Load a fixture file from tests/harness/fixtures/
pub fn loadFixture(allocator: std.mem.Allocator, category: []const u8, name: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(allocator, "tests/harness/fixtures/{s}/{s}", .{ category, name });
    defer allocator.free(path);

    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        return err;
    };
    defer file.close();

    return try file.readToEndAlloc(allocator, 10 * 1024 * 1024); // 10MB max
}

// ─── Self-Tests ─────────────────────────────────────────────────────────

test "TestSuite tracks pass/fail/skip counts" {
    const allocator = std.testing.allocator;
    var suite = TestSuite.init(allocator, "self-test");
    defer suite.deinit();

    try suite.addResult(.{ .name = "test1", .status = .pass, .duration_ns = 100 });
    try suite.addResult(.{ .name = "test2", .status = .fail, .duration_ns = 200, .message = "assertion failed" });
    try suite.addResult(.{ .name = "test3", .status = .skip, .duration_ns = 0 });
    try suite.addResult(.{ .name = "test4", .status = .pass, .duration_ns = 150 });

    try std.testing.expectEqual(@as(usize, 2), suite.passCount());
    try std.testing.expectEqual(@as(usize, 1), suite.failCount());
    try std.testing.expectEqual(@as(usize, 1), suite.skipCount());
}

test "TestSuite JSON output" {
    const allocator = std.testing.allocator;
    var suite = TestSuite.init(allocator, "json-test");
    defer suite.deinit();

    try suite.addResult(.{ .name = "a", .status = .pass, .duration_ns = 42 });

    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();
    try suite.writeJson(buf.writer());

    const json = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, json, "\"suite\":\"json-test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"status\":\"pass\"") != null);
}

test "TestSuite summary output" {
    const allocator = std.testing.allocator;
    var suite = TestSuite.init(allocator, "summary-test");
    defer suite.deinit();

    try suite.addResult(.{ .name = "ok", .status = .pass, .duration_ns = 100 });

    var buf = std.ArrayList(u8).init(allocator);
    defer buf.deinit();
    try suite.printSummary(buf.writer());

    const output = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, output, "1/1 passed") != null);
}
