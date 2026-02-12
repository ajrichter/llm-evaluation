# Testing Strategy & Test Harness

**Philosophy:** Tests exist before code. The harness validates capabilities, not implementations. Every module has a conformance suite that defines the contract.

---

## 1. Test Harness Architecture

```
tests/
├── harness/
│   ├── runner.zig              # Test runner with parallel execution
│   ├── assertions.zig          # Custom assertion library
│   ├── fixtures/               # Shared test data
│   │   ├── conversations/      # Serialized conversation fixtures
│   │   ├── codebases/          # Minimal project trees for testing
│   │   ├── configs/            # Config file variations
│   │   └── themes/             # Theme files for rendering tests
│   ├── mocks/
│   │   ├── llm_server.zig      # Mock LLM API server (HTTP)
│   │   ├── pty.zig             # Mock PTY for deterministic I/O
│   │   ├── filesystem.zig      # Virtual filesystem for isolation
│   │   └── mcp_server.zig      # Mock MCP server
│   └── helpers/
│       ├── screen_capture.zig  # Capture rendered screen state
│       ├── input_replay.zig    # Replay keyboard/mouse input sequences
│       └── diff_checker.zig    # Verify file edit correctness
│
├── conformance/
│   ├── terminal/               # VT sequence conformance
│   ├── agent/                  # Agent behavior conformance
│   ├── renderer/               # Visual regression tests
│   └── integration/            # End-to-end scenarios
│
├── unit/
│   ├── terminal/
│   ├── agent/
│   ├── renderer/
│   ├── session/
│   ├── config/
│   ├── indexer/
│   └── plugin/
│
├── integration/
│   ├── agent_terminal/         # Agent <-> Terminal interaction
│   ├── agent_session/          # Agent <-> Session persistence
│   ├── agent_indexer/          # Agent <-> Codebase awareness
│   ├── full_workflow/          # Complete user scenarios
│   └── multi_agent/            # Subagent orchestration
│
├── performance/
│   ├── benchmarks/             # Microbenchmarks per subsystem
│   │   ├── vt_parse.zig
│   │   ├── render_frame.zig
│   │   ├── token_stream.zig
│   │   └── index_scan.zig
│   └── regressions/            # Perf regression detection
│
└── fuzz/
    ├── vt_input.zig            # Fuzz VT parser with random byte streams
    ├── config_parse.zig        # Fuzz config parser
    └── agent_input.zig         # Fuzz agent with adversarial prompts
```

---

## 2. Mock Infrastructure

All tests run without network access, real LLM calls, or filesystem side effects. This requires four mock subsystems built as part of Phase 0.

### 2.1 Mock LLM Server

A lightweight HTTP server that serves scripted Anthropic Messages API responses. This is the most critical piece of test infrastructure — it allows the full agent loop to be tested end-to-end without spending tokens.

**Capabilities:**
- Serve pre-recorded SSE response streams with configurable per-token delays
- Simulate `tool_use` content blocks in responses
- Simulate errors: rate limits (429), network failures, malformed JSON, partial streams
- Record incoming requests for assertion (verify context assembly, tool results included)
- Configurable latency profiles (fast, slow, intermittent)
- Multiple scripted exchanges in sequence (multi-turn conversations)

**Usage example:**

```zig
const server = try MockLLMServer.init(.{
    .port = 0,  // random port
    .script = &[_]ScriptedResponse{
        .{ .type = .text, .content = "I'll help you with that.", .delay_ms = 10 },
        .{ .type = .tool_use, .tool = "bash", .input = .{ .command = "ls -la" } },
        .{ .type = .text, .content = "Here are your files:", .delay_ms = 5 },
    },
});
defer server.deinit();

// Point agent at mock server
var agent = try Agent.init(.{ .api_base = server.url() });
// ... run test ...

// Assert the request the agent sent
const req = server.getLastRequest();
try std.testing.expect(req.messages.len == 1);
try std.testing.expectEqualStrings("fix the bug", req.messages[0].content);
```

