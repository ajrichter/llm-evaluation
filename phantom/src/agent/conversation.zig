// Conversation — Conversation history manager.
//
// Maintains the ordered sequence of messages between the user and the
// agent. Provides operations for:
// - Adding messages (user input, assistant responses, tool results)
// - Retrieving the conversation history for API calls
// - Clearing and compacting the history
// - Tracking token usage across the conversation
//
// The conversation manager does not own the string content within
// messages — those are typically owned by an arena allocator that
// lives for the duration of the session.

const std = @import("std");
const provider = @import("provider.zig");
const Role = provider.Role;
const ContentBlock = provider.ContentBlock;

// ─── Conversation Message ───────────────────────────────────────────────

/// A message in the conversation history, extending the provider Message
/// with conversation-specific metadata.
pub const Message = struct {
    /// Who produced this message.
    role: Role,
    /// Ordered content blocks within the message.
    content: []const ContentBlock,
    /// Tool calls embedded in this message (for assistant messages).
    tool_calls: []const ToolCall,
    /// Tool results embedded in this message (for user messages).
    tool_results: []const ToolResultEntry,
    /// Estimated token count for this message.
    token_count: u32,
    /// Timestamp when this message was added (milliseconds since epoch).
    timestamp_ms: i64,

    pub const ToolCall = struct {
        id: []const u8,
        name: []const u8,
        input_json: []const u8,
    };

    pub const ToolResultEntry = struct {
        tool_use_id: []const u8,
        content: []const u8,
        is_error: bool,
    };

    /// Create a simple user text message.
    pub fn userText(allocator: std.mem.Allocator, text: []const u8, token_count: u32) !Message {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .text = text };
        return Message{
            .role = .user,
            .content = blocks,
            .tool_calls = &.{},
            .tool_results = &.{},
            .token_count = token_count,
            .timestamp_ms = std.time.milliTimestamp(),
        };
    }

    /// Create a simple assistant text message.
    pub fn assistantText(allocator: std.mem.Allocator, text: []const u8, token_count: u32) !Message {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .text = text };
        return Message{
            .role = .assistant,
            .content = blocks,
            .tool_calls = &.{},
            .tool_results = &.{},
            .token_count = token_count,
            .timestamp_ms = std.time.milliTimestamp(),
        };
    }

    /// Create a system message.
    pub fn systemText(allocator: std.mem.Allocator, text: []const u8) !Message {
        const blocks = try allocator.alloc(ContentBlock, 1);
        blocks[0] = .{ .text = text };
        return Message{
            .role = .system,
            .content = blocks,
            .tool_calls = &.{},
            .tool_results = &.{},
            .token_count = 0,
            .timestamp_ms = std.time.milliTimestamp(),
        };
    }

    /// Return the first text content, or null if none.
    pub fn firstText(self: *const Message) ?[]const u8 {
        for (self.content) |block| {
            switch (block) {
                .text => |t| return t,
                else => {},
            }
        }
        return null;
    }

    /// Free the content blocks slice.
    pub fn deinit(self: *Message, allocator: std.mem.Allocator) void {
        if (self.content.len > 0) {
            allocator.free(self.content);
        }
    }
};

// ─── Conversation Manager ───────────────────────────────────────────────

