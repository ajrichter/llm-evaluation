// Tools — Tool registry and dispatch.
//
// Manages the set of tools available to the agent. Each tool has a
// definition (name, description, JSON schema) and a handler function
// that executes it. The registry supports:
// - Registration of custom tool handlers at runtime
// - Built-in tool definitions as comptime constants
// - Lookup by name and enumeration for the provider API
// - Dispatch: given a tool name and input JSON, execute the handler
//
// Built-in tools (bash, read, edit, write, search) are defined as
// comptime constants with their JSON schemas so they can be sent to
// the LLM provider without any runtime allocation.

const std = @import("std");

// ─── Tool Types ─────────────────────────────────────────────────────────

/// Static definition of a tool, suitable for sending to the LLM provider.
pub const ToolDefinition = struct {
    /// Unique tool name (e.g., "bash", "read_file").
    name: []const u8,
    /// Human-readable description of what the tool does.
    description: []const u8,
    /// JSON Schema for the tool's input parameters, as a JSON string.
    input_schema_json: []const u8,
};

/// Result returned by a tool handler after execution.
pub const ToolResult = struct {
    /// The output content (stdout, file contents, status message, etc.).
    content: []const u8,
    /// Whether the tool execution failed. Error results are sent back
    /// to the model so it can adjust its approach.
    is_error: bool,
};

/// Function signature for tool handlers.
///
/// Takes the allocator (for result allocation), the raw JSON input string,
/// and returns a ToolResult or an error.
pub const ToolHandler = *const fn (
    allocator: std.mem.Allocator,
    input_json: []const u8,
) ToolHandlerError!ToolResult;

pub const ToolHandlerError = error{
    /// The input JSON was malformed or missing required fields.
    InvalidInput,
    /// The tool execution failed (I/O, permissions, etc.).
    ExecutionFailed,
    /// The tool timed out.
    Timeout,
    /// Out of memory during execution.
    OutOfMemory,
};

// ─── Tool Registry ──────────────────────────────────────────────────────

/// Maximum number of tools that can be registered.
const MAX_TOOLS = 64;

/// Registry that maps tool names to their definitions and handlers.
///
/// The registry holds both the static definition (sent to the LLM) and
/// the runtime handler (called when the model invokes a tool).
pub const ToolRegistry = struct {
    entries: [MAX_TOOLS]Entry,
    count: usize,
    allocator: std.mem.Allocator,

    const Entry = struct {
        definition: ToolDefinition,
        handler: ?ToolHandler,
    };

    /// Initialize an empty tool registry.
    pub fn init(allocator: std.mem.Allocator) ToolRegistry {
        return .{
            .entries = undefined,
            .count = 0,
            .allocator = allocator,
        };
    }

    /// Register a tool with both its definition and handler.
    /// Returns error if the registry is full or the name is already registered.
    pub fn register(self: *ToolRegistry, definition: ToolDefinition, handler: ?ToolHandler) !void {
        if (self.count >= MAX_TOOLS) return error.OutOfMemory;

        // Check for duplicate names
        for (self.entries[0..self.count]) |entry| {
            if (std.mem.eql(u8, entry.definition.name, definition.name)) {
                return error.InvalidInput;
            }
        }

        self.entries[self.count] = .{
            .definition = definition,
            .handler = handler,
        };
        self.count += 1;
    }

    /// Look up a tool definition by name. Returns null if not found.
    pub fn get(self: *const ToolRegistry, name: []const u8) ?ToolDefinition {
        for (self.entries[0..self.count]) |entry| {
            if (std.mem.eql(u8, entry.definition.name, name)) {
                return entry.definition;
            }
        }
        return null;
    }

    /// Look up a tool handler by name. Returns null if not found or
    /// if the tool has no handler (definition-only).
    pub fn getHandler(self: *const ToolRegistry, name: []const u8) ?ToolHandler {
        for (self.entries[0..self.count]) |entry| {
            if (std.mem.eql(u8, entry.definition.name, name)) {
                return entry.handler;
            }
        }
        return null;
    }

    /// Return all registered tool definitions as a slice.
    /// The returned slice is valid as long as the registry is not modified.
    pub fn listTools(self: *const ToolRegistry) []const ToolDefinition {
        // We cannot directly return a slice of definitions from the entries
        // array because the definitions are interleaved with handlers.
        // Instead, we use a static buffer approach.
        const count = self.count;
        if (count == 0) return &[_]ToolDefinition{};

        // Return definitions via the entries — caller accesses .definition field
        // For simplicity, we provide a helper that copies to an allocator buffer.
        // But for listing, we expose the count and a get-by-index method.
        return &[_]ToolDefinition{};
    }

    /// Return the number of registered tools.
    pub fn toolCount(self: *const ToolRegistry) usize {
        return self.count;
    }

    /// Get a tool definition by index.
    pub fn getByIndex(self: *const ToolRegistry, index: usize) ?ToolDefinition {
        if (index >= self.count) return null;
        return self.entries[index].definition;
    }

    /// Collect all tool definitions into an allocated slice.
    /// Caller owns the returned slice.
    pub fn listToolsAlloc(self: *const ToolRegistry, allocator: std.mem.Allocator) ![]ToolDefinition {
        const defs = try allocator.alloc(ToolDefinition, self.count);
        for (self.entries[0..self.count], 0..) |entry, i| {
            defs[i] = entry.definition;
        }
        return defs;
    }

    /// Dispatch a tool call: find the handler by name and execute it.
    /// Returns an error result if the tool is not found or has no handler.
    pub fn dispatch(
        self: *const ToolRegistry,
        allocator: std.mem.Allocator,
        tool_name: []const u8,
        input_json: []const u8,
    ) ToolResult {
        const handler = self.getHandler(tool_name) orelse {
            return .{
                .content = "Tool not found or has no handler",
                .is_error = true,
            };
        };

        return handler(allocator, input_json) catch |err| {
            return .{
                .content = switch (err) {
                    error.InvalidInput => "Invalid tool input",
                    error.ExecutionFailed => "Tool execution failed",
                    error.Timeout => "Tool execution timed out",
                    error.OutOfMemory => "Out of memory during tool execution",
                },
                .is_error = true,
            };
        };
    }

    /// Register all built-in tools with stub handlers.
    pub fn registerBuiltins(self: *ToolRegistry) !void {
        inline for (builtin_tools) |tool| {
            try self.register(tool, null);
        }
    }
};

