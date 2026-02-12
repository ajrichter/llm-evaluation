// Engine — Core agent loop.
//
// The Engine is the central coordinator that ties together all agent
// subsystems: provider, tools, permissions, conversation, and context.
// It implements the agentic loop:
//
// 1. User sends input
// 2. Engine assembles context (system prompt + conversation history)
// 3. Engine calls the LLM provider (streaming)
// 4. As the response streams in, text is forwarded to the UI
// 5. When the model requests a tool, the engine:
//    a. Checks permissions
//    b. Dispatches the tool
//    c. Sends the result back to the model
//    d. Continues the loop (goto step 3)
// 6. When the model finishes (stop_reason = end_turn), the loop ends
//
// The engine tracks its own state machine for UI display and error
// recovery.

const std = @import("std");
const provider_mod = @import("provider.zig");
const tools_mod = @import("tools.zig");
const permissions_mod = @import("permissions.zig");
const conversation_mod = @import("conversation.zig");
const context_mod = @import("context.zig");
const streaming_mod = @import("streaming.zig");

const Provider = provider_mod.Provider;
const ProviderConfig = provider_mod.ProviderConfig;
const ProviderError = provider_mod.ProviderError;
const ToolRegistry = tools_mod.ToolRegistry;
const PermissionEngine = permissions_mod.PermissionEngine;
const Permission = permissions_mod.Permission;
const ConversationManager = conversation_mod.ConversationManager;
const ContextAssembler = context_mod.ContextAssembler;
const StreamPipeline = streaming_mod.StreamPipeline;
const StreamEvent = streaming_mod.StreamEvent;

// ─── Agent State Machine ────────────────────────────────────────────────

/// The current state of the agent engine, exposed for UI rendering
/// and user feedback.
pub const AgentState = enum {
    /// The agent is waiting for user input.
    idle,
    /// The agent is waiting for the LLM to respond (thinking).
    thinking,
    /// The agent is executing a tool.
    tool_executing,
    /// The agent is receiving streaming tokens from the LLM.
    streaming,
    /// The agent encountered an error and is in a recovery state.
    @"error",

    pub fn toString(self: AgentState) []const u8 {
        return switch (self) {
            .idle => "idle",
            .thinking => "thinking",
            .tool_executing => "executing tool",
            .streaming => "streaming",
            .@"error" => "error",
        };
    }

    /// Whether the agent is actively processing (not idle or error).
    pub fn isActive(self: AgentState) bool {
        return switch (self) {
            .thinking, .tool_executing, .streaming => true,
            .idle, .@"error" => false,
        };
    }
};

/// Events emitted by the engine for the UI layer to consume.
pub const EngineEvent = union(enum) {
    /// The agent state changed.
    state_changed: AgentState,
    /// A chunk of assistant text was received.
    text_delta: []const u8,
    /// A tool is about to be executed.
    tool_start: ToolStartInfo,
    /// A tool has finished executing.
    tool_end: ToolEndInfo,
    /// The agent turn is complete.
    turn_complete: TurnCompleteInfo,
    /// An error occurred.
    engine_error: []const u8,
    /// Permission check is needed — the UI should prompt the user.
    permission_needed: PermissionNeededInfo,
};

pub const ToolStartInfo = struct {
    tool_name: []const u8,
    tool_id: []const u8,
    input_json: []const u8,
};

pub const ToolEndInfo = struct {
    tool_name: []const u8,
    tool_id: []const u8,
    result_content: []const u8,
    is_error: bool,
};

pub const TurnCompleteInfo = struct {
    input_tokens: u32,
    output_tokens: u32,
    tool_calls_made: u32,
};

pub const PermissionNeededInfo = struct {
    tool_name: []const u8,
    tool_id: []const u8,
    input_json: []const u8,
};

/// Callback for engine events.
pub const EngineEventCallback = *const fn (ctx: ?*anyopaque, event: EngineEvent) void;

// ─── Engine ─────────────────────────────────────────────────────────────

