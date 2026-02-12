// VT Parser — ANSI/VT100/VT220/xterm compatible escape sequence parser.
//
// Implements a state machine that processes raw byte streams and emits
// structured actions. The parser is separate from terminal state — it
// produces actions that are applied to the Screen by the caller.
//
// Based on the DEC VT state machine described by Paul Flo Williams:
// https://vt100.net/emu/dec_ansi_parser
//
// Design:
// - Pure function: feed bytes in, get actions out
// - No allocations in the hot path
// - SIMD fast path for ASCII-only runs (skip state machine entirely)

const std = @import("std");

/// Maximum number of CSI parameters
const MAX_PARAMS = 16;

/// Maximum length of an OSC string
const MAX_OSC_LEN = 4096;

/// Maximum length of intermediate bytes
const MAX_INTERMEDIATES = 4;

/// Parser states following the VT state machine
pub const State = enum {
    ground,
    escape,
    escape_intermediate,
    csi_entry,
    csi_param,
    csi_intermediate,
    csi_ignore,
    osc_string,
    dcs_entry,
    dcs_param,
    dcs_intermediate,
    dcs_passthrough,
    dcs_ignore,
    sos_pm_apc_string,
};

/// Actions emitted by the parser for the terminal to apply.
pub const Action = union(enum) {
    /// Print a character to the screen at the cursor position
    print: u21,

    /// Execute a C0/C1 control code
    execute: u8,

    /// CSI (Control Sequence Introducer) dispatch
    csi_dispatch: CsiAction,

    /// ESC dispatch (simple escape sequence)
    esc_dispatch: EscAction,

    /// OSC (Operating System Command) dispatch
    osc_dispatch: OscAction,

    /// DCS hook (Device Control String start)
    dcs_hook: DcsAction,

    /// DCS put (data within DCS)
    dcs_put: u8,

    /// DCS unhook (Device Control String end)
    dcs_unhook: void,

    /// No action (e.g., intermediate states)
    none: void,
};

pub const CsiAction = struct {
    params: [MAX_PARAMS]u16,
    param_count: u8,
    intermediates: [MAX_INTERMEDIATES]u8,
    intermediate_count: u8,
    final_byte: u8,
    /// Whether '?' prefix was present (private mode)
    private_marker: ?u8 = null,
};

pub const EscAction = struct {
    intermediates: [MAX_INTERMEDIATES]u8,
    intermediate_count: u8,
    final_byte: u8,
};

pub const OscAction = struct {
    data: [MAX_OSC_LEN]u8,
    len: usize,
};

pub const DcsAction = struct {
    params: [MAX_PARAMS]u16,
    param_count: u8,
    intermediates: [MAX_INTERMEDIATES]u8,
    intermediate_count: u8,
    final_byte: u8,
};

