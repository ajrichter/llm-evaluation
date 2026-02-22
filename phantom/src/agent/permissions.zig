// Permissions — Capability-based permission engine.
//
// Controls which tools the agent is allowed to invoke without user
// confirmation. The permission model is layered:
//
// 1. Built-in defaults (read = allow, bash/write/edit = ask)
// 2. Project config (PHANTOM.md or .phantom/config)
// 3. Session overrides (user grants during the session)
//
// Each rule specifies a tool name, a permission level, and a scope.
// The engine evaluates rules in priority order: session > project > always,
// with explicit rules taking precedence over defaults.

const std = @import("std");

// ─── Permission Types ───────────────────────────────────────────────────

/// The permission level for a tool invocation.
pub const Permission = enum {
    /// Tool may be executed without user confirmation.
    allow,
    /// Tool must not be executed.
    deny,
    /// The user must be prompted for confirmation.
    ask,

    pub fn toString(self: Permission) []const u8 {
        return switch (self) {
            .allow => "allow",
            .deny => "deny",
            .ask => "ask",
        };
    }
};

/// Scope defines when a permission rule applies.
pub const Scope = enum {
    /// The rule applies globally across all projects and sessions.
    always,
    /// The rule applies only to the current project directory.
    project,
    /// The rule applies only to the current interactive session.
    session,

    pub fn toString(self: Scope) []const u8 {
        return switch (self) {
            .always => "always",
            .project => "project",
            .session => "session",
        };
    }

    /// Higher priority scopes override lower. Session > project > always.
    pub fn priority(self: Scope) u8 {
        return switch (self) {
            .always => 0,
            .project => 1,
            .session => 2,
        };
    }
};

/// A single permission rule binding a tool name to a permission at a scope.
pub const PermissionRule = struct {
    /// The tool name this rule applies to, or "*" for all tools.
    tool_name: []const u8,
    /// The permission level.
    permission: Permission,
    /// The scope at which this rule was defined.
    scope: Scope,
};

/// Context provided when checking a permission, allowing rules to consider
/// the execution environment.
pub const PermissionContext = struct {
    /// The working directory of the current project.
    project_dir: ?[]const u8 = null,
    /// Whether the session is interactive (has a TTY).
    interactive: bool = true,
    /// Path being operated on (for file tools).
    target_path: ?[]const u8 = null,
};

// ─── Permission Engine ──────────────────────────────────────────────────

/// Maximum number of permission rules.
const MAX_RULES = 128;