/// The core agent engine that orchestrates the agentic coding loop.
pub const Engine = struct {
    /// Memory allocator for the engine's internal operations.
    allocator: std.mem.Allocator,
    /// The LLM provider interface.
    provider_instance: ?Provider,
    /// Configuration for the provider.
    config: ProviderConfig,
    /// Tool registry for dispatch.
    tools: ToolRegistry,
    /// Permission engine for access control.
    permissions: PermissionEngine,
    /// Conversation history manager.
    conversation: ConversationManager,
    /// Context assembler for system prompts.
    context: ContextAssembler,
    /// Current agent state.
    state: AgentState,
    /// Number of tool calls made in the current turn.
    tool_calls_this_turn: u32,
    /// Maximum tool calls per turn (safety limit).
    max_tool_calls_per_turn: u32,
    /// Event callback for UI notifications.
    event_callback: ?EngineEventCallback,
    /// Opaque context for the event callback.
    event_callback_ctx: ?*anyopaque,
    /// Error message from the last error state.
    last_error: ?[]const u8,

    /// Initialize the engine with all subsystems.
    pub fn init(allocator: std.mem.Allocator, config: ProviderConfig) Engine {
        return .{
            .allocator = allocator,
            .provider_instance = null,
            .config = config,
            .tools = ToolRegistry.init(allocator),
            .permissions = PermissionEngine.initWithDefaults(allocator),
            .conversation = ConversationManager.init(allocator),
            .context = ContextAssembler.init(allocator),
            .state = .idle,
            .tool_calls_this_turn = 0,
            .max_tool_calls_per_turn = 50,
            .event_callback = null,
            .event_callback_ctx = null,
            .last_error = null,
        };
    }

    /// Free all engine resources.
    pub fn deinit(self: *Engine) void {
        self.conversation.deinit();
        self.context.deinit();
    }

    /// Set the LLM provider.
    pub fn setProvider(self: *Engine, prov: Provider) void {
        self.provider_instance = prov;
    }

    /// Set the event callback for UI notifications.
    pub fn setEventCallback(self: *Engine, callback: EngineEventCallback, ctx: ?*anyopaque) void {
        self.event_callback = callback;
        self.event_callback_ctx = ctx;
    }

    /// Transition to a new state and notify via callback.
    pub fn transitionTo(self: *Engine, new_state: AgentState) void {
        self.state = new_state;
        if (self.event_callback) |cb| {
            cb(self.event_callback_ctx, .{ .state_changed = new_state });
        }
    }

    /// Process user input: the main entry point for a conversation turn.
    ///
    /// This function:
    /// 1. Adds the user message to conversation history
    /// 2. Assembles the system context
    /// 3. Transitions to the thinking state
    /// 4. Calls the provider (non-streaming for now)
    /// 5. Handles tool calls if the model requests them
    /// 6. Returns to idle when the turn is complete
    pub fn processUserInput(self: *Engine, input: []const u8) !void {
        if (self.state.isActive()) {
            return error.InvalidInput; // Already processing
        }

        // Reset turn counter
        self.tool_calls_this_turn = 0;

        // Add user message to conversation
        var user_msg = try conversation_mod.Message.userText(
            self.allocator,
            input,
            estimateTokens(input),
        );
        errdefer user_msg.deinit(self.allocator);
        try self.conversation.addMessage(user_msg);

        // Transition to thinking
        self.transitionTo(.thinking);

        // Assemble system context
        const system_prompt = self.context.assembleSystemMessage() catch |err| {
            self.handleError("Failed to assemble context");
            return err;
        };
        defer self.allocator.free(system_prompt);

        // Update config with system prompt
        var call_config = self.config;
        if (system_prompt.len > 0) {
            call_config.system_prompt = system_prompt;
        }

        // Transition to streaming
        self.transitionTo(.streaming);

        // In a full implementation, we would call the provider here:
        // try self.provider_instance.?.streamMessage(messages, call_config, ...);
        //
        // For now, transition back to idle since the HTTP layer is not
        // yet implemented.
        self.transitionTo(.idle);

        // Emit turn complete
        if (self.event_callback) |cb| {
            cb(self.event_callback_ctx, .{ .turn_complete = .{
                .input_tokens = 0,
                .output_tokens = 0,
                .tool_calls_made = self.tool_calls_this_turn,
            } });
        }
    }

    /// Handle a tool call from the model.
    pub fn handleToolCall(
        self: *Engine,
        tool_name: []const u8,
        tool_id: []const u8,
        input_json: []const u8,
    ) !tools_mod.ToolResult {
        // Check permission
        const perm = self.permissions.checkPermission(tool_name, .{});
        switch (perm) {
            .deny => {
                return .{
                    .content = "Permission denied: this tool is not allowed",
                    .is_error = true,
                };
            },
            .ask => {
                // In a full implementation, we would prompt the user here.
                // For now, emit a permission_needed event.
                if (self.event_callback) |cb| {
                    cb(self.event_callback_ctx, .{ .permission_needed = .{
                        .tool_name = tool_name,
                        .tool_id = tool_id,
                        .input_json = input_json,
                    } });
                }
                // Default to deny when we can't ask
                return .{
                    .content = "Permission required: user confirmation needed",
                    .is_error = true,
                };
            },
            .allow => {},
        }

        // Check safety limit
        if (self.tool_calls_this_turn >= self.max_tool_calls_per_turn) {
            return .{
                .content = "Tool call limit exceeded for this turn",
                .is_error = true,
            };
        }

        self.transitionTo(.tool_executing);
        self.tool_calls_this_turn += 1;

        // Emit tool start event
        if (self.event_callback) |cb| {
            cb(self.event_callback_ctx, .{ .tool_start = .{
                .tool_name = tool_name,
                .tool_id = tool_id,
                .input_json = input_json,
            } });
        }

        // Dispatch the tool
        const result = self.tools.dispatch(self.allocator, tool_name, input_json);

        // Emit tool end event
        if (self.event_callback) |cb| {
            cb(self.event_callback_ctx, .{ .tool_end = .{
                .tool_name = tool_name,
                .tool_id = tool_id,
                .result_content = result.content,
                .is_error = result.is_error,
            } });
        }

        self.transitionTo(.streaming);
        return result;
    }

    /// Handle an error and transition to error state.
    fn handleError(self: *Engine, message: []const u8) void {
        self.last_error = message;
        self.transitionTo(.@"error");
        if (self.event_callback) |cb| {
            cb(self.event_callback_ctx, .{ .engine_error = message });
        }
    }

    /// Reset the engine from an error state back to idle.
    pub fn resetFromError(self: *Engine) void {
        if (self.state == .@"error") {
            self.last_error = null;
            self.transitionTo(.idle);
        }
    }

    /// Get the current conversation token count.
    pub fn tokenCount(self: *const Engine) u64 {
        return self.conversation.getTokenCount();
    }

    /// Get the number of messages in the conversation.
    pub fn messageCount(self: *const Engine) usize {
        return self.conversation.messageCount();
    }
};

