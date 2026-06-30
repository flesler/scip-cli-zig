#!/usr/bin/env bash
# Source from hooks/scripts: repair $HOME when cross-test isolation leaked into the shell.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT

real_home() {
	if [[ -n "${SCIP_CLI_REAL_HOME:-}" ]]; then
		printf '%s' "${SCIP_CLI_REAL_HOME}"
		return
	fi
	if [[ -n "${USER:-}" ]] && [[ -d "/home/${USER}" ]]; then
		printf '%s' "/home/${USER}"
		return
	fi
	getent passwd "${USER:-root}" 2>/dev/null | cut -d: -f6
}

# Bare `HOME=…/tests/cross/py-fixture-home` in a persistent shell (agent debugging) sticks.
# `zig build test-cross` itself does not export HOME; mimic cross tests with `env HOME=… cmd`.
if [[ "${HOME:-}" == *"/tests/cross/"* ]] || [[ ! -f "${HOME:-}/.gitconfig" ]]; then
	export HOME="$(real_home)"
fi

# When HOME was isolated, git still needs the real ~/.gitconfig (dotfiles symlink).
if [[ ! -f "${HOME}/.gitconfig" ]]; then
	for candidate in "/home/${USER}/.gitconfig" "/home/flesler/.gitconfig"; do
		if [[ -f "${candidate}" ]]; then
			export GIT_CONFIG_GLOBAL="${candidate}"
			break
		fi
	done
fi
