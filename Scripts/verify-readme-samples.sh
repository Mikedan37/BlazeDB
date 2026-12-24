#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/readme-verify-common.sh
source "$ROOT_DIR/Scripts/lib/readme-verify-common.sh"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/blazedb-readme-samples-XXXXXX")"
MAX_SECONDS=300

cleanup() {
  git -C "$ROOT_DIR" worktree remove --force "$TMP_DIR" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== BlazeDB README sample verification ==="

echo "Checking coverage checklist ↔ harness sync"
"$ROOT_DIR/Scripts/check-readme-sample-coverage.sh"

echo "Creating detached worktree at: $TMP_DIR"
git -C "$ROOT_DIR" worktree add --detach "$TMP_DIR" HEAD >/dev/null

echo "Syncing local working-tree changes into sample snapshot"
while IFS= read -r relpath; do
  [ -z "$relpath" ] && continue
  src="$ROOT_DIR/$relpath"
  dst="$TMP_DIR/$relpath"
  mkdir -p "$(dirname "$dst")"
  if [ -d "$src" ]; then
    rm -rf "$dst"
    cp -R "$src" "$dst"
  elif [ -f "$src" ]; then
    cp "$src" "$dst"
  fi
done < <(
  {
    git -C "$ROOT_DIR" diff --name-only
    git -C "$ROOT_DIR" diff --cached --name-only
    git -C "$ROOT_DIR" ls-files --others --exclude-standard
  } | sort -u
)

echo "Running StartHere (the README's own code)"
START_TS="$(date +%s)"
mkdir -p "$TMP_DIR/sample-home"
if ! START_HERE_OUTPUT="$(readme_verify_run_product StartHere "$TMP_DIR" "$TMP_DIR/sample-home")"; then
  echo "$START_HERE_OUTPUT"
  echo "FAILED: the first sample in README.md does not run"
  exit 1
fi
if [ "$(echo "$START_HERE_OUTPUT" | grep -c "Milk and eggs")" -ne 2 ]; then
  echo "$START_HERE_OUTPUT"
  echo "FAILED: the first sample in README.md should find the note twice, by query and by id"
  exit 1
fi
echo "PASS: README sample"

echo "Running ReadmeSamples (more documented patterns)"
if readme_verify_run_product ReadmeSamples "$TMP_DIR" "$TMP_DIR/sample-home"; then
  END_TS="$(date +%s)"
  ELAPSED="$((END_TS - START_TS))"
  echo "Sample verification runtime: ${ELAPSED}s"
  if [ "$ELAPSED" -gt "$MAX_SECONDS" ]; then
    echo "FAILED: README samples exceeded ${MAX_SECONDS}s target"
    exit 1
  fi
  echo "PASS: README samples compile and run within ${MAX_SECONDS}s"
else
  echo "FAILED: ReadmeSamples did not complete successfully"
  exit 1
fi

echo "=== README sample verification complete ==="
