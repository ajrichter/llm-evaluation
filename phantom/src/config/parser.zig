// Config Parser — Ghostty-style key-value configuration.
//
// Format: simple key = value pairs, one per line.
// Comments start with #. Empty lines are ignored.
// No TOML/YAML/JSON — just plain text.
//
// Example:
//   # Model settings
//   model = claude-sonnet-4-5-20250929
//   font-size = 14
//   keybind = ctrl+r=search_history

const std = @import("std");

pub const ConfigValue = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
};

pub const ConfigEntry = struct {
    key: []const u8,
    value: []const u8,
    line_number: usize,
};

pub const ParseError = struct {
    line_number: usize,
    message: []const u8,
};

pub const ConfigParser = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMap(ConfigValue),
    raw_entries: std.ArrayList(ConfigEntry),
    errors: std.ArrayList(ParseError),

    pub fn init(allocator: std.mem.Allocator) ConfigParser {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(ConfigValue).init(allocator),
            .raw_entries = std.ArrayList(ConfigEntry).init(allocator),
            .errors = std.ArrayList(ParseError).init(allocator),
        };
    }

    pub fn deinit(self: *ConfigParser) void {
        // Free all stored keys and string values
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            switch (entry.value_ptr.*) {
                .string => |s| self.allocator.free(s),
                else => {},
            }
        }
        self.entries.deinit();

        for (self.raw_entries.items) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        self.raw_entries.deinit();

        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit();
    }

    /// Parse a config file from a string.
    pub fn parse(self: *ConfigParser, source: []const u8) !void {
        var line_number: usize = 0;
        var line_iter = std.mem.splitScalar(u8, source, '\n');

        while (line_iter.next()) |raw_line| {
            line_number += 1;
            const line = std.mem.trim(u8, raw_line, " \t\r");

            // Skip empty lines and comments
            if (line.len == 0 or line[0] == '#') continue;

            // Find the '=' separator
            const eq_pos = std.mem.indexOfScalar(u8, line, '=') orelse {
                const msg = try std.fmt.allocPrint(self.allocator, "missing '=' in key-value pair", .{});
                try self.errors.append(.{ .line_number = line_number, .message = msg });
                continue;
            };

            const raw_key = std.mem.trim(u8, line[0..eq_pos], " \t");
            const raw_value = std.mem.trim(u8, line[eq_pos + 1 ..], " \t");

            if (raw_key.len == 0) {
                const msg = try std.fmt.allocPrint(self.allocator, "empty key", .{});
                try self.errors.append(.{ .line_number = line_number, .message = msg });
                continue;
            }

            // Store raw entry
            const key_copy = try self.allocator.dupe(u8, raw_key);
            const val_copy = try self.allocator.dupe(u8, raw_value);
            try self.raw_entries.append(.{
                .key = key_copy,
                .value = val_copy,
                .line_number = line_number,
            });

            // Parse value type and store in typed map
            const map_key = try self.allocator.dupe(u8, raw_key);
            const config_val = parseValue(self.allocator, raw_value) catch |err| {
                _ = err;
                const msg = try std.fmt.allocPrint(self.allocator, "invalid value for key '{s}'", .{raw_key});
                try self.errors.append(.{ .line_number = line_number, .message = msg });
                self.allocator.free(map_key);
                continue;
            };

            // If key already exists, remove old entry
            if (self.entries.fetchRemove(raw_key)) |old| {
                self.allocator.free(old.key);
                switch (old.value) {
                    .string => |s| self.allocator.free(s),
                    else => {},
                }
            }

            try self.entries.put(map_key, config_val);
        }
    }

    /// Parse a config file from disk.
    pub fn parseFile(self: *ConfigParser, path: []const u8) !void {
        const file = try std.fs.cwd().openFile(path, .{});
        defer file.close();

        const source = try file.readToEndAlloc(self.allocator, 1024 * 1024); // 1MB max
        defer self.allocator.free(source);

        try self.parse(source);
    }

    /// Get a string value.
    pub fn getString(self: *const ConfigParser, key: []const u8) ?[]const u8 {
        const val = self.entries.get(key) orelse return null;
        return switch (val) {
            .string => |s| s,
            else => null,
        };
    }

    /// Get an integer value.
    pub fn getInt(self: *const ConfigParser, key: []const u8) ?i64 {
        const val = self.entries.get(key) orelse return null;
        return switch (val) {
            .integer => |i| i,
            else => null,
        };
    }

    /// Get a boolean value.
    pub fn getBool(self: *const ConfigParser, key: []const u8) ?bool {
        const val = self.entries.get(key) orelse return null;
        return switch (val) {
            .boolean => |b| b,
            else => null,
        };
    }

    /// Get a float value.
    pub fn getFloat(self: *const ConfigParser, key: []const u8) ?f64 {
        const val = self.entries.get(key) orelse return null;
        return switch (val) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }

    /// Get raw entry count
    pub fn entryCount(self: *const ConfigParser) usize {
        return self.entries.count();
    }

    /// Check if there were parse errors
    pub fn hasErrors(self: *const ConfigParser) bool {
        return self.errors.items.len > 0;
    }
};

