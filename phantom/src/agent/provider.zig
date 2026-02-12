// Provider — LLM provider abstraction layer.
//
// Defines a vtable-based interface for interacting with large language model
// backends. Any provider (Anthropic, OpenAI, local models) implements the
// same interface so the agent engine can remain backend-agnostic.
//
// Design:
// - Vtable pattern for runtime polymorphism (no comptime generics at boundary)
// - Message types model the full multi-turn conversation protocol
// - ProviderConfig carries connection and model parameters

const std = @import("std");

// ─── Message Types ──────────────────────────────────────────────────────

/// Role of a message participant in the conversation.
pub const Role = enum {
    system,
    user,
    assistant,

    pub fn toString(self: Role) []const u8 {
        return switch (self) {
            .system => "system",
            .user => "user",
            .assistant => "assistant",
        };
    }
};

/// A single content block within a message. Messages can carry text,
/// tool invocations, or tool results depending on the conversation stage.
pub const ContentBlock = union(enum) {
    /// Plain text content.
    text: []const u8,

    /// The model is requesting a tool invocation.
    tool_use: ToolUseBlock,

    /// The result of executing a tool, sent back to the model.
    tool_result: ToolResultBlock,
};

/// Represents a tool_use content block from the model.
pub const ToolUseBlock = struct {
    /// Unique identifier for this tool invocation (used to pair with results).
    id: []const u8,
    /// Name of the tool the model wants to call.
    name: []const u8,
    /// JSON-encoded input arguments for the tool.
    input_json: []const u8,
};

/// Represents the result of a tool execution sent back to the model.
pub const ToolResultBlock = struct {
    /// The tool_use id this result corresponds to.
    tool_use_id: []const u8,
    /// The output content (text or error message).
    content: []const u8,
    /// Whether the tool execution produced an error.
    is_error: bool,
};

/// A message in the conversation history. Each message has a role and one
/// or more content blocks.
pub const Message = struct {
    /// Who produced this message.
    role: Role,
    /// Ordered content blocks within the message.
    content: []const ContentBlock,
    /// Estimated token count for context window management.
    token_count: u32 = 0,

    /// Create a simple text message with a single content block.
    pub fn initText(allocator: std.mem.Allocator, role: Role, text: []const u8) !Message {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .text = text };
        return Message{
            .role = role,
            .content = blocks,
        };
    }

    /// Create a message carrying a tool result.
    pub fn initToolResult(allocator: std.mem.Allocator, tool_use_id: []const u8, content: []const u8, is_error: bool) !Message {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .tool_result = .{
            .tool_use_id = tool_use_id,
            .content = content,
            .is_error = is_error,
        } };
        return Message{
            .role = .user,
            .content = blocks,
        };
    }

    /// Free the content blocks slice (does not free the strings themselves,
    /// as they are typically owned by the conversation or arena allocator).
    pub fn deinit(self: *Message, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
        self.content = &.{};
    }

    /// Return the first text content block, or null if none exists.
    pub fn firstText(self: *const Message) ?[]const u8 {
        for (self.content) |block| {
            switch (block) {
                .text => |t| return t,
                else => {},
            }
        }
        return null;
    }
};

// ─── Provider Configuration ─────────────────────────────────────────────

/// Configuration for connecting to an LLM provider.
pub const ProviderConfig = struct {
    /// API key for authentication. Null means use environment variable.
    api_key: ?[]const u8 = null,
    /// Base URL for the API endpoint.
    api_base: []const u8 = "https://api.anthropic.com",
    /// Model identifier to use for completions.
    model: []const u8 = "claude-sonnet-4-5-20250929",
    /// Maximum tokens to generate in a single response.
    max_tokens: u32 = 8192,
    /// Temperature for sampling (0.0 = deterministic, 1.0 = creative).
    temperature: f32 = 0.0,
    /// Optional system prompt prepended to all conversations.
    system_prompt: ?[]const u8 = null,
    /// Request timeout in milliseconds.
    timeout_ms: u32 = 120_000,

    /// Create a config with sensible defaults for Anthropic.
    pub fn anthropicDefault() ProviderConfig {
        return .{};
    }

    /// Create a config for a custom endpoint (e.g., local proxy).
    pub fn custom(api_base: []const u8, model: []const u8) ProviderConfig {
        return .{
            .api_base = api_base,
            .model = model,
        };
    }
};

// ─── Provider Response ──────────────────────────────────────────────────

/// The result of a non-streaming provider call.
pub const ProviderResponse = struct {
    /// The assistant message returned by the model.
    message: Message,
    /// Tokens consumed by the input (prompt).
    input_tokens: u32,
    /// Tokens generated in the output.
    output_tokens: u32,
    /// Model identifier that actually served the request.
    model: []const u8,
    /// Stop reason: "end_turn", "tool_use", "max_tokens", etc.
    stop_reason: []const u8,
};

/// Information about a model available from the provider.
pub const ModelInfo = struct {
    id: []const u8,
    display_name: []const u8,
    max_tokens: u32,
};

// ─── Provider Errors ────────────────────────────────────────────────────

pub const ProviderError = error{
    /// The API key is missing or invalid.
    AuthenticationFailed,
    /// The request was rejected (bad parameters, content policy, etc.).
    RequestRejected,
    /// Rate limit exceeded; retry after backoff.
    RateLimited,
    /// The provider returned an unexpected response format.
    InvalidResponse,
    /// Network or connection error.
    ConnectionFailed,
    /// Request timed out.
    Timeout,
    /// The model returned an error in its response.
    ModelError,
    /// Generic provider failure.
    ProviderUnavailable,
    /// Out of memory.
    OutOfMemory,
};

// ─── Provider Vtable ────────────────────────────────────────────────────

