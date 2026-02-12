# CLI Testing Best Practices

Research and patterns drawn from Ghostty, codex-cli, Alacritty, WezTerm, and kitty — adapted for Phantom's Zig implementation.

---

## 1. VT/Terminal Conformance Testing

### Source-of-Truth Hierarchy

Ghostty defines a clear priority order for "correct behavior." Phantom should adopt the same:

1. **Published standards** (ECMA-48, ANSI X3.64)
2. **xterm behavior** (the de facto standard)
3. **Other popular terminals** (kitty, Alacritty, WezTerm)

When standards disagree with xterm, document the deviation and follow the standard. When xterm disagrees with other terminals, follow xterm.

### Conformance Test Structure (Ghostty Pattern)

Store named conformance tests as standalone files that can be replayed in any terminal:

```
tests/conformance/terminal/
├── csi_cursor_movement.txt     # Raw byte sequences + expected state
├── sgr_color_256.txt
├── sgr_color_truecolor.txt
├── alternate_screen.txt
├── scrollback_limits.txt
├── kitty_keyboard.txt
└── ...
```

Each test file contains:
- Input byte sequence (the VT escape sequence to feed)
- Expected terminal state after processing (screen grid, cursor position, attributes)

Build system integration:
```bash
# Run all conformance tests
zig build test-conformance

# Run a specific named conformance test
zig build test-conformance -- --name csi_cursor_movement
```

### Parser Testing (Separate from Terminal State)

Follow Ghostty and Alacritty's pattern: the VT parser emits **actions**, not side effects. Test the parser in isolation by asserting on emitted actions, then test terminal state separately.

```zig
// Parser test: verify emitted actions
test "CSI bold sequence" {
    var parser = VtParser.init();
    const actions = parser.feed("\x1b[1m");
    try expectEqual(actions[0], .{ .sgr = .{ .bold = true } });
}

// Terminal test: verify state change
test "bold attribute applied to screen" {
    var terminal = Terminal.init(80, 24, std.testing.allocator);
    defer terminal.deinit();
    terminal.feed("\x1b[1mHello");
    const cell = terminal.screen.getCell(0, 0);
    try expect(cell.attrs.bold);
    try expectEqual(cell.char, 'H');
}
```

### SIMD vs. Scalar Dual Testing

Ghostty maintains both SIMD and scalar code paths. Both must produce identical results:

```zig
test "SIMD and scalar produce identical output" {
    const input = loadFixture("large_mixed_output.bin");
    const scalar_result = parseScalar(input);
    const simd_result = parseSIMD(input);
    try expectEqualSlices(Action, scalar_result, simd_result);
}
```

### vttest Integration

