// Phantom CLI — entry point
//
// Launches the interactive AI shell. Parses CLI arguments, loads config,
// initializes the terminal and agent, then enters the main event loop.

const std = @import("std");
const lib = @import("lib.zig");

const Args = struct {
    config_path: ?[]const u8 = null,
    api_base: ?[]const u8 = null,
    model: ?[]const u8 = null,
    headless: bool = false,
    no_color: bool = false,
    no_history: bool = false,
    no_index: bool = false,
    working_dir: ?[]const u8 = null,
    help: bool = false,
    version: bool = false,
};

fn parseArgs(allocator: std.mem.Allocator) !Args {
    _ = allocator;
    var args = Args{};
    var arg_iter = std.process.args();
    _ = arg_iter.next(); // skip program name

    while (arg_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            args.help = true;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            args.version = true;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            args.headless = true;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            args.no_color = true;
        } else if (std.mem.eql(u8, arg, "--no-history")) {
            args.no_history = true;
        } else if (std.mem.eql(u8, arg, "--no-index")) {
            args.no_index = true;
        } else if (std.mem.eql(u8, arg, "--config")) {
            args.config_path = arg_iter.next();
        } else if (std.mem.eql(u8, arg, "--api-base")) {
            args.api_base = arg_iter.next();
        } else if (std.mem.eql(u8, arg, "--model")) {
            args.model = arg_iter.next();
        } else if (std.mem.eql(u8, arg, "--working-dir")) {
            args.working_dir = arg_iter.next();
        }
    }
    return args;
}

fn printUsage(writer: anytype) !void {
    try writer.writeAll(
        \\Usage: phantom [options]
        \\
        \\A GPU-accelerated interactive shell for agentic AI coding.
        \\
        \\Options:
        \\  -h, --help              Show this help message
        \\  -v, --version           Show version
        \\  --headless              Run without GPU renderer (for testing)
        \\  --no-color              Disable colors
        \\  --no-history            Don't persist or load prompt history
        \\  --no-index              Disable background indexer
        \\  --config <path>         Override config file location
        \\  --api-base <url>        Override LLM API base URL
        \\  --model <name>          Override model name
        \\  --working-dir <path>    Set working directory
        \\
        \\Interactive commands:
        \\  /help                   Show available slash commands
        \\  /clear                  Clear conversation history
        \\  /compact                Summarize and compress context
        \\  /model <name>           Switch active model
        \\  /config                 Open configuration
        \\  /rewind [n]             Rewind to checkpoint
        \\  /status                 Show session statistics
        \\  /export <format>        Export conversation (json, md)
        \\  !<command>              Execute bash command directly
        \\
    );
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const stdout = std.io.getStdOut().writer();
    const args = try parseArgs(allocator);

    if (args.version) {
        try stdout.print("phantom {s}\n", .{lib.version_string});
        return;
    }

    if (args.help) {
        try printUsage(stdout);
        return;
    }

    // Load configuration
    const config_path = args.config_path orelse getDefaultConfigPath(allocator);
    _ = config_path;

    // Display startup banner
    try stdout.writeAll(
        \\
        \\ ██████╗ ██╗  ██╗ █████╗ ███╗   ██╗████████╗ ██████╗ ███╗   ███╗
        \\ ██╔══██╗██║  ██║██╔══██╗████╗  ██║╚══██╔══╝██╔═══██╗████╗ ████║
        \\ ██████╔╝███████║███████║██╔██╗ ██║   ██║   ██║   ██║██╔████╔██║
        \\ ██╔═══╝ ██╔══██║██╔══██║██║╚██╗██║   ██║   ██║   ██║██║╚██╔╝██║
        \\ ██║     ██║  ██║██║  ██║██║ ╚████║   ██║   ╚██████╔╝██║ ╚═╝ ██║
        \\ ╚═╝     ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝   ╚═╝    ╚═════╝ ╚═╝     ╚═╝
        \\
    );
    try stdout.print(" v{s} | AI-native terminal shell\n\n", .{lib.version_string});

    // TODO: Initialize terminal emulation
    // TODO: Initialize agent engine
    // TODO: Initialize session store
    // TODO: Initialize background indexer
    // TODO: Enter main event loop

    try stdout.writeAll("Phantom is not yet fully implemented. Run `zig build test` to run the test suite.\n");
}

fn getDefaultConfigPath(allocator: std.mem.Allocator) ?[]const u8 {
    _ = allocator;
    // TODO: Use XDG_CONFIG_HOME or ~/.config/phantom/config
    return null;
}

test "parse args: empty" {
    // parseArgs reads from std.process.args which isn't testable directly.
    // Agent conformance tests will exercise CLI arg parsing via process spawning.
}
