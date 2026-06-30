.PHONY: setup pre-commit test build test-cross fmt fmt-check sync-upstream check-upstream

setup:
	@chmod +x scripts/hooks/pre-commit
	@git config core.hooksPath scripts/hooks
	@echo "Ready. Git hooks in scripts/hooks/ (no Python required)."

pre-commit:
	./scripts/test.sh

test:
	zig build test

build:
	zig build -Doptimize=ReleaseFast

test-cross:
	zig build test-cross

fmt:
	zig fmt src tests

fmt-check:
	zig fmt --check src tests

sync-upstream:
	@chmod +x scripts/sync-upstream.sh
	@scripts/sync-upstream.sh --apply

check-upstream:
	@chmod +x scripts/sync-upstream.sh
	@scripts/sync-upstream.sh --check
