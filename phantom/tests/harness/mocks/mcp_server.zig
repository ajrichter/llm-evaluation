// Mock MCP Server — minimal Model Context Protocol server for testing.
//
// Capabilities:
// - Register tools with JSON schemas
// - Respond to tool calls with scripted results
// - Simulate protocol errors and disconnections
// - Verify client protocol compliance

const std = @import("std");

pub const McpTool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8, // JSON schema as string
};

pub const McpToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const MockMcpServer = struct {
    allocator: std.mem.Allocator,
    tools: std.ArrayList(McpTool),
    scripted_results: std.StringHashMap(McpToolResult),
    call_log: std.ArrayList(McpCall),
    simulate_disconnect: bool,

    pub const McpCall = struct {
        tool_name: []const u8,
        arguments: []const u8,
        timestamp_ns: i128,
    };

    pub fn init(allocator: std.mem.Allocator) MockMcpServer {
        return .{
            .allocator = allocator,
            .tools = std.ArrayList(McpTool).init(allocator),
            .scripted_results = std.StringHashMap(McpToolResult).init(allocator),
            .call_log = std.ArrayList(McpCall).init(allocator),
            .simulate_disconnect = false,
        };
    }

    pub fn deinit(self: *MockMcpServer) void {
        self.tools.deinit();
        self.scripted_results.deinit();
        for (self.call_log.items) |*call| {
            self.allocator.free(call.tool_name);
            self.allocator.free(call.arguments);
        }
        self.call_log.deinit();
    }

    /// Register a tool that the mock server exposes to clients.
    pub fn registerTool(self: *MockMcpServer, tool: McpTool) !void {
        try self.tools.append(tool);
    }

    /// Set the scripted result for a tool call.
    pub fn setToolResult(self: *MockMcpServer, tool_name: []const u8, result: McpToolResult) !void {
        try self.scripted_results.put(tool_name, result);
    }

    /// Simulate a tool call from a client.
    pub fn handleToolCall(self: *MockMcpServer, tool_name: []const u8, arguments: []const u8) !McpToolResult {
        if (self.simulate_disconnect) return error.ConnectionReset;

        // Record the call
        const log_name = try self.allocator.dupe(u8, tool_name);
        const log_args = try self.allocator.dupe(u8, arguments);
        try self.call_log.append(.{
            .tool_name = log_name,
            .arguments = log_args,
            .timestamp_ns = std.time.nanoTimestamp(),
        });

        // Return scripted result or default
        if (self.scripted_results.get(tool_name)) |result| {
            return result;
        }

        return .{ .content = "Mock result for " ++ tool_name, .is_error = false };
    }

    /// List available tools (implements MCP tools/list).
    pub fn listTools(self: *const MockMcpServer) []const McpTool {
        return self.tools.items;
    }

    /// Get number of tool calls received.
    pub fn callCount(self: *const MockMcpServer) usize {
        return self.call_log.items.len;
    }

    /// Get the last tool call.
    pub fn lastCall(self: *const MockMcpServer) ?*const McpCall {
        if (self.call_log.items.len == 0) return null;
        return &self.call_log.items[self.call_log.items.len - 1];
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "MockMcpServer registers and lists tools" {
    const allocator = std.testing.allocator;
    var server = MockMcpServer.init(allocator);
    defer server.deinit();

    try server.registerTool(.{
        .name = "search",
        .description = "Search the codebase",
        .input_schema = "{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\"}}}",
    });

    const tools = server.listTools();
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("search", tools[0].name);
}

test "MockMcpServer handles tool calls" {
    const allocator = std.testing.allocator;
    var server = MockMcpServer.init(allocator);
    defer server.deinit();

    try server.setToolResult("search", .{ .content = "Found 3 results" });

    const result = try server.handleToolCall("search", "{\"query\":\"foo\"}");
    try std.testing.expectEqualStrings("Found 3 results", result.content);
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqual(@as(usize, 1), server.callCount());
}

test "MockMcpServer simulates disconnect" {
    const allocator = std.testing.allocator;
    var server = MockMcpServer.init(allocator);
    defer server.deinit();

    server.simulate_disconnect = true;
    const result = server.handleToolCall("any", "{}");
    try std.testing.expectError(error.ConnectionReset, result);
}