/// Rough token estimation: ~4 characters per token (rough approximation).
fn estimateTokens(text: []const u8) u32 {
    const count = text.len / 4;
    return @intCast(@max(count, 1));
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "AgentState initial state is idle" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    try std.testing.expectEqual(AgentState.idle, engine.state);
}

test "AgentState.isActive for each state" {
    try std.testing.expect(!AgentState.idle.isActive());
    try std.testing.expect(AgentState.thinking.isActive());
    try std.testing.expect(AgentState.tool_executing.isActive());
    try std.testing.expect(AgentState.streaming.isActive());
    try std.testing.expect(!AgentState.@"error".isActive());
}

test "AgentState.toString produces readable strings" {
    try std.testing.expectEqualStrings("idle", AgentState.idle.toString());
    try std.testing.expectEqualStrings("thinking", AgentState.thinking.toString());
    try std.testing.expectEqualStrings("executing tool", AgentState.tool_executing.toString());
    try std.testing.expectEqualStrings("streaming", AgentState.streaming.toString());
    try std.testing.expectEqualStrings("error", AgentState.@"error".toString());
}

test "Engine transitionTo updates state" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    engine.transitionTo(.thinking);
    try std.testing.expectEqual(AgentState.thinking, engine.state);

    engine.transitionTo(.streaming);
    try std.testing.expectEqual(AgentState.streaming, engine.state);

    engine.transitionTo(.idle);
    try std.testing.expectEqual(AgentState.idle, engine.state);
}

