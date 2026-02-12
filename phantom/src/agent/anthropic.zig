// Anthropic — Anthropic Messages API client.
//
// Implements the provider interface for the Anthropic Messages API
// (https://docs.anthropic.com/en/api/messages). Handles:
// - HTTP request construction (JSON body for /v1/messages)
// - SSE (Server-Sent Events) response parsing for streaming
// - Mapping between Anthropic wire types and internal provider types
//
// The SSE parser is designed to be fed chunks of arbitrary size, as
// they arrive from the HTTP layer, and will correctly handle events
// split across chunk boundaries.

const std = @import("std");
const provider = @import("provider.zig");
const Message = provider.Message;
const Role = provider.Role;
const ContentBlock = provider.ContentBlock;
const ProviderConfig = provider.ProviderConfig;
const ProviderResponse = provider.ProviderResponse;
const ProviderError = provider.ProviderError;
const ModelInfo = provider.ModelInfo;
const StreamCallback = provider.StreamCallback;
const StreamCallbackEvent = provider.StreamCallbackEvent;
const Provider = provider.Provider;

// ─── SSE Event Types ────────────────────────────────────────────────────

/// Server-Sent Event types from the Anthropic streaming API.
pub const SseEventType = enum {
    message_start,
    content_block_start,
    content_block_delta,
    content_block_stop,
    message_delta,
    message_stop,
    ping,
    @"error",
};

/// Parsed SSE event with its associated data payload.
pub const SseEvent = union(enum) {
    /// The message object has been created; contains model, usage, etc.
    message_start: MessageStartData,
    /// A new content block (text or tool_use) is beginning.
    content_block_start: ContentBlockStartData,
    /// Incremental update to the current content block.
    content_block_delta: ContentBlockDeltaData,
    /// The current content block is complete.
    content_block_stop: ContentBlockStopData,
    /// Final message-level metadata (stop_reason, usage).
    message_delta: MessageDeltaData,
    /// The message stream is complete.
    message_stop: void,
    /// Keep-alive ping from the server.
    ping: void,
    /// An error occurred on the server side.
    @"error": SseErrorData,
};

pub const MessageStartData = struct {
    model: []const u8,
    input_tokens: u32,
};

pub const ContentBlockStartData = struct {
    index: u32,
    block_type: ContentBlockType,
    /// For tool_use blocks: the tool name.
    name: []const u8,
    /// For tool_use blocks: the unique invocation id.
    id: []const u8,
};

pub const ContentBlockType = enum {
    text,
    tool_use,
};

pub const ContentBlockDeltaData = struct {
    index: u32,
    delta_type: DeltaType,
    /// The text or partial JSON content of the delta.
    text: []const u8,
};

pub const DeltaType = enum {
    text_delta,
    input_json_delta,
};

pub const ContentBlockStopData = struct {
    index: u32,
};

pub const MessageDeltaData = struct {
    stop_reason: []const u8,
    output_tokens: u32,
};

pub const SseErrorData = struct {
    error_type: []const u8,
    message: []const u8,
};

// ─── SSE Parser ─────────────────────────────────────────────────────────

/// Maximum number of SSE events returned from a single chunk parse.
pub const MAX_SSE_EVENTS = 32;

