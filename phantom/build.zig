const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // ─── Core Library (libphantom) ───────────────────────────────────────

    const lib = b.addStaticLibrary(.{
        .name = "phantom",
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib.linkLibC();
    b.installArtifact(lib);

    const shared_lib = b.addSharedLibrary(.{
        .name = "phantom",
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    shared_lib.linkLibC();
    b.installArtifact(shared_lib);

    // ─── CLI Binary ─────────────────────────────────────────────────────

    const exe = b.addExecutable(.{
        .name = "phantom",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.linkLibC();
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the Phantom CLI");
    run_step.dependOn(&run_cmd.step);

    // ─── Tests ──────────────────────────────────────────────────────────

    // All tests
    const test_step = b.step("test", "Run all tests");

    // Unit tests for each module
    const test_modules = .{
        .{ "test-terminal", "src/terminal/parser.zig", "Run terminal parser tests" },
        .{ "test-screen", "src/terminal/screen.zig", "Run screen buffer tests" },
        .{ "test-pty", "src/terminal/pty.zig", "Run PTY tests" },
        .{ "test-input", "src/terminal/input.zig", "Run input handling tests" },
        .{ "test-osc", "src/terminal/osc.zig", "Run OSC tests" },
        .{ "test-agent", "src/agent/engine.zig", "Run agent engine tests" },
        .{ "test-provider", "src/agent/provider.zig", "Run provider tests" },
        .{ "test-anthropic", "src/agent/anthropic.zig", "Run Anthropic API tests" },
        .{ "test-streaming", "src/agent/streaming.zig", "Run streaming tests" },
        .{ "test-tools", "src/agent/tools.zig", "Run tool registry tests" },
        .{ "test-permissions", "src/agent/permissions.zig", "Run permission tests" },
        .{ "test-context", "src/agent/context.zig", "Run context assembly tests" },
        .{ "test-conversation", "src/agent/conversation.zig", "Run conversation tests" },
        .{ "test-session", "src/session/store.zig", "Run session store tests" },
        .{ "test-checkpoint", "src/session/checkpoint.zig", "Run checkpoint tests" },
        .{ "test-config", "src/config/parser.zig", "Run config parser tests" },
        .{ "test-config-schema", "src/config/schema.zig", "Run config schema tests" },
        .{ "test-indexer", "src/indexer/watcher.zig", "Run indexer tests" },
    };

    inline for (test_modules) |module| {
        const mod_test = b.addTest(.{
            .root_source_file = b.path(module[1]),
            .target = target,
            .optimize = optimize,
        });
        mod_test.linkLibC();
        const mod_run = b.addRunArtifact(mod_test);
        test_step.dependOn(&mod_run.step);

        const mod_step = b.step(module[0], module[2]);
        mod_step.dependOn(&mod_run.step);
    }

    // Library tests (comprehensive)
    const lib_tests = b.addTest(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib_tests.linkLibC();
    const lib_test_run = b.addRunArtifact(lib_tests);
    test_step.dependOn(&lib_test_run.step);

    // ─── Test Harness Tests ─────────────────────────────────────────────

    const harness_test_step = b.step("test-harness", "Run test harness self-tests");
    const harness_tests = b.addTest(.{
        .root_source_file = b.path("tests/harness/runner.zig"),
        .target = target,
        .optimize = optimize,
    });
    harness_tests.linkLibC();
    const harness_run = b.addRunArtifact(harness_tests);
    harness_test_step.dependOn(&harness_run.step);
    test_step.dependOn(&harness_run.step);

    // ─── Conformance Tests ──────────────────────────────────────────────

    const conformance_step = b.step("test-conformance", "Run conformance test suites");

    const conformance_modules = .{
        .{ "tests/conformance/terminal/vt_basic.zig", "Terminal VT basic conformance" },
        .{ "tests/conformance/agent/tool_dispatch.zig", "Agent tool dispatch conformance" },
    };

    inline for (conformance_modules) |module| {
        const conf_test = b.addTest(.{
            .root_source_file = b.path(module[0]),
            .target = target,
            .optimize = optimize,
        });
        conf_test.linkLibC();
        const conf_run = b.addRunArtifact(conf_test);
        conformance_step.dependOn(&conf_run.step);
        test_step.dependOn(&conf_run.step);
    }

    // ─── Benchmarks ─────────────────────────────────────────────────────

    const bench_step = b.step("bench", "Run performance benchmarks");
    const bench_exe = b.addExecutable(.{
        .name = "phantom-bench",
        .root_source_file = b.path("tests/performance/benchmarks/bench_main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_exe.linkLibC();
    const bench_run = b.addRunArtifact(bench_exe);
    bench_step.dependOn(&bench_run.step);

    // ─── Fuzz ───────────────────────────────────────────────────────────

    const fuzz_step = b.step("fuzz", "Run fuzz tests");
    const fuzz_targets = .{
        .{ "tests/fuzz/vt_input.zig", "fuzz-vt" },
        .{ "tests/fuzz/config_parse.zig", "fuzz-config" },
    };

    inline for (fuzz_targets) |fuzz_target| {
        const fuzz_test = b.addTest(.{
            .root_source_file = b.path(fuzz_target[0]),
            .target = target,
            .optimize = optimize,
        });
        fuzz_test.linkLibC();
        const fuzz_run = b.addRunArtifact(fuzz_test);
        fuzz_step.dependOn(&fuzz_run.step);

        const fuzz_named = b.step(fuzz_target[1], "Fuzz " ++ fuzz_target[1]);
        fuzz_named.dependOn(&fuzz_run.step);
    }
}
