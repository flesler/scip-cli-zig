#!/usr/bin/env bash
# Bump version (optional), test, tag, push, GitHub release + binary artifact,
# then smoke-test a clean build from the tag.
set -euo pipefail

if [ ! -t 1 ]; then
    echo "Error: publish.sh must be run unfiltered (stdout is piped)" >&2
    echo "Run directly without | tail, | head, etc." >&2
    exit 1
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/dev-env.sh
source "${ROOT}/scripts/dev-env.sh"
cd "${ROOT}"

BUMP="${1:-}"
VERSION_FILE="src/version.zig"
ZON_FILE="build.zig.zon"
BIN_NAME="scip-cli"
GH_SCRIPTS="${GH_SCRIPTS:-${HOME}/.claude/skills/gh/scripts}"
SYNC_RELEASE="${GH_SCRIPTS}/sync-github-release.sh"

usage() {
	cat <<'EOF'
Usage: scripts/publish.sh [patch|minor|major]

  patch|minor|major  Bump src/version.zig (+ build.zig.zon), commit, then publish
  (no argument)      Publish the current version without bumping

Runs scripts/test.sh and scripts/build.sh, creates git tag vX.Y.Z, pushes,
creates/updates a GitHub release (with linux binary), then smoke-builds from tag:
  git archive vX.Y.Z | tar -x … && zig build -Doptimize=ReleaseFast
  scip-cli --version  (must report scip-cli X.Y.Z)
EOF
	exit 1
}

case "${BUMP}" in
"" | patch | minor | major) ;;
-h | --help) usage ;;
*)
	echo "Error: unknown bump level '${BUMP}' (expected patch, minor, or major)" >&2
	usage
	;;
esac

read_version() {
	grep -E 'pub const version = ' "${VERSION_FILE}" | sed -E 's/.*"([^"]+)".*/\1/'
}

bump_version() {
	local level="$1"
	local current major minor patch new
	current="$(read_version)"
	IFS=. read -r major minor patch <<<"${current}"
	case "${level}" in
	patch) patch=$((patch + 1)) ;;
	minor)
		minor=$((minor + 1))
		patch=0
		;;
	major)
		major=$((major + 1))
		minor=0
		patch=0
		;;
	*)
		echo "Error: invalid bump level: ${level}" >&2
		exit 1
		;;
	esac
	new="${major}.${minor}.${patch}"
	sed -i "s/pub const version = \".*\"/pub const version = \"${new}\"/" "${VERSION_FILE}"
	sed -i "s/\\.version = \".*\"/\\.version = \"${new}\"/" "${ZON_FILE}"
	printf '%s' "${new}"
}

local_binary() {
	printf '%s/zig-out/bin/%s' "${ROOT}" "${BIN_NAME}"
}

has_local_mapping() {
	local bin mapped
	bin="$(command -v "${BIN_NAME}" 2>/dev/null || true)"
	mapped="$(local_binary)"
	[[ -n "${bin}" && "${bin}" == "${mapped}" ]]
}

version_line() {
	"$(local_binary)" --version 2>/dev/null | head -1
}

version_ok() {
	local out="$1"
	[[ "${out}" == "${BIN_NAME} ${VERSION}"* ]]
}

"${ROOT}/scripts/test.sh"

if [[ -n "${BUMP}" ]]; then
	if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
		echo "Error: working tree has uncommitted changes; commit or stash before bumping" >&2
		git status --short
		exit 1
	fi

	echo "Bumping ${BUMP} version..."
	NEW_VERSION="$(bump_version "${BUMP}")"
	echo "New version: ${NEW_VERSION}"

	git add "${VERSION_FILE}" "${ZON_FILE}"
	git commit -m "v${NEW_VERSION}"
fi

"${ROOT}/scripts/build.sh"

VERSION="$(read_version)"
echo "Publishing version ${VERSION}..."

LOCAL_OUT="$(version_line)"
if ! version_ok "${LOCAL_OUT}"; then
	echo "Error: local binary version mismatch: ${LOCAL_OUT}" >&2
	exit 1
fi

if git rev-parse "v${VERSION}" >/dev/null 2>&1; then
	echo "Error: tag v${VERSION} already exists" >&2
	exit 1
fi

HAD_LOCAL_MAPPING=0
if has_local_mapping; then
	HAD_LOCAL_MAPPING=1
	echo "Detected local mapping: $(local_binary)"
fi

echo "Creating git tag v${VERSION}..."
git tag -a "v${VERSION}" -m "v${VERSION}"
git push origin HEAD "v${VERSION}"

REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
if [[ -z "${REPO}" ]]; then
	REPO="flesler/scip-cli-zig"
fi

"${SYNC_RELEASE}" "${REPO}" "${VERSION}" --install "$(cat <<EOF
\`\`\`bash
git clone https://github.com/${REPO}
cd scip-cli-zig
git checkout v{{VERSION}}
zig build -Doptimize=ReleaseFast
./zig-out/bin/scip-cli --version
\`\`\`
EOF
)" --execute

ARTIFACT_DIR="${ROOT}/dist"
mkdir -p "${ARTIFACT_DIR}"
ARCH="$(uname -m)"
ARTIFACT_NAME="${BIN_NAME}-${VERSION}-linux-${ARCH}"
ARTIFACT_PATH="${ARTIFACT_DIR}/${ARTIFACT_NAME}"
cp "$(local_binary)" "${ARTIFACT_PATH}"
gh release upload "v${VERSION}" -R "${REPO}" "${ARTIFACT_PATH}#${ARTIFACT_NAME}" --clobber

echo "Smoke testing source build @v${VERSION}..."
SMOKE_DIR="$(mktemp -d)"
cleanup() {
	rm -rf "${SMOKE_DIR}"
}
trap cleanup EXIT

git archive "v${VERSION}" | tar -x -C "${SMOKE_DIR}"
(
	cd "${SMOKE_DIR}"
	zig build -Doptimize=ReleaseFast
)

SMOKE_BIN="${SMOKE_DIR}/zig-out/bin/${BIN_NAME}"
SMOKE_OUT="$("${SMOKE_BIN}" --version 2>/dev/null | head -1)"
if ! version_ok "${SMOKE_OUT}"; then
	echo "Error: smoke build version mismatch: ${SMOKE_OUT}" >&2
	exit 1
fi
echo "Smoke test OK: ${SMOKE_OUT}"

if [[ "${HAD_LOCAL_MAPPING}" -eq 1 ]]; then
	echo "Restoring local mapping (zig build)..."
	zig build -Doptimize=ReleaseFast
	RESTORED_OUT="$(version_line)"
	if ! version_ok "${RESTORED_OUT}"; then
		echo "Error: restored local version mismatch: ${RESTORED_OUT}" >&2
		exit 1
	fi
	echo "Local mapping restored: ${RESTORED_OUT}"
else
	echo "No local zig-out/bin mapping to restore"
fi

echo "Published v${VERSION} successfully!"
echo "Release: https://github.com/${REPO}/releases/tag/v${VERSION}"
