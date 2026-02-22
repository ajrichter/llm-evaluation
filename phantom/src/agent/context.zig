// Context — Context assembly for agent system prompts.
//
// Assembles the system-level context that is prepended to every
// conversation with the LLM. This includes:
// - PHANTOM.md project instructions (if present)
// - Current git status and branch information
// - Working directory and environment details
// - Tool result summaries from previous turns
//
// The context assembler collects blocks from various sources and
// formats them into a single coherent system message.

const std = @import("std");

// ─── Context Block Types ────────────────────────────────────────────────

/// Source of a context block, used for ordering and deduplication.
pub const ContextSource = enum {
    /// Project-level instructions from PHANTOM.md.
    phantom_md,
    /// Git repository status (branch, dirty files, etc.).
    git_status,
    /// Contents of a specific file included for context.
    file_content,
    /// Result from a previously executed tool.
    tool_result,
    /// Environment information (cwd, platform, date, etc.).
    environment,
    /// Custom context injected by plugins or configuration.
    custom,

    pub fn toString(self: ContextSource) []const u8 {
        return switch (self) {
            .phantom_md => "PHANTOM.md",
            .git_status => "Git Status",
            .file_content => "File Content",
            .tool_result => "Tool Result",
            .environment => "Environment",
            .custom => "Custom",
        };
    }

    /// Priority for ordering: lower values appear first in the system prompt.
    pub fn priority(self: ContextSource) u8 {
        return switch (self) {
            .environment => 0,
            .phantom_md => 1,
            .git_status => 2,
            .file_content => 3,
            .tool_result => 4,
            .custom => 5,
        };
    }
};

/// A single block of context content with its source metadata.
pub const ContextBlock = struct {
    /// Where this context came from.
    source: ContextSource,
    /// The actual content text.
    content: []const u8,
    /// Optional label for display (e.g., file path for file_content).
    label: ?[]const u8 = null,

    /// Format this block as a section in the system prompt.
    /// Returns an allocated string; caller owns the memory.
    pub fn format(self: *const ContextBlock, allocator: std.mem.Allocator) ![]u8 {
        const header = self.label orelse self.source.toString();
        return std.fmt.allocPrint(
            allocator,
            "<context source=\"{s}\">\n{s}\n</context>",
            .{ header, self.content },
        );
    }
};

// ─── Context Assembler ──────────────────────────────────────────────────

/// Maximum number of context blocks.
const MAX_CONTEXT_BLOCKS = 32;

/// Assembles context blocks into a system message for the LLM.
pub const ContextAssembler = struct {
    blocks: std.ArrayList(ContextBlock),
    allocator: std.mem.Allocator,

    /// Initialize the context assembler.
    pub fn init(allocator: std.mem.Allocator) ContextAssembler {
        return .{
            .blocks = std.ArrayList(ContextBlock).init(allocator),
            .allocator = allocator,
        };
    }

    /// Free all resources.
    pub fn deinit(self: *ContextAssembler) void {
        self.blocks.deinit();
    }

    /// Add a context block.
    pub fn addBlock(self: *ContextAssembler, block: ContextBlock) !void {
        try self.blocks.append(block);
    }

    /// Add a context block from source and content.
    pub fn add(self: *ContextAssembler, source: ContextSource, content: []const u8) !void {
        try self.blocks.append(.{
            .source = source,
            .content = content,
        });
    }

    /// Add a labeled context block.
    pub fn addLabeled(self: *ContextAssembler, source: ContextSource, content: []const u8, label: []const u8) !void {
        try self.blocks.append(.{
            .source = source,
            .content = content,
            .label = label,
        });
    }

    /// Return the number of context blocks.
    pub fn blockCount(self: *const ContextAssembler) usize {
        return self.blocks.items.len;
    }

    /// Clear all context blocks.
    pub fn clear(self: *ContextAssembler) void {
        self.blocks.clearRetainingCapacity();
    }

    /// Assemble all context blocks into a single system message string.
    /// Blocks are sorted by source priority and formatted with XML-like tags.
    /// Caller owns the returned memory.
    pub fn assembleSystemMessage(self: *ContextAssembler) ![]u8 {
        // Sort blocks by source priority
        const items = self.blocks.items;
        std.mem.sort(ContextBlock, items, {}, struct {
            fn lessThan(_: void, a: ContextBlock, b: ContextBlock) bool {
                return a.source.priority() < b.source.priority();
            }
        }.lessThan);

        var result = std.ArrayList(u8).init(self.allocator);
        errdefer result.deinit();

        for (items, 0..) |block, i| {
            if (i > 0) {
                try result.appendSlice("\n\n");
            }
            const formatted = try block.format(self.allocator);
            defer self.allocator.free(formatted);
            try result.appendSlice(formatted);
        }

        return result.toOwnedSlice();
    }
};

/// Build a default environment context block with common metadata.
pub fn buildEnvironmentBlock(
    allocator: std.mem.Allocator,
    working_dir: []const u8,
    platform: []const u8,
) !ContextBlock {
    const content = try std.fmt.allocPrint(
        allocator,
        "Working directory: {s}\nPlatform: {s}",
        .{ working_dir, platform },
    );
    return ContextBlock{
        .source = .environment,
        .content = content,
    };
}

/// Build a PHANTOM.md context block from file contents.
pub fn buildPhantomMdBlock(content: []const u8) ContextBlock {
    return ContextBlock{
        .source = .phantom_md,
        .content = content,
        .label = "PHANTOM.md",
    };
}

