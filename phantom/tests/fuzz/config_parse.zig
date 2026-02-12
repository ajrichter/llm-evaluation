// Fuzz Config Parser — random config files must never crash.
//
// Invariants:
// 1. Parser never crashes on any input
// 2. Parser reports errors cleanly for malformed input
// 3. No memory leaks

const std = @import("std");
const ConfigParser = @import("../../src/config/parser.zig").ConfigParser;

test "fuzz: empty input" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("");
    try std.testing.expectEqual(@as(usize, 0), parser.entryCount());
}

test "fuzz: only comments" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("# comment\n# another\n# and more\n");
    try std.testing.expectEqual(@as(usize, 0), parser.entryCount());
}

test "fuzz: only whitespace" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("   \n\t\t\n  \t  \n");
    try std.testing.expectEqual(@as(usize, 0), parser.entryCount());
}

test "fuzz: lines without equals sign" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("this is not a config line\nneither is this\n");
    try std.testing.expect(parser.hasErrors());
}

test "fuzz: empty key" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(" = value\n");
    try std.testing.expect(parser.hasErrors());
}

test "fuzz: empty value" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("key = \n");
    try std.testing.expectEqual(@as(usize, 1), parser.entryCount());
}

test "fuzz: very long key" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    var line_buf: [2048]u8 = undefined;
    @memset(line_buf[0..1000], 'k');
    @memcpy(line_buf[1000..1009], " = value\n");
    try parser.parse(line_buf[0..1009]);
    try std.testing.expectEqual(@as(usize, 1), parser.entryCount());
}

test "fuzz: very long value" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    var line_buf: [2048]u8 = undefined;
    @memcpy(line_buf[0..6], "key = ");
    @memset(line_buf[6..1006], 'v');
    line_buf[1006] = '\n';
    try parser.parse(line_buf[0..1007]);
    try std.testing.expectEqual(@as(usize, 1), parser.entryCount());
}

test "fuzz: multiple equals signs" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("key = value = with = equals\n");
    // First '=' splits, rest is part of value
    try std.testing.expectEqual(@as(usize, 1), parser.entryCount());
    try std.testing.expectEqualStrings("value = with = equals", parser.getString("key").?);
}

test "fuzz: special characters in values" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\path = /usr/local/bin/program --flag "arg"
        \\cmd = echo 'hello world' | grep hello
        \\special = @#$%^&*()
    );

    try std.testing.expectEqual(@as(usize, 3), parser.entryCount());
}

test "fuzz: mixed valid and invalid lines" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\good = value
        \\bad line
        \\also-good = stuff
        \\another bad line
        \\final = ok
    );

    try std.testing.expectEqual(@as(usize, 3), parser.entryCount());
    try std.testing.expect(parser.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), parser.errors.items.len);
}
