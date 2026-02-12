# Implementation Plan

Phased roadmap with deliverables, exit criteria, and dependency graph for each phase.

---

## Phase Overview

| Phase | Name | Weeks | Focus | Exit Criteria |
|-------|------|-------|-------|---------------|
| 0 | Foundation | 1-3 | Build system, test harness, mock infrastructure, CI | `zig build test` runs, CI green, all mocks operational |
| 1 | Terminal Core | 4-8 | VT parser, screen buffer, PTY, input, basic renderer | Can run a shell, edit in vim, cat large files. Conformance green. |
| 2 | Agent Engine | 9-14 | LLM client, tools, permissions, context, REPL | Full coding conversation. Agent reads, edits, runs commands. |
| 3 | Session & Persistence | 15-18 | SQLite store, checkpoints, rewind, history | Sessions survive restarts. Checkpoints work. History searchable. |
| 4 | Polish & Power Features | 19-24 | Subagents, MCP, plan mode, plugins, Metal renderer | Feature-complete for v0.1. All performance targets met. |
| 5 | Platform & Ecosystem | 25+ | Native apps, multi-model, LSP, plugin marketplace | Production release. |

---

## Phase 0: Foundation (Weeks 1-3)

**Goal:** Everything needed to write and run tests before any feature code exists.

### Deliverables

- [ ] Repository structure and `build.zig` with all build targets defined
- [ ] `build.zig.zon` with pinned Zig version and dependency declarations
- [ ] Test harness framework:
  - [ ] Parallel test runner
  - [ ] Custom assertion library with clear diff output
  - [ ] Fixture loading utilities
- [ ] Mock LLM server:
  - [ ] HTTP server with SSE streaming
  - [ ] Scripted response sequences
  - [ ] Error simulation (429, network failure, malformed JSON)
  - [ ] Request recording for assertion
- [ ] Mock PTY:
  - [ ] Deterministic byte sequence replay
  - [ ] Write capture
  - [ ] Signal simulation
- [ ] Virtual filesystem:
  - [ ] In-memory file tree creation from fixtures
  - [ ] Operation tracking (reads, writes, deletes)
  - [ ] Error simulation
- [ ] CI pipeline (`.github/workflows/ci.yml`):
  - [ ] All stages defined (lint, build, test, conformance, integration, fuzz, bench, visual)
  - [ ] Tests will be empty/trivial but pipeline structure is complete
- [ ] `PHANTOM.md` project context file
- [ ] `.gitignore` configured for Zig build artifacts

### Exit Criteria

- `zig build test` succeeds with at least one trivial test per category
- CI pipeline runs green end-to-end
- Mock LLM server can serve a scripted multi-turn conversation
- Mock PTY can replay a recorded byte sequence

---

## Phase 1: Terminal Core (Weeks 4-8)

**Goal:** A working terminal emulator that can host a shell session.

### Deliverables

- [ ] VT parser:
  - [ ] Full state machine (ground, escape, CSI, OSC, DCS, etc.)
  - [ ] SIMD-accelerated UTF-8 fast path for ASCII-heavy output
  - [ ] All CSI sequences: cursor movement, erase, scroll, insert/delete
  - [ ] SGR attributes: bold, italic, underline, colors (16, 256, truecolor)
- [ ] Screen buffer:
  - [ ] Primary and alternate screen
  - [ ] PageList-based scrollback (bounded memory)
  - [ ] Line wrapping, rewrapping on resize
- [ ] PTY management:
  - [ ] Fork, exec, read/write
  - [ ] Resize (SIGWINCH)
  - [ ] Child process lifecycle (SIGCHLD)
- [ ] Input handling:
  - [ ] Keyboard (standard + Kitty keyboard protocol)
  - [ ] Mouse (X10, SGR modes)
  - [ ] Paste (bracketed paste mode)
- [ ] Config parser:
  - [ ] Key-value format parsing
  - [ ] Comptime schema validation
  - [ ] File loading (`~/.config/phantom/config`)
- [ ] Basic OpenGL renderer:
  - [ ] Text rendering with font atlas
  - [ ] Color rendering (all SGR modes)
  - [ ] Cursor rendering
  - [ ] No agent UI yet — just raw terminal
