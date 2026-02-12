// libphantom — C-ABI compatible core library
//
// This is the root module of the Phantom shared library. Platform-specific
// GUI shells (macOS/AppKit, Linux/GTK4) and third-party embedders consume
// this library via the exported C functions at the bottom of this file.

const std = @import("std");

// ─── Module Imports ─────────────────────────────────────────────────────
pub const terminal = struct {
    pub const Parser = @import("terminal/parser.zig").Parser;
    pub const Screen = @import("terminal/screen.zig").Screen;
    pub const Cell = @import("terminal/screen.zig").Cell;
    pub const Scrollback = @import("terminal/scrollback.zig").Scrollback;
    pub const Pty = @import("terminal/pty.zig").Pty;
    pub const Input = @import("terminal/input.zig");
    pub const Osc = @import("terminal/osc.zig");
};

pub const agent = struct {
    pub const Engine = @import("agent/engine.zig").Engine;
    pub const Provider = @import("agent/provider.zig").Provider;
    pub const Anthropic = @import("agent/anthropic.zig").AnthropicProvider;
    pub const Streaming = @import("agent/streaming.zig");
    pub const ToolRegistry = @import("agent/tools.zig").ToolRegistry;
    pub const Permissions = @import("agent/permissions.zig").PermissionEngine;
    pub const Context = @import("agent/context.zig");
    pub const Conversation = @import("agent/conversation.zig").ConversationManager;
};

pub const session = struct {
    pub const Store = @import("session/store.zig").SessionStore;
    pub const Checkpoint = @import("session/checkpoint.zig").CheckpointManager;
};

pub const config = struct {
    pub const ConfigParser = @import("config/parser.zig").ConfigParser;
    pub const Schema = @import("config/schema.zig");
};

pub const indexer = struct {
    pub const Watcher = @import("indexer/watcher.zig").Watcher;
};

// ─── Version ────────────────────────────────────────────────────────────
pub const version = std.SemanticVersion{
    .major = 0,
    .minor = 1,
    .patch = 0,
};

pub const version_string = "0.1.0";

// ─── C ABI Exports ──────────────────────────────────────────────────────
//
// All exported functions use C-compatible types only:
//   - Opaque pointers for objects
//   - c_int for status codes (0 = success, negative = error)
//   - [*:0]const u8 for strings
//
// Error details available via phantom_error_message().

var last_error: ?[]const u8 = null;

export fn phantom_version() [*:0]const u8 {
    return "0.1.0";
}

export fn phantom_error_message() [*:0]const u8 {
    if (last_error) |msg| {
        // Safety: we know our error messages are null-terminated
        return @ptrCast(msg.ptr);
    }
    return "no error";
}

// ─── Session Handle ─────────────────────────────────────────────────────

pub const PhantomSession = opaque {};

export fn phantom_session_create() ?*PhantomSession {
    // TODO: Implement session creation
    return null;
}

export fn phantom_session_destroy(_: ?*PhantomSession) void {
    // TODO: Implement session destruction
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "version string is correct" {
    const v = phantom_version();
    const slice = std.mem.span(v);
    try std.testing.expectEqualStrings("0.1.0", slice);
}

test "error message default" {
    const msg = phantom_error_message();
    const slice = std.mem.span(msg);
    try std.testing.expectEqualStrings("no error", slice);
}

test {
    // Pull in all module tests
    _ = terminal.Parser;
    _ = terminal.Screen;
    _ = terminal.Scrollback;
    _ = terminal.Pty;
    _ = terminal.Input;
    _ = terminal.Osc;
    _ = agent.Engine;
    _ = agent.Provider;
    _ = agent.Anthropic;
    _ = agent.Streaming;
    _ = agent.ToolRegistry;
    _ = agent.Permissions;
    _ = agent.Context;
    _ = agent.Conversation;
    _ = session.Store;
    _ = session.Checkpoint;
    _ = config.ConfigParser;
    _ = config.Schema;
    _ = indexer.Watcher;
}
