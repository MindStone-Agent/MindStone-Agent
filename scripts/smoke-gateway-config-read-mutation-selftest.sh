#!/usr/bin/env bash
# Self-test for smoke-gateway-config-read-mutation.sh's own guards, each run under "${BASH}" (the bash running this
# file: on macOS that is bash 3.2, where an unbound variable under an EXIT trap exits 0):
#   1. a run where no mutant runs (ONLY=NOPE) exits non-zero;
#   2. a run that stops early on an unbound variable exits non-zero (the last-line guard);
#   3. a run of one mutant that is expected and killed (ONLY=R4a) exits 0.
# Run it alone, like the mutation check: each case runs the check, which rewrites source files for a moment.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
HARNESS="scripts/smoke-gateway-config-read-mutation.sh"
# The early-stop copy sits beside the harness, so it finds the project the same way.
EARLY_STOP="scripts/.smoke-gateway-config-read-mutation-selftest-early-stop.sh"
OUT="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-config-read-mutation-selftest.XXXXXX")"
trap 'rm -rf "${OUT}" "${EARLY_STOP}"' EXIT
failed=0
say() { if [[ "$1" == ok ]]; then echo "ok $2"; else echo "FAIL $2"; failed=$((failed + 1)); fi; }
echo "== Gateway config read mutation check self-test (${BASH} ${BASH_VERSION}) =="
sources_sum() { find packages/*/src scripts/docker-gateway-entrypoint.sh -type f | LC_ALL=C sort | xargs shasum -a 256 | shasum -a 256; }
SOURCES_BEFORE="$(sources_sum)"

status=0
ONLY=NOPE "${BASH}" "${HARNESS}" </dev/null >"${OUT}/none.txt" 2>&1 || status=$?
if [[ "${status}" -ne 0 ]] && grep -q "^ERROR: 0 mutants ran" "${OUT}/none.txt"; then
  say ok "a run where no mutant runs exits non-zero (exit ${status})"
else
  say fail "a run where no mutant runs exits non-zero (exit ${status}): $(tail -n 3 "${OUT}/none.txt")"
fi

python3 - "${HARNESS}" "${EARLY_STOP}" <<'PY'
import sys
source, target = sys.argv[1], sys.argv[2]
text = open(source).read()
anchor = "trap cleanup EXIT\n"
if text.count(anchor) != 1:
    sys.exit("the harness's trap line was not found exactly once")
open(target, "w").write(text.replace(anchor, anchor + ': "${MUTATION_SELFTEST_NOT_SET}"\n'))
PY
status=0
"${BASH}" "${EARLY_STOP}" </dev/null >"${OUT}/early.txt" 2>&1 || status=$?
if [[ "${status}" -ne 0 ]] && grep -q "MUTATION_SELFTEST_NOT_SET: unbound variable" "${OUT}/early.txt" && grep -q "^ERROR: the mutation check stopped before its last line" "${OUT}/early.txt"; then
  say ok "a run that stops early on an unbound variable exits non-zero (exit ${status})"
else
  say fail "a run that stops early on an unbound variable exits non-zero (exit ${status}): $(tail -n 3 "${OUT}/early.txt")"
fi
rm -f "${EARLY_STOP}"

status=0
ONLY=R4a "${BASH}" "${HARNESS}" </dev/null >"${OUT}/one.txt" 2>&1 || status=$?
if [[ "${status}" -eq 0 ]] && grep -q "^Gateway config read mutation check passed: 1 mutants killed by name (R4a)\.$" "${OUT}/one.txt"; then
  say ok "a run of one mutant that is expected and killed exits 0"
else
  say fail "a run of one mutant that is expected and killed exits 0 (exit ${status}): $(tail -n 3 "${OUT}/one.txt")"
fi

[[ "$(sources_sum)" == "${SOURCES_BEFORE}" ]] && say ok "the source files are as they were after the self-test" || say fail "the source files are as they were after the self-test"

if [[ "${failed}" -gt 0 ]]; then
  echo "Gateway config read mutation check self-test: ${failed} failed"
  exit 1
fi
echo "Gateway config read mutation check self-test passed."
