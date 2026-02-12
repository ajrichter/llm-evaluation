# Architecture & Best Practices

This document describes the architecture of Phantom: module boundaries, the thread model, inter-module communication, and Zig-specific best practices that apply across the codebase.

---

## 1. High-Level Architecture

Phantom follows a **library-first** pattern inspired by Ghostty's `libghostty`. All core logic lives in a shared library (`libphantom`) that exposes a stable C ABI. Platform-specific GUI shells are thin consumers of this library.

```
┌─────────────────────────────────────────────────────────┐
│                    Platform Shell                        │
│  ┌──────────┐  ┌──────────┐  ┌────────────────────┐    │
│  │  macOS    │  │  Linux   │  │  Embeddable        │    │
│  │  Swift/   │  │  GTK4    │  │  (libphantom.so)   │    │
│  │  AppKit   │  │          │  │                    │    │
│  └────┬─────┘  └────┬─────┘  └────────┬───────────┘    │
│       └──────────────┴─────────────────┘                │
│                      │                                  │
│              ┌───────┴────────┐                         │
│              │  libphantom    │  (C ABI, Zig core)      │
│              │                │                         │
│  ┌───────────┼────────────────┼───────────────────┐     │
│  │           │                │                   │     │
│  │  ┌────────▼──┐  ┌─────────▼──┐  ┌───────────┐ │     │
│  │  │ Terminal   │  │ Agent      │  │ Renderer  │ │     │
│  │  │ Emulation  │  │ Engine     │  │ (GPU)     │ │     │
│  │  │            │  │            │  │           │ │     │
│  │  │ • VT parse │  │ • LLM API  │  │ • Metal   │ │     │
│  │  │ • PTY mgmt │  │ • Tools    │  │ • OpenGL  │ │     │
│  │  │ • Screen   │  │ • MCP      │  │ • Shaders │ │     │
│  │  │ • Input    │  │ • Sessions │  │ • Font    │ │     │
│  │  └────────────┘  │ • Perms    │  └───────────┘ │     │
│  │                  │ • Plugins  │                 │     │
│  │                  └────────────┘                 │     │
│  │                                                │     │
│  │  ┌────────────┐  ┌────────────┐  ┌───────────┐ │     │
│  │  │ Indexer    │  │ Config     │  │ Session   │ │     │
│  │  │            │  │            │  │ Store     │ │     │
│  │  │ • FS watch │  │ • Key-val  │  │           │ │     │
│  │  │ • LSP      │  │ • Policies │  │ • SQLite  │ │     │
│  │  │ • Search   │  │ • Themes   │  │ • Checkpt │ │     │
│  │  └────────────┘  └────────────┘  └───────────┘ │     │
│  │                                                │     │
│  │              SHARED CORE (Zig)                  │     │
│  └────────────────────────────────────────────────┘     │
└─────────────────────────────────────────────────────────┘
```

### Why Library-First?

- **Embeddability.** IDE extensions (VS Code, JetBrains) consume `libphantom` directly — no shelling out.
- **Testability.** Unit and conformance tests link against the library without launching a GUI.
- **Platform decoupling.** macOS (Swift/AppKit) and Linux (GTK4) shells can diverge in native chrome without forking core logic.

---

## 2. Repository Structure