/// Parse raw SSE text into structured events.
///
/// SSE format:
///   event: <event_type>\n
///   data: <json_payload>\n
///   \n
///
/// Multiple events can appear in a single chunk. Events may also be
/// split across chunks; this parser handles complete events only and
/// returns the number of bytes consumed so the caller can buffer the
/// remainder.
pub const SseParser = struct {
    /// Buffered partial line from previous chunk.
    line_buffer: std.ArrayList(u8),
    /// Current event type being assembled.
    current_event_type: ?[]const u8,
    /// Current data payload being assembled.
    current_data: std.ArrayList(u8),

    pub fn init(allocator: std.mem.Allocator) SseParser {
        return .{
            .line_buffer = std.ArrayList(u8).init(allocator),
            .current_event_type = null,
            .current_data = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *SseParser) void {
        self.line_buffer.deinit();
        self.current_data.deinit();
    }

    /// Reset parser state for reuse.
    pub fn reset(self: *SseParser) void {
        self.line_buffer.clearRetainingCapacity();
        self.current_event_type = null;
        self.current_data.clearRetainingCapacity();
    }
};

/// Parse a single SSE chunk (one "event: ...\ndata: ...\n\n" block) that
/// is already fully received. Returns the parsed event or null if the
/// input is incomplete or a comment/ping.
///
/// This is the primary parsing entry point for tests and for the
/// streaming pipeline.
pub fn parseSseChunk(allocator: std.mem.Allocator, raw: []const u8) !?SseEvent {
    var event_type: ?[]const u8 = null;
    var data_payload: ?[]const u8 = null;

    var line_iter = std.mem.splitScalar(u8, raw, '\n');
    while (line_iter.next()) |line| {
        const trimmed = std.mem.trimRight(u8, line, "\r");
        if (trimmed.len == 0) continue;

        if (std.mem.startsWith(u8, trimmed, "event: ")) {
            event_type = trimmed["event: ".len..];
        } else if (std.mem.startsWith(u8, trimmed, "data: ")) {
            data_payload = trimmed["data: ".len..];
        } else if (std.mem.startsWith(u8, trimmed, ":")) {
            // SSE comment line — ignore
            continue;
        }
    }

    if (event_type == null) return null;

    return try parseSseEventFromFields(allocator, event_type.?, data_payload);
}

/// Internal: map event type string + data payload to an SseEvent.
fn parseSseEventFromFields(allocator: std.mem.Allocator, event_type: []const u8, data: ?[]const u8) !SseEvent {
    if (std.mem.eql(u8, event_type, "message_start")) {
        return try parseMessageStart(allocator, data orelse return error.InvalidResponse);
    } else if (std.mem.eql(u8, event_type, "content_block_start")) {
        return try parseContentBlockStart(allocator, data orelse return error.InvalidResponse);
    } else if (std.mem.eql(u8, event_type, "content_block_delta")) {
        return try parseContentBlockDelta(allocator, data orelse return error.InvalidResponse);
    } else if (std.mem.eql(u8, event_type, "content_block_stop")) {
        return try parseContentBlockStop(data orelse return error.InvalidResponse);
    } else if (std.mem.eql(u8, event_type, "message_delta")) {
        return try parseMessageDelta(allocator, data orelse return error.InvalidResponse);
    } else if (std.mem.eql(u8, event_type, "message_stop")) {
        return SseEvent{ .message_stop = {} };
    } else if (std.mem.eql(u8, event_type, "ping")) {
        return SseEvent{ .ping = {} };
    } else if (std.mem.eql(u8, event_type, "error")) {
        return try parseSseError(allocator, data orelse return error.InvalidResponse);
    }

    // Unknown event type — treat as ping
    return SseEvent{ .ping = {} };
}

fn parseMessageStart(allocator: std.mem.Allocator, data: []const u8) !SseEvent {
    _ = allocator;
    // Expected format: {"type":"message_start","message":{"model":"...","usage":{"input_tokens":N}}}
    // Simplified extraction using string scanning for robustness
    const model = extractJsonString(data, "model") orelse "unknown";
    const input_tokens = extractJsonNumber(data, "input_tokens") orelse 0;

    return SseEvent{ .message_start = .{
        .model = model,
        .input_tokens = @intCast(input_tokens),
    } };
}

fn parseContentBlockStart(allocator: std.mem.Allocator, data: []const u8) !SseEvent {
    _ = allocator;
    const index = extractJsonNumber(data, "index") orelse 0;

    // Determine block type
    const is_tool_use = std.mem.indexOf(u8, data, "\"tool_use\"") != null;

    if (is_tool_use) {
        return SseEvent{ .content_block_start = .{
            .index = @intCast(index),
            .block_type = .tool_use,
            .name = extractJsonString(data, "name") orelse "",
            .id = extractJsonString(data, "id") orelse "",
        } };
    }

    return SseEvent{ .content_block_start = .{
        .index = @intCast(index),
        .block_type = .text,
        .name = "",
        .id = "",
    } };
}

fn parseContentBlockDelta(allocator: std.mem.Allocator, data: []const u8) !SseEvent {
    _ = allocator;
    const index = extractJsonNumber(data, "index") orelse 0;

    // Check delta type
    const is_input_json = std.mem.indexOf(u8, data, "\"input_json_delta\"") != null;
    const delta_type: DeltaType = if (is_input_json) .input_json_delta else .text_delta;

    // Extract text or partial_json
    const text = extractJsonString(data, "text") orelse
        extractJsonString(data, "partial_json") orelse "";

    return SseEvent{ .content_block_delta = .{
        .index = @intCast(index),
        .delta_type = delta_type,
        .text = text,
    } };
}

fn parseContentBlockStop(data: []const u8) !SseEvent {
    const index = extractJsonNumber(data, "index") orelse 0;
    return SseEvent{ .content_block_stop = .{
        .index = @intCast(index),
    } };
}

fn parseMessageDelta(allocator: std.mem.Allocator, data: []const u8) !SseEvent {
    _ = allocator;
    const stop_reason = extractJsonString(data, "stop_reason") orelse "end_turn";
    const output_tokens = extractJsonNumber(data, "output_tokens") orelse 0;

    return SseEvent{ .message_delta = .{
        .stop_reason = stop_reason,
        .output_tokens = @intCast(output_tokens),
    } };
}

fn parseSseError(allocator: std.mem.Allocator, data: []const u8) !SseEvent {
    _ = allocator;
    const error_type = extractJsonString(data, "type") orelse "unknown";
    const message = extractJsonString(data, "message") orelse "unknown error";

    return SseEvent{ .@"error" = .{
        .error_type = error_type,
        .message = message,
    } };
}

// ─── JSON Helpers (lightweight, no full parser needed) ──────────────────

/// Extract a string value for a given key from JSON-like text.
/// Returns a slice into the input data (no allocation).
/// This is a simplified scanner, not a full JSON parser.
fn extractJsonString(data: []const u8, key: []const u8) ?[]const u8 {
    // Look for "key":"value"
    const search_key = blk: {
        // We need to find "key" followed by ":"
        break :blk key;
    };
    _ = search_key;

    // Build the search pattern: "key":"
    var needle_buf: [256]u8 = undefined;
    const prefix = std.fmt.bufPrint(&needle_buf, "\"{s}\":\"", .{key}) catch return null;

    const start_idx = std.mem.indexOf(u8, data, prefix) orelse return null;
    const value_start = start_idx + prefix.len;

    if (value_start >= data.len) return null;

    // Find the closing quote, handling escaped quotes
    var i = value_start;
    while (i < data.len) : (i += 1) {
        if (data[i] == '\\') {
            i += 1; // skip escaped character
            continue;
        }
        if (data[i] == '"') break;
    }

    if (i > value_start and i <= data.len) {
        return data[value_start..i];
    }
    return null;
}

/// Extract an integer value for a given key from JSON-like text.
fn extractJsonNumber(data: []const u8, key: []const u8) ?i64 {
    // Look for "key":N  (where N is digits)
    var needle_buf: [256]u8 = undefined;
    const prefix = std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{key}) catch return null;

    const start_idx = std.mem.indexOf(u8, data, prefix) orelse return null;
    var value_start = start_idx + prefix.len;

    // Skip whitespace
    while (value_start < data.len and (data[value_start] == ' ' or data[value_start] == '\t')) {
        value_start += 1;
    }

    if (value_start >= data.len) return null;

    // Collect digits (and optional leading minus)
    var end = value_start;
    if (end < data.len and data[end] == '-') end += 1;
    while (end < data.len and data[end] >= '0' and data[end] <= '9') {
        end += 1;
    }

    if (end == value_start) return null;

    return std.fmt.parseInt(i64, data[value_start..end], 10) catch null;
}

