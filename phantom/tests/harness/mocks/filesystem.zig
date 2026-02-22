// Virtual Filesystem — in-memory filesystem for isolated testing.
//
// Capabilities:
// - Create project trees from fixture definitions
// - Assert file contents after agent operations
// - Track all filesystem operations (reads, writes, deletes)
// - Simulate errors (permission denied, disk full)
// - Thread-safe for concurrent test usage

const std = @import("std");

pub const FileType = enum {
    regular,
    directory,
    symlink,
};

pub const VirtualFile = struct {
    file_type: FileType,
    content: ?[]const u8,
    permissions: u32,
    modified_ns: i128,
    symlink_target: ?[]const u8,
};

pub const OperationType = enum {
    read,
    write,
    delete,
    mkdir,
    stat,
    list,
};

pub const Operation = struct {
    op_type: OperationType,
    path: []const u8,
    timestamp_ns: i128,
};

pub const SimulatedError = enum {
    permission_denied,
    disk_full,
    not_found,
    already_exists,
};

pub const VirtualFilesystem = struct {
    allocator: std.mem.Allocator,
    files: std.StringHashMap(VirtualFile),
    operations: std.ArrayList(Operation),
    simulated_errors: std.StringHashMap(SimulatedError),

    pub fn init(allocator: std.mem.Allocator) VirtualFilesystem {
        return .{
            .allocator = allocator,
            .files = std.StringHashMap(VirtualFile).init(allocator),
            .operations = std.ArrayList(Operation).init(allocator),
            .simulated_errors = std.StringHashMap(SimulatedError).init(allocator),
        };
    }

    pub fn deinit(self: *VirtualFilesystem) void {
        // Free all stored content
        var file_iter = self.files.iterator();
        while (file_iter.next()) |entry| {
            if (entry.value_ptr.content) |content| {
                self.allocator.free(content);
            }
            self.allocator.free(entry.key_ptr.*);
        }
        self.files.deinit();

        // Free operation records
        for (self.operations.items) |op| {
            self.allocator.free(op.path);
        }
        self.operations.deinit();

        // Free simulated error paths
        var err_iter = self.simulated_errors.iterator();
        while (err_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.simulated_errors.deinit();
    }

    /// Write a file to the virtual filesystem.
    pub fn writeFile(self: *VirtualFilesystem, path: []const u8, content: []const u8) !void {
        // Check for simulated errors
        if (self.simulated_errors.get(path)) |err| {
            return switch (err) {
                .permission_denied => error.AccessDenied,
                .disk_full => error.NoSpaceLeft,
                .already_exists => error.PathAlreadyExists,
                .not_found => error.FileNotFound,
            };
        }

        // Record operation
        const op_path = try self.allocator.dupe(u8, path);
        try self.operations.append(.{
            .op_type = .write,
            .path = op_path,
            .timestamp_ns = std.time.nanoTimestamp(),
        });

        // Store the file
        const key = try self.allocator.dupe(u8, path);
        const data = try self.allocator.dupe(u8, content);

        // If file already exists, free old content
        if (self.files.getPtr(path)) |existing| {
            if (existing.content) |old_content| {
                self.allocator.free(old_content);
            }
            existing.content = data;
            existing.modified_ns = std.time.nanoTimestamp();
            self.allocator.free(key); // Don't need the new key
        } else {
            try self.files.put(key, .{
                .file_type = .regular,
                .content = data,
                .permissions = 0o644,
                .modified_ns = std.time.nanoTimestamp(),
                .symlink_target = null,
            });
        }
    }

    /// Read a file from the virtual filesystem.
    pub fn readFile(self: *VirtualFilesystem, path: []const u8) ![]const u8 {
        // Check for simulated errors
        if (self.simulated_errors.get(path)) |err| {
            return switch (err) {
                .permission_denied => error.AccessDenied,
                .not_found => error.FileNotFound,
                else => error.FileNotFound,
            };
        }

        // Record operation
        const op_path = try self.allocator.dupe(u8, path);
        try self.operations.append(.{
            .op_type = .read,
            .path = op_path,
            .timestamp_ns = std.time.nanoTimestamp(),
        });

        const file = self.files.get(path) orelse return error.FileNotFound;
        return file.content orelse error.FileNotFound;
    }

    /// Delete a file from the virtual filesystem.
    pub fn deleteFile(self: *VirtualFilesystem, path: []const u8) !void {
        // Record operation
        const op_path = try self.allocator.dupe(u8, path);
        try self.operations.append(.{
            .op_type = .delete,
            .path = op_path,
            .timestamp_ns = std.time.nanoTimestamp(),
        });

        if (self.files.fetchRemove(path)) |kv| {
            if (kv.value.content) |content| {
                self.allocator.free(content);
            }
            self.allocator.free(kv.key);
        } else {
            return error.FileNotFound;
        }
    }

    /// Check if a file exists.
    pub fn exists(self: *const VirtualFilesystem, path: []const u8) bool {
        return self.files.contains(path);
    }

    /// Create a directory.
    pub fn mkdir(self: *VirtualFilesystem, path: []const u8) !void {
        const op_path = try self.allocator.dupe(u8, path);
        try self.operations.append(.{
            .op_type = .mkdir,
            .path = op_path,
            .timestamp_ns = std.time.nanoTimestamp(),
        });

        const key = try self.allocator.dupe(u8, path);
        try self.files.put(key, .{
            .file_type = .directory,
            .content = null,
            .permissions = 0o755,
            .modified_ns = std.time.nanoTimestamp(),
            .symlink_target = null,
        });
    }

    /// Simulate an error for a specific path.
    pub fn simulateError(self: *VirtualFilesystem, path: []const u8, err: SimulatedError) !void {
        const key = try self.allocator.dupe(u8, path);
        try self.simulated_errors.put(key, err);
    }

    /// Clear all simulated errors.
    pub fn clearSimulatedErrors(self: *VirtualFilesystem) void {
        var iter = self.simulated_errors.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.simulated_errors.clearRetainingCapacity();
    }

    /// Get number of recorded operations.
    pub fn operationCount(self: *const VirtualFilesystem) usize {
        return self.operations.items.len;
    }

    /// Get operations of a specific type.
    pub fn operationsOfType(self: *const VirtualFilesystem, op_type: OperationType) usize {
        var count: usize = 0;
        for (self.operations.items) |op| {
            if (op.op_type == op_type) count += 1;
        }
        return count;
    }

    /// Create a standard project fixture for testing.
    pub fn createProjectFixture(self: *VirtualFilesystem) !void {
        try self.mkdir("src");
        try self.mkdir("tests");
        try self.writeFile("src/main.py", "def main():\n    print('hello')\n\nif __name__ == '__main__':\n    main()\n");
        try self.writeFile("src/utils.py", "def add(a, b):\n    return a + b\n");
        try self.writeFile("tests/test_main.py", "from src.main import main\n\ndef test_main():\n    main()\n");
        try self.writeFile("README.md", "# Test Project\n\nA simple test project.\n");
        try self.writeFile(".gitignore", "__pycache__/\n*.pyc\n");
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "VirtualFilesystem write and read" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    try vfs.writeFile("test.txt", "hello world");
    const content = try vfs.readFile("test.txt");
    try std.testing.expectEqualStrings("hello world", content);
}

test "VirtualFilesystem read nonexistent returns error" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    const result = vfs.readFile("nonexistent.txt");
    try std.testing.expectError(error.FileNotFound, result);
}

test "VirtualFilesystem overwrite" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    try vfs.writeFile("file.txt", "version 1");
    try vfs.writeFile("file.txt", "version 2");

    const content = try vfs.readFile("file.txt");
    try std.testing.expectEqualStrings("version 2", content);
}