### 2.2 Mock PTY

Deterministic PTY for testing terminal I/O without real subprocesses.

**Capabilities:**
- Feed known byte sequences as if they came from a child process
- Capture bytes written to the PTY (agent's commands)
- Simulate timing (delays between chunks)
- Simulate child process signals (SIGWINCH, SIGCHLD, etc.)
- Deterministic — same input always produces same output

### 2.3 Virtual Filesystem

In-memory filesystem for isolated testing of file-related tools (Read, Edit, Write, Search).

**Capabilities:**
- Create project trees from fixture definitions (declarative)
- Assert file contents after agent operations
- Track all filesystem operations (reads, writes, deletes) for verification
- Simulate errors (permission denied, disk full, file not found)
- Thread-safe — multiple tests can use independent virtual filesystems concurrently

### 2.4 Mock MCP Server

A minimal MCP protocol server for testing MCP client integration.

**Capabilities:**
- Register tools with schemas
- Respond to tool calls with scripted results
- Simulate protocol errors and disconnections
- Verify client protocol compliance

---

## 3. Test Categories

### 3.1 Terminal Conformance Tests

**Purpose:** Prove VT emulation correctness before building anything on top. These tests define the behavioral contract the terminal must satisfy.

| Test Suite | What It Validates | Pass Criteria |
|------------|-------------------|---------------|
| `vt_basic_sequences` | CSI cursor movement, erase, scroll | Screen state matches expected grid |
| `vt_color` | SGR color codes (16, 256, truecolor) | Cell attributes match expected palette |
| `vt_unicode` | Wide chars, combining marks, grapheme clusters | Correct column widths, no render artifacts |
| `vt_alternate_screen` | DECSET 1049 alternate buffer switching | Clean switch, restore, no state leakage |
| `vt_mouse` | Mouse reporting modes (X10, SGR, etc.) | Correct escape sequences generated |
| `vt_osc` | Hyperlinks, clipboard, title, shell integration | OSC payloads parsed and dispatched correctly |
| `vt_kitty_keyboard` | Kitty progressive keyboard enhancement | All enhancement levels produce correct input |
| `vt_kitty_graphics` | Image display, placement, animation | Pixel-accurate rendering verified by screen capture |
| `vt_sync_render` | BSU/ESU synchronized output | No visible tearing during batched updates |
| `vt_stress` | 100MB of rapid output, resize during output | No crash, no memory leak, latency < threshold |

**Approach:** Port and extend Ghostty's conformance test methodology. Each test feeds a byte sequence to the parser, then asserts against the resulting terminal state (screen grid, cursor position, attributes, scrollback contents).

### 3.2 Agent Conformance Tests

**Purpose:** Validate agent engine behavior — tool dispatch, permissions, streaming, error recovery — independent of any real LLM.

| Test Suite | What It Validates | Pass Criteria |
|------------|-------------------|---------------|
| `agent_tool_dispatch` | Tool calls routed to correct handlers | Each tool receives expected arguments, returns structured output |
| `agent_permission_deny` | Denied tools are never executed | Tool blocked, user prompted, no side effects |
| `agent_permission_allow` | Allowed tools execute without prompting | Tool runs immediately, output captured |
| `agent_streaming` | Token stream flows to renderer without drops | All tokens arrive in order, no duplicates, no gaps |
| `agent_context_assembly` | PHANTOM.md, git info, files included in context | System message contains expected context blocks |
| `agent_compaction` | `/compact` reduces history without losing key info | Token count decreases, critical facts preserved |
| `agent_checkpoint_create` | Checkpoints created at correct points | Git stash created, metadata stored in session DB |
| `agent_checkpoint_restore` | `/rewind` restores code and conversation state | Files match checkpoint, conversation truncated correctly |
| `agent_subagent_spawn` | `Task` tool creates isolated subagent | Subagent runs in own PTY, results flow back to parent |
| `agent_subagent_parallel` | Multiple subagents run concurrently | No cross-contamination, results collected correctly |
| `agent_error_recovery` | Network failure, malformed response, tool crash | Graceful degradation, user notified, no state corruption |
| `agent_conversation_persist` | Session save/load roundtrip | Conversation identical after save and reload |
| `agent_multiline_input` | Multi-line prompts handled correctly | Full input sent as single message |
| `agent_interrupt` | Ctrl+C stops in-progress operation | Current tool cancelled, partial results preserved, shell responsive |

**Approach:** The mock LLM server returns scripted responses (including `tool_use` blocks). Tests assert the full lifecycle: context assembly -> API call -> response parsing -> tool execution -> output rendering -> state update.

### 3.3 Renderer Tests

| Test Suite | What It Validates | Pass Criteria |
|------------|-------------------|---------------|
| `render_basic_text` | ASCII text renders correctly | Pixel comparison within tolerance |
| `render_colors` | All color modes render correct hues | Color distance < threshold per cell |
| `render_wide_chars` | CJK, emoji render at correct widths | No overlap, correct column span |
| `render_cursor` | Cursor shapes and blinking | Cursor visible at correct position |
| `render_diff_overlay` | Agent diff view renders inline | Diff markers, colors, accept/reject UI visible |
| `render_thinking_indicator` | Animated thinking spinner | Animation frames cycle correctly |
| `render_status_bar` | Status bar content and layout | All fields present, truncation correct |
| `render_split_panes` | Multiple panes render independently | No bleed between panes, correct sizing |
| `render_shader` | Custom shaders compile and apply | Visual effect matches reference image |
| `render_perf_60fps` | Maintains 60fps during heavy output | Frame time < 16.6ms at p95 |

**Approach:** Headless renderer writes to an offscreen framebuffer. Screen capture helper extracts cell data or pixel blocks for comparison against reference images.

### 3.4 Integration Tests (End-to-End)

These exercise the full stack — real (mock-backed) agent conversations driving terminal I/O and filesystem changes.

| Scenario | Description |
|----------|-------------|
| `e2e_hello_world` | Launch phantom, send "say hello", verify response renders |
| `e2e_file_edit` | Agent edits a file, user approves, file on disk updated correctly |
| `e2e_bash_execution` | Agent runs a bash command, output streams to viewport in real-time |
| `e2e_project_init` | `/init` creates PHANTOM.md with correct project analysis |
| `e2e_session_resume` | Close and reopen phantom, resume previous conversation |
| `e2e_checkpoint_roundtrip` | Agent makes changes -> checkpoint -> more changes -> rewind -> files restored |
| `e2e_mcp_tool` | Connect mock MCP server, agent discovers and uses MCP tool |
| `e2e_subagent_workflow` | Agent spawns subagent for subtask, collects results, continues |
| `e2e_config_hot_reload` | Change config file, verify settings apply without restart |
| `e2e_plugin_lifecycle` | Install plugin, use its slash command, uninstall plugin |
| `e2e_large_codebase` | Index a 10k-file project, agent answers questions using index |
| `e2e_concurrent_agents` | Two panes running independent agent sessions simultaneously |

**Approach:** Spawn a real phantom process (linked against mock LLM server). Drive it with the `input_replay` helper. Assert on `screen_capture` output and filesystem state.

---

## 4. Performance Benchmarks

Every benchmark has a hard target. Regressions > 10% block merges.

| Benchmark | Target | Measurement |
|-----------|--------|-------------|
| `startup_time` | < 100ms cold start | Time from exec to first rendered frame |
| `vt_throughput` | > 500 MB/s parsing | Bytes/sec through VT parser |
| `render_latency` | < 8ms per frame | GPU frame time at 1080p |
| `token_to_pixel` | < 5ms first-token-to-screen | Time from API response chunk to rendered glyph |
| `file_edit_apply` | < 50ms for 1000-line file | Time to apply diff and write to disk |
| `index_10k_files` | < 5s initial index | Time to index a 10k-file project |
| `session_load` | < 200ms for 100-message conversation | Time to load and render conversation |
| `memory_baseline` | < 50MB idle | RSS after startup with no conversation |
| `memory_ceiling` | < 500MB after 8hr session | RSS after sustained use |

**Regression detection:** Each PR runs benchmarks and compares against the baseline from `main`. Results are stored as JSON artifacts. A > 10% regression in any benchmark fails the pipeline and requires explicit override to merge.

---

## 5. Fuzz Testing

Fuzz testing is a first-class concern. Fuzz targets are run in CI on every commit (10-minute budget per target) and as extended runs overnight.

| Fuzzer | Purpose | Invariants |
|--------|---------|------------|
| `fuzz_vt_parser` | Random byte streams fed to VT parser | Must never crash, must never corrupt screen state, must never leak memory |
| `fuzz_config_parser` | Random config files fed to config parser | Must never crash, must report parse errors cleanly |
| `fuzz_agent_response` | Malformed LLM API responses fed to agent | Must gracefully degrade, must not corrupt session state |
| `fuzz_mcp_messages` | Random MCP protocol messages fed to client | Must not crash, must not execute unvalidated tool calls |

**Tooling:** Use Zig's built-in fuzz testing support (`std.testing.fuzz`). Corpus seeds stored in `tests/fuzz/corpus/`. Crashes are treated as P0 bugs.

---

## 6. Coverage Goals

| Category | Target | Rationale |
|----------|--------|-----------|
| Line coverage (overall) | > 80% | Confidence to ship quickly |
| Branch coverage (parser) | > 95% | Parser bugs cause cascading failures |
| Branch coverage (permissions) | 100% | Security-critical — every path must be tested |
| Integration scenario coverage | All Tier 1 features | Every user-facing capability has at least one e2e test |

**Measurement:** Use `zig build test -Drelease-debug` with coverage instrumentation. CI publishes coverage reports as build artifacts. Coverage regressions in security-critical modules (permissions, config parsing) block merges.

---

## 7. Test Development Workflow

### Writing a New Test

1. **Identify the contract.** What behavior must this code exhibit? Write the test first.
2. **Choose the right category:**
   - Does it test a single function in isolation? -> `unit/`
   - Does it test a behavioral contract across inputs? -> `conformance/`
   - Does it test multiple modules interacting? -> `integration/`
   - Does it measure performance? -> `performance/`
3. **Use mocks for external dependencies.** No test should call a real LLM API, spawn a real subprocess (unless it's an e2e test), or depend on specific filesystem state.
4. **Assert on observable behavior, not implementation details.** Test what the code does, not how it does it.
5. **Keep tests fast.** Unit tests should complete in < 100ms. Conformance suites in < 10s. Integration tests in < 60s.

### Running Tests

```bash
# All tests
zig build test

# Specific test category
zig build test -- --test-filter "conformance.terminal"

# Performance benchmarks
zig build bench

# Fuzz testing (10 minutes per target)
zig build fuzz -- --timeout 600
```

---

## 8. Test Infrastructure Dependencies

These must be built during Phase 0 (Foundation) before any feature code is written.

| Component | Priority | Blocks |
|-----------|----------|--------|
| Test runner with parallel execution | P0 | Everything |
| Custom assertion library | P0 | Everything |
| Mock LLM server | P0 | All agent tests |
| Mock PTY | P0 | All terminal + agent-bash tests |
| Virtual filesystem | P0 | All file tool tests |
| Screen capture helper | P1 | Renderer tests, e2e tests |
| Input replay helper | P1 | e2e tests |
| Diff checker helper | P1 | Edit tool tests |
| Mock MCP server | P2 | MCP integration tests (Tier 2) |
| Benchmark harness + baseline tracking | P2 | Performance regression detection |
