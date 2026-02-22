# PHANTOM

AI context file for agents working on the Phantom codebase.

## Project

Phantom is a GPU-accelerated interactive terminal shell for agentic AI coding, built in Zig.
It follows a library-first architecture (`libphantom`) with platform-native GUI shells as thin consumers.

## Architecture

- `src/lib.zig` — Library entry point, C ABI exports
- `src/main.zig` — CLI binary entry point
- `src/terminal/` — VT parser, screen buffer, PTY, input handling
- `src/agent/` — LLM API client, tool registry, permissions, conversation management
- `src/renderer/` — GPU rendering (Metal/OpenGL) — not yet implemented
- `src/session/` — SQLite session store, checkpoints
- `src/config/` — Key-value config parser, schema, hot reload
- `src/indexer/` — Filesystem watcher, codebase indexer
- `src/plugin/` — Plugin system (Tier 3, not yet implemented)

## Building

```bash
zig build          # Build all targets
zig build test     # Run all tests
zig build run      # Run the CLI
```

## Testing

- Tests are in `tests/` with subcategories: harness, conformance, unit, integration, performance, fuzz
- Mock infrastructure: `tests/harness/mocks/` — LLM server, PTY, filesystem, MCP server
- All tests run without network access. LLM interactions use the mock server.
- Use `std.testing.allocator` in ALL tests for leak detection.

## Conventions

- `zig fmt` is enforced — run before committing
- No `@panic` in library code except truly unrecoverable states
- All public functions accept an `Allocator` parameter
- Error unions everywhere — no hidden panics
- C ABI exports: opaque handles, c_int return codes, null-terminated strings

## Current Phase

Phase 0 (Foundation) — Build system, test harness, mock infrastructure, CI pipeline.
See `zig-cli/progress-tracker.json` for detailed status.