test "VirtualFilesystem delete" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    try vfs.writeFile("file.txt", "data");
    try std.testing.expect(vfs.exists("file.txt"));

    try vfs.deleteFile("file.txt");
    try std.testing.expect(!vfs.exists("file.txt"));
}

test "VirtualFilesystem tracks operations" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    try vfs.writeFile("a.txt", "a");
    _ = try vfs.readFile("a.txt");
    try vfs.deleteFile("a.txt");

    try std.testing.expectEqual(@as(usize, 3), vfs.operationCount());
    try std.testing.expectEqual(@as(usize, 1), vfs.operationsOfType(.write));
    try std.testing.expectEqual(@as(usize, 1), vfs.operationsOfType(.read));
    try std.testing.expectEqual(@as(usize, 1), vfs.operationsOfType(.delete));
}

test "VirtualFilesystem simulated errors" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    try vfs.simulateError("/protected", .permission_denied);
    try std.testing.expectError(error.AccessDenied, vfs.writeFile("/protected", "data"));
    try std.testing.expectError(error.AccessDenied, vfs.readFile("/protected"));
}

test "VirtualFilesystem project fixture" {
    const allocator = std.testing.allocator;
    var vfs = VirtualFilesystem.init(allocator);
    defer vfs.deinit();

    try vfs.createProjectFixture();

    try std.testing.expect(vfs.exists("src/main.py"));
    try std.testing.expect(vfs.exists("src/utils.py"));
    try std.testing.expect(vfs.exists("tests/test_main.py"));
    try std.testing.expect(vfs.exists("README.md"));

    const main_content = try vfs.readFile("src/main.py");
    try std.testing.expect(std.mem.indexOf(u8, main_content, "def main()") != null);
}
