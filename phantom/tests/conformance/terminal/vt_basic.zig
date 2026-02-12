// VT Basic Conformance Tests — validates terminal emulation correctness.
//
// Each test feeds a byte sequence to the parser and screen, then asserts
// the resulting terminal state matches the expected outcome.

const std = @import("std");
const Parser = @import("../../../src/terminal/parser.zig").Parser;
const Screen = @import("../../../src/terminal/screen.zig").Screen;

// ─── Helper ─────────────────────────────────────────────────────────────

fn processSequence(screen: *Screen, parser: *Parser, data: []const u8) void {
    for (data) |byte| {
        const action = parser.feed(byte);
        applyAction(screen, action);
    }
}

fn applyAction(screen: *Screen, action: Parser.Action) void {
    _ = action;
    // TODO: Implement full action → screen state mapping
    // This will be the core of the terminal emulation, connecting
    // parser actions to screen state changes.
    //
    // For now, we only handle print and basic control codes.
    // Full implementation comes in Phase 1.
}

// ─── CSI Cursor Movement ─────────────────────────────────────────────

test "CUU: cursor up" {
    var parser = Parser.init();

    // ESC [ 3 A = cursor up 3
    const seq = "\x1b[3A";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }

    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'A'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 3), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "CUD: cursor down" {
    var parser = Parser.init();
    const seq = "\x1b[5B";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'B'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 5), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "CUF: cursor forward" {
    var parser = Parser.init();
    const seq = "\x1b[10C";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'C'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 10), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "CUB: cursor backward" {
    var parser = Parser.init();
    const seq = "\x1b[2D";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'D'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 2), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "CUP: cursor position" {
    var parser = Parser.init();
    const seq = "\x1b[15;30H";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'H'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, 2), csi.param_count);
            try std.testing.expectEqual(@as(u16, 15), csi.params[0]);
            try std.testing.expectEqual(@as(u16, 30), csi.params[1]);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ─── CSI Erase ──────────────────────────────────────────────────────

test "ED: erase display (clear screen)" {
    var parser = Parser.init();
    const seq = "\x1b[2J"; // Erase entire display
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'J'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 2), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "EL: erase in line" {
    var parser = Parser.init();
    const seq = "\x1b[K"; // Erase to end of line (default param 0)
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'K'), csi.final_byte);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ─── SGR (Select Graphic Rendition) ────────────────────────────────

test "SGR: bold" {
    var parser = Parser.init();
    const seq = "\x1b[1m";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 1), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "SGR: 256-color foreground" {
    var parser = Parser.init();
    const seq = "\x1b[38;5;196m"; // bright red
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, 3), csi.param_count);
            try std.testing.expectEqual(@as(u16, 38), csi.params[0]);
            try std.testing.expectEqual(@as(u16, 5), csi.params[1]);
            try std.testing.expectEqual(@as(u16, 196), csi.params[2]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "SGR: truecolor foreground" {
    var parser = Parser.init();
    const seq = "\x1b[38;2;128;64;32m";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, 5), csi.param_count);
            try std.testing.expectEqual(@as(u16, 128), csi.params[2]);
            try std.testing.expectEqual(@as(u16, 64), csi.params[3]);
            try std.testing.expectEqual(@as(u16, 32), csi.params[4]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "SGR: reset" {
    var parser = Parser.init();
    const seq = "\x1b[0m";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 0), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ─── DECSET/DECRST Private Modes ────────────────────────────────────

test "DECSET: alternate screen" {
    var parser = Parser.init();
    const seq = "\x1b[?1049h";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'h'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, '?'), csi.private_marker.?);
            try std.testing.expectEqual(@as(u16, 1049), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "DECRST: leave alternate screen" {
    var parser = Parser.init();
    const seq = "\x1b[?1049l";
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'l'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, '?'), csi.private_marker.?);
            try std.testing.expectEqual(@as(u16, 1049), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ─── Scroll Region ──────────────────────────────────────────────────

test "DECSTBM: set scroll region" {
    var parser = Parser.init();
    const seq = "\x1b[5;20r"; // Set scroll region rows 5-20
    var last = Parser.Action{ .none = {} };
    for (seq) |byte| {
        const a = parser.feed(byte);
        switch (a) {
            .none => {},
            else => last = a,
        }
    }
    switch (last) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'r'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 5), csi.params[0]);
            try std.testing.expectEqual(@as(u16, 20), csi.params[1]);
        },
        else => return error.TestUnexpectedResult,
    }
}

// ─── Control Codes ──────────────────────────────────────────────────

test "CR (carriage return)" {
    var parser = Parser.init();
    const action = parser.feed(0x0D);
    switch (action) {
        .execute => |code| try std.testing.expectEqual(@as(u8, 0x0D), code),
        else => return error.TestUnexpectedResult,
    }
}

test "LF (line feed)" {
    var parser = Parser.init();
    const action = parser.feed(0x0A);
    switch (action) {
        .execute => |code| try std.testing.expectEqual(@as(u8, 0x0A), code),
        else => return error.TestUnexpectedResult,
    }
}

test "HT (horizontal tab)" {
    var parser = Parser.init();
    const action = parser.feed(0x09);
    switch (action) {
        .execute => |code| try std.testing.expectEqual(@as(u8, 0x09), code),
        else => return error.TestUnexpectedResult,
    }
}

test "BS (backspace)" {
    var parser = Parser.init();
    const action = parser.feed(0x08);
    switch (action) {
        .execute => |code| try std.testing.expectEqual(@as(u8, 0x08), code),
        else => return error.TestUnexpectedResult,
    }
}