[vttest](https://invisible-island.net/vttest/) is the classic VT terminal conformance test program. Run it periodically and track passing tests:

- Track conformance via a GitHub issue (Alacritty uses [#240](https://github.com/alacritty/alacritty/issues/240))
- Don't block CI on vttest (many tests require visual inspection)
- Use it as a regression detection tool during development

### Round-Trip Testing (WezTerm Pattern)

WezTerm's `termwiz` crate can decode escape sequences AND re-encode them. This enables round-trip property testing:

```zig
test "round-trip VT sequence" {
    const input = "\x1b[38;2;255;128;0m";  // truecolor foreground
    const parsed = try parser.decode(input);
    const reencoded = try encoder.encode(parsed);
    try expectEqualStrings(input, reencoded);
}
```

This catches subtle parsing bugs where the parser accepts a sequence but misinterprets a parameter.

---

## 2. LLM API Mocking (codex-cli Pattern)

### SSE Mock Server Architecture

codex-cli's test infrastructure is the reference. Key patterns:

**1. Scripted response sequences with `mount_sse*` helpers:**

```zig
const server = try MockLLMServer.init(.{ .port = 0 });
defer server.deinit();

// Mount a scripted SSE response
try server.mountSSE(&.{
    ev_response_created("resp_001"),
    ev_text_delta("I'll help you with that."),
    ev_function_call("bash", .{ .command = "ls -la" }),
    ev_completed(),
});
```

**2. Request capture and typed assertion:**

```zig
// After running the agent against the mock...
const req = server.getLastRequest();
try expectEqualStrings("claude-sonnet-4-5-20250929", req.model);
try expect(req.messages.len == 1);
try expectEqualStrings("fix the bug", req.messages[0].content);
try expect(req.tools.len > 0);  // tools were included
```

**3. Error simulation:**

```zig
// Simulate rate limiting
try server.mountError(.{ .status = 429, .retry_after = 1 });

// Simulate network failure (close connection mid-stream)
try server.mountPartialResponse(&.{
    ev_text_delta("I'll help"),
    ev_disconnect(),  // Server drops connection here
});

// Simulate malformed JSON
try server.mountRaw("data: {invalid json\n\n");
```

**4. Base URL redirection (zero code changes in the tool under test):**

```zig
var agent = try Agent.init(.{
    .api_base = server.url(),  // Points to localhost mock
    .api_key = "test-key",
});
```

### Fixture-Based Regression Tests

Store complete scripted conversations as fixtures:

```
tests/harness/fixtures/conversations/
├── simple_greeting.json          # Single turn, text only
├── file_edit_workflow.json       # Multi-turn with Edit tool
├── bash_execution.json           # Tool use with output streaming
├── permission_denied.json        # Permission engine blocks a tool
├── error_recovery.json           # Network error mid-conversation
└── compaction.json               # Conversation exceeds token limit
```

Each fixture contains:
- Scripted API responses (what the mock server returns)
- Expected agent behavior (which tools are called, in what order)
- Expected terminal output (what the user sees)
- Expected filesystem state (for file-editing tests)

---

## 3. E2E Testing for Interactive Terminal Apps

### Separate Model from UI

This is the single most important architectural decision for testability:

- **Model tests** verify: "when the user does X, the application state becomes Y"
- **UI tests** verify: "when the application state is Y, the screen looks like Z"

This means the agent engine, tool dispatch, permission engine, and session store can all be tested without launching a GUI or rendering a single frame.

### PTY-Based E2E Testing

For tests that must exercise the full stack (input -> agent -> tool -> output -> render):

```zig
test "e2e: agent edits a file" {
    // Set up virtual filesystem with a test project
    var vfs = try VirtualFS.fromFixture("small_project");
    defer vfs.deinit();

    // Start phantom in headless mode with mock LLM server
    var phantom = try Phantom.initHeadless(.{
        .api_base = mock_server.url(),
        .working_dir = vfs.root(),
    });
    defer phantom.deinit();

    // Send input
    try phantom.sendInput("Fix the typo in main.py\n");

    // Wait for agent to complete (mock server returns Edit tool call)
    try phantom.waitForIdle(5000);  // 5s timeout

    // Assert file was modified
    const contents = try vfs.readFile("main.py");
    try expect(std.mem.indexOf(u8, contents, "def main():") != null);

    // Assert screen shows the diff
    const screen = phantom.captureScreen();
    try expect(screen.containsText("Edit main.py"));
}
```

### Headless Mode

Phantom should have a `--headless` flag (or programmatic mode) that:
- Skips GPU renderer initialization
- Writes terminal state to an in-memory buffer
- Accepts input via API instead of keyboard
- Enables deterministic testing without a display server

### Input Replay Helper

Pre-recorded input sequences for reproducible testing:

```zig
const replay = try InputReplay.fromFile("tests/fixtures/input/edit_workflow.json");
while (replay.next()) |event| {
    switch (event) {
        .key => |k| phantom.sendKey(k),
        .text => |t| phantom.sendText(t),
        .delay => |ms| std.time.sleep(ms * std.time.ns_per_ms),
        .resize => |s| phantom.resize(s.cols, s.rows),
    }
}
```

### Screen Capture and Assertion

```zig
const screen = phantom.captureScreen();

// Text-based assertions (preferred — resilient to style changes)
try expect(screen.containsText("Phantom ready"));
try expect(screen.lineContains(0, "phantom v0.1.0"));

// Cell-based assertions (when attributes matter)
const cell = screen.getCell(5, 0);
try expect(cell.attrs.bold);
try expectEqual(cell.fg, Color.green);

// Snapshot comparison (for visual regression)
try screen.assertMatchesSnapshot("tests/snapshots/startup_screen.txt");
```

### Flags for Testability

Add these flags/modes for testing convenience (and they're good UX too):

| Flag | Purpose |
|------|---------|
| `--headless` | No GPU renderer, in-memory screen buffer |
| `--no-color` | Disable colors (for text-based assertion) |
| `--json` | Output tool results as JSON (machine-readable) |
| `--api-base <url>` | Redirect LLM API calls (for mock server) |
| `--config <path>` | Override config file location |
| `--no-history` | Don't persist or load prompt history |
| `--no-index` | Disable background indexer |

---

## 4. Zig-Specific Testing Patterns

### Memory Leak Detection (Mandatory)

Every test must use `std.testing.allocator`:

```zig
test "parser handles malformed input without leaking" {
    const allocator = std.testing.allocator;
    var parser = try Parser.init(allocator);
    defer parser.deinit();

    // Feed garbage — parser should handle it gracefully
    parser.feed("\x1b[999;999;999;999m");

    // If parser.deinit() doesn't free everything, test fails automatically
}
```

### Allocation Failure Testing

Use `std.testing.checkAllAllocationFailures` to verify every allocation failure path:

```zig
test "conversation manager handles OOM gracefully" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        testConversationManagerUnderOOM,
        .{},
    );
}

fn testConversationManagerUnderOOM(allocator: std.mem.Allocator) !void {
    var mgr = try ConversationManager.init(allocator);
    defer mgr.deinit();
    try mgr.addMessage(.user, "hello");
    // If any allocation fails, the function must return the error
    // without leaking previously allocated memory
}
```

This is especially important for Phantom because:
- The agent engine does many allocations per turn
- OOM during streaming must not corrupt session state
- PTY operations allocate buffers that must be cleaned up

### Fuzz Testing (Built-in)

Zig's integrated fuzz testing is a first-class tool:

```zig
test "fuzz VT parser" {
    try std.testing.fuzz(.{ .corpus = &.{
        "\x1b[1m",          // seed: bold
        "\x1b[38;2;0;0;0m", // seed: truecolor
        "\x1b[?1049h",      // seed: alternate screen
    }}, struct {
        fn run(input: []const u8) !void {
            var parser = VtParser.init();
            for (input) |byte| {
                _ = parser.feedByte(byte);
            }
            // Invariant: parser is always in a valid state
            try std.testing.expect(parser.isValid());
        }
    }.run, .{});
}
```

Run with `zig build test --fuzz`. This starts a coverage-guided fuzzer with a live dashboard.

### Named Build Steps per Subsystem (Ghostty Pattern)

Ghostty has 30+ CI build configurations. Phantom should have per-subsystem test steps:

```zig
// In build.zig:
const test_all = b.step("test", "Run all tests");
const test_vt = b.step("test-terminal", "Run terminal emulation tests");
const test_agent = b.step("test-agent", "Run agent engine tests");
const test_renderer = b.step("test-renderer", "Run renderer tests");
const test_session = b.step("test-session", "Run session store tests");
const test_config = b.step("test-config", "Run config parser tests");
const test_conformance = b.step("test-conformance", "Run conformance suites");
const bench = b.step("bench", "Run performance benchmarks");
const fuzz = b.step("fuzz", "Run fuzz tests");
```

This allows developers to run only the tests relevant to their changes.

### Test Helpers (Reduce Boilerplate)

```zig
// tests/harness/helpers.zig

/// Create a terminal with a standard size for testing
pub fn testTerminal(allocator: std.mem.Allocator) !*Terminal {
    return Terminal.init(allocator, .{ .cols = 80, .rows = 24 });
}

/// Feed a string to terminal and return screen state
pub fn feedAndCapture(terminal: *Terminal, input: []const u8) Screen {
    terminal.feed(input);
    return terminal.captureScreen();
}

/// Assert terminal cursor is at expected position
pub fn expectCursor(terminal: *Terminal, row: u16, col: u16) !void {
    try std.testing.expectEqual(row, terminal.cursor.row);
    try std.testing.expectEqual(col, terminal.cursor.col);
}

/// Create a mock agent with pre-scripted LLM responses
pub fn testAgent(allocator: std.mem.Allocator, mock_url: []const u8) !*Agent {
    return Agent.init(allocator, .{
        .api_base = mock_url,
        .api_key = "test-key-not-real",
    });
}
```

---

## 5. Performance & Benchmark Testing

### Benchmark Step in build.zig

Always benchmark in `ReleaseFast`:

```zig
const bench_step = b.step("bench", "Run performance benchmarks");
const bench_exe = b.addExecutable(.{
    .name = "phantom-bench",
    .root_source_file = b.path("tests/performance/bench_main.zig"),
    .target = target,
    .optimize = .ReleaseFast,  // Always release mode for benchmarks
});
const run_bench = b.addRunArtifact(bench_exe);
bench_step.dependOn(&run_bench.step);
```

### vtebench for Terminal Throughput

Alacritty's [vtebench](https://github.com/alacritty/vtebench) generates standardized VT workloads. Use it to measure PTY read + parse throughput:

| Benchmark Suite | What It Measures |
|----------------|-----------------|
| `dense_cells` | Rendering many unique characters per cell |
| `scrolling` | Full-screen scroll performance |
| `scrolling_bottom_region` | Scroll region (subset of screen) |
| `unicode` | Wide character and combining mark handling |

### SIMD vs. Memcpy Baseline (Ghostty Pattern)

Ghostty benchmarks its SIMD parser against raw `memcpy` to establish a meaningful ceiling:

```zig
bench "VT parser throughput" {
    const data = loadFixture("100mb_mixed_output.bin");

    // Baseline: memcpy (theoretical maximum)
    const memcpy_time = benchMemcpy(data);

    // Scalar path
    const scalar_time = benchParseScalar(data);

    // SIMD path
    const simd_time = benchParseSIMD(data);

    report("memcpy", data.len, memcpy_time);
    report("scalar", data.len, scalar_time);
    report("simd", data.len, simd_time);
}
```

### CI Regression Tracking

Store benchmark results as JSON artifacts. Compare against the baseline from `main`:

```json
{
  "benchmarks": [
    {
      "name": "vt_parse_throughput",
      "value": 523.4,
      "unit": "MB/s",
      "baseline": 510.2,
      "change_pct": 2.6
    },
    {
      "name": "startup_time",
      "value": 87,
      "unit": "ms",
      "baseline": 92,
      "change_pct": -5.4
    }
  ]
}
```

Rules:
- **> 10% regression:** Block merge
- **> 5% regression:** Warning in PR comment
- **> 10% improvement:** Update baseline on merge

Reference: Zig's own [gotta-go-fast](https://github.com/ziglang/gotta-go-fast) performance tracking system.

---

## 6. Summary: Testing Pyramid for Phantom

```
                    ┌─────────────┐
                    │  Fuzz Tests  │  Random input → no crashes
                    │  (nightly)   │
                    ├─────────────┤
                    │  E2E Tests   │  Full stack with mock LLM
                    │  (~5 min)    │
                ┌───┴─────────────┴───┐
                │  Integration Tests   │  Module interactions
                │  (~3 min)            │
            ┌───┴─────────────────────┴───┐
            │  Conformance Tests           │  Behavioral contracts
            │  (~3 min)                    │
        ┌───┴─────────────────────────────┴───┐
        │  Unit Tests                          │  Individual functions
        │  (~1 min)                            │
    ┌───┴─────────────────────────────────────┴───┐
    │  Static Analysis (zig fmt, comptime checks)  │  Instant
    └─────────────────────────────────────────────┘
```

**Key principle:** Most tests should be at the bottom of the pyramid (fast, isolated, no mocks needed). Only use E2E tests for critical user workflows. Fuzz tests run on a separate schedule with longer budgets.

---

## Sources

- [Ghostty conformance tests and VT parser testing](https://github.com/ghostty-org/ghostty)
- [Ghostty SIMD benchmarks](https://mitchellh.com/writing/ghostty-devlog-006)
- [libghostty architecture](https://mitchellh.com/writing/libghostty-is-coming)
- [codex-cli mock infrastructure (AGENTS.md)](https://github.com/openai/codex/blob/main/AGENTS.md)
- [Alacritty VTE parser and vttest tracking](https://github.com/alacritty/alacritty/issues/240)
- [vtebench terminal benchmarks](https://github.com/alacritty/vtebench)
- [WezTerm / termwiz round-trip testing](https://github.com/wezterm/wezterm)
- [Kitty graphics protocol conformance](https://github.com/kovidgoyal/kitty/discussions/6331)
- [Zig integrated fuzz testing](https://github.com/ziglang/zig/pull/20773)
- [Zig custom test runners](https://www.openmymind.net/Using-A-Custom-Test-Runner-In-Zig/)
- [Zig allocation failure testing](https://www.ryanliptak.com/blog/improving-fuzz-testing-with-zig-allocators/)
- [zBench Zig benchmark library](https://github.com/hendriknielaender/zBench)
- [Zig gotta-go-fast perf tracking](https://github.com/ziglang/gotta-go-fast)