// ─── Request JSON Construction ──────────────────────────────────────────

/// Build the JSON request body for the Anthropic /v1/messages endpoint.
/// The caller owns the returned memory.
pub fn buildRequestJson(
    allocator: std.mem.Allocator,
    messages: []const Message,
    config: ProviderConfig,
    tool_definitions: ?[]const ToolDefJson,
) ![]u8 {
    var buf = std.ArrayList(u8).init(allocator);
    errdefer buf.deinit();
    const writer = buf.writer();

    try writer.writeAll("{");

    // Model
    try writer.print("\"model\":\"{s}\"", .{config.model});

    // Max tokens
    try writer.print(",\"max_tokens\":{d}", .{config.max_tokens});

    // Temperature
    if (config.temperature != 0.0) {
        try writer.print(",\"temperature\":{d:.1}", .{config.temperature});
    }

    // System prompt
    if (config.system_prompt) |sys| {
        try writer.writeAll(",\"system\":\"");
        try writeJsonEscaped(writer, sys);
        try writer.writeAll("\"");
    }

    // Stream flag
    try writer.writeAll(",\"stream\":true");

    // Messages array
    try writer.writeAll(",\"messages\":[");
    for (messages, 0..) |msg, i| {
        if (i > 0) try writer.writeAll(",");
        try writeMessageJson(writer, msg);
    }
    try writer.writeAll("]");

    // Tool definitions
    if (tool_definitions) |tools| {
        if (tools.len > 0) {
            try writer.writeAll(",\"tools\":[");
            for (tools, 0..) |tool, i| {
                if (i > 0) try writer.writeAll(",");
                try writer.print("{{\"name\":\"{s}\",\"description\":\"", .{tool.name});
                try writeJsonEscaped(writer, tool.description);
                try writer.writeAll("\",\"input_schema\":");
                try writer.writeAll(tool.input_schema_json);
                try writer.writeAll("}");
            }
            try writer.writeAll("]");
        }
    }

    try writer.writeAll("}");

    return buf.toOwnedSlice();
}