/// The permission engine evaluates rules to determine whether a tool
/// invocation should be allowed, denied, or requires user confirmation.
pub const PermissionEngine = struct {
    rules: [MAX_RULES]PermissionRule,
    rule_count: usize,
    /// The default permission for tools with no matching rule.
    default_permission: Permission,
    allocator: std.mem.Allocator,

    /// Initialize the permission engine with a default permission level.
    pub fn init(allocator: std.mem.Allocator, default_permission: Permission) PermissionEngine {
        return .{
            .rules = undefined,
            .rule_count = 0,
            .default_permission = default_permission,
            .allocator = allocator,
        };
    }

    /// Initialize with built-in default rules for standard tools.
    pub fn initWithDefaults(allocator: std.mem.Allocator) PermissionEngine {
        var engine = init(allocator, .ask);
        // Read is generally safe — allow by default
        engine.addRuleUnchecked(.{ .tool_name = "read", .permission = .allow, .scope = .always });
        engine.addRuleUnchecked(.{ .tool_name = "search", .permission = .allow, .scope = .always });
        // Mutating tools require confirmation
        engine.addRuleUnchecked(.{ .tool_name = "bash", .permission = .ask, .scope = .always });
        engine.addRuleUnchecked(.{ .tool_name = "edit", .permission = .ask, .scope = .always });
        engine.addRuleUnchecked(.{ .tool_name = "write", .permission = .ask, .scope = .always });
        return engine;
    }

    /// Add a permission rule. Returns error if the rules array is full.
    pub fn addRule(self: *PermissionEngine, rule: PermissionRule) !void {
        if (self.rule_count >= MAX_RULES) return error.OutOfMemory;
        self.rules[self.rule_count] = rule;
        self.rule_count += 1;
    }

    /// Internal: add a rule without error checking (used during init).
    fn addRuleUnchecked(self: *PermissionEngine, rule: PermissionRule) void {
        if (self.rule_count < MAX_RULES) {
            self.rules[self.rule_count] = rule;
            self.rule_count += 1;
        }
    }

    /// Check the permission for a tool invocation.
    ///
    /// Evaluates all matching rules and returns the one with the highest
    /// scope priority. If no rules match, returns the default permission.
    pub fn checkPermission(self: *const PermissionEngine, tool_name: []const u8, context: PermissionContext) Permission {
        _ = context; // Reserved for future path-based and project-based rules

        var best_match: ?PermissionRule = null;
        var best_priority: u8 = 0;

        for (self.rules[0..self.rule_count]) |rule| {
            const matches = std.mem.eql(u8, rule.tool_name, tool_name) or
                std.mem.eql(u8, rule.tool_name, "*");

            if (matches) {
                const priority = rule.scope.priority();
                // Exact name match has higher precedence than wildcard at same scope
                const is_exact = std.mem.eql(u8, rule.tool_name, tool_name);
                const effective_priority = if (is_exact) priority + 10 else priority;

                if (best_match == null or effective_priority > best_priority) {
                    best_match = rule;
                    best_priority = effective_priority;
                }
            }
        }

        if (best_match) |rule| {
            return rule.permission;
        }

        return self.default_permission;
    }

    /// Check if a tool is allowed (returns true for .allow, false otherwise).
    pub fn isAllowed(self: *const PermissionEngine, tool_name: []const u8, context: PermissionContext) bool {
        return self.checkPermission(tool_name, context) == .allow;
    }

    /// Check if a tool is denied (returns true for .deny, false otherwise).
    pub fn isDenied(self: *const PermissionEngine, tool_name: []const u8, context: PermissionContext) bool {
        return self.checkPermission(tool_name, context) == .deny;
    }

    /// Grant a session-level permission for a tool (e.g., user says "yes").
    pub fn grantSession(self: *PermissionEngine, tool_name: []const u8) !void {
        try self.addRule(.{
            .tool_name = tool_name,
            .permission = .allow,
            .scope = .session,
        });
    }

    /// Deny a tool for the remainder of the session.
    pub fn denySession(self: *PermissionEngine, tool_name: []const u8) !void {
        try self.addRule(.{
            .tool_name = tool_name,
            .permission = .deny,
            .scope = .session,
        });
    }

    /// Return the total number of rules.
    pub fn ruleCount(self: *const PermissionEngine) usize {
        return self.rule_count;
    }

    /// Clear all session-scoped rules (e.g., on session reset).
    pub fn clearSessionRules(self: *PermissionEngine) void {
        var write_idx: usize = 0;
        for (self.rules[0..self.rule_count]) |rule| {
            if (rule.scope != .session) {
                self.rules[write_idx] = rule;
                write_idx += 1;
            }
        }
        self.rule_count = write_idx;
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────

test "PermissionEngine default permission is returned for unknown tools" {
    const allocator = std.testing.allocator;
    const engine = PermissionEngine.init(allocator, .ask);

    const perm = engine.checkPermission("unknown_tool", .{});
    try std.testing.expectEqual(Permission.ask, perm);
}

test "PermissionEngine default deny returns deny for unknown tools" {
    const allocator = std.testing.allocator;
    const engine = PermissionEngine.init(allocator, .deny);

    const perm = engine.checkPermission("anything", .{});
    try std.testing.expectEqual(Permission.deny, perm);
}

test "PermissionEngine explicit rule overrides default" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .deny);

    try engine.addRule(.{
        .tool_name = "read",
        .permission = .allow,
        .scope = .always,
    });

    try std.testing.expectEqual(Permission.allow, engine.checkPermission("read", .{}));
    try std.testing.expectEqual(Permission.deny, engine.checkPermission("bash", .{}));
}

test "PermissionEngine session scope overrides project and always" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .deny);

    // Always scope: deny bash
    try engine.addRule(.{
        .tool_name = "bash",
        .permission = .deny,
        .scope = .always,
    });

    // Project scope: ask bash
    try engine.addRule(.{
        .tool_name = "bash",
        .permission = .ask,
        .scope = .project,
    });

    // Session scope: allow bash (highest priority)
    try engine.addRule(.{
        .tool_name = "bash",
        .permission = .allow,
        .scope = .session,
    });

    try std.testing.expectEqual(Permission.allow, engine.checkPermission("bash", .{}));
}

