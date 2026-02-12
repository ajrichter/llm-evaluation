// Checkpoint Manager — git stash-based code snapshots.
//
// Creates and restores checkpoints that capture the state of the working
// directory at a point in time. Integrates with git stash for the actual
// file snapshots and with the session store for checkpoint metadata.

const std = @import("std");

pub const CheckpointId = u64;

pub const Checkpoint = struct {
    id: CheckpointId,
    session_id: u64,
    description: []const u8,
    created_at: i64,
    git_stash_ref: ?[]const u8, // e.g., "stash@{0}"
    message_index: usize, // conversation message index at checkpoint
    files_modified: u32,
};

pub const CheckpointManager = struct {
    allocator: std.mem.Allocator,
    checkpoints: std.ArrayList(Checkpoint),
    next_id: CheckpointId,

    pub fn init(allocator: std.mem.Allocator) CheckpointManager {
        return .{
            .allocator = allocator,
            .checkpoints = std.ArrayList(Checkpoint).init(allocator),
            .next_id = 1,
        };
    }

    pub fn deinit(self: *CheckpointManager) void {
        for (self.checkpoints.items) |cp| {
            self.allocator.free(cp.description);
            if (cp.git_stash_ref) |ref| self.allocator.free(ref);
        }
        self.checkpoints.deinit();
    }

    /// Create a checkpoint at the current state.
    /// In production, this would run `git stash push` under the hood.
    pub fn createCheckpoint(
        self: *CheckpointManager,
        session_id: u64,
        description: []const u8,
        message_index: usize,
    ) !CheckpointId {
        const id = self.next_id;
        self.next_id += 1;

        const desc_copy = try self.allocator.dupe(u8, description);

        // TODO: Actually run `git stash push -m "phantom-checkpoint-{id}"
        // For now, record metadata only
        const stash_ref = try std.fmt.allocPrint(self.allocator, "stash@{{{d}}}", .{self.checkpoints.items.len});

        try self.checkpoints.append(.{
            .id = id,
            .session_id = session_id,
            .description = desc_copy,
            .created_at = std.time.timestamp(),
            .git_stash_ref = stash_ref,
            .message_index = message_index,
            .files_modified = 0,
        });

        return id;
    }

    /// List checkpoints for a session (newest first).
    pub fn listCheckpoints(self: *const CheckpointManager, session_id: u64) ![]const Checkpoint {
        var result = std.ArrayList(Checkpoint).init(self.allocator);
        for (self.checkpoints.items) |cp| {
            if (cp.session_id == session_id) {
                try result.append(cp);
            }
        }
        // Reverse to get newest first
        std.mem.reverse(Checkpoint, result.items);
        return try result.toOwnedSlice();
    }

    /// Get a specific checkpoint
    pub fn getCheckpoint(self: *const CheckpointManager, id: CheckpointId) ?Checkpoint {
        for (self.checkpoints.items) |cp| {
            if (cp.id == id) return cp;
        }
        return null;
    }

    /// Restore to a checkpoint.
    /// In production, this would run `git stash apply` and truncate conversation.
    pub fn restoreCheckpoint(self: *CheckpointManager, id: CheckpointId) !Checkpoint {
        const cp = self.getCheckpoint(id) orelse return error.CheckpointNotFound;

        // TODO: Actually run `git stash apply {ref}`
        // TODO: Truncate conversation to message_index
        // TODO: Remove checkpoints newer than this one

        return cp;
    }

    /// Get the number of checkpoints
    pub fn count(self: *const CheckpointManager) usize {
        return self.checkpoints.items.len;
    }

    /// Get the most recent checkpoint for a session
    pub fn latestCheckpoint(self: *const CheckpointManager, session_id: u64) ?Checkpoint {
        var latest: ?Checkpoint = null;
        for (self.checkpoints.items) |cp| {
            if (cp.session_id == session_id) {
                if (latest == null or cp.created_at > latest.?.created_at) {
                    latest = cp;
                }
            }
        }
        return latest;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "CheckpointManager create and retrieve" {
    const allocator = std.testing.allocator;
    var mgr = CheckpointManager.init(allocator);
    defer mgr.deinit();

    const id = try mgr.createCheckpoint(1, "Before editing main.py", 5);
    try std.testing.expectEqual(@as(CheckpointId, 1), id);
    try std.testing.expectEqual(@as(usize, 1), mgr.count());

    const cp = mgr.getCheckpoint(id).?;
    try std.testing.expectEqualStrings("Before editing main.py", cp.description);
    try std.testing.expectEqual(@as(u64, 1), cp.session_id);
    try std.testing.expectEqual(@as(usize, 5), cp.message_index);
}

test "CheckpointManager list for session" {
    const allocator = std.testing.allocator;
    var mgr = CheckpointManager.init(allocator);
    defer mgr.deinit();

    _ = try mgr.createCheckpoint(1, "cp1", 1);
    _ = try mgr.createCheckpoint(1, "cp2", 3);
    _ = try mgr.createCheckpoint(2, "other session", 1);

    const cps = try mgr.listCheckpoints(1);
    defer allocator.free(cps);
    try std.testing.expectEqual(@as(usize, 2), cps.len);
}

test "CheckpointManager latest checkpoint" {
    const allocator = std.testing.allocator;
    var mgr = CheckpointManager.init(allocator);
    defer mgr.deinit();

    _ = try mgr.createCheckpoint(1, "first", 1);
    _ = try mgr.createCheckpoint(1, "second", 5);

    const latest = mgr.latestCheckpoint(1).?;
    try std.testing.expectEqualStrings("second", latest.description);
}

test "CheckpointManager getCheckpoint returns null for missing" {
    const allocator = std.testing.allocator;
    var mgr = CheckpointManager.init(allocator);
    defer mgr.deinit();

    try std.testing.expect(mgr.getCheckpoint(999) == null);
}

test "CheckpointManager restore" {
    const allocator = std.testing.allocator;
    var mgr = CheckpointManager.init(allocator);
    defer mgr.deinit();

    const id = try mgr.createCheckpoint(1, "restore target", 3);
    const cp = try mgr.restoreCheckpoint(id);
    try std.testing.expectEqualStrings("restore target", cp.description);
}

test "CheckpointManager restore nonexistent fails" {
    const allocator = std.testing.allocator;
    var mgr = CheckpointManager.init(allocator);
    defer mgr.deinit();

    const result = mgr.restoreCheckpoint(999);
    try std.testing.expectError(error.CheckpointNotFound, result);
}
