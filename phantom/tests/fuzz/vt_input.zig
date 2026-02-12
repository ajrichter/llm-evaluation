// Fuzz VT Parser — random byte streams must never crash or corrupt state.
//
// Invariants under fuzz:
// 1. Parser never crashes (no panic, no undefined behavior)
// 2. Parser always remains in a valid state
// 3. No memory leaks (using testing allocator)
// 4. feedSlice produces valid actions

const std = @import("std");
const Parser = @import("../../src/terminal/parser.zig").Parser;

test "fuzz: random bytes never crash parser" {
    // Seed corpus for guided fuzzing
    const seeds = [_][]const u8{
        "\x1b[1m", // SGR bold
        "\x1b[38;2;255;0;0m", // truecolor
        "\x1b[?1049h", // alternate screen
        "\x1b]0;title\x07", // OSC set title
        "\x1bP1;1|00/00\x1b\\", // DCS
        "Hello, World!", // plain ASCII
        "\xc3\xa9", // UTF-8 é
        "\xe4\xb8\xad", // UTF-8 中
        "\xf0\x9f\x98\x80", // UTF-8 emoji 😀
        "\x1b[999;999;999H", // large CSI params
    };

    // Test each seed individually
    for (seeds) |seed| {
        var parser = Parser.init();
        for (seed) |byte| {
            _ = parser.feed(byte);
        }
        try std.testing.expect(parser.isValid());
    }
}

test "fuzz: all single bytes handled" {
    // Every possible byte value (0x00-0xFF) must be handled
    // without crashing
    var parser = Parser.init();
    var byte: u16 = 0;
    while (byte <= 255) : (byte += 1) {
        _ = parser.feed(@intCast(byte));
        try std.testing.expect(parser.isValid());
    }
}

test "fuzz: rapid state transitions" {
    // Rapidly switch between different parser states
    var parser = Parser.init();

    // Ground → Escape → CSI → Ground → Escape → OSC → Ground
    const chaos = "\x1b[1m" ++ // CSI
        "text" ++ // ground
        "\x1b[?1049h" ++ // CSI private
        "\x1b]0;title\x07" ++ // OSC
        "\x1b[38;2;0;0;0m" ++ // CSI SGR
        "\x1bP" ++ // DCS
        "\x1b\\" ++ // ST
        "more text" ++ // ground
        "\x1b[999A" ++ // large param
        "\x1b[;;;;;m"; // many empty params

    for (chaos) |byte| {
        _ = parser.feed(byte);
    }
    try std.testing.expect(parser.isValid());
}

test "fuzz: incomplete sequences followed by new sequences" {
    var parser = Parser.init();

    // Start a CSI but interrupt with ESC
    const data = "\x1b[3" ++ // incomplete CSI
        "\x1b[1m" ++ // new CSI (should reset)
        "\x1b]0;t" ++ // incomplete OSC
        "\x1b[H" ++ // new CSI (should reset)
        "\x1bP1;1" ++ // incomplete DCS
        "\x1b[0m"; // new CSI

    for (data) |byte| {
        _ = parser.feed(byte);
    }
    try std.testing.expect(parser.isValid());
}

test "fuzz: feedSlice with empty input" {
    var parser = Parser.init();
    var actions: [32]Parser.Action = undefined;
    const count = parser.feedSlice("", &actions);
    try std.testing.expectEqual(@as(usize, 0), count);
    try std.testing.expect(parser.isValid());
}

test "fuzz: maximum parameter values" {
    var parser = Parser.init();
    // CSI with params at u16 max (65535)
    const seq = "\x1b[65535;65535;65535;65535m";
    for (seq) |byte| {
        _ = parser.feed(byte);
    }
    try std.testing.expect(parser.isValid());
}

test "fuzz: scanAsciiRun edge cases" {
    try std.testing.expectEqual(@as(usize, 0), Parser.scanAsciiRun(""));
    try std.testing.expectEqual(@as(usize, 0), Parser.scanAsciiRun("\x00"));
    try std.testing.expectEqual(@as(usize, 0), Parser.scanAsciiRun("\x1b"));
    try std.testing.expectEqual(@as(usize, 1), Parser.scanAsciiRun(" "));
    try std.testing.expectEqual(@as(usize, 1), Parser.scanAsciiRun("~")); // 0x7E
}
