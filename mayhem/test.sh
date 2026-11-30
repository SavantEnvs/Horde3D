#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# Runs upstream's Catch unit suite (Horde3D/Tests: shader parser, shader resource, h3dutils binary
# shader generation; Null render backend), built by mayhem/build.sh with normal flags. The suite
# reads ../../Content/ relative to its working directory, so it runs in a scratch dir whose
# Content links to Horde3D/Binaries/Content.
RUNNER="$SRC/mayhem/build/test/H3DUnitTests"
if [ ! -x "$RUNNER" ]; then
  echo "missing $RUNNER (mayhem/build.sh should have built it)" >&2
  emit_ctrf "catch" 0 1 0; exit 1
fi
WORK="$(mktemp -d "${TMPDIR:-/tmp}/h3dtests-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
ln -s "$SRC/Horde3D/Binaries/Content" "$WORK/Content"
mkdir -p "$WORK/a/b"
# Each test case runs in its own process, in upstream's declared order (later cases read the binary
# shader the first one writes): the cases pass individually, but running them all in one process
# trips an assertion in the Null backend's texture-handle bookkeeping (egRendererBase.h:153) when
# the engine is re-initialised between cases (a cross-case state issue in the suite, not a test failure).
cd "$WORK/a/b"
mapfile -t CASES < <("$RUNNER" --list-test-names-only | sed '/^[[:space:]]*$/d')
passed=0; failed=0
for t in "${CASES[@]}"; do
  if "$RUNNER" "$t" > "$WORK/case.txt" 2>&1 && grep -aq '^All tests passed' "$WORK/case.txt"; then
    passed=$((passed + 1)); echo "PASS: $t ($(grep -a '^All tests passed' "$WORK/case.txt"))"
  else
    failed=$((failed + 1)); echo "FAIL: $t"; cat "$WORK/case.txt"
  fi
done
# The suite has 9 cases; finding none means the runner is broken, which is a failure.
[ "${#CASES[@]}" -gt 0 ] || { echo "no test cases listed" >&2; failed=1; }
emit_ctrf "catch" "$passed" "$failed" 0