- [ ] Terminal conformance suite: all `vt_*` tests passing

### Dependencies

- Requires Phase 0: mock PTY for parser tests, test runner for conformance suite

### Exit Criteria

- Launch phantom, get a shell prompt
- Run `vim`, `htop`, `cat` on a large file — all render correctly
- Resize window — content reflows
- All terminal conformance tests green
- VT parser throughput > 500 MB/s

---

## Phase 2: Agent Engine (Weeks 9-14)

**Goal:** A working AI coding assistant in the terminal.

### Deliverables

- [ ] Anthropic Messages API client:
  - [ ] Streaming HTTP client (SSE parsing)
  - [ ] Authentication (API key from config or command)
  - [ ] Retry with exponential backoff on transient errors
  - [ ] Request construction (system message, conversation history, tools)
- [ ] Tool registry and dispatch:
  - [ ] Declarative tool definitions (comptime)
  - [ ] JSON schema generation for API
  - [ ] Runtime dispatch to handler functions
  - [ ] Tool result capture and formatting
- [ ] Built-in tools:
  - [ ] `Bash` — execute in managed PTY, stream output
  - [ ] `Read` — read file with line ranges
  - [ ] `Edit` — surgical string replacement
  - [ ] `Write` — create/overwrite file
  - [ ] `Search` — regex search over files (ripgrep-style)
- [ ] Permission engine:
  - [ ] Capability-based model (read, write, execute, network)
  - [ ] Policy file parsing (`.phantom/permissions.toml`)
  - [ ] Per-tool, per-scope rules
  - [ ] Interactive approve/deny prompt
- [ ] Context assembly:
  - [ ] `PHANTOM.md` loading and inclusion
  - [ ] Git status and branch info
  - [ ] Relevant file inclusion heuristics
  - [ ] Tool result inclusion in conversation
- [ ] Conversation manager:
  - [ ] Message history management
  - [ ] `/clear` — reset conversation
  - [ ] `/compact` — LLM-powered summarization
- [ ] Interactive shell:
  - [ ] Multiline input editing
  - [ ] Input history (up/down arrows)
  - [ ] Slash command parsing and dispatch
  - [ ] `!command` passthrough to shell
- [ ] Streaming renderer integration:
  - [ ] Token-by-token text rendering
  - [ ] Tool use block rendering (collapsible)
  - [ ] Thinking indicator (spinner)
- [ ] Agent conformance suite: all `agent_*` tests passing

### Dependencies

- Requires Phase 1: terminal emulation for PTY-based tool execution and rendering
- Requires Phase 0: mock LLM server for all agent tests

### Exit Criteria

- Full coding conversation: ask a question, agent reads code, suggests edits, user approves
- Agent executes bash commands, output streams in real-time
- Permission system blocks unauthorized tool use
- All agent conformance tests green
- Token streaming latency < 5ms from API chunk to screen

---

## Phase 3: Session & Persistence (Weeks 15-18)

**Goal:** Conversations survive restarts. Users can rewind mistakes.

### Deliverables

- [ ] SQLite session store:
  - [ ] Schema design (conversations, messages, tool_results, checkpoints, usage)
  - [ ] CRUD operations with prepared statements
  - [ ] Full-text search via FTS5
  - [ ] Concurrent read safety
- [ ] Conversation persistence:
  - [ ] Auto-save on each message
  - [ ] Resume previous session on launch
  - [ ] List and switch between sessions
- [ ] Checkpoint system:
  - [ ] Automatic checkpoint on file edits
  - [ ] Git stash-based code snapshots
  - [ ] Checkpoint metadata in session DB
  - [ ] `/rewind [n]` command
- [ ] Prompt history:
  - [ ] Persistent history across sessions
  - [ ] `Ctrl+R` fuzzy search
  - [ ] Deduplication
- [ ] Token tracking:
  - [ ] Per-message token counts (input + output)
  - [ ] Running cost calculation
  - [ ] Display in status bar footer
- [ ] Session export:
  - [ ] `/export json` — full conversation as JSON
  - [ ] `/export md` — human-readable markdown
