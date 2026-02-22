// Config Schema — comptime-validated configuration fields.
//
// All valid configuration keys are defined here. The schema is used to:
// 1. Validate config files at load time (unknown keys → warning)
// 2. Generate documentation from source (comptime)
// 3. Provide default values
// 4. Define type constraints

const std = @import("std");

pub const ConfigField = struct {
    key: []const u8,
    description: []const u8,
    field_type: FieldType,
    default: ?[]const u8,
    category: Category,
};

pub const FieldType = enum {
    string,
    integer,
    float,
    boolean,
    keybind,
    color,
    path,
};

pub const Category = enum {
    model,
    appearance,
    agent,
    permissions,
    shell,
    keybindings,
    advanced,
};

/// All valid configuration fields.
/// This is the single source of truth for config keys.
pub const fields = [_]ConfigField{
    // Model
    .{ .key = "model", .description = "Default LLM model to use", .field_type = .string, .default = "claude-sonnet-4-5-20250929", .category = .model },
    .{ .key = "api-key-cmd", .description = "Shell command to retrieve API key", .field_type = .string, .default = null, .category = .model },
    .{ .key = "api-base", .description = "Override API base URL", .field_type = .string, .default = null, .category = .model },

    // Appearance
    .{ .key = "theme", .description = "Color theme name", .field_type = .string, .default = "phantom-dark", .category = .appearance },
    .{ .key = "font-family", .description = "Font family for terminal text", .field_type = .string, .default = "monospace", .category = .appearance },
    .{ .key = "font-size", .description = "Font size in points", .field_type = .integer, .default = "14", .category = .appearance },
    .{ .key = "background-opacity", .description = "Background opacity (0.0 to 1.0)", .field_type = .float, .default = "1.0", .category = .appearance },
    .{ .key = "cursor-shape", .description = "Cursor shape: block, underline, bar", .field_type = .string, .default = "block", .category = .appearance },
    .{ .key = "cursor-blink", .description = "Enable cursor blinking", .field_type = .boolean, .default = "true", .category = .appearance },

    // Agent
    .{ .key = "auto-compact", .description = "Automatically compact context when threshold is reached", .field_type = .boolean, .default = "true", .category = .agent },
    .{ .key = "compact-threshold", .description = "Token count at which auto-compact triggers", .field_type = .integer, .default = "150000", .category = .agent },
    .{ .key = "checkpoint-on-edit", .description = "Create checkpoint before file edits", .field_type = .boolean, .default = "true", .category = .agent },
    .{ .key = "max-subagents", .description = "Maximum concurrent subagents", .field_type = .integer, .default = "4", .category = .agent },
    .{ .key = "thinking-visible", .description = "Show thinking/reasoning tokens", .field_type = .boolean, .default = "false", .category = .agent },

    // Permissions
    .{ .key = "default-permission", .description = "Default permission for unspecified tools: ask, allow, deny", .field_type = .string, .default = "ask", .category = .permissions },
    .{ .key = "allow-bash", .description = "Bash tool permission: always, project, ask, deny", .field_type = .string, .default = "ask", .category = .permissions },
    .{ .key = "allow-file-write", .description = "File write permission: always, project, ask, deny", .field_type = .string, .default = "ask", .category = .permissions },
    .{ .key = "allow-file-read", .description = "File read permission: always, project, ask, deny", .field_type = .string, .default = "always", .category = .permissions },

    // Shell
    .{ .key = "shell", .description = "Default shell program", .field_type = .path, .default = null, .category = .shell },
    .{ .key = "working-directory", .description = "Initial working directory (or 'inherit')", .field_type = .string, .default = "inherit", .category = .shell },

    // Keybindings
    .{ .key = "keybind", .description = "Key binding (key=action format, can appear multiple times)", .field_type = .keybind, .default = null, .category = .keybindings },

    // Advanced
    .{ .key = "scrollback-lines", .description = "Maximum scrollback lines", .field_type = .integer, .default = "10000", .category = .advanced },
    .{ .key = "render-fps", .description = "Target renderer FPS", .field_type = .integer, .default = "60", .category = .advanced },
};

/// Look up a field definition by key. Returns null if the key is not recognized.
pub fn getField(key: []const u8) ?ConfigField {
    for (fields) |field| {
        if (std.mem.eql(u8, field.key, key)) return field;
    }
    return null;
}

/// Check if a key is valid
pub fn isValidKey(key: []const u8) bool {
    return getField(key) != null;
}

/// Get all fields in a category
pub fn fieldsInCategory(category: Category) []const ConfigField {
    // Note: this returns a comptime slice, so it's zero-cost at runtime
    comptime var count: usize = 0;
    comptime {
        for (fields) |f| {
            if (f.category == category) count += 1;
        }
    }
    comptime var result: [count]ConfigField = undefined;
    comptime var i: usize = 0;
    comptime {
        for (fields) |f| {
            if (f.category == category) {
                result[i] = f;
                i += 1;
            }
        }
    }
    return &result;
}

// ─── Tests ──────────────────────────────────────────────────────────────

test "getField returns known fields" {
    const model = getField("model");
    try std.testing.expect(model != null);
    try std.testing.expectEqualStrings("model", model.?.key);
    try std.testing.expectEqual(FieldType.string, model.?.field_type);
    try std.testing.expectEqual(Category.model, model.?.category);
}

test "getField returns null for unknown fields" {
    try std.testing.expect(getField("nonexistent-key") == null);
}

test "isValidKey validates" {
    try std.testing.expect(isValidKey("font-size"));
    try std.testing.expect(isValidKey("model"));
    try std.testing.expect(!isValidKey("unknown"));
}

test "fieldsInCategory returns correct count" {
    const model_fields = fieldsInCategory(.model);
    try std.testing.expect(model_fields.len >= 2); // model, api-key-cmd, api-base

    const appearance_fields = fieldsInCategory(.appearance);
    try std.testing.expect(appearance_fields.len >= 4);
}

test "all fields have descriptions" {
    for (fields) |field| {
        try std.testing.expect(field.description.len > 0);
        try std.testing.expect(field.key.len > 0);
    }
}

test "default values are valid for their types" {
    for (fields) |field| {
        if (field.default) |default_str| {
            switch (field.field_type) {
                .integer => {
                    _ = std.fmt.parseInt(i64, default_str, 10) catch {
                        std.debug.print("Invalid integer default for {s}: {s}\n", .{ field.key, default_str });
                        return error.TestUnexpectedResult;
                    };
                },
                .float => {
                    _ = std.fmt.parseFloat(f64, default_str) catch {
                        std.debug.print("Invalid float default for {s}: {s}\n", .{ field.key, default_str });
                        return error.TestUnexpectedResult;
                    };
                },
                .boolean => {
                    if (!std.mem.eql(u8, default_str, "true") and !std.mem.eql(u8, default_str, "false")) {
                        std.debug.print("Invalid boolean default for {s}: {s}\n", .{ field.key, default_str });
                        return error.TestUnexpectedResult;
                    }
                },
                else => {},
            }
        }
    }
}
