// Mock PTY — deterministic PTY for testing terminal I/O.
//
// Capabilities:
// - Feed known byte sequences as if from a child process
// - Capture bytes written to the PTY (agent's commands)
// - Simulate timing (delays between chunks)
// - Simulate child process signals (SIGWINCH, etc.)
// - Deterministic: same input always produces same output

const std = @import("std");

pub const MockSignal = enum {
    sigwinch,
    sigchld,
    sigterm,
    sigint,
};

pub const ReplayChunk = struct {
    data: []const u8,
    delay_ms: u32 = 0,
};

pub const MockPty = struct {
    allocator: std.mem.Allocator,

    // Input replay (data fed TO the consumer as if from child process)
    replay_chunks: []const ReplayChunk,
    replay_index: usize,

    // Output capture (data written BY the consumer to the PTY)
    write_buffer: std.ArrayList(u8),

    // Signal queue
    signal_queue: std.ArrayList(MockSignal),

    // State
    cols: u16,
    rows: u16,
    closed: bool,

    pub fn init(allocator: std.mem.Allocator, chunks: []const ReplayChunk) MockPty {
        return .{
            .allocator = allocator,
            .replay_chunks = chunks,
            .replay_index = 0,
            .write_buffer = std.ArrayList(u8).init(allocator),
            .signal_queue = std.ArrayList(MockSignal).init(allocator),
            .cols = 80,
            .rows = 24,
            .closed = false,
        };
    }

    pub fn deinit(self: *MockPty) void {
        self.write_buffer.deinit();
        self.signal_queue.deinit();
    }

    /// Read next chunk from the replay script (simulates reading from PTY fd).
    /// Returns null when all chunks have been consumed.
    pub fn read(self: *MockPty) ?[]const u8 {
        if (self.closed) return null;
        if (self.replay_index >= self.replay_chunks.len) return null;

        const chunk = self.replay_chunks[self.replay_index];
        self.replay_index += 1;

        // Simulate delay
        if (chunk.delay_ms > 0) {
            std.time.sleep(@as(u64, chunk.delay_ms) * std.time.ns_per_ms);
        }

        return chunk.data;
    }

    /// Write bytes to the PTY (simulates agent/shell writing commands).
    /// Captured for later assertion.
    pub fn write(self: *MockPty, data: []const u8) !void {
        try self.write_buffer.appendSlice(data);
    }

    /// Get all bytes written to the PTY.
    pub fn getWrittenBytes(self: *const MockPty) []const u8 {
        return self.write_buffer.items;
    }

    /// Clear the write buffer.
    pub fn clearWriteBuffer(self: *MockPty) void {
        self.write_buffer.clearRetainingCapacity();
    }

    /// Simulate a resize event.
    pub fn resize(self: *MockPty, cols: u16, rows: u16) !void {
        self.cols = cols;
        self.rows = rows;
        try self.signal_queue.append(.sigwinch);
    }

    /// Queue a signal for the consumer to pick up.
    pub fn queueSignal(self: *MockPty, sig: MockSignal) !void {
        try self.signal_queue.append(sig);
    }

    /// Dequeue the next pending signal, if any.
    pub fn nextSignal(self: *MockPty) ?MockSignal {
        if (self.signal_queue.items.len == 0) return null;
        return self.signal_queue.orderedRemove(0);
    }

    /// Close the mock PTY.
    pub fn close(self: *MockPty) void {
        self.closed = true;
    }

    /// Check if all replay chunks have been consumed.
    pub fn isComplete(self: *const MockPty) bool {
        return self.replay_index >= self.replay_chunks.len;
    }

    /// Reset to beginning of replay script.
    pub fn reset(self: *MockPty) void {
        self.replay_index = 0;
        self.write_buffer.clearRetainingCapacity();
        self.signal_queue.clearRetainingCapacity();
        self.closed = false;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "MockPty reads replay chunks in order" {
    const allocator = std.testing.allocator;
    const chunks = [_]ReplayChunk{
        .{ .data = "Hello " },
        .{ .data = "World\n" },
    };
    var pty = MockPty.init(allocator, &chunks);
    defer pty.deinit();

    const chunk1 = pty.read().?;
    try std.testing.expectEqualStrings("Hello ", chunk1);

    const chunk2 = pty.read().?;
    try std.testing.expectEqualStrings("World\n", chunk2);

    try std.testing.expect(pty.read() == null);
    try std.testing.expect(pty.isComplete());
}

test "MockPty captures writes" {
    const allocator = std.testing.allocator;
    const chunks = [_]ReplayChunk{};
    var pty = MockPty.init(allocator, &chunks);
    defer pty.deinit();

    try pty.write("ls -la\n");
    try pty.write("echo done\n");

    try std.testing.expectEqualStrings("ls -la\necho done\n", pty.getWrittenBytes());
}

test "MockPty handles resize" {
    const allocator = std.testing.allocator;
    const chunks = [_]ReplayChunk{};
    var pty = MockPty.init(allocator, &chunks);
    defer pty.deinit();

    try std.testing.expectEqual(@as(u16, 80), pty.cols);
    try std.testing.expectEqual(@as(u16, 24), pty.rows);

    try pty.resize(120, 40);
    try std.testing.expectEqual(@as(u16, 120), pty.cols);
    try std.testing.expectEqual(@as(u16, 40), pty.rows);

    const sig = pty.nextSignal().?;
    try std.testing.expectEqual(MockSignal.sigwinch, sig);
}

test "MockPty signal queue" {
    const allocator = std.testing.allocator;
    const chunks = [_]ReplayChunk{};
    var pty = MockPty.init(allocator, &chunks);
    defer pty.deinit();

    try pty.queueSignal(.sigchld);
    try pty.queueSignal(.sigterm);

    try std.testing.expectEqual(MockSignal.sigchld, pty.nextSignal().?);
    try std.testing.expectEqual(MockSignal.sigterm, pty.nextSignal().?);
    try std.testing.expect(pty.nextSignal() == null);
}

test "MockPty reset restores initial state" {
    const allocator = std.testing.allocator;
    const chunks = [_]ReplayChunk{
        .{ .data = "data" },
    };
    var pty = MockPty.init(allocator, &chunks);
    defer pty.deinit();

    _ = pty.read();
    try pty.write("cmd");
    pty.close();

    try std.testing.expect(pty.closed);
    try std.testing.expect(pty.isComplete());

    pty.reset();
    try std.testing.expect(!pty.closed);
    try std.testing.expect(!pty.isComplete());
    try std.testing.expectEqual(@as(usize, 0), pty.getWrittenBytes().len);
}

test "MockPty returns null when closed" {
    const allocator = std.testing.allocator;
    const chunks = [_]ReplayChunk{
        .{ .data = "data" },
    };
    var pty = MockPty.init(allocator, &chunks);
    defer pty.deinit();

    pty.close();
    try std.testing.expect(pty.read() == null);
}