test "PermissionEngine wildcard rule applies to all tools" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .deny);

    try engine.addRule(.{
        .tool_name = "*",
        .permission = .allow,
        .scope = .always,
    });

    try std.testing.expectEqual(Permission.allow, engine.checkPermission("bash", .{}));
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("read", .{}));
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("any_tool", .{}));
}

test "PermissionEngine exact name takes precedence over wildcard at same scope" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .deny);

    // Wildcard allow
    try engine.addRule(.{
        .tool_name = "*",
        .permission = .allow,
        .scope = .always,
    });

    // Explicit deny for bash at same scope
    try engine.addRule(.{
        .tool_name = "bash",
        .permission = .deny,
        .scope = .always,
    });

    // bash should be denied (explicit > wildcard)
    try std.testing.expectEqual(Permission.deny, engine.checkPermission("bash", .{}));
    // Other tools should still be allowed
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("read", .{}));
}

test "PermissionEngine initWithDefaults sets expected rules" {
    const allocator = std.testing.allocator;
    const engine = PermissionEngine.initWithDefaults(allocator);

    // Read and search should be allowed
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("read", .{}));
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("search", .{}));

    // Mutating tools should require confirmation
    try std.testing.expectEqual(Permission.ask, engine.checkPermission("bash", .{}));
    try std.testing.expectEqual(Permission.ask, engine.checkPermission("edit", .{}));
    try std.testing.expectEqual(Permission.ask, engine.checkPermission("write", .{}));

    // Unknown tools fall back to default (ask)
    try std.testing.expectEqual(Permission.ask, engine.checkPermission("custom_tool", .{}));
}

test "PermissionEngine grantSession allows a previously denied tool" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .deny);

    try std.testing.expectEqual(Permission.deny, engine.checkPermission("bash", .{}));

    try engine.grantSession("bash");
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("bash", .{}));
}

test "PermissionEngine denySession denies a previously allowed tool" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .allow);

    try std.testing.expectEqual(Permission.allow, engine.checkPermission("bash", .{}));

    try engine.denySession("bash");
    try std.testing.expectEqual(Permission.deny, engine.checkPermission("bash", .{}));
}

test "PermissionEngine clearSessionRules removes only session rules" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .deny);

    // Add an always rule
    try engine.addRule(.{
        .tool_name = "read",
        .permission = .allow,
        .scope = .always,
    });

    // Add a session rule
    try engine.grantSession("bash");

    try std.testing.expectEqual(@as(usize, 2), engine.ruleCount());

    engine.clearSessionRules();

    try std.testing.expectEqual(@as(usize, 1), engine.ruleCount());
    // read (always) should still be allowed
    try std.testing.expectEqual(Permission.allow, engine.checkPermission("read", .{}));
    // bash session grant should be gone, falls back to default deny
    try std.testing.expectEqual(Permission.deny, engine.checkPermission("bash", .{}));
}

test "PermissionEngine isAllowed and isDenied helpers" {
    const allocator = std.testing.allocator;
    var engine = PermissionEngine.init(allocator, .ask);

    try engine.addRule(.{ .tool_name = "read", .permission = .allow, .scope = .always });
    try engine.addRule(.{ .tool_name = "forbidden", .permission = .deny, .scope = .always });

    try std.testing.expect(engine.isAllowed("read", .{}));
    try std.testing.expect(!engine.isAllowed("forbidden", .{}));
    try std.testing.expect(engine.isDenied("forbidden", .{}));
    try std.testing.expect(!engine.isDenied("read", .{}));
}

test "Permission.toString produces correct strings" {
    try std.testing.expectEqualStrings("allow", Permission.allow.toString());
    try std.testing.expectEqualStrings("deny", Permission.deny.toString());
    try std.testing.expectEqualStrings("ask", Permission.ask.toString());
}

test "Scope.priority ordering" {
    try std.testing.expect(Scope.session.priority() > Scope.project.priority());
    try std.testing.expect(Scope.project.priority() > Scope.always.priority());
}