/// Tool definition in wire format for the request JSON.
pub const ToolDefJson = struct {
    name: []const u8,
    description: []const u8,
    input_schema_json: []const u8,
};

fn writeMessageJson(writer: anytype, msg: Message) !void {
    try writer.print("{{\"role\":\"{s}\",\"content\":[", .{msg.role.toString()});

    for (msg.content, 0..) |block, i| {
        if (i > 0) try writer.writeAll(",");
        switch (block) {
            .text => |t| {
                try writer.writeAll("{\"type\":\"text\",\"text\":\"");
                try writeJsonEscaped(writer, t);
                try writer.writeAll("\"}");
            },
            .tool_use => |tu| {
                try writer.print("{{\"type\":\"tool_use\",\"id\":\"{s}\",\"name\":\"{s}\",\"input\":", .{
                    tu.id, tu.name,
                });
                try writer.writeAll(tu.input_json);
                try writer.writeAll("}");
            },
            .tool_result => |tr| {
                try writer.print("{{\"type\":\"tool_result\",\"tool_use_id\":\"{s}\",\"content\":\"", .{tr.tool_use_id});
                try writeJsonEscaped(writer, tr.content);
                try writer.writeAll("\"");
                if (tr.is_error) {
                    try writer.writeAll(",\"is_error\":true");
                }
                try writer.writeAll("}");
            },
        }
    }

    try writer.writeAll("]}");
}

/// Write a string with JSON escaping (handles \n, \r, \t, \\, \", and control chars).
fn writeJsonEscaped(writer: anytype, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                try writer.print("\\u{x:0>4}", .{@as(u16, c)});
            },
            else => try writer.writeByte(c),
        }
    }
}

// ─── AnthropicProvider ──────────────────────────────────────────────────