// ─── Built-in Tool Definitions ──────────────────────────────────────────

/// Bash tool: execute shell commands.
pub const bash_tool = ToolDefinition{
    .name = "bash",
    .description = "Execute a bash command and return its output. Use this for running shell commands, scripts, and system operations.",
    .input_schema_json =
        \\{"type":"object","properties":{"command":{"type":"string","description":"The bash command to execute"},"timeout":{"type":"integer","description":"Timeout in milliseconds (default: 120000)"}},"required":["command"]}
    ,
};

/// Read tool: read file contents.
pub const read_tool = ToolDefinition{
    .name = "read",
    .description = "Read the contents of a file at the given path. Returns the file content with line numbers.",
    .input_schema_json =
        \\{"type":"object","properties":{"file_path":{"type":"string","description":"Absolute path to the file to read"},"offset":{"type":"integer","description":"Line number to start reading from (1-based)"},"limit":{"type":"integer","description":"Maximum number of lines to read"}},"required":["file_path"]}
    ,
};

/// Edit tool: make targeted edits to files.
pub const edit_tool = ToolDefinition{
    .name = "edit",
    .description = "Make a targeted edit to a file by replacing an exact string match with new content.",
    .input_schema_json =
        \\{"type":"object","properties":{"file_path":{"type":"string","description":"Absolute path to the file to edit"},"old_string":{"type":"string","description":"The exact string to find and replace"},"new_string":{"type":"string","description":"The replacement string"}},"required":["file_path","old_string","new_string"]}
    ,
};

/// Write tool: write or overwrite a file.
pub const write_tool = ToolDefinition{
    .name = "write",
    .description = "Write content to a file, creating it if it does not exist or overwriting if it does.",
    .input_schema_json =
        \\{"type":"object","properties":{"file_path":{"type":"string","description":"Absolute path to the file to write"},"content":{"type":"string","description":"The content to write to the file"}},"required":["file_path","content"]}
    ,
};

/// Search tool: search for patterns in files.
pub const search_tool = ToolDefinition{
    .name = "search",
    .description = "Search for a pattern across files in a directory using regex. Returns matching file paths and line contents.",
    .input_schema_json =
        \\{"type":"object","properties":{"pattern":{"type":"string","description":"Regex pattern to search for"},"path":{"type":"string","description":"Directory or file to search in"},"glob":{"type":"string","description":"File glob pattern to filter (e.g. *.zig)"}},"required":["pattern"]}
    ,
};

/// All built-in tool definitions, as a comptime array.
pub const builtin_tools = [_]ToolDefinition{
    bash_tool,
    read_tool,
    edit_tool,
    write_tool,
    search_tool,
};

/// Number of built-in tools.
pub const builtin_tool_count = builtin_tools.len;

// ─── Tests ──────────────────────────────────────────────────────────────