test "Engine transitionTo fires callback" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    const Context = struct {
        last_state: AgentState = .idle,
        callback_count: u32 = 0,
    };
    var ctx = Context{};

    const callback = struct {
        fn handler(raw_ctx: ?*anyopaque, event: EngineEvent) void {
            const c: *Context = @ptrCast(@alignCast(raw_ctx.?));
            switch (event) {
                .state_changed => |s| {
                    c.last_state = s;
                    c.callback_count += 1;
                },
                else => {},
            }
        }
    }.handler;

    engine.setEventCallback(callback, @ptrCast(&ctx));

    engine.transitionTo(.thinking);
    try std.testing.expectEqual(AgentState.thinking, ctx.last_state);
    try std.testing.expectEqual(@as(u32, 1), ctx.callback_count);

    engine.transitionTo(.streaming);
    try std.testing.expectEqual(AgentState.streaming, ctx.last_state);
    try std.testing.expectEqual(@as(u32, 2), ctx.callback_count);
}

test "Engine processUserInput adds message to conversation" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    try engine.processUserInput("Hello, agent!");

    try std.testing.expectEqual(@as(usize, 1), engine.messageCount());
    try std.testing.expectEqual(AgentState.idle, engine.state);
}

test "Engine handleToolCall respects permission deny" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    // Deny bash explicitly
    try engine.permissions.addRule(.{
        .tool_name = "bash",
        .permission = .deny,
        .scope = .session,
    });

    const result = try engine.handleToolCall("bash", "id_1", "{}");
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "denied") != null);
}

test "Engine handleToolCall respects tool call limit" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    engine.max_tool_calls_per_turn = 0; // No tool calls allowed

    // Grant permission for the tool
    try engine.permissions.grantSession("read");

    const result = try engine.handleToolCall("read", "id_1", "{}");
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.content, "limit exceeded") != null);
}

test "Engine resetFromError transitions back to idle" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    engine.transitionTo(.@"error");
    engine.last_error = "test error";

    engine.resetFromError();
    try std.testing.expectEqual(AgentState.idle, engine.state);
    try std.testing.expect(engine.last_error == null);
}

test "Engine resetFromError does nothing if not in error state" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    engine.transitionTo(.streaming);
    engine.resetFromError();
    // Should still be streaming — reset only works from error state
    try std.testing.expectEqual(AgentState.streaming, engine.state);
}

test "Engine init registers default permissions" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    // Verify the built-in permission defaults are present
    try std.testing.expect(engine.permissions.isAllowed("read", .{}));
    try std.testing.expect(!engine.permissions.isAllowed("bash", .{}));
}

test "estimateTokens produces reasonable estimates" {
    // Short text
    try std.testing.expectEqual(@as(u32, 1), estimateTokens("Hi"));
    // Longer text (~100 chars)
    const long_text = "This is a longer piece of text that should produce a reasonable token estimate for testing purposes.";
    const estimate = estimateTokens(long_text);
    try std.testing.expect(estimate > 10);
    try std.testing.expect(estimate < 100);
}

test "Engine handleToolCall dispatches allowed tools" {
    const allocator = std.testing.allocator;
    var engine = Engine.init(allocator, ProviderConfig{});
    defer engine.deinit();

    // Register a test tool with a handler
    try engine.tools.register(.{
        .name = "test_tool",
        .description = "test",
        .input_schema_json = "{}",
    }, struct {
        fn handler(_: std.mem.Allocator, _: []const u8) tools_mod.ToolHandlerError!tools_mod.ToolResult {
            return .{ .content = "executed", .is_error = false };
        }
    }.handler);

    // Grant permission
    try engine.permissions.grantSession("test_tool");

    const result = try engine.handleToolCall("test_tool", "id_1", "{}");
    try std.testing.expectEqualStrings("executed", result.content);
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqual(@as(u32, 1), engine.tool_calls_this_turn);
}
