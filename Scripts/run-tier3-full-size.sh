#!/bin/bash
# Full size: the tests that run small by default (see BlazeDBTests/Tier3Heavy/Helpers/TestSize.swift).
# Every test gets a process of its own, so memory cannot add up from one test to the next, and its peak is printed.
# GitHub runs this weekly, before a release, and after a change to storage, transactions, MVCC or encryption
# (.github/workflows/full-size.yml). Usage: ./Scripts/run-tier3-full-size.sh [regular expression for the test names]
set -euo pipefail
. "$(dirname "$0")/lib/temp_lifecycle.sh"
blazedb_temp_setup "full-size"
export RUN_HEAVY_STRESS=1 BLAZEDB_FULL_SIZE=1
mkdir -p .logs
swift build --build-tests
python3 - "${1:-}" <<'PY'
import os, re, subprocess, sys, time

SUITES = ["PerformanceProfilingTests", "BaselinePerformanceTests", "BlazeDBPerformanceTests", "BlazeDBStressTests",
          "FuzzTests/testFuzz_TransactionChaos", "CompleteGCValidationTests"]
listed = subprocess.run(["swift", "test", "list", "--skip-build"], capture_output=True, text=True, check=True).stdout.split()
tests = []
for suite in SUITES:
    found = [t for t in listed if re.search(r"^BlazeDB_Tier(?:3_Heavy|2_Extended)\.%s(?:/|$)" % re.escape(suite), t)]
    if not found:
        sys.exit("ERROR: no test found for %s. Was it renamed? This list must follow." % suite)
    tests += found
tests = [t for t in tests if re.search(sys.argv[1], t)]
if not tests:
    sys.exit("ERROR: no test matches %r" % sys.argv[1])
failed, unit = [], 1 << 30 if sys.platform == "darwin" else 1 << 20     # ru_maxrss: bytes on macOS, KB on Linux
print("%d tests at full size, one process each" % len(tests), flush=True)
for name in tests:
    log, start = ".logs/full-size-%s.log" % re.sub(r"\W+", "-", name), time.time()
    with open(log, "w") as out:
        p = subprocess.Popen(["swift", "test", "--skip-build", "--disable-swift-testing", "--filter", "^%s$" % re.escape(name)],
                             stdout=out, stderr=subprocess.STDOUT)
        _, status, use = os.wait4(p.pid, 0)
        p.returncode = os.waitstatus_to_exitcode(status) if hasattr(os, "waitstatus_to_exitcode") else status
    text = open(log, errors="replace").read()
    ok = p.returncode == 0 and re.search(r"Executed 1 test,", text)
    print("%s  %6.1f s  peak %4.1f GB  %s" % ("ok    " if ok else "FAILED", time.time() - start, use.ru_maxrss / unit, name), flush=True)
    if not ok:
        failed.append(name)
        print("\n".join(text.splitlines()[-40:]), flush=True)
print("%d of %d passed" % (len(tests) - len(failed), len(tests)))
sys.exit(1 if failed else 0)
PY