/// Callback type for streaming: called once per content event.
pub const StreamCallback = *const fn (ctx: ?*anyopaque, event: StreamCallbackEvent) void;

/// Events delivered via the stream callback.
pub const StreamCallbackEvent = union(enum) {
    /// A chunk of text content.
    text_delta: []const u8,
    /// A tool invocation has started.
    tool_use_start: ToolUseBlock,
    /// A chunk of tool input JSON.
    tool_input_delta: []const u8,
    /// The response is complete.
    message_complete: ProviderResponse,
    /// An error occurred during streaming.
    stream_error: []const u8,
};

/// The provider interface. Implementors populate the vtable with their
/// backend-specific logic.
pub const Provider = struct {
    /// Opaque pointer to the concrete provider implementation.
    ptr: *anyopaque,
    /// Virtual function table.
    vtable: *const VTable,

    pub const VTable = struct {
        /// Send a complete message and wait for the full response.
        sendMessage: *const fn (
            ptr: *anyopaque,
            messages: []const Message,
            config: ProviderConfig,
        ) ProviderError!ProviderResponse,

        /// Send a message with streaming response via callback.
        streamMessage: *const fn (
            ptr: *anyopaque,
            messages: []const Message,
            config: ProviderConfig,
            callback: StreamCallback,
            callback_ctx: ?*anyopaque,
        ) ProviderError!void,

        /// List models available from this provider.
        listModels: *const fn (
            ptr: *anyopaque,
            allocator: std.mem.Allocator,
        ) ProviderError![]const ModelInfo,
    };

    /// Send a message and receive the complete response.
    pub fn sendMessage(self: Provider, messages: []const Message, config: ProviderConfig) ProviderError!ProviderResponse {
        return self.vtable.sendMessage(self.ptr, messages, config);
    }

    /// Send a message with streaming response.
    pub fn streamMessage(
        self: Provider,
        messages: []const Message,
        config: ProviderConfig,
        callback: StreamCallback,
        callback_ctx: ?*anyopaque,
    ) ProviderError!void {
        return self.vtable.streamMessage(self.ptr, messages, config, callback, callback_ctx);
    }

    /// List available models.
    pub fn listModels(self: Provider, allocator: std.mem.Allocator) ProviderError![]const ModelInfo {
        return self.vtable.listModels(self.ptr, allocator);
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "Message.initText creates a single text block" {
    const allocator = std.testing.allocator;
    var msg = try Message.initText(allocator, .user, "Hello, world!");
    defer msg.deinit(allocator);

    try std.testing.expectEqual(Role.user, msg.role);
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    switch (msg.content[0]) {
        .text => |t| try std.testing.expectEqualStrings("Hello, world!", t),
        else => return error.TestUnexpectedResult,
    }
}

test "Message.initToolResult creates a tool result block" {
    const allocator = std.testing.allocator;
    var msg = try Message.initToolResult(allocator, "tool_123", "file contents here", false);
    defer msg.deinit(allocator);

    try std.testing.expectEqual(Role.user, msg.role);
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    switch (msg.content[0]) {
        .tool_result => |tr| {
            try std.testing.expectEqualStrings("tool_123", tr.tool_use_id);
            try std.testing.expectEqualStrings("file contents here", tr.content);
            try std.testing.expect(!tr.is_error);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "Message.firstText returns first text block" {
    const allocator = std.testing.allocator;
    var msg = try Message.initText(allocator, .assistant, "response text");
    defer msg.deinit(allocator);

    const text = msg.firstText();
    try std.testing.expect(text != null);
    try std.testing.expectEqualStrings("response text", text.?);
}

test "Message.firstText returns null for tool-only messages" {
    const allocator = std.testing.allocator;
    const blocks = try allocator.alloc(ContentBlock, 1);
    defer allocator.free(blocks);
    blocks[0] = .{ .tool_result = .{
        .tool_use_id = "id_1",
        .content = "result",
        .is_error = false,
    } };
    const msg = Message{ .role = .user, .content = blocks };
    try std.testing.expect(msg.firstText() == null);
}

test "ProviderConfig defaults are sensible" {
    const config = ProviderConfig{};
    try std.testing.expectEqualStrings("https://api.anthropic.com", config.api_base);
    try std.testing.expectEqualStrings("claude-sonnet-4-5-20250929", config.model);
    try std.testing.expectEqual(@as(u32, 8192), config.max_tokens);
    try std.testing.expect(config.api_key == null);
    try std.testing.expect(config.system_prompt == null);
}

test "ProviderConfig.anthropicDefault matches bare init" {
    const default_config = ProviderConfig.anthropicDefault();
    const bare_config = ProviderConfig{};
    try std.testing.expectEqualStrings(default_config.api_base, bare_config.api_base);
    try std.testing.expectEqualStrings(default_config.model, bare_config.model);
    try std.testing.expectEqual(default_config.max_tokens, bare_config.max_tokens);
}

test "ProviderConfig.custom overrides base and model" {
    const config = ProviderConfig.custom("http://localhost:8080", "local-llama");
    try std.testing.expectEqualStrings("http://localhost:8080", config.api_base);
    try std.testing.expectEqualStrings("local-llama", config.model);
    // Other fields keep defaults
    try std.testing.expectEqual(@as(u32, 8192), config.max_tokens);
}

test "Role.toString produces correct strings" {
    try std.testing.expectEqualStrings("system", Role.system.toString());
    try std.testing.expectEqualStrings("user", Role.user.toString());
    try std.testing.expectEqualStrings("assistant", Role.assistant.toString());
}

test "Message.deinit frees content and leaves empty slice" {
    const allocator = std.testing.allocator;
    var msg = try Message.initText(allocator, .user, "test");
    msg.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), msg.content.len);
}
