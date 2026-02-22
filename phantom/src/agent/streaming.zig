// Streaming — Token streaming pipeline.
//
// Converts raw SSE events from the Anthropic API into a normalized stream
// of semantic events that the agent engine can process. Handles:
// - Text token accumulation and forwarding
// - Tool use detection and input JSON reassembly from partial deltas
// - Stream lifecycle (start, content, completion)
//
// The pipeline is agnostic to the transport layer — it operates on
// parsed SseEvent values, not raw bytes.

const std = @import("std");
const anthropic = @import("anthropic.zig");
const SseEvent = anthropic.SseEvent;
const ContentBlockType = anthropic.ContentBlockType;
const DeltaType = anthropic.DeltaType;

// ─── Stream Events ──────────────────────────────────────────────────────

/// Normalized stream event emitted by the pipeline. These are the events
/// that the agent engine and UI subscribe to.
pub const StreamEvent = union(enum) {
    /// A chunk of text content from the assistant.
    text_delta: []const u8,

    /// A tool invocation has started. Contains the tool name and unique id.
    tool_use_start: ToolUseStartData,

    /// A chunk of the tool's input JSON (may be partial).
    tool_input_delta: []const u8,

    /// The current tool invocation's input is complete.
    tool_use_end: void,

    /// The entire message is complete (all content blocks finished).
    message_complete: MessageCompleteData,

    /// An error occurred during streaming.
    @"error": []const u8,
};

pub const ToolUseStartData = struct {
    tool_name: []const u8,
    tool_id: []const u8,
};

pub const MessageCompleteData = struct {
    stop_reason: []const u8,
    input_tokens: u32,
    output_tokens: u32,
    model: []const u8,
};

// ─── Stream Buffer ──────────────────────────────────────────────────────

/// Accumulates partial JSON fragments for tool input reassembly.
///
/// The Anthropic streaming API sends tool input JSON in small delta
/// chunks that are not individually valid JSON. This buffer collects
/// them and provides the complete JSON once the content block ends.
pub const StreamBuffer = struct {
    /// The accumulated bytes so far.
    data: std.ArrayList(u8),
    /// Whether we are currently accumulating (between tool_use_start and tool_use_end).
    active: bool,

    pub fn init(allocator: std.mem.Allocator) StreamBuffer {
        return .{
            .data = std.ArrayList(u8).init(allocator),
            .active = false,
        };
    }

    pub fn deinit(self: *StreamBuffer) void {
        self.data.deinit();
    }

    /// Begin accumulating a new tool input.
    pub fn begin(self: *StreamBuffer) void {
        self.data.clearRetainingCapacity();
        self.active = true;
    }

    /// Append a partial JSON fragment.
    pub fn append(self: *StreamBuffer, chunk: []const u8) !void {
        try self.data.appendSlice(chunk);
    }

    /// Finalize and return the complete accumulated JSON.
    /// The returned slice is valid until the next `begin()` or `deinit()`.
    pub fn finalize(self: *StreamBuffer) []const u8 {
        self.active = false;
        return self.data.items;
    }

    /// Return the current accumulated content without finalizing.
    pub fn peek(self: *const StreamBuffer) []const u8 {
        return self.data.items;
    }

    /// Return the current byte count of accumulated data.
    pub fn len(self: *const StreamBuffer) usize {
        return self.data.items.len;
    }

    /// Reset the buffer, discarding any accumulated data.
    pub fn reset(self: *StreamBuffer) void {
        self.data.clearRetainingCapacity();
        self.active = false;
    }
};

// ─── Stream Pipeline ────────────────────────────────────────────────────

/// Maximum number of StreamEvents that can be produced from a single SSE event.
pub const MAX_PIPELINE_EVENTS = 4;

