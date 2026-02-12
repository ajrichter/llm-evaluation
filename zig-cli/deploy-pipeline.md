# Deploy Pipeline

This document defines the CI/CD pipeline, release process, artifact management, and gating rules for Phantom.

---

## 1. Pipeline Overview

Every commit triggers the full pipeline. PRs must pass all stages before merge. The pipeline is designed around **fast feedback first** — cheap checks run before expensive ones.

```
┌─────────┐   ┌─────────┐   ┌─────────┐   ┌─────────────┐
│  lint   │──>│  build  │──>│  unit   │──>│ conformance │
│ (30s)   │   │ (2min)  │   │ (1min)  │   │   (3min)    │
└─────────┘   └─────────┘   └─────────┘   └──────┬──────┘
                                                   │
              ┌─────────┐   ┌─────────┐   ┌────────▼──────┐
              │ visual  │<──│  bench  │<──│ integration  │
              │ (2min)  │   │ (3min)  │   │   (5min)     │
              └────┬────┘   └─────────┘   └──────────────┘
                   │
              ┌────▼────┐
              │  fuzz   │
              │ (10min) │
              └─────────┘
```

**Total pipeline time target: < 25 minutes** for full run. The critical path (lint -> build -> unit -> conformance -> integration) completes in ~12 minutes.

---

## 2. Pipeline Stages

### Stage 1: Lint (~30s)

Fast syntax and style checks. Fails fast before any compilation.

| Check | Tool | Rule |
|-------|------|------|
| Code formatting | `zig fmt --check src/ tests/` | All code must be zig-fmt'd |
| Import ordering | Custom lint step | Std library first, then project imports |
| Deprecated API usage | Comptime checks | No use of deprecated internal APIs |
| TODO/FIXME audit | Grep-based check | New TODOs must reference an issue number |

### Stage 2: Build (~2min)

Compile the project in multiple configurations.

| Target | Configuration | Purpose |
|--------|--------------|---------|
| `x86_64-linux` | Debug | Primary dev/test target |
| `x86_64-linux` | ReleaseSafe | Release candidate with safety checks |
| `x86_64-linux` | ReleaseFast | Production binary |
| `aarch64-linux` | ReleaseFast | ARM Linux support |
| `x86_64-macos` | ReleaseFast | macOS Intel |
| `aarch64-macos` | ReleaseFast | macOS Apple Silicon |
| `libphantom.so` | ReleaseFast | Shared library (Linux) |
| `libphantom.dylib` | ReleaseFast | Shared library (macOS) |

**Artifacts:** All binaries and libraries are uploaded as build artifacts for downstream stages.

### Stage 3: Unit Tests (~1min)

Run all unit tests with leak detection enabled.

```bash
zig build test -Drelease-debug
```

| Rule | Enforcement |
|------|------------|
| All unit tests pass | Pipeline fails on any test failure |
| No memory leaks | `GeneralPurposeAllocator` in test mode detects leaks |
| No new test warnings | Warnings treated as errors in CI |
| Coverage collected | Coverage report uploaded as artifact |

### Stage 4: Conformance Tests (~3min)

Run behavioral conformance suites. These validate contracts, not implementation details.

| Suite | Description | Gate |
|-------|-------------|------|
| Terminal conformance | VT parsing, screen state, PTY behavior | All must pass |
| Agent conformance | Tool dispatch, permissions, streaming, error recovery | All must pass |
| Session conformance | Save/load roundtrip, checkpoint integrity | All must pass |
| Config conformance | Parsing, validation, hot reload behavior | All must pass |

### Stage 5: Integration Tests (~5min)

End-to-end scenarios using mock LLM server, real (sandboxed) filesystem, and input replay.

| Rule | Enforcement |
|------|------------|
| All e2e scenarios pass | Pipeline fails on any failure |
| Test isolation verified | No test leaves side effects for another |
| Timeout per test: 30s | Hung tests are killed and reported |

### Stage 6: Performance Benchmarks (~3min)

Microbenchmarks for critical paths. Results compared against the baseline from `main`.

| Rule | Enforcement |
|------|------------|
| Benchmark regressions > 10% | **Block merge** — requires explicit override |
| Benchmark regressions > 5% | Warning in PR comment |
| Benchmark improvements > 10% | Noted in PR comment, baseline updated on merge |
| Results stored as JSON artifact | Historical tracking and dashboards |

### Stage 7: Visual Regression (~2min)

Headless renderer tests comparing screenshots against reference images.

| Rule | Enforcement |
|------|------------|
| Pixel diff > threshold | **Block merge** — requires manual approval of new screenshots |
| New UI elements | Must include reference images |
| Approved diffs | Update reference images in the same PR |

### Stage 8: Fuzz Testing (~10min)