pub const Parser = struct {
    state: State,
    params: [MAX_PARAMS]u16,
    param_count: u8,
    intermediates: [MAX_INTERMEDIATES]u8,
    intermediate_count: u8,
    osc_data: [MAX_OSC_LEN]u8,
    osc_len: usize,
    private_marker: ?u8,

    // UTF-8 decoding state
    utf8_buf: [4]u8,
    utf8_len: u8,
    utf8_expected: u8,

    pub fn init() Parser {
        return .{
            .state = .ground,
            .params = [_]u16{0} ** MAX_PARAMS,
            .param_count = 0,
            .intermediates = [_]u8{0} ** MAX_INTERMEDIATES,
            .intermediate_count = 0,
            .osc_data = [_]u8{0} ** MAX_OSC_LEN,
            .osc_len = 0,
            .private_marker = null,
            .utf8_buf = [_]u8{0} ** 4,
            .utf8_len = 0,
            .utf8_expected = 0,
        };
    }

    /// Feed a single byte to the parser and get the resulting action.
    pub fn feed(self: *Parser, byte: u8) Action {
        // C0 control codes are handled anywhere (except within certain states)
        if (byte < 0x20 and self.state != .osc_string and self.state != .dcs_passthrough) {
            return self.handleC0(byte);
        }

        return switch (self.state) {
            .ground => self.stateGround(byte),
            .escape => self.stateEscape(byte),
            .escape_intermediate => self.stateEscapeIntermediate(byte),
            .csi_entry => self.stateCsiEntry(byte),
            .csi_param => self.stateCsiParam(byte),
            .csi_intermediate => self.stateCsiIntermediate(byte),
            .csi_ignore => self.stateCsiIgnore(byte),
            .osc_string => self.stateOscString(byte),
            .dcs_entry => self.stateDcsEntry(byte),
            .dcs_param => self.stateDcsParam(byte),
            .dcs_intermediate => self.stateDcsIntermediate(byte),
            .dcs_passthrough => self.stateDcsPassthrough(byte),
            .dcs_ignore => self.stateDcsIgnore(byte),
            .sos_pm_apc_string => self.stateSosPmApc(byte),
        };
    }

    /// Feed multiple bytes and collect actions into the provided buffer.
    /// Returns the number of actions produced.
    pub fn feedSlice(self: *Parser, bytes: []const u8, actions: []Action) usize {
        var count: usize = 0;
        for (bytes) |byte| {
            const action = self.feed(byte);
            switch (action) {
                .none => {},
                else => {
                    if (count < actions.len) {
                        actions[count] = action;
                        count += 1;
                    }
                },
            }
        }
        return count;
    }

    /// Fast path: scan for printable ASCII bytes that can skip the state machine.
    /// Returns the number of bytes that are simple printable ASCII.
    pub fn scanAsciiRun(bytes: []const u8) usize {
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) {
            const b = bytes[i];
            // Printable ASCII: 0x20..0x7E
            if (b < 0x20 or b > 0x7E) break;
        }
        return i;
    }

    /// Check if the parser is in a valid state (useful for fuzz testing invariants).
    pub fn isValid(self: *const Parser) bool {
        // State must be a valid enum value (always true for Zig enums)
        // Param count must not exceed maximum
        if (self.param_count > MAX_PARAMS) return false;
        if (self.intermediate_count > MAX_INTERMEDIATES) return false;
        if (self.osc_len > MAX_OSC_LEN) return false;
        return true;
    }

    // ─── State Handlers ─────────────────────────────────────────────

    fn handleC0(self: *Parser, byte: u8) Action {
        switch (byte) {
            0x1B => { // ESC
                self.transitionTo(.escape);
                return .{ .none = {} };
            },
            0x00...0x06, 0x08, 0x0E...0x1A, 0x1C...0x1F => {
                return .{ .execute = byte };
            },
            0x07 => { // BEL
                if (self.state == .osc_string) {
                    return self.dispatchOsc();
                }
                return .{ .execute = byte };
            },
            0x09 => return .{ .execute = byte }, // HT (tab)
            0x0A => return .{ .execute = byte }, // LF
            0x0B => return .{ .execute = byte }, // VT
            0x0C => return .{ .execute = byte }, // FF
            0x0D => return .{ .execute = byte }, // CR
            else => return .{ .none = {} },
        }
    }

    fn stateGround(self: *Parser, byte: u8) Action {
        if (byte >= 0x20 and byte <= 0x7E) {
            // Printable ASCII
            return .{ .print = @intCast(byte) };
        } else if (byte >= 0x80 and byte <= 0x9F) {
            // C1 control codes (8-bit)
            return self.handleC1(byte);
        } else if (byte >= 0xA0) {
            // UTF-8 continuation or start
            return self.handleUtf8(byte);
        }
        return .{ .none = {} };
    }

    fn handleC1(self: *Parser, byte: u8) Action {
        switch (byte) {
            0x90 => { // DCS
                self.transitionTo(.dcs_entry);
                return .{ .none = {} };
            },
            0x9B => { // CSI
                self.transitionTo(.csi_entry);
                return .{ .none = {} };
            },
            0x9D => { // OSC
                self.transitionTo(.osc_string);
                return .{ .none = {} };
            },
            0x98, 0x9E, 0x9F => { // SOS, PM, APC
                self.transitionTo(.sos_pm_apc_string);
                return .{ .none = {} };
            },
            else => return .{ .execute = byte },
        }
    }

    fn handleUtf8(self: *Parser, byte: u8) Action {
        if (self.utf8_expected == 0) {
            // Start of new UTF-8 sequence
            if (byte & 0xE0 == 0xC0) {
                self.utf8_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_expected = 2;
            } else if (byte & 0xF0 == 0xE0) {
                self.utf8_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_expected = 3;
            } else if (byte & 0xF8 == 0xF0) {
                self.utf8_buf[0] = byte;
                self.utf8_len = 1;
                self.utf8_expected = 4;
            } else {
                // Invalid UTF-8 start byte — emit replacement character
                return .{ .print = 0xFFFD };
            }
        } else {
            // Continuation byte
            if (byte & 0xC0 == 0x80) {
                self.utf8_buf[self.utf8_len] = byte;
                self.utf8_len += 1;
            } else {
                // Invalid continuation — reset and emit replacement
                self.utf8_expected = 0;
                self.utf8_len = 0;
                return .{ .print = 0xFFFD };
            }
        }

        if (self.utf8_len == self.utf8_expected) {
            // Complete UTF-8 sequence — decode codepoint
            const cp = decodeUtf8(self.utf8_buf[0..self.utf8_len]);
            self.utf8_expected = 0;
            self.utf8_len = 0;
            return .{ .print = cp };
        }

        return .{ .none = {} };
    }

    fn stateEscape(self: *Parser, byte: u8) Action {
        if (byte >= 0x20 and byte <= 0x2F) {
            // Intermediate byte
            self.collectIntermediate(byte);
            self.state = .escape_intermediate;
            return .{ .none = {} };
        } else if (byte == 0x5B) {
            // '[' → CSI
            self.transitionTo(.csi_entry);
            return .{ .none = {} };
        } else if (byte == 0x5D) {
            // ']' → OSC
            self.transitionTo(.osc_string);
            return .{ .none = {} };
        } else if (byte == 0x50) {
            // 'P' → DCS
            self.transitionTo(.dcs_entry);
            return .{ .none = {} };
        } else if (byte == 0x58 or byte == 0x5E or byte == 0x5F) {
            // 'X', '^', '_' → SOS, PM, APC
            self.transitionTo(.sos_pm_apc_string);
            return .{ .none = {} };
        } else if (byte >= 0x30 and byte <= 0x7E) {
            // Final byte — dispatch ESC sequence
            self.state = .ground;
            return .{ .esc_dispatch = .{
                .intermediates = self.intermediates,
                .intermediate_count = self.intermediate_count,
                .final_byte = byte,
            } };
        }
        self.state = .ground;
        return .{ .none = {} };
    }

    fn stateEscapeIntermediate(self: *Parser, byte: u8) Action {
        if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            return .{ .none = {} };
        } else if (byte >= 0x30 and byte <= 0x7E) {
            self.state = .ground;
            return .{ .esc_dispatch = .{
                .intermediates = self.intermediates,
                .intermediate_count = self.intermediate_count,
                .final_byte = byte,
            } };
        }
        self.state = .ground;
        return .{ .none = {} };
    }

    fn stateCsiEntry(self: *Parser, byte: u8) Action {
        if (byte >= 0x30 and byte <= 0x39) {
            // Digit — start collecting parameter
            self.state = .csi_param;
            return self.stateCsiParam(byte);
        } else if (byte == 0x3B) {
            // ';' — empty param, move to next
            self.paramNext();
            self.state = .csi_param;
            return .{ .none = {} };
        } else if (byte == 0x3C or byte == 0x3D or byte == 0x3E or byte == 0x3F) {
            // '<', '=', '>', '?' — private marker
            self.private_marker = byte;
            self.state = .csi_param;
            return .{ .none = {} };
        } else if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            self.state = .csi_intermediate;
            return .{ .none = {} };
        } else if (byte >= 0x40 and byte <= 0x7E) {
            // Final byte (no params)
            return self.dispatchCsi(byte);
        }
        self.state = .csi_ignore;
        return .{ .none = {} };
    }

    fn stateCsiParam(self: *Parser, byte: u8) Action {
        if (byte >= 0x30 and byte <= 0x39) {
            // Digit — accumulate parameter value
            if (self.param_count == 0) self.param_count = 1;
            const idx = self.param_count - 1;
            if (idx < MAX_PARAMS) {
                self.params[idx] = self.params[idx] *| 10 +| @as(u16, byte - 0x30);
            }
            return .{ .none = {} };
        } else if (byte == 0x3B) {
            // ';' — next parameter
            self.paramNext();
            return .{ .none = {} };
        } else if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            self.state = .csi_intermediate;
            return .{ .none = {} };
        } else if (byte >= 0x40 and byte <= 0x7E) {
            return self.dispatchCsi(byte);
        } else if (byte == 0x3A) {
            // ':' — sub-parameter separator (used in SGR colon syntax)
            // For now, treat as parameter separator
            self.paramNext();
            return .{ .none = {} };
        }
        self.state = .csi_ignore;
        return .{ .none = {} };
    }

    fn stateCsiIntermediate(self: *Parser, byte: u8) Action {
        if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            return .{ .none = {} };
        } else if (byte >= 0x40 and byte <= 0x7E) {
            return self.dispatchCsi(byte);
        }
        self.state = .csi_ignore;
        return .{ .none = {} };
    }

    fn stateCsiIgnore(self: *Parser, byte: u8) Action {
        if (byte >= 0x40 and byte <= 0x7E) {
            self.state = .ground;
        }
        return .{ .none = {} };
    }

    fn stateOscString(self: *Parser, byte: u8) Action {
        if (byte == 0x07) {
            // BEL terminates OSC
            return self.dispatchOsc();
        } else if (byte == 0x1B) {
            // ESC — could be ST (\x1b\\)
            // We'll handle the '\' in the next byte via escape state
            return self.dispatchOsc();
        } else if (byte == 0x9C) {
            // ST (8-bit)
            return self.dispatchOsc();
        } else {
            // Collect OSC data
            if (self.osc_len < MAX_OSC_LEN) {
                self.osc_data[self.osc_len] = byte;
                self.osc_len += 1;
            }
            return .{ .none = {} };
        }
    }

    fn stateDcsEntry(self: *Parser, byte: u8) Action {
        if (byte >= 0x30 and byte <= 0x39 or byte == 0x3B) {
            self.state = .dcs_param;
            return self.stateDcsParam(byte);
        } else if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            self.state = .dcs_intermediate;
            return .{ .none = {} };
        } else if (byte >= 0x40 and byte <= 0x7E) {
            self.state = .dcs_passthrough;
            return .{ .dcs_hook = .{
                .params = self.params,
                .param_count = self.param_count,
                .intermediates = self.intermediates,
                .intermediate_count = self.intermediate_count,
                .final_byte = byte,
            } };
        }
        self.state = .dcs_ignore;
        return .{ .none = {} };
    }

    fn stateDcsParam(self: *Parser, byte: u8) Action {
        if (byte >= 0x30 and byte <= 0x39) {
            if (self.param_count == 0) self.param_count = 1;
            const idx = self.param_count - 1;
            if (idx < MAX_PARAMS) {
                self.params[idx] = self.params[idx] *| 10 +| @as(u16, byte - 0x30);
            }
            return .{ .none = {} };
        } else if (byte == 0x3B) {
            self.paramNext();
            return .{ .none = {} };
        } else if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            self.state = .dcs_intermediate;
            return .{ .none = {} };
        } else if (byte >= 0x40 and byte <= 0x7E) {
            self.state = .dcs_passthrough;
            return .{ .dcs_hook = .{
                .params = self.params,
                .param_count = self.param_count,
                .intermediates = self.intermediates,
                .intermediate_count = self.intermediate_count,
                .final_byte = byte,
            } };
        }
        self.state = .dcs_ignore;
        return .{ .none = {} };
    }

    fn stateDcsIntermediate(self: *Parser, byte: u8) Action {
        if (byte >= 0x20 and byte <= 0x2F) {
            self.collectIntermediate(byte);
            return .{ .none = {} };
        } else if (byte >= 0x40 and byte <= 0x7E) {
            self.state = .dcs_passthrough;
            return .{ .dcs_hook = .{
                .params = self.params,
                .param_count = self.param_count,
                .intermediates = self.intermediates,
                .intermediate_count = self.intermediate_count,
                .final_byte = byte,
            } };
        }
        self.state = .dcs_ignore;
        return .{ .none = {} };
    }

    fn stateDcsPassthrough(self: *Parser, byte: u8) Action {
        if (byte == 0x9C or byte == 0x1B) {
            self.state = .ground;
            return .{ .dcs_unhook = {} };
        }
        return .{ .dcs_put = byte };
    }

    fn stateDcsIgnore(self: *Parser, byte: u8) Action {
        if (byte == 0x9C or byte == 0x1B) {
            self.state = .ground;
        }
        return .{ .none = {} };
    }

    fn stateSosPmApc(self: *Parser, byte: u8) Action {
        // Consume until ST
        if (byte == 0x9C or byte == 0x1B) {
            self.state = .ground;
        }
        return .{ .none = {} };
    }

    // ─── Helpers ────────────────────────────────────────────────────

    fn transitionTo(self: *Parser, state: State) void {
        // Clear state when entering a new sequence
        switch (state) {
            .escape => {
                self.param_count = 0;
                self.intermediate_count = 0;
                self.private_marker = null;
                self.params = [_]u16{0} ** MAX_PARAMS;
                self.intermediates = [_]u8{0} ** MAX_INTERMEDIATES;
            },
            .csi_entry => {
                self.param_count = 0;
                self.intermediate_count = 0;
                self.private_marker = null;
                self.params = [_]u16{0} ** MAX_PARAMS;
                self.intermediates = [_]u8{0} ** MAX_INTERMEDIATES;
            },
            .osc_string => {
                self.osc_len = 0;
            },
            .dcs_entry => {
                self.param_count = 0;
                self.intermediate_count = 0;
                self.params = [_]u16{0} ** MAX_PARAMS;
                self.intermediates = [_]u8{0} ** MAX_INTERMEDIATES;
            },
            else => {},
        }
        self.state = state;
    }

    fn collectIntermediate(self: *Parser, byte: u8) void {
        if (self.intermediate_count < MAX_INTERMEDIATES) {
            self.intermediates[self.intermediate_count] = byte;
            self.intermediate_count += 1;
        }
    }

    fn paramNext(self: *Parser) void {
        if (self.param_count < MAX_PARAMS) {
            self.param_count += 1;
            if (self.param_count < MAX_PARAMS) {
                self.params[self.param_count - 1] = 0;
            }
        }
    }

    fn dispatchCsi(self: *Parser, final_byte: u8) Action {
        const action = Action{ .csi_dispatch = .{
            .params = self.params,
            .param_count = self.param_count,
            .intermediates = self.intermediates,
            .intermediate_count = self.intermediate_count,
            .final_byte = final_byte,
            .private_marker = self.private_marker,
        } };
        self.state = .ground;
        return action;
    }

    fn dispatchOsc(self: *Parser) Action {
        const action = Action{ .osc_dispatch = .{
            .data = self.osc_data,
            .len = self.osc_len,
        } };
        self.state = .ground;
        return action;
    }
};