/// Manages the conversation history between user and agent.
pub const ConversationManager = struct {
    messages: std.ArrayList(Message),
    allocator: std.mem.Allocator,
    /// Running total of estimated token count across all messages.
    total_tokens: u64,
    /// Maximum number of messages before auto-compact should trigger.
    max_messages: usize,

    /// Initialize a new conversation manager.
    pub fn init(allocator: std.mem.Allocator) ConversationManager {
        return .{
            .messages = std.ArrayList(Message).init(allocator),
            .allocator = allocator,
            .total_tokens = 0,
            .max_messages = 1000,
        };
    }

    /// Free all resources. Note: does not free the string content within
    /// messages, as those are typically owned by a session arena.
    pub fn deinit(self: *ConversationManager) void {
        self.messages.deinit();
    }

    /// Add a message to the conversation history.
    pub fn addMessage(self: *ConversationManager, msg: Message) !void {
        try self.messages.append(msg);
        self.total_tokens += msg.token_count;
    }

    /// Get the full conversation history as a slice.
    pub fn getHistory(self: *const ConversationManager) []const Message {
        return self.messages.items;
    }

    /// Get the number of messages in the conversation.
    pub fn messageCount(self: *const ConversationManager) usize {
        return self.messages.items.len;
    }

    /// Get the total estimated token count across all messages.
    pub fn getTokenCount(self: *const ConversationManager) u64 {
        return self.total_tokens;
    }

    /// Clear all messages and reset token count.
    pub fn clear(self: *ConversationManager) void {
        self.messages.clearRetainingCapacity();
        self.total_tokens = 0;
    }

    /// Get the last message in the conversation, or null if empty.
    pub fn lastMessage(self: *const ConversationManager) ?*const Message {
        const items = self.messages.items;
        if (items.len == 0) return null;
        return &items[items.len - 1];
    }

    /// Get a message by index.
    pub fn getMessage(self: *const ConversationManager, index: usize) ?*const Message {
        if (index >= self.messages.items.len) return null;
        return &self.messages.items[index];
    }

    /// Compact the conversation history (stub).
    ///
    /// In a full implementation this would:
    /// 1. Summarize older messages using the LLM
    /// 2. Replace the summarized messages with a single summary message
    /// 3. Preserve recent messages in full detail
    ///
    /// For now, this is a no-op that returns false to indicate no
    /// compaction was performed.
    pub fn compact(self: *ConversationManager) bool {
        _ = self;
        // TODO: Implement LLM-powered conversation compaction
        // Steps:
        // 1. Select messages older than the keep_recent threshold
        // 2. Send them to the LLM with a summarization prompt
        // 3. Replace with a single summary message
        // 4. Update total_tokens accordingly
        return false;
    }

    /// Convert the conversation to provider messages (for API calls).
    /// Returns a slice of provider.Message. Caller owns the returned slice.
    pub fn toProviderMessages(self: *const ConversationManager, allocator: std.mem.Allocator) ![]provider.Message {
        const history = self.getHistory();
        const result = try allocator.alloc(provider.Message, history.len);
        for (history, 0..) |msg, i| {
            result[i] = .{
                .role = msg.role,
                .content = msg.content,
                .token_count = msg.token_count,
            };
        }
        return result;
    }

    /// Check if the conversation has exceeded the message limit.
    pub fn needsCompaction(self: *const ConversationManager) bool {
        return self.messages.items.len >= self.max_messages;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "ConversationManager addMessage and getHistory" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    var msg1 = try Message.userText(allocator, "Hello", 5);
    defer msg1.deinit(allocator);
    try conv.addMessage(msg1);

    var msg2 = try Message.assistantText(allocator, "Hi there!", 10);
    defer msg2.deinit(allocator);
    try conv.addMessage(msg2);

    const history = conv.getHistory();
    try std.testing.expectEqual(@as(usize, 2), history.len);
    try std.testing.expectEqual(Role.user, history[0].role);
    try std.testing.expectEqual(Role.assistant, history[1].role);
}

test "ConversationManager tracks token count" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    var msg1 = try Message.userText(allocator, "test", 100);
    defer msg1.deinit(allocator);
    try conv.addMessage(msg1);

    var msg2 = try Message.assistantText(allocator, "response", 200);
    defer msg2.deinit(allocator);
    try conv.addMessage(msg2);

    try std.testing.expectEqual(@as(u64, 300), conv.getTokenCount());
}

test "ConversationManager clear resets state" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    var msg = try Message.userText(allocator, "test", 50);
    defer msg.deinit(allocator);
    try conv.addMessage(msg);

    try std.testing.expectEqual(@as(usize, 1), conv.messageCount());
    try std.testing.expectEqual(@as(u64, 50), conv.getTokenCount());

    conv.clear();

    try std.testing.expectEqual(@as(usize, 0), conv.messageCount());
    try std.testing.expectEqual(@as(u64, 0), conv.getTokenCount());
}

