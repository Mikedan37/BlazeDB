#!/bin/bash
# Validates Examples/ReadmeSamples/README.md coverage table ↔ harness sync.
# Also compares the samples in README.md and Docs/GettingStarted/README.md with the code that CI runs.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COVERAGE_DOC="$ROOT_DIR/Examples/ReadmeSamples/README.md"
MAIN_SWIFT="$ROOT_DIR/Examples/ReadmeSamples/main.swift"
PACKAGE_SWIFT="$ROOT_DIR/Package.swift"

if [[ ! -f "$COVERAGE_DOC" ]]; then
  echo "FAILED: missing $COVERAGE_DOC"
  exit 1
fi

TABLE=$(
  awk '
    /^## Coverage table$/ { in_table=1; next }
    in_table && /^## / { exit }
    in_table && /^\|/ && !/^\|[-| ]+\|/ && !/README anchor/ { print }
  ' "$COVERAGE_DOC"
)

if [[ -z "$TABLE" ]]; then
  echo "FAILED: could not parse coverage table in $COVERAGE_DOC"
  exit 1
fi

failures=0

check_verify_function() {
  local fn="$1"
  if ! grep -q "func ${fn}()" "$MAIN_SWIFT"; then
    echo "FAILED: coverage table references ${fn}() but it is not defined in main.swift"
    failures=$((failures + 1))
    return
  fi
  if ! grep -q "try ${fn}()" "$MAIN_SWIFT"; then
    echo "FAILED: ${fn}() is defined but not called from main()"
    failures=$((failures + 1))
    return
  fi
  echo "OK: ${fn}()"
}

check_hello_blazedb() {
  if ! grep -q 'name: "HelloBlazeDB"' "$PACKAGE_SWIFT"; then
    echo "FAILED: coverage table references HelloBlazeDB but Package.swift has no HelloBlazeDB target"
    failures=$((failures + 1))
    return
  fi
  echo "OK: HelloBlazeDB executable"
}

echo "=== README sample coverage checklist enforcement ==="

while IFS= read -r row; do
  status="$(echo "$row" | awk -F'|' '{gsub(/^ +| +$/, "", $3); print $3}')"
  verified_by="$(echo "$row" | awk -F'|' '{gsub(/^ +| +$/, "", $4); print $4}')"

  if [[ "$status" != "Verified" ]]; then
    continue
  fi

  if echo "$verified_by" | grep -q 'HelloBlazeDB'; then
    check_hello_blazedb
    continue
  fi
  # Checked below, against the documentation itself.
  if echo "$verified_by" | grep -q 'StartHere` executable\|compared with'; then
    continue
  fi

  fn="$(echo "$verified_by" | sed -n 's/.*`\([a-zA-Z0-9_]*\)()`*.*/\1/p')"
  if [[ -z "$fn" ]]; then
    echo "FAILED: Verified row has no parseable verify function: $row"
    failures=$((failures + 1))
    continue
  fi

  check_verify_function "$fn"
done <<< "$TABLE"

if [[ "$failures" -gt 0 ]]; then
  echo "FAILED: $failures coverage checklist issue(s)"
  exit 1
fi

echo "=== Documentation samples are the code that CI runs ==="
python3 - "$ROOT_DIR" <<'PY'
import pathlib, re, subprocess, sys

root = pathlib.Path(sys.argv[1])
# Each document must contain these files of Examples/StartHere as complete samples.
documents = {
    "README.md": ["main.swift", "NotesView.swift", "NotesApp.swift"],
    "Docs/GettingStarted/README.md": ["main.swift", "DatabasePassword.swift"],
}
version = (root / "VERSION").read_text().strip()
problems = []

# The samples install the released version, so its own minimums count. While a release is
# being prepared its tag does not exist yet.
released = subprocess.run(
    ["git", "-C", str(root), "show", f"v{version}:Package.swift"], capture_output=True, text=True
)
package = released.stdout if released.returncode == 0 else (root / "Package.swift").read_text()


def sample(name):
    """The file without its first comment line and the platform condition around it."""
    lines = (root / "Examples/StartHere" / name).read_text().splitlines(keepends=True)[1:]
    return "".join(line for line in lines if not line.startswith(("#if canImport(", "#endif")))


def minimum(text, platform):
    found = re.search(rf"\.{platform}\(\.v(\d+)\)", text)
    return int(found.group(1)) if found else None


for name, files in documents.items():
    blocks = re.findall(r"^```swift\n(.*?)^```", (root / name).read_text(), flags=re.S | re.M)
    # Only one file of a target can be the entry point, so the copy of the app has no @main.
    samples = [block.replace("@main\n", "") for block in blocks]
    for file in files:
        if sample(file) not in samples:
            problems.append(f"{name} does not contain Examples/StartHere/{file} word for word. Change both together")
    known = [sample(file) for file in files]
    for block in samples:
        if re.search(r"^import BlazeDB$", block, flags=re.M) and block not in known:
            problems.append(f"{name} has a sample that is not in Examples/StartHere: {block.splitlines()[0]} ...")

    manifests = [block for block in blocks if "import PackageDescription" in block]
    if not manifests:
        problems.append(f"{name} has no Package.swift sample")
    for block in manifests:
        if f'from: "{version}"' not in block:
            problems.append(f"{name} does not install version {version}")
        for platform in ["macOS", "iOS"]:
            stated, needed = minimum(block, platform), minimum(package, platform)
            if stated is None or stated < needed:
                problems.append(f"{name} needs .{platform}(.v{needed}) or later in platforms")
    print(f"OK: {name} read, {len(files)} samples and {len(manifests)} Package.swift")

for problem in problems:
    print(f"FAILED: {problem}")
sys.exit(1 if problems else 0)
PY

echo "PASS: coverage checklist matches ReadmeSamples harness"
echo "=== Coverage checklist enforcement complete ==="
