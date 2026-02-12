// OSC (Operating System Command) sequence handler.
//
// Handles OSC sequences that set terminal properties like:
// - Window title (OSC 0, 2)
// - Clipboard operations (OSC 52)
// - Hyperlinks (OSC 8)
// - Color queries/changes (OSC 10-19)
// - Shell integration (OSC 133)
// - Notifications (OSC 9, 777)

const std = @import("std");

pub const OscCommand = union(enum) {
    /// OSC 0: Set icon name and window title
    set_title: []const u8,

    /// OSC 2: Set window title
    set_window_title: []const u8,

    /// OSC 7: Current working directory
    set_cwd: []const u8,

    /// OSC 8: Hyperlink
    hyperlink: Hyperlink,

    /// OSC 9: Notification (iTerm2 / Growl)
    notification: []const u8,

    /// OSC 10: Set/query foreground color
    foreground_color: ?[]const u8,

    /// OSC 11: Set/query background color
    background_color: ?[]const u8,

    /// OSC 52: Clipboard
    clipboard: Clipboard,

    /// OSC 133: Shell integration (prompt markers)
    shell_integration: ShellIntegration,

    /// Unknown/unsupported OSC
    unknown: struct {
        code: u16,
        data: []const u8,
    },
};

pub const Hyperlink = struct {
    uri: []const u8,
    id: ?[]const u8 = null,
};

pub const Clipboard = struct {
    selection: u8, // 'c' = clipboard, 'p' = primary, 's' = secondary
    data: ?[]const u8, // null = query, else = base64-encoded content to set
};

pub const ShellIntegration = struct {
    kind: Kind,
    data: ?[]const u8 = null,

    pub const Kind = enum {
        prompt_start, // 133;A
        command_start, // 133;B
        command_executed, // 133;C
        command_finished, // 133;D
    };
};

/// Parse an OSC payload (the data between OSC and ST/BEL).
pub fn parse(data: []const u8) OscCommand {
    // Find the OSC code (digits before the first ';')
    var code_end: usize = 0;
    while (code_end < data.len and data[code_end] != ';') : (code_end += 1) {}

    const code = std.fmt.parseInt(u16, data[0..code_end], 10) catch {
        return .{ .unknown = .{ .code = 0, .data = data } };
    };

    const payload = if (code_end < data.len) data[code_end + 1 ..] else "";

    return switch (code) {
        0 => .{ .set_title = payload },
        2 => .{ .set_window_title = payload },
        7 => .{ .set_cwd = payload },
        8 => parseHyperlink(payload),
        9 => .{ .notification = payload },
        10 => .{ .foreground_color = if (payload.len > 0) payload else null },
        11 => .{ .background_color = if (payload.len > 0) payload else null },
        52 => parseClipboard(payload),
        133 => parseShellIntegration(payload),
        else => .{ .unknown = .{ .code = code, .data = payload } },
    };
}

fn parseHyperlink(payload: []const u8) OscCommand {
    // Format: params;uri
    // params can be empty or "id=value"
    var sep: usize = 0;
    while (sep < payload.len and payload[sep] != ';') : (sep += 1) {}

    const params = payload[0..sep];
    const uri = if (sep < payload.len) payload[sep + 1 ..] else "";

    var id: ?[]const u8 = null;
    if (params.len > 0) {
        if (std.mem.indexOf(u8, params, "id=")) |idx| {
            id = params[idx + 3 ..];
        }
    }

    return .{ .hyperlink = .{ .uri = uri, .id = id } };
}

fn parseClipboard(payload: []const u8) OscCommand {
    // Format: <selection>;<base64data>
    if (payload.len == 0) {
        return .{ .clipboard = .{ .selection = 'c', .data = null } };
    }

    const selection = payload[0];
    if (payload.len < 2 or payload[1] != ';') {
        return .{ .clipboard = .{ .selection = selection, .data = null } };
    }

    const data = payload[2..];
    if (data.len == 0 or std.mem.eql(u8, data, "?")) {
        return .{ .clipboard = .{ .selection = selection, .data = null } };
    }

    return .{ .clipboard = .{ .selection = selection, .data = data } };
}

fn parseShellIntegration(payload: []const u8) OscCommand {
    if (payload.len == 0) {
        return .{ .shell_integration = .{ .kind = .prompt_start } };
    }

    const kind: ShellIntegration.Kind = switch (payload[0]) {
        'A' => .prompt_start,
        'B' => .command_start,
        'C' => .command_executed,
        'D' => .command_finished,
        else => .prompt_start,
    };

    const data = if (payload.len > 2 and payload[1] == ';') payload[2..] else null;

    return .{ .shell_integration = .{ .kind = kind, .data = data } };
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "parse OSC 0: set title" {
    const cmd = parse("0;My Terminal");
    switch (cmd) {
        .set_title => |title| try std.testing.expectEqualStrings("My Terminal", title),
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 2: set window title" {
    const cmd = parse("2;Window Title");
    switch (cmd) {
        .set_window_title => |title| try std.testing.expectEqualStrings("Window Title", title),
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 7: set cwd" {
    const cmd = parse("7;file:///home/user/project");
    switch (cmd) {
        .set_cwd => |cwd| try std.testing.expectEqualStrings("file:///home/user/project", cwd),
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 8: hyperlink" {
    const cmd = parse("8;;https://example.com");
    switch (cmd) {
        .hyperlink => |link| {
            try std.testing.expectEqualStrings("https://example.com", link.uri);
            try std.testing.expect(link.id == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 8: hyperlink with id" {
    const cmd = parse("8;id=link1;https://example.com");
    switch (cmd) {
        .hyperlink => |link| {
            try std.testing.expectEqualStrings("https://example.com", link.uri);
            try std.testing.expectEqualStrings("link1", link.id.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 52: clipboard set" {
    const cmd = parse("52;c;SGVsbG8=");
    switch (cmd) {
        .clipboard => |clip| {
            try std.testing.expectEqual(@as(u8, 'c'), clip.selection);
            try std.testing.expectEqualStrings("SGVsbG8=", clip.data.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 52: clipboard query" {
    const cmd = parse("52;c;?");
    switch (cmd) {
        .clipboard => |clip| {
            try std.testing.expectEqual(@as(u8, 'c'), clip.selection);
            try std.testing.expect(clip.data == null);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 133: shell integration prompt start" {
    const cmd = parse("133;A");
    switch (cmd) {
        .shell_integration => |si| try std.testing.expectEqual(ShellIntegration.Kind.prompt_start, si.kind),
        else => return error.TestUnexpectedResult,
    }
}

test "parse OSC 133: shell integration command finished" {
    const cmd = parse("133;D;0");
    switch (cmd) {
        .shell_integration => |si| {
            try std.testing.expectEqual(ShellIntegration.Kind.command_finished, si.kind);
            try std.testing.expectEqualStrings("0", si.data.?);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parse unknown OSC" {
    const cmd = parse("9999;some data");
    switch (cmd) {
        .unknown => |u| {
            try std.testing.expectEqual(@as(u16, 9999), u.code);
            try std.testing.expectEqualStrings("some data", u.data);
        },
        else => return error.TestUnexpectedResult,
    }
}