/// Converts SSE events into normalized StreamEvents.
///
/// Maintains state about the current content block being processed so it
/// can correctly pair tool_use_start with tool_use_end and accumulate
/// partial JSON input.
pub const StreamPipeline = struct {
    /// Buffer for accumulating partial tool input JSON.
    tool_buffer: StreamBuffer,
    /// Model name from message_start.
    model: []const u8,
    /// Input token count from message_start.
    input_tokens: u32,
    /// Output token count (updated on message_delta).
    output_tokens: u32,
    /// The current content block type being processed.
    current_block_type: ?ContentBlockType,
    /// Name of the tool currently being invoked (if any).
    current_tool_name: []const u8,
    /// ID of the tool currently being invoked (if any).
    current_tool_id: []const u8,
    /// Number of events processed so far.
    events_processed: u64,

    pub fn init(allocator: std.mem.Allocator) StreamPipeline {
        return .{
            .tool_buffer = StreamBuffer.init(allocator),
            .model = "",
            .input_tokens = 0,
            .output_tokens = 0,
            .current_block_type = null,
            .current_tool_name = "",
            .current_tool_id = "",
            .events_processed = 0,
        };
    }

    pub fn deinit(self: *StreamPipeline) void {
        self.tool_buffer.deinit();
    }

    /// Process a single SSE event and produce zero or more StreamEvents.
    /// Returns the number of events written to the output buffer.
    pub fn process(self: *StreamPipeline, sse_event: SseEvent, out: []StreamEvent) !usize {
        self.events_processed += 1;

        return switch (sse_event) {
            .message_start => |ms| {
                self.model = ms.model;
                self.input_tokens = ms.input_tokens;
                return 0;
            },
            .content_block_start => |cbs| blk: {
                self.current_block_type = cbs.block_type;
                switch (cbs.block_type) {
                    .text => break :blk 0,
                    .tool_use => {
                        self.current_tool_name = cbs.name;
                        self.current_tool_id = cbs.id;
                        self.tool_buffer.begin();
                        if (out.len > 0) {
                            out[0] = .{ .tool_use_start = .{
                                .tool_name = cbs.name,
                                .tool_id = cbs.id,
                            } };
                            break :blk 1;
                        }
                        break :blk 0;
                    },
                }
            },
            .content_block_delta => |cbd| blk: {
                switch (cbd.delta_type) {
                    .text_delta => {
                        if (out.len > 0) {
                            out[0] = .{ .text_delta = cbd.text };
                            break :blk 1;
                        }
                        break :blk 0;
                    },
                    .input_json_delta => {
                        try self.tool_buffer.append(cbd.text);
                        if (out.len > 0) {
                            out[0] = .{ .tool_input_delta = cbd.text };
                            break :blk 1;
                        }
                        break :blk 0;
                    },
                }
            },
            .content_block_stop => blk: {
                const was_tool = self.current_block_type == .tool_use;
                self.current_block_type = null;
                if (was_tool) {
                    _ = self.tool_buffer.finalize();
                    if (out.len > 0) {
                        out[0] = .{ .tool_use_end = {} };
                        break :blk 1;
                    }
                }
                break :blk 0;
            },
            .message_delta => |md| {
                self.output_tokens = md.output_tokens;
                return 0;
            },
            .message_stop => blk: {
                if (out.len > 0) {
                    out[0] = .{ .message_complete = .{
                        .stop_reason = "end_turn",
                        .input_tokens = self.input_tokens,
                        .output_tokens = self.output_tokens,
                        .model = self.model,
                    } };
                    break :blk 1;
                }
                break :blk 0;
            },
            .ping => 0,
            .@"error" => |e| blk: {
                if (out.len > 0) {
                    out[0] = .{ .@"error" = e.message };
                    break :blk 1;
                }
                break :blk 0;
            },
        };
    }

    /// Reset the pipeline for a new message stream.
    pub fn reset(self: *StreamPipeline) void {
        self.tool_buffer.reset();
        self.model = "";
        self.input_tokens = 0;
        self.output_tokens = 0;
        self.current_block_type = null;
        self.current_tool_name = "";
        self.current_tool_id = "";
        self.events_processed = 0;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "StreamBuffer accumulates partial JSON" {
    const allocator = std.testing.allocator;
    var buf = StreamBuffer.init(allocator);
    defer buf.deinit();

    buf.begin();
    try std.testing.expect(buf.active);

    try buf.append("{\"command\":");
    try buf.append("\"ls -la\"}");

    try std.testing.expectEqual(@as(usize, 22), buf.len());

    const result = buf.finalize();
    try std.testing.expect(!buf.active);
    try std.testing.expectEqualStrings("{\"command\":\"ls -la\"}", result);
}

test "StreamBuffer reset clears state" {
    const allocator = std.testing.allocator;
    var buf = StreamBuffer.init(allocator);
    defer buf.deinit();

    buf.begin();
    try buf.append("some data");
    buf.reset();

    try std.testing.expect(!buf.active);
    try std.testing.expectEqual(@as(usize, 0), buf.len());
}

test "StreamBuffer peek does not finalize" {
    const allocator = std.testing.allocator;
    var buf = StreamBuffer.init(allocator);
    defer buf.deinit();

    buf.begin();
    try buf.append("partial");
    const peeked = buf.peek();
    try std.testing.expectEqualStrings("partial", peeked);
    try std.testing.expect(buf.active); // Still active after peek
}

test "StreamPipeline converts text_delta SSE events" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    // Feed a content_block_start for text
    const start_count = try pipeline.process(SseEvent{ .content_block_start = .{
        .index = 0,
        .block_type = .text,
        .name = "",
        .id = "",
    } }, &out);
    try std.testing.expectEqual(@as(usize, 0), start_count);

    // Feed a text delta
    const delta_count = try pipeline.process(SseEvent{ .content_block_delta = .{
        .index = 0,
        .delta_type = .text_delta,
        .text = "Hello, world!",
    } }, &out);
    try std.testing.expectEqual(@as(usize, 1), delta_count);
    switch (out[0]) {
        .text_delta => |t| try std.testing.expectEqualStrings("Hello, world!", t),
        else => return error.TestUnexpectedResult,
    }
}

test "StreamPipeline converts tool_use SSE event sequence" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    // 1. content_block_start with tool_use
    const start_count = try pipeline.process(SseEvent{ .content_block_start = .{
        .index = 1,
        .block_type = .tool_use,
        .name = "bash",
        .id = "toolu_abc",
    } }, &out);
    try std.testing.expectEqual(@as(usize, 1), start_count);
    switch (out[0]) {
        .tool_use_start => |tus| {
            try std.testing.expectEqualStrings("bash", tus.tool_name);
            try std.testing.expectEqualStrings("toolu_abc", tus.tool_id);
        },
        else => return error.TestUnexpectedResult,
    }

    // 2. input_json_delta
    const delta_count = try pipeline.process(SseEvent{ .content_block_delta = .{
        .index = 1,
        .delta_type = .input_json_delta,
        .text = "{\"cmd\":\"ls\"}",
    } }, &out);
    try std.testing.expectEqual(@as(usize, 1), delta_count);
    switch (out[0]) {
        .tool_input_delta => |d| try std.testing.expectEqualStrings("{\"cmd\":\"ls\"}", d),
        else => return error.TestUnexpectedResult,
    }

    // 3. content_block_stop
    const stop_count = try pipeline.process(SseEvent{ .content_block_stop = .{
        .index = 1,
    } }, &out);
    try std.testing.expectEqual(@as(usize, 1), stop_count);
    switch (out[0]) {
        .tool_use_end => {},
        else => return error.TestUnexpectedResult,
    }
}

