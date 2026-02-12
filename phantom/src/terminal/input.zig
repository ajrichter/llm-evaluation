// Input Handling — keyboard, mouse, paste, IME.
//
// Translates platform input events into VT escape sequences that
// can be sent to the child process via the PTY.

const std = @import("std");

pub const Modifier = packed struct {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,

    pub fn none() Modifier {
        return .{};
    }

    /// Convert modifiers to CSI parameter value (per xterm spec)
    pub fn toParam(self: Modifier) u8 {
        var val: u8 = 1; // base value
        if (self.shift) val += 1;
        if (self.alt) val += 2;
        if (self.ctrl) val += 4;
        if (self.super) val += 8;
        return val;
    }
};

pub const Key = enum {
    // Regular keys
    a, b, c, d, e, f, g, h, i, j, k, l, m,
    n, o, p, q, r, s, t, u, v, w, x, y, z,

    // Number keys
    @"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9",

    // Function keys
    f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12,

    // Special keys
    escape,
    enter,
    tab,
    backspace,
    delete,
    insert,
    home,
    end,
    page_up,
    page_down,
    up,
    down,
    left,
    right,
    space,

    // Punctuation
    minus,
    equals,
    left_bracket,
    right_bracket,
    backslash,
    semicolon,
    apostrophe,
    grave,
    comma,
    period,
    slash,
};

pub const KeyEvent = struct {
    key: Key,
    modifiers: Modifier = .{},
    /// For text input, the actual UTF-8 text
    text: ?[]const u8 = null,
};

pub const MouseButton = enum {
    left,
    middle,
    right,
    scroll_up,
    scroll_down,
    release,
};

pub const MouseEvent = struct {
    button: MouseButton,
    col: u16,
    row: u16,
    modifiers: Modifier = .{},
};

