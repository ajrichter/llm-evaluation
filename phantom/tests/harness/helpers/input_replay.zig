// Input Replay Helper — replay recorded input sequences for e2e tests.
//
// Reads a sequence of input events and feeds them to a Phantom instance
// with configurable timing.

const std = @import("std");
const input = @import("../../../src/terminal/input.zig");

pub const ReplayEventType = enum {
    key,
    text,
    delay,
    resize,
};

pub const ReplayEvent = union(enum) {
    key: input.KeyEvent,
    text: []const u8,
    delay_ms: u32,
    resize: struct { cols: u16, rows: u16 },
};

pub const InputReplay = struct {
    events: []const ReplayEvent,
    index: usize,

    pub fn init(events: []const ReplayEvent) InputReplay {
        return .{
            .events = events,
            .index = 0,
        };
    }

    /// Get the next event in the sequence
    pub fn next(self: *InputReplay) ?ReplayEvent {
        if (self.index >= self.events.len) return null;
        const event = self.events[self.index];
        self.index += 1;
        return event;
    }

    /// Reset to the beginning
    pub fn reset(self: *InputReplay) void {
        self.index = 0;
    }

    /// Check if all events have been consumed
    pub fn isComplete(self: *const InputReplay) bool {
        return self.index >= self.events.len;
    }

    /// Get remaining event count
    pub fn remaining(self: *const InputReplay) usize {
        return self.events.len - self.index;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "InputReplay sequences events" {
    const events = [_]ReplayEvent{
        .{ .text = "hello\n" },
        .{ .delay_ms = 100 },
        .{ .key = .{ .key = .enter } },
    };

    var replay = InputReplay.init(&events);
    try std.testing.expectEqual(@as(usize, 3), replay.remaining());

    const e1 = replay.next().?;
    switch (e1) {
        .text => |t| try std.testing.expectEqualStrings("hello\n", t),
        else => return error.TestUnexpectedResult,
    }

    const e2 = replay.next().?;
    switch (e2) {
        .delay_ms => |ms| try std.testing.expectEqual(@as(u32, 100), ms),
        else => return error.TestUnexpectedResult,
    }

    _ = replay.next();
    try std.testing.expect(replay.isComplete());
    try std.testing.expect(replay.next() == null);
}

test "InputReplay reset" {
    const events = [_]ReplayEvent{
        .{ .text = "a" },
    };

    var replay = InputReplay.init(&events);
    _ = replay.next();
    try std.testing.expect(replay.isComplete());

    replay.reset();
    try std.testing.expect(!replay.isComplete());
    try std.testing.expectEqual(@as(usize, 1), replay.remaining());
}