```
phantom/
├── build.zig                   # Top-level build definition
├── build.zig.zon               # Package manifest
├── src/
│   ├── lib.zig                 # libphantom entry point (C ABI exports)
│   ├── main.zig                # CLI binary entry point
│   │
│   ├── terminal/               # VT emulation subsystem
│   │   ├── parser.zig          # VT state machine (SIMD fast path)
│   │   ├── screen.zig          # Screen buffer (primary + alternate)
│   │   ├── scrollback.zig      # PageList-based scrollback
│   │   ├── pty.zig             # PTY creation and lifecycle
│   │   ├── input.zig           # Keyboard, mouse, paste, IME
│   │   └── osc.zig             # OSC sequences (hyperlinks, clipboard, etc.)
│   │
│   ├── agent/                  # Agent engine
│   │   ├── engine.zig          # Core agent loop (prompt → response → tools)
│   │   ├── provider.zig        # LLM provider abstraction
│   │   ├── anthropic.zig       # Anthropic Messages API client
│   │   ├── streaming.zig       # Token streaming pipeline
│   │   ├── tools.zig           # Tool registry and dispatch
│   │   ├── tools/              # Built-in tool implementations
│   │   │   ├── bash.zig
│   │   │   ├── edit.zig
│   │   │   ├── write.zig
│   │   │   ├── read.zig
│   │   │   ├── search.zig
│   │   │   ├── task.zig        # Subagent spawning
│   │   │   └── web_search.zig
│   │   ├── permissions.zig     # Capability-based permission engine
│   │   ├── context.zig         # Context assembly (PHANTOM.md, git, files)
│   │   └── conversation.zig    # Conversation manager (history, compaction)
│   │
│   ├── renderer/               # GPU rendering
│   │   ├── metal.zig           # Metal backend (macOS)
│   │   ├── opengl.zig          # OpenGL backend (Linux)
│   │   ├── font.zig            # Font discovery + shaping (harfbuzz)
│   │   ├── atlas.zig           # Font atlas with LRU cache
│   │   ├── shaders/            # GLSL + MSL shader sources
│   │   └── ui.zig              # Agent-specific overlays (diffs, status bar, spinner)
│   │
│   ├── session/                # Persistent state
│   │   ├── store.zig           # SQLite session store
│   │   ├── checkpoint.zig      # Git stash-based checkpoints
│   │   └── export.zig          # Session export (JSON, markdown)
│   │
│   ├── config/                 # Configuration
│   │   ├── parser.zig          # Key-value config parser
│   │   ├── schema.zig          # Config schema (comptime validated)
│   │   ├── hotreload.zig       # File watcher for incremental reload
│   │   └── keybinds.zig        # Keybinding system
│   │
│   ├── indexer/                # Background codebase intelligence
│   │   ├── watcher.zig         # Filesystem watcher (inotify / FSEvents)
│   │   ├── index.zig           # Incremental file index
│   │   ├── search.zig          # Content search (ripgrep-style)
│   │   ├── gitignore.zig       # .gitignore-aware traversal
│   │   └── lsp.zig             # LSP client (Tier 3)
│   │
│   └── plugin/                 # Plugin system (Tier 3)
│       ├── manifest.zig        # Plugin manifest parsing (TOML)
│       ├── registry.zig        # Plugin discovery and lifecycle
│       ├── wasm.zig            # WASM sandbox runtime
│       └── hooks.zig           # Event bus and hook dispatch
│
├── shell/                      # Platform-native shells
│   ├── macos/                  # Swift/AppKit wrapper
│   └── linux/                  # GTK4 wrapper
│
├── tests/                      # All tests (see testing.md for full breakdown)
│   ├── harness/
│   ├── conformance/
│   ├── unit/
│   ├── integration/
│   ├── performance/
│   └── fuzz/
│
├── docs/                       # Generated documentation
├── .phantom/                   # Project-level Phantom config
│   ├── config                  # Project config overrides
│   └── permissions.toml        # Project permission policy
└── PHANTOM.md                  # AI context file (like CLAUDE.md)
```

---

## 3. Module Specifications

### 3.1 Terminal Emulation (`src/terminal/`)

VT100/VT220/xterm compatible terminal emulator. This is the foundation layer — everything else renders into or reads from the terminal state.