/// Encode a key event into VT escape sequences for the PTY
pub fn encodeKey(event: KeyEvent, buf: []u8, application_cursor: bool) usize {
    const has_modifiers = event.modifiers.shift or event.modifiers.alt or
        event.modifiers.ctrl or event.modifiers.super;

    // Simple text input (no modifiers except shift)
    if (event.text) |text| {
        if (!event.modifiers.ctrl and !event.modifiers.alt and !event.modifiers.super) {
            const len = @min(text.len, buf.len);
            @memcpy(buf[0..len], text[0..len]);
            return len;
        }
    }

    switch (event.key) {
        .enter => {
            buf[0] = '\r';
            return 1;
        },
        .tab => {
            if (event.modifiers.shift) {
                // Shift+Tab = CSI Z
                return writeStr(buf, "\x1b[Z");
            }
            buf[0] = '\t';
            return 1;
        },
        .backspace => {
            if (event.modifiers.alt) {
                buf[0] = 0x1b;
                buf[1] = 0x7f;
                return 2;
            }
            buf[0] = 0x7f;
            return 1;
        },
        .escape => {
            buf[0] = 0x1b;
            return 1;
        },
        .delete => return encodeFunctionKey(buf, "3", has_modifiers, event.modifiers),
        .insert => return encodeFunctionKey(buf, "2", has_modifiers, event.modifiers),
        .home => {
            if (application_cursor) return writeStr(buf, "\x1bOH");
            return encodeFunctionKey(buf, "1", has_modifiers, event.modifiers);
        },
        .end => {
            if (application_cursor) return writeStr(buf, "\x1bOF");
            return encodeFunctionKey(buf, "4", has_modifiers, event.modifiers);
        },
        .page_up => return encodeFunctionKey(buf, "5", has_modifiers, event.modifiers),
        .page_down => return encodeFunctionKey(buf, "6", has_modifiers, event.modifiers),
        .up => {
            if (application_cursor and !has_modifiers) return writeStr(buf, "\x1bOA");
            return encodeArrowKey(buf, 'A', has_modifiers, event.modifiers);
        },
        .down => {
            if (application_cursor and !has_modifiers) return writeStr(buf, "\x1bOB");
            return encodeArrowKey(buf, 'B', has_modifiers, event.modifiers);
        },
        .right => {
            if (application_cursor and !has_modifiers) return writeStr(buf, "\x1bOC");
            return encodeArrowKey(buf, 'C', has_modifiers, event.modifiers);
        },
        .left => {
            if (application_cursor and !has_modifiers) return writeStr(buf, "\x1bOD");
            return encodeArrowKey(buf, 'D', has_modifiers, event.modifiers);
        },
        .f1 => return encodeFKey(buf, "P", has_modifiers, event.modifiers),
        .f2 => return encodeFKey(buf, "Q", has_modifiers, event.modifiers),
        .f3 => return encodeFKey(buf, "R", has_modifiers, event.modifiers),
        .f4 => return encodeFKey(buf, "S", has_modifiers, event.modifiers),
        .f5 => return encodeFunctionKey(buf, "15", has_modifiers, event.modifiers),
        .f6 => return encodeFunctionKey(buf, "17", has_modifiers, event.modifiers),
        .f7 => return encodeFunctionKey(buf, "18", has_modifiers, event.modifiers),
        .f8 => return encodeFunctionKey(buf, "19", has_modifiers, event.modifiers),
        .f9 => return encodeFunctionKey(buf, "20", has_modifiers, event.modifiers),
        .f10 => return encodeFunctionKey(buf, "21", has_modifiers, event.modifiers),
        .f11 => return encodeFunctionKey(buf, "23", has_modifiers, event.modifiers),
        .f12 => return encodeFunctionKey(buf, "24", has_modifiers, event.modifiers),
        .space => {
            if (event.modifiers.ctrl) {
                buf[0] = 0x00; // Ctrl+Space = NUL
                return 1;
            }
            buf[0] = ' ';
            return 1;
        },
        else => {
            // Letters with Ctrl modifier → control character
            if (event.modifiers.ctrl) {
                const letter = keyToAscii(event.key);
                if (letter) |ch| {
                    if (event.modifiers.alt) {
                        buf[0] = 0x1b;
                        buf[1] = ch & 0x1f;
                        return 2;
                    }
                    buf[0] = ch & 0x1f;
                    return 1;
                }
            }
            // Letters with Alt → ESC + letter
            if (event.modifiers.alt) {
                const letter = keyToAscii(event.key);
                if (letter) |ch| {
                    buf[0] = 0x1b;
                    buf[1] = ch;
                    return 2;
                }
            }
            // Plain letter
            const letter = keyToAscii(event.key);
            if (letter) |ch| {
                buf[0] = ch;
                return 1;
            }
            return 0;
        },
    }
}

/// Encode a mouse event into VT escape sequences (SGR mode)
pub fn encodeMouse(event: MouseEvent, buf: []u8) usize {
    // SGR mouse mode: ESC [ < Cb ; Cx ; Cy M/m
    const button_code: u8 = switch (event.button) {
        .left => 0,
        .middle => 1,
        .right => 2,
        .scroll_up => 64,
        .scroll_down => 65,
        .release => 0, // final char differs
    };

    var mod_bits: u8 = 0;
    if (event.modifiers.shift) mod_bits |= 4;
    if (event.modifiers.alt) mod_bits |= 8;
    if (event.modifiers.ctrl) mod_bits |= 16;

    const cb = button_code | mod_bits;
    const final_char: u8 = if (event.button == .release) 'm' else 'M';

    return std.fmt.bufPrint(buf, "\x1b[<{d};{d};{d}{c}", .{
        cb,
        event.col + 1,
        event.row + 1,
        final_char,
    }) catch 0 |_| buf.len;
}

// ─── Helpers ────────────────────────────────────────────────────────────

fn writeStr(buf: []u8, s: []const u8) usize {
    const len = @min(s.len, buf.len);
    @memcpy(buf[0..len], s[0..len]);
    return len;
}

fn encodeArrowKey(buf: []u8, final: u8, has_mod: bool, mod: Modifier) usize {
    if (has_mod) {
        return std.fmt.bufPrint(buf, "\x1b[1;{d}{c}", .{ mod.toParam(), final }) catch 0 |_| buf.len;
    }
    buf[0] = 0x1b;
    buf[1] = '[';
    buf[2] = final;
    return 3;
}

