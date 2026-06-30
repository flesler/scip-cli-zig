#!/usr/bin/env bash
# Publish gate: fmt + unit tests (no test-cross — needs npx + Python scip-cli).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/dev-env.sh
source "${ROOT}/scripts/dev-env.sh"
cd "${ROOT}"

echo "Running zig fmt --check..."
zig fmt --check src tests

echo "Running zig build test..."
zig build test

echo "All checks passed!"
