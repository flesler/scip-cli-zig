# scip-cli-zig

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

Zig implementation of [scip-cli](https://github.com/flesler/scip-cli) — fast code intelligence via SCIP indexes for TypeScript/JavaScript and Python (Go/Rust indexing not ported yet).

Feature and CLI output parity with upstream **scip-cli 2.5.0** (Python reference). Cross-language integration tests compare stdout/stderr/exit codes against `scip-cli` on PATH.

## Why

AI agents waste tokens on grep and file scanning. scip-cli gives precise, type-aware navigation in milliseconds — and `analyze` surfaces dead code, cycles, and coupling from the SCIP index.

## Installation

**From source** (requires [Zig 0.17.0-dev](https://ziglang.org/download/) or newer):

```bash
git clone https://github.com/flesler/scip-cli-zig
cd scip-cli-zig
git checkout v2.5.0          # optional pin
zig build -Doptimize=ReleaseFast
./zig-out/bin/scip-cli --version   # must show scip-cli 2.5.0
```

Or download a release binary from [GitHub Releases](https://github.com/flesler/scip-cli-zig/releases).

The built binary is named `scip-cli` — rename or symlink to `scip-cli-zig` so you do **not** shadow Python `scip-cli` on PATH.

**Zig package manager** (no central registry; source fetch only):

```bash
zig fetch --save=scipcli git+https://github.com/flesler/scip-cli-zig/#v2.5.0
```

`build.zig.zon` defines the hashed tarball (`third_party/` includes vendored SQLite). Usual install path is clone + `zig build`.

**Prerequisites:** Node.js (`npx`) for TypeScript/Python indexers. Indexers install on first use; the `scip` converter auto-downloads to `~/.cache/scip-cli/bin/`.

## For AI Agents

```bash
./zig-out/bin/scip-cli skill ~/.claude/skills/scip-cli/
./zig-out/bin/scip-cli skill   # dump SKILL.md to stdout
```

Bundled from `src/commands/SKILL.md` (synced from upstream). See also `migration-problems.md` for Zig 0.17 port traps.

## Usage

```bash
scip-cli <command> [arguments]
```

| Command | Purpose |
|---------|---------|
| `refs` | Find references to a symbol |
| `code` | Definition + source snippet |
| `search` | Search symbols by pattern |
| `symbols` | List symbols in a file |
| `rdeps` | Reverse file dependencies |
| `deps` | Outbound dependencies |
| `members` | Class/interface members |
| `analyze` | SQL health dashboards |
| `reindex` | Force re-index |
| `skill` | Install or dump SKILL.md |

See `scip-cli skill` or upstream [README](https://github.com/flesler/scip-cli) for pipelines, analyze tiers, and `.scip-cli.json` options.

## Development

```bash
make setup           # git hooks (bash, no Python)
zig build            # zig-out/bin/scip-cli
zig build test       # unit tests
zig build test-cross # parity vs Python scip-cli (needs npx + scip-cli on PATH)
zig fmt src tests
make pre-commit      # zig fmt --check + zig build test (publish gate)
make sync-upstream   # refresh fixtures/docs from upstream Python repo
```

Git hooks (after `make setup`):

| Hook | Tool |
|------|------|
| Format | `zig fmt` (auto-fix staged `.zig` files) |
| Test | `zig build test` (when `.zig` / `build.zig` / `build.zig.zon` staged) |

Hooks and `scripts/{test,publish}.sh` source `scripts/dev-env.sh`, which resets `$HOME` if cross-test isolation (`tests/cross/*-home`) leaked into your shell, and points `GIT_CONFIG_GLOBAL` at your real `~/.gitconfig` when needed.

Release: `scripts/publish.sh patch` (or `minor` / `major`) — test, version bump (`src/version.zig` + `build.zig.zon`), tag, push, GitHub release + Linux binary, smoke-build from tag.

**Cross-language parity:** `tests/cross_test.zig` runs the same commands against Python `scip-cli` and `zig-out/bin/scip-cli` on the shared `typescript-project` fixture.

### Supported projects

| Language | Markers | Indexer | Zig port |
|----------|---------|---------|----------|
| TypeScript/JS | `package.json`, `tsconfig.json` | `scip-typescript` (via `npx`) | yes |
| Python | `pyproject.toml`, `setup.py` | `scip-python` (via `npx`) | yes |
| Go | `go.mod` | `scip-go` (via `go install`) | not yet |
| Rust | `Cargo.toml` | `rust-analyzer` (via `rustup`) | not yet |

Optional manual indexer install:

```bash
npm install -g @sourcegraph/scip-typescript
npm install -g @sourcegraph/scip-python
```

`.scip-cli.json` `maxHeapMb` tunes Node heap for `scip-typescript` / `scip-python` only.

`SCIP_CLI_TS_INDEX_BATCH_SIZE` splits large TS monorepos into multiple `scip-typescript` runs. `SCIP_CLI_INDEX_WORKERS` controls parallel batch runs (default: up to 8).

### Python / `test-cross`

This repo is Zig-only for build and hooks. Python appears only for **cross-comparison tests** (`zig build test-cross`), which diff output against the reference [scip-cli](https://github.com/flesler/scip-cli) install (`scip-cli` on PATH, or a sibling `../scip-cli` with `pip install -e ".[dev]"`). Requires Node.js + `npx` for the shared fixture index.

## License

MIT