**Responsibilities:**
- ANSI/VT sequence parser (state machine with SIMD-accelerated UTF-8 fast path)
- Screen buffer management (primary + alternate screen, scrollback via `PageList`)
- PTY creation and lifecycle management
- Input handling (keyboard, mouse, paste, IME)
- OSC sequences (hyperlinks, shell integration, clipboard)
- Kitty graphics protocol (image display)
- Kitty keyboard protocol (progressive enhancement)
- Synchronized rendering (BSU/ESU)

**Key patterns from Ghostty to adopt:**
- **`PageList` for scrollback:** Paged memory allocator instead of one giant growable array. Bounded memory, cache-friendly.
- **SIMD `nextSlice()`:** Fast scanning of UTF-8 byte sequences to skip pure-ASCII runs without decoding.
- **Separate parser from actions:** The VT state machine emits events; terminal state applies them. Keeps the parser testable in isolation.

**Inter-module interfaces:**
- Renderer reads `Screen` state under a read-lock to produce frames.
- Agent Engine writes tool output into the PTY as subprocess I/O.
- IO thread bridges the PTY fd and the terminal state via a ring buffer.

### 3.2 Agent Engine (`src/agent/`)

The brain. Manages LLM interactions, tool dispatch, permission enforcement, and conversation state.

**Responsibilities:**
- **Provider abstraction:** Pluggable LLM backends. Anthropic Messages API first, then OpenAI-compatible, local via ollama.
- **Streaming pipeline:** Token events flow directly from HTTP response stream to renderer — no buffering full responses.
- **Tool registry:** Declarative tool definitions (name, description, input schema). Runtime dispatch to handler functions.
- **Built-in tools:** `Bash`, `Edit`, `Write`, `Read`, `Search`, `Task` (subagent), `WebSearch`.
- **Conversation manager:** Message history, compaction (LLM-powered summarization), branching.
- **Permission engine:** Capability-based model. Policy files (`.phantom/permissions.toml`) define per-tool, per-scope rules. Default: ask the user.
- **Context assembly:** Automatically includes `PHANTOM.md`, git status, relevant file excerpts, tool results.

**Key design decisions:**
- **Streaming is first-class.** The agent never waits for a full response before acting. Each SSE chunk is parsed, tool_use blocks are detected incrementally, and text tokens flow to the renderer immediately.
- **Tools are sandboxed by permission, not by process.** The `Bash` tool runs in a real PTY managed by the IO thread. Isolation comes from the permission engine, not from containerization (though plugin tools may use WASM sandboxing).
- **Subagents are lightweight.** A `Task` tool call spawns a new agent instance on the subagent pool with its own PTY, conversation, and scoped context. Results are collected via channels.

### 3.3 Renderer (`src/renderer/`)

GPU-accelerated terminal rendering with agent-specific UI overlays.

**Responsibilities:**
- Metal backend (macOS) and OpenGL backend (Linux)
- Font discovery via platform APIs (CoreText on macOS, fontconfig on Linux)
- Font shaping via harfbuzz
- Font atlas with LRU caching
- Custom shader pipeline (GLSL/MSL)
- Inline image rendering (Kitty graphics protocol)
- Agent UI elements: thinking indicators, diff overlays, progress bars, plan view, status bar

**Key patterns:**
- **Runs on its own thread at vsync.** Reads terminal state under a read-lock. Never blocks the IO or agent thread.
- **Zero-copy token rendering.** Streaming tokens from the agent write directly into the screen buffer; the renderer picks them up on the next frame.
- **Cell-based rendering.** Every character cell has: codepoint(s), foreground color, background color, attribute flags. The renderer draws cells, not strings.

### 3.4 Session Store (`src/session/`)

Persistent conversation and workspace state via SQLite.

**Responsibilities:**
- Conversation CRUD (create, list, resume, delete)
- Full-text search over messages and tool outputs (FTS5)
- Checkpoint creation and restoration (integrates with `git stash`)
- Token usage tracking and cost accounting
- Session export (JSON, markdown)

**Why SQLite:** Battle-tested, single-file, concurrent-read safe, supports FTS5 for search, tiny footprint. Claude Code's JSON transcript files don't scale and can't be searched efficiently.