fn parseValue(allocator: std.mem.Allocator, raw: []const u8) !ConfigValue {
    if (raw.len == 0) return ConfigValue{ .string = try allocator.dupe(u8, "") };

    // Boolean
    if (std.mem.eql(u8, raw, "true")) return ConfigValue{ .boolean = true };
    if (std.mem.eql(u8, raw, "false")) return ConfigValue{ .boolean = false };

    // Integer
    if (std.fmt.parseInt(i64, raw, 10)) |int_val| {
        return ConfigValue{ .integer = int_val };
    } else |_| {}

    // Float
    if (std.fmt.parseFloat(f64, raw)) |float_val| {
        return ConfigValue{ .float = float_val };
    } else |_| {}

    // String (default)
    return ConfigValue{ .string = try allocator.dupe(u8, raw) };
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "ConfigParser parses key-value pairs" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\# Comment
        \\model = claude-sonnet-4-5-20250929
        \\font-size = 14
        \\background-opacity = 0.95
        \\auto-compact = true
    );

    try std.testing.expect(!parser.hasErrors());
    try std.testing.expectEqual(@as(usize, 4), parser.entryCount());

    try std.testing.expectEqualStrings("claude-sonnet-4-5-20250929", parser.getString("model").?);
    try std.testing.expectEqual(@as(i64, 14), parser.getInt("font-size").?);
    try std.testing.expectEqual(@as(f64, 0.95), parser.getFloat("background-opacity").?);
    try std.testing.expectEqual(true, parser.getBool("auto-compact").?);
}

test "ConfigParser skips comments and empty lines" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\# This is a comment
        \\
        \\  # Indented comment
        \\key = value
        \\
    );

    try std.testing.expectEqual(@as(usize, 1), parser.entryCount());
    try std.testing.expectEqualStrings("value", parser.getString("key").?);
}

test "ConfigParser handles boolean values" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\enabled = true
        \\disabled = false
    );

    try std.testing.expectEqual(true, parser.getBool("enabled").?);
    try std.testing.expectEqual(false, parser.getBool("disabled").?);
}

test "ConfigParser reports errors for malformed lines" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\good = value
        \\this has no equals sign
        \\also-good = stuff
    );

    try std.testing.expect(parser.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), parser.errors.items[0].line_number);
}

test "ConfigParser handles duplicate keys (last wins)" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\key = first
        \\key = second
    );

    try std.testing.expectEqualStrings("second", parser.getString("key").?);
}

test "ConfigParser returns null for missing keys" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse("key = value");

    try std.testing.expect(parser.getString("nonexistent") == null);
    try std.testing.expect(parser.getInt("nonexistent") == null);
    try std.testing.expect(parser.getBool("nonexistent") == null);
}

test "ConfigParser handles spaces around separators" {
    const allocator = std.testing.allocator;
    var parser = ConfigParser.init(allocator);
    defer parser.deinit();

    try parser.parse(
        \\  key1  =  value1
        \\key2=value2
    );

    try std.testing.expectEqualStrings("value1", parser.getString("key1").?);
    try std.testing.expectEqualStrings("value2", parser.getString("key2").?);
}
