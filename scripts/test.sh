#!/usr/bin/env bash
# Publish gate: fmt + unit tests (no test-cross — needs npx + Python scip-cli).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

echo "Running zig fmt --check..."
zig fmt --check src tests

echo "Running zig build test..."
zig build test

echo "All checks passed!"