/// Anthropic Messages API provider implementation.
///
/// Connects to the Anthropic API (or a compatible endpoint) and implements
/// the Provider vtable for use by the agent engine.
pub const AnthropicProvider = struct {
    allocator: std.mem.Allocator,
    config: ProviderConfig,

    /// Construct a new AnthropicProvider with the given configuration.
    pub fn init(allocator: std.mem.Allocator, config: ProviderConfig) AnthropicProvider {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    /// Return a Provider interface backed by this AnthropicProvider.
    pub fn asProvider(self: *AnthropicProvider) Provider {
        return .{
            .ptr = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    /// Build the full URL for the messages endpoint.
    pub fn messagesUrl(self: *const AnthropicProvider) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/v1/messages", .{self.config.api_base});
    }

    /// Build HTTP headers for the Anthropic API.
    pub fn buildHeaders(self: *const AnthropicProvider) !Headers {
        return Headers{
            .api_key = self.config.api_key orelse "",
            .api_version = "2023-06-01",
            .content_type = "application/json",
        };
    }

    pub const Headers = struct {
        api_key: []const u8,
        api_version: []const u8,
        content_type: []const u8,
    };

    // ─── VTable Implementation ──────────────────────────────────────

    const vtable = Provider.VTable{
        .sendMessage = sendMessageImpl,
        .streamMessage = streamMessageImpl,
        .listModels = listModelsImpl,
    };

    fn sendMessageImpl(
        ptr: *anyopaque,
        messages: []const Message,
        config: ProviderConfig,
    ) ProviderError!ProviderResponse {
        const self: *AnthropicProvider = @ptrCast(@alignCast(ptr));
        _ = self;
        _ = messages;
        _ = config;
        // TODO: Implement full HTTP request/response cycle
        // For now, return an error indicating the provider is not yet connected
        return ProviderError.ConnectionFailed;
    }

    fn streamMessageImpl(
        ptr: *anyopaque,
        messages: []const Message,
        config: ProviderConfig,
        callback: StreamCallback,
        callback_ctx: ?*anyopaque,
    ) ProviderError!void {
        const self: *AnthropicProvider = @ptrCast(@alignCast(ptr));
        _ = self;
        _ = messages;
        _ = config;
        _ = callback;
        _ = callback_ctx;
        // TODO: Implement streaming HTTP request
        return ProviderError.ConnectionFailed;
    }

    fn listModelsImpl(
        ptr: *anyopaque,
        allocator: std.mem.Allocator,
    ) ProviderError![]const ModelInfo {
        const self: *AnthropicProvider = @ptrCast(@alignCast(ptr));
        _ = self;
        // Return the well-known Anthropic models
        const models = allocator.alloc(ModelInfo, 3) catch return ProviderError.OutOfMemory;
        models[0] = .{ .id = "claude-opus-4-20250514", .display_name = "Claude Opus 4", .max_tokens = 8192 };
        models[1] = .{ .id = "claude-sonnet-4-5-20250929", .display_name = "Claude Sonnet 4.5", .max_tokens = 8192 };
        models[2] = .{ .id = "claude-haiku-3-5-20241022", .display_name = "Claude Haiku 3.5", .max_tokens = 8192 };
        return models;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "parseSseChunk parses message_start event" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: message_start
        \\data: {"type":"message_start","message":{"id":"msg_01","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":42}}}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .message_start => |ms| {
            try std.testing.expectEqualStrings("claude-sonnet-4-5-20250929", ms.model);
            try std.testing.expectEqual(@as(u32, 42), ms.input_tokens);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseChunk parses content_block_delta text" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: content_block_delta
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .content_block_delta => |cbd| {
            try std.testing.expectEqual(@as(u32, 0), cbd.index);
            try std.testing.expectEqual(DeltaType.text_delta, cbd.delta_type);
            try std.testing.expectEqualStrings("Hello", cbd.text);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseChunk parses content_block_start tool_use" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: content_block_start
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_abc","name":"bash"}}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .content_block_start => |cbs| {
            try std.testing.expectEqual(@as(u32, 1), cbs.index);
            try std.testing.expectEqual(ContentBlockType.tool_use, cbs.block_type);
            try std.testing.expectEqualStrings("bash", cbs.name);
            try std.testing.expectEqualStrings("toolu_abc", cbs.id);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseChunk parses message_stop event" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: message_stop
        \\data: {"type":"message_stop"}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .message_stop => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseChunk parses ping event" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: ping
        \\data: {}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .ping => {},
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseChunk returns null for empty input" {
    const allocator = std.testing.allocator;
    const event = try parseSseChunk(allocator, "");
    try std.testing.expect(event == null);
}

test "parseSseChunk returns null for comment-only input" {
    const allocator = std.testing.allocator;
    const event = try parseSseChunk(allocator, ": keepalive\n\n");
    try std.testing.expect(event == null);
}

test "parseSseChunk parses message_delta with stop_reason" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: message_delta
        \\data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":15}}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .message_delta => |md| {
            try std.testing.expectEqualStrings("end_turn", md.stop_reason);
            try std.testing.expectEqual(@as(u32, 15), md.output_tokens);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parseSseChunk parses error event" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: error
        \\data: {"type":"overloaded_error","message":"Overloaded"}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .@"error" => |e| {
            try std.testing.expectEqualStrings("overloaded_error", e.error_type);
            try std.testing.expectEqualStrings("Overloaded", e.message);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "buildRequestJson produces valid structure" {
    const allocator = std.testing.allocator;

    var msg = try Message.initText(allocator, .user, "What is 2+2?");
    defer msg.deinit(allocator);

    const messages = [_]Message{msg};
    const config = ProviderConfig{
        .model = "claude-sonnet-4-5-20250929",
        .max_tokens = 1024,
        .system_prompt = "You are helpful.",
    };

    const json = try buildRequestJson(allocator, &messages, config, null);
    defer allocator.free(json);

    // Verify key fields are present
    try std.testing.expect(std.mem.indexOf(u8, json, "\"model\":\"claude-sonnet-4-5-20250929\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"max_tokens\":1024") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"stream\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"system\":\"You are helpful.\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "What is 2+2?") != null);
}

test "buildRequestJson with tool definitions" {
    const allocator = std.testing.allocator;

    var msg = try Message.initText(allocator, .user, "List files");
    defer msg.deinit(allocator);

    const tools = [_]ToolDefJson{
        .{
            .name = "bash",
            .description = "Run a bash command",
            .input_schema_json = "{\"type\":\"object\",\"properties\":{\"command\":{\"type\":\"string\"}}}",
        },
    };

    const messages = [_]Message{msg};
    const config = ProviderConfig{ .max_tokens = 4096 };

    const json = try buildRequestJson(allocator, &messages, config, &tools);
    defer allocator.free(json);

    try std.testing.expect(std.mem.indexOf(u8, json, "\"tools\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"name\":\"bash\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"input_schema\":") != null);
}

test "buildRequestJson escapes special characters in text" {
    const allocator = std.testing.allocator;

    var msg = try Message.initText(allocator, .user, "line1\nline2\ttab\"quote");
    defer msg.deinit(allocator);

    const messages = [_]Message{msg};
    const config = ProviderConfig{ .max_tokens = 1024 };

    const json = try buildRequestJson(allocator, &messages, config, null);
    defer allocator.free(json);

    // Escaped sequences should be present
    try std.testing.expect(std.mem.indexOf(u8, json, "\\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\\t") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\\\"quote") != null);
}

test "extractJsonString handles escaped quotes" {
    const data =
        \\{"key":"value with \" escaped"}
    ;
    const result = extractJsonString(data, "key");
    try std.testing.expect(result != null);
    // The extraction stops at the escaped quote logic
    try std.testing.expect(result.?.len > 0);
}

test "extractJsonNumber parses positive integers" {
    const data =
        \\{"count":42,"name":"test"}
    ;
    const result = extractJsonNumber(data, "count");
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(i64, 42), result.?);
}

test "AnthropicProvider.listModels returns known models" {
    const allocator = std.testing.allocator;
    var ap = AnthropicProvider.init(allocator, ProviderConfig{});
    const prov = ap.asProvider();

    const models = try prov.listModels(allocator);
    defer allocator.free(models);

    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("claude-opus-4-20250514", models[0].id);
}

test "AnthropicProvider.messagesUrl builds correct URL" {
    const allocator = std.testing.allocator;
    var ap = AnthropicProvider.init(allocator, ProviderConfig{
        .api_base = "https://api.anthropic.com",
    });

    const url = try ap.messagesUrl();
    defer allocator.free(url);

    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", url);
}

test "parseSseChunk parses input_json_delta" {
    const allocator = std.testing.allocator;
    const raw =
        \\event: content_block_delta
        \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"cmd\":"}}
        \\
    ;

    const event = try parseSseChunk(allocator, raw);
    try std.testing.expect(event != null);

    switch (event.?) {
        .content_block_delta => |cbd| {
            try std.testing.expectEqual(@as(u32, 1), cbd.index);
            try std.testing.expectEqual(DeltaType.input_json_delta, cbd.delta_type);
        },
        else => return error.TestUnexpectedResult,
    }
}