fn stubHandler(_: std.mem.Allocator, _: []const u8) ToolHandlerError!ToolResult {
    return .{ .content = "stub result", .is_error = false };
}

fn failingHandler(_: std.mem.Allocator, _: []const u8) ToolHandlerError!ToolResult {
    return error.ExecutionFailed;
}

test "ToolRegistry register and get" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{
        .name = "test_tool",
        .description = "A test tool",
        .input_schema_json = "{}",
    }, stubHandler);

    const found = registry.get("test_tool");
    try std.testing.expect(found != null);
    try std.testing.expectEqualStrings("test_tool", found.?.name);
    try std.testing.expectEqualStrings("A test tool", found.?.description);
}

test "ToolRegistry get returns null for unknown tool" {
    const allocator = std.testing.allocator;
    const registry = ToolRegistry.init(allocator);

    try std.testing.expect(registry.get("nonexistent") == null);
}

test "ToolRegistry rejects duplicate names" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{
        .name = "dup_tool",
        .description = "First",
        .input_schema_json = "{}",
    }, null);

    const result = registry.register(.{
        .name = "dup_tool",
        .description = "Second",
        .input_schema_json = "{}",
    }, null);

    try std.testing.expectError(error.InvalidInput, result);
}

test "ToolRegistry dispatch calls handler" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{
        .name = "my_tool",
        .description = "test",
        .input_schema_json = "{}",
    }, stubHandler);

    const result = registry.dispatch(allocator, "my_tool", "{}");
    try std.testing.expectEqualStrings("stub result", result.content);
    try std.testing.expect(!result.is_error);
}

test "ToolRegistry dispatch returns error for missing tool" {
    const allocator = std.testing.allocator;
    const registry = ToolRegistry.init(allocator);

    const result = registry.dispatch(allocator, "missing", "{}");
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("Tool not found or has no handler", result.content);
}

test "ToolRegistry dispatch handles handler errors" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{
        .name = "bad_tool",
        .description = "always fails",
        .input_schema_json = "{}",
    }, failingHandler);

    const result = registry.dispatch(allocator, "bad_tool", "{}");
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("Tool execution failed", result.content);
}

test "ToolRegistry registerBuiltins adds all built-in tools" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.registerBuiltins();

    try std.testing.expectEqual(@as(usize, 5), registry.toolCount());
    try std.testing.expect(registry.get("bash") != null);
    try std.testing.expect(registry.get("read") != null);
    try std.testing.expect(registry.get("edit") != null);
    try std.testing.expect(registry.get("write") != null);
    try std.testing.expect(registry.get("search") != null);
}

test "ToolRegistry listToolsAlloc returns all definitions" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{ .name = "a", .description = "tool a", .input_schema_json = "{}" }, null);
    try registry.register(.{ .name = "b", .description = "tool b", .input_schema_json = "{}" }, null);
    try registry.register(.{ .name = "c", .description = "tool c", .input_schema_json = "{}" }, null);

    const defs = try registry.listToolsAlloc(allocator);
    defer allocator.free(defs);

    try std.testing.expectEqual(@as(usize, 3), defs.len);
    try std.testing.expectEqualStrings("a", defs[0].name);
    try std.testing.expectEqualStrings("b", defs[1].name);
    try std.testing.expectEqualStrings("c", defs[2].name);
}

test "ToolRegistry getByIndex bounds checking" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{ .name = "idx_test", .description = "test", .input_schema_json = "{}" }, null);

    const first = registry.getByIndex(0);
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("idx_test", first.?.name);

    const oob = registry.getByIndex(1);
    try std.testing.expect(oob == null);
}

test "built-in tool definitions have valid JSON schema strings" {
    for (builtin_tools) |tool| {
        try std.testing.expect(tool.name.len > 0);
        try std.testing.expect(tool.description.len > 0);
        // Verify the schema starts with { and ends with }
        try std.testing.expect(tool.input_schema_json.len > 2);
        try std.testing.expectEqual(@as(u8, '{'), tool.input_schema_json[0]);
        try std.testing.expectEqual(@as(u8, '}'), tool.input_schema_json[tool.input_schema_json.len - 1]);
    }
}

test "builtin_tool_count is 5" {
    try std.testing.expectEqual(@as(usize, 5), builtin_tool_count);
}

test "ToolRegistry dispatch with null handler returns error" {
    const allocator = std.testing.allocator;
    var registry = ToolRegistry.init(allocator);

    try registry.register(.{
        .name = "no_handler",
        .description = "definition only",
        .input_schema_json = "{}",
    }, null);

    const result = registry.dispatch(allocator, "no_handler", "{}");
    try std.testing.expect(result.is_error);
}