- [ ] Session conformance tests passing

### Dependencies

- Requires Phase 2: agent engine produces conversations to persist

### Exit Criteria

- Close phantom, reopen, `/resume` continues where you left off
- `/rewind` restores files and conversation to checkpoint state
- `Ctrl+R` finds prompts from previous sessions
- Session load time < 200ms for 100-message conversation

---

## Phase 4: Polish & Power Features (Weeks 19-24)

**Goal:** Feature-complete for v0.1 public release.

### Deliverables

- [ ] Subagent / Task tool:
  - [ ] Subagent pool with work-stealing queue
  - [ ] Dedicated PTY per subagent
  - [ ] Visual multiplexing (split panes or status indicators)
  - [ ] Result collection and integration into parent conversation
- [ ] Background job manager:
  - [ ] Long-running processes tracked in status bar
  - [ ] Output captured to scrollback
  - [ ] Job list, cancel, foreground
- [ ] MCP client:
  - [ ] MCP protocol implementation
  - [ ] Tool discovery from MCP servers
  - [ ] `/mcp` commands (connect, list, disconnect)
- [ ] Plan mode:
  - [ ] `/plan` enters think-before-execute mode
  - [ ] Dedicated plan view with collapsible outline
  - [ ] Per-step approve/reject
- [ ] Plugin system:
  - [ ] Plugin manifest parsing
  - [ ] Slash command plugins
  - [ ] Tool plugins
  - [ ] Hook plugins (pre/post tool execution)
  - [ ] `phantom plugin add/remove/list`
- [ ] Theme support:
  - [ ] Ghostty-compatible theme format
  - [ ] `/theme` command
  - [ ] Custom shader support
- [ ] Metal renderer (macOS):
  - [ ] Full rendering feature parity with OpenGL
  - [ ] macOS-native performance optimizations
- [ ] Status bar, diff overlays, thinking indicator (polished UI)
- [ ] All integration tests passing
- [ ] All performance benchmarks hitting targets

### Dependencies

- Requires Phase 2 + 3: full agent and session infrastructure

### Exit Criteria

- All Tier 1 + Tier 2 features working
- Performance targets met (< 100ms startup, < 5ms token-to-screen, < 50MB idle)
- > 80% test coverage
- Zero P0 bugs

---

## Phase 5: Platform & Ecosystem (Weeks 25+)

**Goal:** Production release, native platform apps, ecosystem growth.

### Deliverables

- [ ] macOS native app (Swift/AppKit shell consuming libphantom)
- [ ] Linux GTK4 app
- [ ] `libphantom` C API stabilization and documentation
- [ ] `phantom.h` header generation from source
- [ ] Multi-model support:
  - [ ] OpenAI-compatible API provider
  - [ ] Local model support via ollama
  - [ ] `/model` command to switch
- [ ] LSP integration in indexer:
  - [ ] Connect to language servers
  - [ ] Go-to-definition, hover, references available to agent
- [ ] Plugin marketplace / registry
- [ ] Documentation site
- [ ] Homebrew formula, AUR package, .deb/.rpm packages

### Exit Criteria

- Native macOS app passes Apple notarization
- Linux GTK4 app packages for Ubuntu, Fedora, Arch
- libphantom API documented with examples
- At least 3 community plugins in registry

---

## Open Questions

These decisions should be resolved during Phase 0, before they affect implementation.

| Question | Options | Current Leaning | Resolve By |
|----------|---------|-----------------|------------|
| Renderer abstraction | Direct Metal/GL vs. WGPU | Direct (Ghostty alignment) | Phase 0 |
| Plugin sandbox | WASM, subprocess, or none | WASM for untrusted, direct for trusted | Phase 0 |
| Config hot reload strategy | Full reload vs. incremental | Incremental (Ghostty pattern) | Phase 1 |
| Ship as single binary? | Static link everything vs. dynamic | Static single binary | Phase 2 |
| Subagent isolation | Thread pool vs. process pool | Thread pool with own PTY | Phase 4 |
| WASM runtime for plugins | Wasmtime, Wasmer, or built-in | TBD — evaluate during Phase 4 | Phase 4 |