### 3.5 Config System (`src/config/`)

Ghostty-style key-value configuration with comptime validation.

**Responsibilities:**
- Config file: `~/.config/phantom/config`
- Project overrides: `.phantom/config`
- Key-value syntax (`key = value` — no TOML/YAML/JSON)
- Hot reload on file change (incremental — only changed keys re-apply)
- Full config documentation generated from source at comptime
- Themes (Ghostty-compatible theme format)
- Keybinding system with platform-appropriate defaults

### 3.6 Indexer (`src/indexer/`)

Background codebase intelligence running on a dedicated thread.

**Responsibilities:**
- Filesystem watcher (inotify on Linux, FSEvents on macOS)
- Incremental file indexing (content hashing, change detection)
- `.gitignore`-aware traversal
- Content search (ripgrep-style regex matching)
- LSP client for go-to-definition, hover, references (Tier 3)

**Inter-module interface:** Publishes to a shared read-only index. The agent queries this index to assemble context.

### 3.7 Plugin System (`src/plugin/`) — Tier 3

Extensibility for slash commands, tools, hooks, and themes.

**Responsibilities:**
- Plugin manifest format (TOML)
- Slash command plugins (executable scripts or WASM modules)
- Tool plugins (register new tools the agent can use)
- Hook plugins (pre/post tool execution, on-message, on-error)
- Theme plugins (colors + optional shaders)
- Plugin discovery and installation (`phantom plugin add <url>`)

---

## 4. Thread Model

Following Ghostty's per-surface thread architecture, extended for agent workloads.

| Thread | Responsibility | Sync Mechanism |
|--------|---------------|----------------|
| **Main / UI** | Event loop, input dispatch, platform integration | Message queue from all threads |
| **IO** | PTY read/write, subprocess management | Ring buffer to terminal state |
| **Renderer** | GPU draw calls, font shaping, compositing | Reads terminal state under read-lock, runs at vsync |
| **Agent** | LLM API calls, tool orchestration, streaming | Channel-based communication with IO and UI |
| **Indexer** | Filesystem watching, LSP, codebase scanning | Background; publishes to shared index (read-lock) |
| **Subagent Pool** | N worker threads for parallel `Task` tool calls | Work-stealing queue, each gets own PTY |

### Thread Communication

```
  Main/UI ←── message queue ──┐
     │                         │
     ├── IO ───ring buffer───→ Terminal State ←──read-lock──── Renderer
     │                         │
     ├── Agent ──channel─────→ IO (tool execution)
     │         ──channel─────→ UI (token streaming, status)
     │
     ├── Indexer ──publish───→ Shared Index (read-lock)
     │
     └── Subagent Pool ──channel──→ Agent (results)
```

**Rules:**
- The renderer **never** blocks any other thread. It reads state under a lock and draws.
- The IO thread **never** calls into the agent. Communication is via ring buffer to terminal state and channels to the agent.
- The agent thread **never** does synchronous I/O on the main thread. API calls and tool execution happen on the agent thread (or subagent pool threads).
- The indexer runs at low priority and backs off under load.

---

## 5. Zig Best Practices

These conventions apply to all code in the Phantom codebase.

### 5.1 Memory Management

- **Use arena allocators for request-scoped work.** Each agent turn (prompt → response → tool execution) gets an arena. Freed all at once when the turn completes.
- **Use `GeneralPurposeAllocator` in debug builds.** Catches leaks and use-after-free.
- **Use `PageAllocator` or `c_allocator` in release builds.** Minimal overhead.
- **Never use `std.heap.page_allocator` directly in library code.** Always accept an `Allocator` parameter so callers control allocation strategy.
- **Document allocation lifetime in function doc comments.** If a function returns allocated memory, state who owns it and when it's freed.

### 5.2 Error Handling