test "StreamPipeline produces message_complete on message_stop" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    // Set up state via message_start
    _ = try pipeline.process(SseEvent{ .message_start = .{
        .model = "claude-sonnet-4-5-20250929",
        .input_tokens = 100,
    } }, &out);

    // Update output tokens via message_delta
    _ = try pipeline.process(SseEvent{ .message_delta = .{
        .stop_reason = "end_turn",
        .output_tokens = 50,
    } }, &out);

    // message_stop should produce message_complete
    const count = try pipeline.process(SseEvent{ .message_stop = {} }, &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    switch (out[0]) {
        .message_complete => |mc| {
            try std.testing.expectEqual(@as(u32, 100), mc.input_tokens);
            try std.testing.expectEqual(@as(u32, 50), mc.output_tokens);
            try std.testing.expectEqualStrings("claude-sonnet-4-5-20250929", mc.model);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "StreamPipeline handles error events" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    const count = try pipeline.process(SseEvent{ .@"error" = .{
        .error_type = "overloaded_error",
        .message = "Server overloaded",
    } }, &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    switch (out[0]) {
        .@"error" => |msg| try std.testing.expectEqualStrings("Server overloaded", msg),
        else => return error.TestUnexpectedResult,
    }
}

test "StreamPipeline ping produces no events" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    const count = try pipeline.process(SseEvent{ .ping = {} }, &out);
    try std.testing.expectEqual(@as(usize, 0), count);
}

test "StreamPipeline reset clears all state" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    // Process some events to build state
    _ = try pipeline.process(SseEvent{ .message_start = .{
        .model = "test-model",
        .input_tokens = 42,
    } }, &out);

    try std.testing.expectEqual(@as(u64, 1), pipeline.events_processed);

    pipeline.reset();
    try std.testing.expectEqual(@as(u64, 0), pipeline.events_processed);
    try std.testing.expectEqual(@as(u32, 0), pipeline.input_tokens);
    try std.testing.expectEqualStrings("", pipeline.model);
}

test "StreamPipeline accumulates tool input across multiple deltas" {
    const allocator = std.testing.allocator;
    var pipeline = StreamPipeline.init(allocator);
    defer pipeline.deinit();

    var out: [MAX_PIPELINE_EVENTS]StreamEvent = undefined;

    // Start tool use
    _ = try pipeline.process(SseEvent{ .content_block_start = .{
        .index = 0,
        .block_type = .tool_use,
        .name = "edit",
        .id = "toolu_xyz",
    } }, &out);

    // Send partial JSON in multiple deltas
    _ = try pipeline.process(SseEvent{ .content_block_delta = .{
        .index = 0,
        .delta_type = .input_json_delta,
        .text = "{\"file\":",
    } }, &out);

    _ = try pipeline.process(SseEvent{ .content_block_delta = .{
        .index = 0,
        .delta_type = .input_json_delta,
        .text = "\"main.zig\",",
    } }, &out);

    _ = try pipeline.process(SseEvent{ .content_block_delta = .{
        .index = 0,
        .delta_type = .input_json_delta,
        .text = "\"content\":\"hello\"}",
    } }, &out);

    // Verify accumulated buffer before finalize
    const accumulated = pipeline.tool_buffer.peek();
    try std.testing.expectEqualStrings(
        "{\"file\":\"main.zig\",\"content\":\"hello\"}",
        accumulated,
    );

    // content_block_stop finalizes
    _ = try pipeline.process(SseEvent{ .content_block_stop = .{
        .index = 0,
    } }, &out);

    try std.testing.expect(!pipeline.tool_buffer.active);
}

test "StreamBuffer multiple begin/finalize cycles" {
    const allocator = std.testing.allocator;
    var buf = StreamBuffer.init(allocator);
    defer buf.deinit();

    // First cycle
    buf.begin();
    try buf.append("first");
    const r1 = buf.finalize();
    try std.testing.expectEqualStrings("first", r1);

    // Second cycle — previous data should be cleared
    buf.begin();
    try buf.append("second");
    const r2 = buf.finalize();
    try std.testing.expectEqualStrings("second", r2);
}
