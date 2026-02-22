# PHANTOM — Zig CLI Tool

**Codename:** Phantom
**Tagline:** A slim, GPU-accelerated interactive shell for agentic AI coding — inspired by Ghostty, powered by the best of Claude Code.

This folder contains planning and design documents for Phantom, a purpose-built terminal that drops you into a Claude Code-style interactive AI shell where the terminal, the shell, and the agent are co-designed as a single system.

## Documents

| Document | Description |
|----------|-------------|
| [Architecture](./architecture.md) | Library-first architecture, module design, thread model, and Zig best practices |
| [Testing](./testing.md) | Test harness design, conformance suites, mocks, fuzz testing, and coverage goals |
| [Deploy Pipeline](./deploy-pipeline.md) | CI/CD stages, release process, artifact management, and gating rules |
| [Implementation Plan](./implementation-plan.md) | Phased roadmap with deliverables, exit criteria, and open questions |

## Design Principles

1. **Speed, Features, Native — pick all three.** GPU-accelerated rendering. Platform-native chrome. Rich agent features.
2. **Library-first architecture.** The core is a C-ABI compatible library (`libphantom`). GUI apps are thin consumers.
3. **Scalable by default.** Multi-threaded I/O, renderer, and agent loops on separate threads.
4. **Convention over configuration, but configurable.** Zero config to start. Deep customization for power users.
5. **Privacy-first.** No telemetry. No cloud dependency for core features. API keys stay local.
6. **Test-driven from day zero.** Every subsystem has conformance tests before implementation begins.

## Why Zig?

- Single binary output with no runtime dependencies
- Predictable performance with no hidden allocations
- C ABI compatibility — `libphantom` can be consumed by Swift, GTK, or any FFI-capable host
- Comptime for configuration validation and documentation generation at build time
- Cross-compilation to all major platforms from a single build host
- Architectural alignment with Ghostty (the reference for terminal GPU rendering in Zig)

## Status

**Phase: Planning** — Documents in this folder describe the intended design. Implementation has not yet started.
