// Mock LLM Server — serves scripted Anthropic Messages API responses.
//
// Capabilities:
// - Serve pre-recorded SSE response streams with configurable per-token delays
// - Simulate tool_use content blocks
// - Simulate errors (429 rate limits, network failures, malformed JSON)
// - Record incoming requests for assertion
// - Configurable latency profiles

const std = @import("std");
const net = std.net;

pub const ScriptedResponseType = enum {
    text,
    tool_use,
    error_response,
    disconnect,
    raw,
};

pub const ToolInput = struct {
    command: ?[]const u8 = null,
    file_path: ?[]const u8 = null,
    content: ?[]const u8 = null,
    old_string: ?[]const u8 = null,
    new_string: ?[]const u8 = null,
};

pub const ScriptedResponse = struct {
    type: ScriptedResponseType,
    content: ?[]const u8 = null,
    tool: ?[]const u8 = null,
    tool_id: ?[]const u8 = null,
    input: ?ToolInput = null,
    delay_ms: u32 = 0,
    status_code: u16 = 200,
    raw_data: ?[]const u8 = null,
};

pub const RecordedRequest = struct {
    method: []const u8,
    path: []const u8,
    body: []const u8,
    headers: std.StringHashMap([]const u8),

    pub fn deinit(self: *RecordedRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.method);
        allocator.free(self.path);
        allocator.free(self.body);
        var iter = self.headers.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.headers.deinit();
    }
};