- **Use error unions everywhere.** No hidden panics in library code.
- **`@panic` only in truly unrecoverable situations** (corrupted internal state, OOM in release). Never in response to external input.
- **Log and propagate.** Errors bubble up through return values. Each layer may add context via `log.err()` before propagating.
- **Exhaustive error sets.** Prefer explicit `error{OutOfMemory, InvalidSequence, ...}` over `anyerror` at API boundaries.

### 5.3 Comptime

- **Config schema validation at comptime.** The config parser's field list is derived from a comptime struct. Misspelled keys fail at build time.
- **Tool definitions at comptime.** Tool metadata (name, description, parameters) is embedded in the binary and used to generate JSON schema for the API.
- **Generated documentation.** Build step extracts doc comments and config fields to produce reference docs.

### 5.4 Testing

- **Every public function has a test.** Tests live next to the code in `test` blocks.
- **Conformance tests are separate** and live in `tests/conformance/`. These test behavior contracts, not internal implementation.
- **Use `std.testing.allocator`** for leak detection in tests.
- **No test should depend on network access.** All LLM interactions use the mock server. All filesystem operations use the virtual filesystem helper.
- **Tests must be deterministic.** No timing-dependent assertions. Use condition variables or test-specific synchronization.

### 5.5 Coding Style

- **Follow `zig fmt` unconditionally.** The CI pipeline enforces this.
- **Naming:** `camelCase` for functions and variables, `PascalCase` for types, `SCREAMING_SNAKE_CASE` for comptime constants.
- **Max function length:** aim for < 80 lines. Extract helpers when functions grow.
- **Errors before happy path.** Handle error cases first, then proceed with the main logic (early return pattern).
- **No `@import` cycles.** If two modules need each other, extract a shared interface.

### 5.6 C ABI Surface

- **`libphantom` exports use `export fn` with C-compatible types only.** No Zig slices, optionals, or error unions at the ABI boundary.
- **Opaque handles for objects.** e.g., `phantom_session_t` is an opaque pointer. Callers create/destroy via `phantom_session_create()` / `phantom_session_destroy()`.
- **Error codes at the ABI boundary.** Return `c_int` status codes (0 = success, negative = error). Provide `phantom_error_message()` for the last error.
- **All strings are null-terminated `[*:0]const u8`** at the C boundary.
- **Header generation.** A build step generates `phantom.h` from the exported functions.

---

## 6. Key Architectural Decisions

| Decision | Choice | Rationale |
|----------|--------|-----------|
| Core language | Zig | Comptime, C ABI, no GC, cross-compilation. Architectural alignment with Ghostty. |
| Renderer | Direct Metal/OpenGL (no WGPU) | Fewer abstraction layers, more control, matches Ghostty approach. |
| Session storage | SQLite | Proven, single-file, concurrent-read, FTS5 for search, tiny footprint. |
| Config format | Key-value (`key = value`) | Simple, Ghostty-compatible, no parser ambiguity (unlike TOML/YAML). |
| Plugin sandbox | WASM for untrusted, direct for trusted | Security for community plugins without penalizing first-party. |
| Distribution | Static single binary | Easiest installation. No runtime dependencies. |
| Config hot reload | Incremental | Only changed keys re-apply. Matches Ghostty. |

---

## 7. Security Considerations

- **API keys never leave the process.** Keys are loaded from the config (or via `api-key-cmd`) and stored only in memory. Never logged, never included in session exports.
- **Permission engine defaults to deny.** Tools that write to the filesystem or execute commands require explicit user approval (or a policy file grant).
- **Plugin WASM sandbox.** Third-party plugins run in a WASM runtime with no filesystem or network access unless explicitly granted via capabilities in the manifest.
- **No telemetry.** Phantom collects no usage data. All data stays local.
- **Input sanitization.** VT parser must handle adversarial input without crashing (validated by fuzz tests). Agent must handle malformed LLM responses gracefully.