/// Build a git status context block.
pub fn buildGitStatusBlock(content: []const u8) ContextBlock {
    return ContextBlock{
        .source = .git_status,
        .content = content,
    };
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "ContextBlock.format produces XML-tagged output" {
    const allocator = std.testing.allocator;
    const block = ContextBlock{
        .source = .phantom_md,
        .content = "Build with: zig build",
        .label = "PHANTOM.md",
    };

    const formatted = try block.format(allocator);
    defer allocator.free(formatted);

    try std.testing.expectEqualStrings(
        "<context source=\"PHANTOM.md\">\nBuild with: zig build\n</context>",
        formatted,
    );
}

test "ContextBlock.format uses source name when label is null" {
    const allocator = std.testing.allocator;
    const block = ContextBlock{
        .source = .git_status,
        .content = "On branch main",
    };

    const formatted = try block.format(allocator);
    defer allocator.free(formatted);

    try std.testing.expect(std.mem.indexOf(u8, formatted, "Git Status") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "On branch main") != null);
}

test "ContextAssembler adds and counts blocks" {
    const allocator = std.testing.allocator;
    var assembler = ContextAssembler.init(allocator);
    defer assembler.deinit();

    try assembler.add(.phantom_md, "project instructions");
    try assembler.add(.git_status, "branch: main");
    try assembler.add(.environment, "cwd: /home/user");

    try std.testing.expectEqual(@as(usize, 3), assembler.blockCount());
}

test "ContextAssembler assembleSystemMessage sorts by priority" {
    const allocator = std.testing.allocator;
    var assembler = ContextAssembler.init(allocator);
    defer assembler.deinit();

    // Add in reverse priority order
    try assembler.add(.tool_result, "result data");
    try assembler.add(.phantom_md, "project config");
    try assembler.add(.environment, "cwd: /tmp");

    const system_msg = try assembler.assembleSystemMessage();
    defer allocator.free(system_msg);

    // Environment (priority 0) should appear before PHANTOM.md (priority 1)
    // which should appear before tool_result (priority 4)
    const env_pos = std.mem.indexOf(u8, system_msg, "cwd: /tmp");
    const phantom_pos = std.mem.indexOf(u8, system_msg, "project config");
    const tool_pos = std.mem.indexOf(u8, system_msg, "result data");

    try std.testing.expect(env_pos != null);
    try std.testing.expect(phantom_pos != null);
    try std.testing.expect(tool_pos != null);
    try std.testing.expect(env_pos.? < phantom_pos.?);
    try std.testing.expect(phantom_pos.? < tool_pos.?);
}

test "ContextAssembler clear removes all blocks" {
    const allocator = std.testing.allocator;
    var assembler = ContextAssembler.init(allocator);
    defer assembler.deinit();

    try assembler.add(.phantom_md, "data");
    try assembler.add(.git_status, "status");
    try std.testing.expectEqual(@as(usize, 2), assembler.blockCount());

    assembler.clear();
    try std.testing.expectEqual(@as(usize, 0), assembler.blockCount());
}

test "ContextAssembler assembleSystemMessage empty produces empty string" {
    const allocator = std.testing.allocator;
    var assembler = ContextAssembler.init(allocator);
    defer assembler.deinit();

    const system_msg = try assembler.assembleSystemMessage();
    defer allocator.free(system_msg);

    try std.testing.expectEqual(@as(usize, 0), system_msg.len);
}

test "ContextAssembler addLabeled sets custom label" {
    const allocator = std.testing.allocator;
    var assembler = ContextAssembler.init(allocator);
    defer assembler.deinit();

    try assembler.addLabeled(.file_content, "fn main() {}", "src/main.zig");

    const system_msg = try assembler.assembleSystemMessage();
    defer allocator.free(system_msg);

    try std.testing.expect(std.mem.indexOf(u8, system_msg, "src/main.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, system_msg, "fn main()") != null);
}

test "buildPhantomMdBlock creates correct block" {
    const block = buildPhantomMdBlock("# My Project\nUse zig build.");
    try std.testing.expectEqual(ContextSource.phantom_md, block.source);
    try std.testing.expectEqualStrings("PHANTOM.md", block.label.?);
    try std.testing.expect(std.mem.indexOf(u8, block.content, "My Project") != null);
}

test "buildGitStatusBlock creates correct block" {
    const block = buildGitStatusBlock("On branch main\nnothing to commit");
    try std.testing.expectEqual(ContextSource.git_status, block.source);
    try std.testing.expect(block.label == null);
}

test "buildEnvironmentBlock formats metadata" {
    const allocator = std.testing.allocator;
    const block = try buildEnvironmentBlock(allocator, "/home/user/project", "linux");
    defer allocator.free(block.content);

    try std.testing.expectEqual(ContextSource.environment, block.source);
    try std.testing.expect(std.mem.indexOf(u8, block.content, "/home/user/project") != null);
    try std.testing.expect(std.mem.indexOf(u8, block.content, "linux") != null);
}

test "ContextSource priority ordering is correct" {
    try std.testing.expect(ContextSource.environment.priority() < ContextSource.phantom_md.priority());
    try std.testing.expect(ContextSource.phantom_md.priority() < ContextSource.git_status.priority());
    try std.testing.expect(ContextSource.git_status.priority() < ContextSource.file_content.priority());
    try std.testing.expect(ContextSource.file_content.priority() < ContextSource.tool_result.priority());
    try std.testing.expect(ContextSource.tool_result.priority() < ContextSource.custom.priority());
}