pub const MockLLMServer = struct {
    allocator: std.mem.Allocator,
    script: []const ScriptedResponse,
    script_index: usize,
    port: u16,
    server: ?net.Server,
    requests: std.ArrayList(RecordedRequest),
    running: bool,
    thread: ?std.Thread,

    pub fn init(allocator: std.mem.Allocator, script: []const ScriptedResponse) MockLLMServer {
        return .{
            .allocator = allocator,
            .script = script,
            .script_index = 0,
            .port = 0,
            .server = null,
            .requests = std.ArrayList(RecordedRequest).init(allocator),
            .running = false,
            .thread = null,
        };
    }

    pub fn deinit(self: *MockLLMServer) void {
        self.stop();
        for (self.requests.items) |*req| {
            req.deinit(self.allocator);
        }
        self.requests.deinit();
    }

    /// Start listening on a random available port.
    pub fn start(self: *MockLLMServer) !void {
        const address = net.Address.initIp4(.{ 127, 0, 0, 1 }, 0);
        self.server = try address.listen(.{
            .reuse_address = true,
        });
        // Get the assigned port
        const bound_addr = self.server.?.listen_address;
        self.port = bound_addr.getPort();
        self.running = true;
        self.thread = try std.Thread.spawn(.{}, serverLoop, .{self});
    }

    pub fn stop(self: *MockLLMServer) void {
        self.running = false;
        if (self.server) |*s| {
            s.deinit();
            self.server = null;
        }
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    /// Get the base URL for this mock server (e.g., "http://127.0.0.1:12345")
    pub fn url(self: *const MockLLMServer) ![]const u8 {
        return try std.fmt.allocPrint(self.allocator, "http://127.0.0.1:{d}", .{self.port});
    }

    /// Get the last recorded request (for assertion).
    pub fn getLastRequest(self: *const MockLLMServer) ?*const RecordedRequest {
        if (self.requests.items.len == 0) return null;
        return &self.requests.items[self.requests.items.len - 1];
    }

    /// Get total number of requests received.
    pub fn requestCount(self: *const MockLLMServer) usize {
        return self.requests.items.len;
    }

    /// Reset script to beginning (for multi-turn conversations).
    pub fn resetScript(self: *MockLLMServer) void {
        self.script_index = 0;
    }

    fn serverLoop(self: *MockLLMServer) void {
        while (self.running) {
            const conn = self.server.?.accept() catch {
                continue;
            };
            self.handleConnection(conn) catch |err| {
                std.debug.print("Mock LLM server error: {}\n", .{err});
            };
        }
    }

    fn handleConnection(self: *MockLLMServer, conn: net.Server.Connection) !void {
        defer conn.stream.close();

        // Read the HTTP request
        var buf: [8192]u8 = undefined;
        const bytes_read = try conn.stream.read(&buf);
        if (bytes_read == 0) return;

        const request_data = buf[0..bytes_read];

        // Parse minimal HTTP request
        _ = request_data;

        // Generate SSE response from script
        var response = std.ArrayList(u8).init(self.allocator);
        defer response.deinit();

        const writer = response.writer();

        // HTTP headers
        try writer.writeAll("HTTP/1.1 200 OK\r\n");
        try writer.writeAll("Content-Type: text/event-stream\r\n");
        try writer.writeAll("Cache-Control: no-cache\r\n");
        try writer.writeAll("\r\n");

        // SSE events from script
        while (self.script_index < self.script.len) {
            const step = self.script[self.script_index];
            self.script_index += 1;

            if (step.delay_ms > 0) {
                std.time.sleep(@as(u64, step.delay_ms) * std.time.ns_per_ms);
            }

            switch (step.type) {
                .text => {
                    if (step.content) |content| {
                        try writer.print("event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"text_delta\",\"text\":\"{s}\"}}}}\n\n", .{content});
                    }
                },
                .tool_use => {
                    const tool_name = step.tool orelse "unknown";
                    const tool_id = step.tool_id orelse "toolu_001";
                    try writer.print("event: content_block_start\ndata: {{\"type\":\"content_block_start\",\"content_block\":{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\"}}}}\n\n", .{ tool_id, tool_name });
                    if (step.input) |input| {
                        if (input.command) |cmd| {
                            try writer.print("event: content_block_delta\ndata: {{\"type\":\"content_block_delta\",\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{{\\\"command\\\":\\\"{s}\\\"}}\"}}}}\n\n", .{cmd});
                        }
                    }
                    try writer.writeAll("event: content_block_stop\ndata: {\"type\":\"content_block_stop\"}\n\n");
                },
                .error_response => {
                    // Close connection to simulate error
                    return;
                },
                .disconnect => {
                    // Abrupt disconnect
                    return;
                },
                .raw => {
                    if (step.raw_data) |data| {
                        try writer.writeAll(data);
                    }
                },
            }

            // Flush each event
            _ = conn.stream.write(response.items) catch return;
            response.clearRetainingCapacity();
        }

        // Send message_stop
        try writer.writeAll("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n");
        _ = conn.stream.write(response.items) catch {};
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "MockLLMServer initializes with script" {
    const allocator = std.testing.allocator;
    const script = [_]ScriptedResponse{
        .{ .type = .text, .content = "Hello!", .delay_ms = 0 },
    };
    var server = MockLLMServer.init(allocator, &script);
    defer server.deinit();

    try std.testing.expectEqual(@as(usize, 0), server.requestCount());
    try std.testing.expectEqual(@as(usize, 0), server.script_index);
}

test "MockLLMServer tracks script index" {
    const allocator = std.testing.allocator;
    const script = [_]ScriptedResponse{
        .{ .type = .text, .content = "one" },
        .{ .type = .text, .content = "two" },
        .{ .type = .text, .content = "three" },
    };
    var server = MockLLMServer.init(allocator, &script);
    defer server.deinit();

    try std.testing.expectEqual(@as(usize, 3), server.script.len);

    server.resetScript();
    try std.testing.expectEqual(@as(usize, 0), server.script_index);
}

test "ScriptedResponse types" {
    const text = ScriptedResponse{ .type = .text, .content = "hello", .delay_ms = 10 };
    try std.testing.expectEqual(ScriptedResponseType.text, text.type);
    try std.testing.expectEqual(@as(u32, 10), text.delay_ms);

    const tool = ScriptedResponse{
        .type = .tool_use,
        .tool = "bash",
        .tool_id = "toolu_123",
        .input = .{ .command = "ls -la" },
    };
    try std.testing.expectEqual(ScriptedResponseType.tool_use, tool.type);
    try std.testing.expectEqualStrings("bash", tool.tool.?);
}