fn decodeUtf8(bytes: []const u8) u21 {
    switch (bytes.len) {
        2 => {
            const cp = (@as(u21, bytes[0] & 0x1F) << 6) |
                @as(u21, bytes[1] & 0x3F);
            return if (cp >= 0x80) cp else 0xFFFD;
        },
        3 => {
            const cp = (@as(u21, bytes[0] & 0x0F) << 12) |
                (@as(u21, bytes[1] & 0x3F) << 6) |
                @as(u21, bytes[2] & 0x3F);
            return if (cp >= 0x800) cp else 0xFFFD;
        },
        4 => {
            const cp = (@as(u21, bytes[0] & 0x07) << 18) |
                (@as(u21, bytes[1] & 0x3F) << 12) |
                (@as(u21, bytes[2] & 0x3F) << 6) |
                @as(u21, bytes[3] & 0x3F);
            return if (cp >= 0x10000 and cp <= 0x10FFFF) cp else 0xFFFD;
        },
        else => return 0xFFFD,
    }
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "parser initial state is ground" {
    const parser = Parser.init();
    try std.testing.expectEqual(State.ground, parser.state);
}

test "parser prints ASCII characters" {
    var parser = Parser.init();
    const action = parser.feed('A');
    switch (action) {
        .print => |cp| try std.testing.expectEqual(@as(u21, 'A'), cp),
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles ESC sequence" {
    var parser = Parser.init();
    _ = parser.feed(0x1B); // ESC
    try std.testing.expectEqual(State.escape, parser.state);

    const action = parser.feed('c'); // ESC c = RIS (reset)
    switch (action) {
        .esc_dispatch => |esc| {
            try std.testing.expectEqual(@as(u8, 'c'), esc.final_byte);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(State.ground, parser.state);
}

test "parser handles CSI cursor movement" {
    var parser = Parser.init();
    // ESC [ 5 A = CUU (cursor up 5)
    _ = parser.feed(0x1B);
    _ = parser.feed('[');
    _ = parser.feed('5');
    const action = parser.feed('A');

    switch (action) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'A'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, 1), csi.param_count);
            try std.testing.expectEqual(@as(u16, 5), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles CSI with multiple params" {
    var parser = Parser.init();
    // ESC [ 10 ; 20 H = CUP (cursor position row 10, col 20)
    const seq = "\x1b[10;20H";
    var last_action: Action = .{ .none = {} };
    for (seq) |byte| {
        const action = parser.feed(byte);
        switch (action) {
            .none => {},
            else => last_action = action,
        }
    }

    switch (last_action) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'H'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, 2), csi.param_count);
            try std.testing.expectEqual(@as(u16, 10), csi.params[0]);
            try std.testing.expectEqual(@as(u16, 20), csi.params[1]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles CSI private mode" {
    var parser = Parser.init();
    // ESC [ ? 1049 h = DECSET alternate screen
    const seq = "\x1b[?1049h";
    var last_action: Action = .{ .none = {} };
    for (seq) |byte| {
        const action = parser.feed(byte);
        switch (action) {
            .none => {},
            else => last_action = action,
        }
    }

    switch (last_action) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'h'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, '?'), csi.private_marker.?);
            try std.testing.expectEqual(@as(u16, 1049), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles SGR bold" {
    var parser = Parser.init();
    // ESC [ 1 m = SGR bold
    const seq = "\x1b[1m";
    var last_action: Action = .{ .none = {} };
    for (seq) |byte| {
        const action = parser.feed(byte);
        switch (action) {
            .none => {},
            else => last_action = action,
        }
    }

    switch (last_action) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final_byte);
            try std.testing.expectEqual(@as(u16, 1), csi.params[0]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles SGR truecolor" {
    var parser = Parser.init();
    // ESC [ 38;2;255;128;0 m = SGR truecolor foreground
    const seq = "\x1b[38;2;255;128;0m";
    var last_action: Action = .{ .none = {} };
    for (seq) |byte| {
        const action = parser.feed(byte);
        switch (action) {
            .none => {},
            else => last_action = action,
        }
    }

    switch (last_action) {
        .csi_dispatch => |csi| {
            try std.testing.expectEqual(@as(u8, 'm'), csi.final_byte);
            try std.testing.expectEqual(@as(u8, 5), csi.param_count);
            try std.testing.expectEqual(@as(u16, 38), csi.params[0]);
            try std.testing.expectEqual(@as(u16, 2), csi.params[1]);
            try std.testing.expectEqual(@as(u16, 255), csi.params[2]);
            try std.testing.expectEqual(@as(u16, 128), csi.params[3]);
            try std.testing.expectEqual(@as(u16, 0), csi.params[4]);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles OSC" {
    var parser = Parser.init();
    // ESC ] 0 ; title BEL = set window title
    const seq = "\x1b]0;My Title\x07";
    var last_action: Action = .{ .none = {} };
    for (seq) |byte| {
        const action = parser.feed(byte);
        switch (action) {
            .none => {},
            else => last_action = action,
        }
    }

    switch (last_action) {
        .osc_dispatch => |osc| {
            const data = osc.data[0..osc.len];
            try std.testing.expectEqualStrings("0;My Title", data);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles control codes" {
    var parser = Parser.init();

    // LF (0x0A)
    const action = parser.feed(0x0A);
    switch (action) {
        .execute => |code| try std.testing.expectEqual(@as(u8, 0x0A), code),
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles UTF-8 two-byte" {
    var parser = Parser.init();
    // é = 0xC3 0xA9
    _ = parser.feed(0xC3);
    const action = parser.feed(0xA9);
    switch (action) {
        .print => |cp| try std.testing.expectEqual(@as(u21, 0xE9), cp), // é
        else => return error.TestUnexpectedResult,
    }
}

test "parser handles UTF-8 three-byte" {
    var parser = Parser.init();
    // 中 = 0xE4 0xB8 0xAD (U+4E2D)
    _ = parser.feed(0xE4);
    _ = parser.feed(0xB8);
    const action = parser.feed(0xAD);
    switch (action) {
        .print => |cp| try std.testing.expectEqual(@as(u21, 0x4E2D), cp),
        else => return error.TestUnexpectedResult,
    }
}

test "parser scanAsciiRun finds run length" {
    try std.testing.expectEqual(@as(usize, 5), Parser.scanAsciiRun("Hello\x1b[1m"));
    try std.testing.expectEqual(@as(usize, 0), Parser.scanAsciiRun("\x1b[1m"));
    try std.testing.expectEqual(@as(usize, 11), Parser.scanAsciiRun("Hello World"));
}

test "parser feedSlice collects actions" {
    var parser = Parser.init();
    var actions: [32]Action = undefined;
    const count = parser.feedSlice("Hi", &actions);
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "parser isValid after init" {
    const parser = Parser.init();
    try std.testing.expect(parser.isValid());
}

test "parser returns to ground after CSI" {
    var parser = Parser.init();
    _ = parser.feed(0x1B);
    _ = parser.feed('[');
    _ = parser.feed('H');
    try std.testing.expectEqual(State.ground, parser.state);
}
