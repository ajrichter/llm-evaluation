// Filesystem Watcher — background codebase intelligence.
//
// Watches the project directory for changes and maintains an index
// of file contents for the agent to query.

const std = @import("std");

pub const FileEntry = struct {
    path: []const u8,
    content_hash: u64,
    size: u64,
    modified_ns: i128,
    is_binary: bool,
};

pub const SearchMatch = struct {
    path: []const u8,
    line_number: usize,
    line_content: []const u8,
};

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    root_path: ?[]const u8,
    index: std.StringHashMap(FileEntry),
    gitignore_patterns: std.ArrayList([]const u8),
    watching: bool,

    pub fn init(allocator: std.mem.Allocator) Watcher {
        return .{
            .allocator = allocator,
            .root_path = null,
            .index = std.StringHashMap(FileEntry).init(allocator),
            .gitignore_patterns = std.ArrayList([]const u8).init(allocator),
            .watching = false,
        };
    }

    pub fn deinit(self: *Watcher) void {
        var iter = self.index.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.path);
        }
        self.index.deinit();

        for (self.gitignore_patterns.items) |pattern| {
            self.allocator.free(pattern);
        }
        self.gitignore_patterns.deinit();

        if (self.root_path) |p| self.allocator.free(p);
    }

    /// Set the root directory to watch
    pub fn setRoot(self: *Watcher, path: []const u8) !void {
        if (self.root_path) |old| self.allocator.free(old);
        self.root_path = try self.allocator.dupe(u8, path);
    }

    /// Add a gitignore pattern
    pub fn addIgnorePattern(self: *Watcher, pattern: []const u8) !void {
        const copy = try self.allocator.dupe(u8, pattern);
        try self.gitignore_patterns.append(copy);
    }

    /// Check if a path should be ignored based on gitignore patterns
    pub fn isIgnored(self: *const Watcher, path: []const u8) bool {
        for (self.gitignore_patterns.items) |pattern| {
            if (matchGlob(pattern, path)) return true;
        }
        return false;
    }

    /// Add or update a file in the index
    pub fn indexFile(self: *Watcher, path: []const u8, content: []const u8) !void {
        if (self.isIgnored(path)) return;

        const hash = std.hash.Wyhash.hash(0, content);
        const key = try self.allocator.dupe(u8, path);
        const path_copy = try self.allocator.dupe(u8, path);

        // Remove old entry if it exists
        if (self.index.fetchRemove(path)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.path);
        }

        try self.index.put(key, .{
            .path = path_copy,
            .content_hash = hash,
            .size = content.len,
            .modified_ns = std.time.nanoTimestamp(),
            .is_binary = isBinary(content),
        });
    }

    /// Remove a file from the index
    pub fn removeFile(self: *Watcher, path: []const u8) void {
        if (self.index.fetchRemove(path)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.path);
        }
    }

    /// Get the number of indexed files
    pub fn fileCount(self: *const Watcher) usize {
        return self.index.count();
    }

    /// Check if a file is in the index
    pub fn hasFile(self: *const Watcher, path: []const u8) bool {
        return self.index.contains(path);
    }

    /// Get file entry
    pub fn getFile(self: *const Watcher, path: []const u8) ?FileEntry {
        return self.index.get(path);
    }

    // TODO: Implement actual filesystem watching with inotify/FSEvents
    // TODO: Implement content search (grep-like)
    // TODO: Implement incremental re-indexing on file change
};

/// Simple glob matching (supports * and **)
fn matchGlob(pattern: []const u8, path: []const u8) bool {
    // Simple prefix/suffix matching for common patterns
    if (pattern.len == 0) return false;

    // Check for directory match (pattern ends with /)
    if (pattern[pattern.len - 1] == '/') {
        return std.mem.startsWith(u8, path, pattern[0 .. pattern.len - 1]);
    }

    // Check for extension match (pattern starts with *)
    if (pattern[0] == '*') {
        return std.mem.endsWith(u8, path, pattern[1..]);
    }

    // Exact match
    return std.mem.eql(u8, pattern, path);
}

/// Heuristic check if content appears to be binary
fn isBinary(content: []const u8) bool {
    const check_len = @min(content.len, 512);
    for (content[0..check_len]) |byte| {
        if (byte == 0) return true; // null byte = binary
    }
    return false;
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "Watcher index and lookup" {
    const allocator = std.testing.allocator;
    var watcher = Watcher.init(allocator);
    defer watcher.deinit();

    try watcher.indexFile("src/main.py", "print('hello')");
    try std.testing.expect(watcher.hasFile("src/main.py"));
    try std.testing.expectEqual(@as(usize, 1), watcher.fileCount());

    const entry = watcher.getFile("src/main.py").?;
    try std.testing.expectEqual(@as(u64, 14), entry.size);
    try std.testing.expect(!entry.is_binary);
}

test "Watcher remove file" {
    const allocator = std.testing.allocator;
    var watcher = Watcher.init(allocator);
    defer watcher.deinit();

    try watcher.indexFile("file.txt", "content");
    try std.testing.expect(watcher.hasFile("file.txt"));

    watcher.removeFile("file.txt");
    try std.testing.expect(!watcher.hasFile("file.txt"));
}

test "Watcher gitignore patterns" {
    const allocator = std.testing.allocator;
    var watcher = Watcher.init(allocator);
    defer watcher.deinit();

    try watcher.addIgnorePattern("*.pyc");
    try watcher.addIgnorePattern("__pycache__/");

    try std.testing.expect(watcher.isIgnored("module.pyc"));
    try std.testing.expect(watcher.isIgnored("__pycache__/foo"));
    try std.testing.expect(!watcher.isIgnored("src/main.py"));
}

test "Watcher skips ignored files" {
    const allocator = std.testing.allocator;
    var watcher = Watcher.init(allocator);
    defer watcher.deinit();

    try watcher.addIgnorePattern("*.pyc");
    try watcher.indexFile("module.pyc", "bytecode");
    try std.testing.expect(!watcher.hasFile("module.pyc"));
}

test "Watcher binary detection" {
    try std.testing.expect(isBinary("\x00\x01\x02\x03"));
    try std.testing.expect(!isBinary("plain text content"));
}

test "Watcher update existing file" {
    const allocator = std.testing.allocator;
    var watcher = Watcher.init(allocator);
    defer watcher.deinit();

    try watcher.indexFile("file.txt", "version 1");
    const hash1 = watcher.getFile("file.txt").?.content_hash;

    try watcher.indexFile("file.txt", "version 2");
    const hash2 = watcher.getFile("file.txt").?.content_hash;

    try std.testing.expect(hash1 != hash2);
    try std.testing.expectEqual(@as(usize, 1), watcher.fileCount());
}

test "Watcher setRoot" {
    const allocator = std.testing.allocator;
    var watcher = Watcher.init(allocator);
    defer watcher.deinit();

    try watcher.setRoot("/home/user/project");
    try std.testing.expectEqualStrings("/home/user/project", watcher.root_path.?);
}