test "ConversationManager lastMessage returns last or null" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    // Empty conversation
    try std.testing.expect(conv.lastMessage() == null);

    var msg = try Message.userText(allocator, "last one", 5);
    defer msg.deinit(allocator);
    try conv.addMessage(msg);

    const last = conv.lastMessage();
    try std.testing.expect(last != null);
    try std.testing.expectEqualStrings("last one", last.?.firstText().?);
}

test "ConversationManager compact returns false (stub)" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    const compacted = conv.compact();
    try std.testing.expect(!compacted);
}

test "ConversationManager getMessage returns correct message" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    var msg1 = try Message.userText(allocator, "first", 10);
    defer msg1.deinit(allocator);
    try conv.addMessage(msg1);

    var msg2 = try Message.assistantText(allocator, "second", 20);
    defer msg2.deinit(allocator);
    try conv.addMessage(msg2);

    const first = conv.getMessage(0);
    try std.testing.expect(first != null);
    try std.testing.expectEqualStrings("first", first.?.firstText().?);

    const second = conv.getMessage(1);
    try std.testing.expect(second != null);
    try std.testing.expectEqualStrings("second", second.?.firstText().?);

    // Out of bounds
    try std.testing.expect(conv.getMessage(5) == null);
}

test "ConversationManager toProviderMessages converts correctly" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    var msg1 = try Message.userText(allocator, "hello", 5);
    defer msg1.deinit(allocator);
    try conv.addMessage(msg1);

    var msg2 = try Message.assistantText(allocator, "world", 5);
    defer msg2.deinit(allocator);
    try conv.addMessage(msg2);

    const prov_msgs = try conv.toProviderMessages(allocator);
    defer allocator.free(prov_msgs);

    try std.testing.expectEqual(@as(usize, 2), prov_msgs.len);
    try std.testing.expectEqual(Role.user, prov_msgs[0].role);
    try std.testing.expectEqual(Role.assistant, prov_msgs[1].role);
}

test "Message.userText creates proper structure" {
    const allocator = std.testing.allocator;
    var msg = try Message.userText(allocator, "test input", 15);
    defer msg.deinit(allocator);

    try std.testing.expectEqual(Role.user, msg.role);
    try std.testing.expectEqual(@as(u32, 15), msg.token_count);
    try std.testing.expectEqual(@as(usize, 1), msg.content.len);
    try std.testing.expectEqualStrings("test input", msg.firstText().?);
    try std.testing.expectEqual(@as(usize, 0), msg.tool_calls.len);
    try std.testing.expectEqual(@as(usize, 0), msg.tool_results.len);
}

test "Message.systemText has zero token count" {
    const allocator = std.testing.allocator;
    var msg = try Message.systemText(allocator, "system instructions");
    defer msg.deinit(allocator);

    try std.testing.expectEqual(Role.system, msg.role);
    try std.testing.expectEqual(@as(u32, 0), msg.token_count);
}

test "ConversationManager needsCompaction respects limit" {
    const allocator = std.testing.allocator;
    var conv = ConversationManager.init(allocator);
    defer conv.deinit();

    conv.max_messages = 2;

    var msg1 = try Message.userText(allocator, "a", 1);
    defer msg1.deinit(allocator);
    try conv.addMessage(msg1);
    try std.testing.expect(!conv.needsCompaction());

    var msg2 = try Message.assistantText(allocator, "b", 1);
    defer msg2.deinit(allocator);
    try conv.addMessage(msg2);
    try std.testing.expect(conv.needsCompaction());
}

test "Message.firstText returns null for empty content" {
    const msg = Message{
        .role = .assistant,
        .content = &.{},
        .tool_calls = &.{},
        .tool_results = &.{},
        .token_count = 0,
        .timestamp_ms = 0,
    };
    try std.testing.expect(msg.firstText() == null);
}