Short fuzz runs on every PR. Extended overnight runs on `main`.

| Target | Duration (PR) | Duration (nightly) |
|--------|---------------|-------------------|
| VT parser | 2 min | 2 hours |
| Config parser | 2 min | 1 hour |
| Agent response parser | 3 min | 2 hours |
| MCP message parser | 3 min | 1 hour |

| Rule | Enforcement |
|------|------------|
| Any crash | **P0 bug** — blocks release |
| Corpus growth | New interesting inputs added to corpus automatically |
| Crash reproduction | Failing input saved as regression test |

---

## 3. Branch Strategy

```
main (protected)
  │
  ├── feature/terminal-parser
  ├── feature/agent-engine
  ├── feature/renderer-opengl
  ├── fix/vt-color-regression
  └── claude/<agent-session-id>    # Claude Code agent branches
```

| Branch | Rules |
|--------|-------|
| `main` | Protected. Requires PR with all pipeline stages green. No force push. |
| `feature/*` | Developer branches. Push freely. PRs into `main`. |
| `fix/*` | Bug fix branches. Same rules as feature branches. |
| `claude/*` | Agent-generated branches. Same pipeline requirements for merge. |
| `release/*` | Created from `main` for release candidates. Tag-based releases. |

---

## 4. Release Process

### Versioning

Semantic versioning: `MAJOR.MINOR.PATCH`

- **MAJOR:** Breaking changes to `libphantom` C API or config format
- **MINOR:** New features, new tools, new slash commands
- **PATCH:** Bug fixes, performance improvements

### Release Steps

1. **Create release branch** from `main`: `release/v0.1.0`
2. **Run full pipeline** including extended fuzz (2+ hours)
3. **Build release artifacts** for all platforms:
   - `phantom-v0.1.0-x86_64-linux.tar.gz`
   - `phantom-v0.1.0-aarch64-linux.tar.gz`
   - `phantom-v0.1.0-x86_64-macos.tar.gz`
   - `phantom-v0.1.0-aarch64-macos.tar.gz`
   - `libphantom-v0.1.0-x86_64-linux.tar.gz` (shared library + header)
   - `libphantom-v0.1.0-aarch64-macos.tar.gz`
4. **Generate checksums** (SHA-256) for all artifacts
5. **Tag the release** commit: `git tag v0.1.0`
6. **Publish artifacts** to GitHub Releases
7. **Update Homebrew formula** (macOS) and package manifests

### Artifact Contents

Each platform archive contains:

```
phantom-v0.1.0-aarch64-macos/
├── bin/phantom              # CLI binary
├── lib/libphantom.dylib     # Shared library
├── include/phantom.h        # C API header
├── share/
│   ├── themes/              # Built-in themes
│   └── completions/         # Shell completions (bash, zsh, fish)
├── LICENSE
└── README.md
```

---

## 5. Environment Configuration

### CI Environment Requirements

| Requirement | Details |
|-------------|---------|
| Zig compiler | Latest stable (pinned in `build.zig.zon`) |
| OS | Ubuntu 22.04+ (Linux CI), macOS 13+ (macOS CI) |
| GPU | Not required — headless renderer for CI |
| Memory | 8GB minimum (fuzz testing is memory-intensive) |
| Disk | 10GB free (build artifacts, fuzz corpus) |

### Secrets Management

| Secret | Usage | Storage |
|--------|-------|---------|
| GitHub token | PR comments, artifact uploads | GitHub Actions secrets |
| Code signing key (macOS) | Sign release binaries | GitHub Actions secrets |
| Notarization credentials | Apple notarization | GitHub Actions secrets |

**No LLM API keys in CI.** All tests use the mock LLM server. This is a hard rule — no exceptions.

---

## 6. Monitoring & Alerts

| Signal | Trigger | Action |
|--------|---------|--------|
| Pipeline failure on `main` | Any stage fails | Alert in team channel, block further merges |
| Fuzz crash (nightly) | Any fuzzer finds a crash | P0 issue created automatically |
| Benchmark regression on `main` | > 5% regression merged | Alert in team channel |
| Build time regression | Pipeline > 30min | Investigate, optimize or parallelize |
| Coverage drop | < 80% line coverage on `main` | Warning, tracked in dashboard |

---

## 7. Pipeline-as-Code

The pipeline is defined in `.github/workflows/` and versioned alongside the source code. No external CI configuration.

```
.github/
└── workflows/
    ├── ci.yml              # Main pipeline (all stages)
    ├── nightly-fuzz.yml    # Extended overnight fuzz runs
    ├── release.yml         # Release artifact build + publish
    └── benchmark.yml       # Benchmark baseline update (runs on main merge)
```

Changes to pipeline definitions go through the same PR review process as code changes.