fn encodeFunctionKey(buf: []u8, num: []const u8, has_mod: bool, mod: Modifier) usize {
    if (has_mod) {
        return std.fmt.bufPrint(buf, "\x1b[{s};{d}~", .{ num, mod.toParam() }) catch 0 |_| buf.len;
    }
    return std.fmt.bufPrint(buf, "\x1b[{s}~", .{num}) catch 0 |_| buf.len;
}

fn encodeFKey(buf: []u8, letter: []const u8, has_mod: bool, mod: Modifier) usize {
    if (has_mod) {
        return std.fmt.bufPrint(buf, "\x1b[1;{d}{s}", .{ mod.toParam(), letter }) catch 0 |_| buf.len;
    }
    return std.fmt.bufPrint(buf, "\x1bO{s}", .{letter}) catch 0 |_| buf.len;
}

fn keyToAscii(key: Key) ?u8 {
    return switch (key) {
        .a => 'a', .b => 'b', .c => 'c', .d => 'd', .e => 'e',
        .f => 'f', .g => 'g', .h => 'h', .i => 'i', .j => 'j',
        .k => 'k', .l => 'l', .m => 'm', .n => 'n', .o => 'o',
        .p => 'p', .q => 'q', .r => 'r', .s => 's', .t => 't',
        .u => 'u', .v => 'v', .w => 'w', .x => 'x', .y => 'y',
        .z => 'z',
        .@"0" => '0', .@"1" => '1', .@"2" => '2', .@"3" => '3', .@"4" => '4',
        .@"5" => '5', .@"6" => '6', .@"7" => '7', .@"8" => '8', .@"9" => '9',
        .minus => '-', .equals => '=', .left_bracket => '[', .right_bracket => ']',
        .backslash => '\\', .semicolon => ';', .apostrophe => '\'', .grave => '`',
        .comma => ',', .period => '.', .slash => '/',
        else => null,
    };
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "encodeKey: Enter" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .enter }, &buf, false);
    try std.testing.expectEqual(@as(usize, 1), len);
    try std.testing.expectEqual(@as(u8, '\r'), buf[0]);
}

test "encodeKey: Escape" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .escape }, &buf, false);
    try std.testing.expectEqual(@as(usize, 1), len);
    try std.testing.expectEqual(@as(u8, 0x1b), buf[0]);
}

test "encodeKey: arrow up" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .up }, &buf, false);
    try std.testing.expectEqual(@as(usize, 3), len);
    try std.testing.expectEqualStrings("\x1b[A", buf[0..len]);
}

test "encodeKey: arrow up in application mode" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .up }, &buf, true);
    try std.testing.expectEqualStrings("\x1bOA", buf[0..len]);
}

test "encodeKey: Ctrl+C" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .c, .modifiers = .{ .ctrl = true } }, &buf, false);
    try std.testing.expectEqual(@as(usize, 1), len);
    try std.testing.expectEqual(@as(u8, 3), buf[0]); // ETX
}

test "encodeKey: Alt+a" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .a, .modifiers = .{ .alt = true } }, &buf, false);
    try std.testing.expectEqual(@as(usize, 2), len);
    try std.testing.expectEqual(@as(u8, 0x1b), buf[0]);
    try std.testing.expectEqual(@as(u8, 'a'), buf[1]);
}

test "encodeKey: Backspace" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .backspace }, &buf, false);
    try std.testing.expectEqual(@as(usize, 1), len);
    try std.testing.expectEqual(@as(u8, 0x7f), buf[0]);
}

test "encodeKey: F5" {
    var buf: [32]u8 = undefined;
    const len = encodeKey(.{ .key = .f5 }, &buf, false);
    try std.testing.expectEqualStrings("\x1b[15~", buf[0..len]);
}

test "Modifier.toParam" {
    const shift = Modifier{ .shift = true };
    try std.testing.expectEqual(@as(u8, 2), shift.toParam());

    const ctrl_shift = Modifier{ .ctrl = true, .shift = true };
    try std.testing.expectEqual(@as(u8, 6), ctrl_shift.toParam());
}
