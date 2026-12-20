#!/usr/bin/env bash
# Mutation check for smoke:provider-quota: the mutant breaks the scoped-answer matcher and the smoke's own matcher
# self-test (unit phase, run on every smoke run before the live checks) must fail on it. A mutant that breaks the file
# is an error, never a kill: the kill is the self-test's own FAIL line. The source is put back (checked by checksum)
# when this ends, however it ends.
#   W1 the word boundaries are dropped from the terms  (killed by the matcher self-test: a run id holding "m1" matches)
#   W2 the leading boundaries are dropped              (killed by the matcher self-test: a run id ending in "m1" matches)
#   W3 the trailing boundaries are dropped             (killed by the matcher self-test: "m1x" matches)
#   W4 the case-insensitive flag is dropped            (killed by the matcher self-test: "Refused M1, Weekly" is missed)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
FILE="scripts/smoke-provider-quota-checks.mjs"
BACKUP="$(mktemp "${TMPDIR:-/tmp}/mindstone-agent-provider-quota.XXXXXX")"
cp -p "${FILE}" "${BACKUP}"
BEFORE="$(shasum -a 256 "${FILE}")"
# A run that stops before its last line (an unbound variable, which bash 3.2 reports to an EXIT trap as status 0)
# fails: only reaching the end sets `completed`.
completed=""
restore() {
  local status=$?
  cp "${BACKUP}" "${FILE}"
  if [[ "$(shasum -a 256 "${FILE}" | cut -d' ' -f1)" != "$(printf '%s' "${BEFORE}" | cut -d' ' -f1)" ]]; then echo "ERROR: file not put back" >&2; status=1; fi
  rm -f "${BACKUP}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the mutation check stopped before its end" >&2; status=1; fi
  exit "${status}"
}
if anchors_only; then trap 'rm -f "${BACKUP}"' EXIT; else trap restore EXIT; fi
mutate() {
  FILE="${FILE}" OLD="$1" NEW="$2" python3 - <<'PY'
import os, sys
path, old, new = os.environ["FILE"], os.environ["OLD"], os.environ["NEW"]
text = open(path).read()
if text.count(old) != 1: sys.exit(f"anchor found {text.count(old)} times: {old!r}")
open(path, "w").write(text.replace(old, new))
PY
}
# The unit phase reads the built core only; it needs no stack, no port and no model.
unit_phase() { env PHASE=unit node "${FILE}" 2>&1; }
echo "== Provider-quota mutation check =="
if ! anchors_only; then
  [[ -f packages/mindstone-core/dist/index.js ]] || { echo "ERROR: build first (npm run build:mindstone)" >&2; exit 1; }
  control_rc=0
  control="$(unit_phase)" || control_rc=$?
  if [[ "${control_rc}" != 0 ]] || grep -q '^FAIL\[' <<<"${control}" || ! grep -q '^CHECKS_DONE phase=unit' <<<"${control}"; then
    echo "the unit phase does not pass cleanly without a mutant (rc=${control_rc})" >&2; printf '%s\n' "${control}" | tail -5 >&2; exit 1
  fi
  echo "-- unmutated: passes"
  [[ "$(grep -c 'SCOPED_ANSWER_LEAK.test(scopedRun.text)' "${FILE}")" == 1 ]] || { echo "ERROR: the live check does not use the self-tested pattern" >&2; exit 1; }
fi
run_mutant() {
  local name="$1" old="$2" new="$3" out rc=0
  cp "${BACKUP}" "${FILE}"
  mutate "${old}" "${new}"
  node --check "${FILE}" || { echo "ERROR: ${name} does not parse" >&2; exit 1; }
  out="$(unit_phase)" || rc=$?
  [[ "${rc}" != 0 ]] || { echo "SURVIVED: ${name}" >&2; exit 1; }
  grep -q '^FAIL\[matcher self-test' <<<"${out}" || { echo "SURVIVED: ${name} (failed, but not by the matcher self-test)" >&2; printf '%s\n' "${out}" | tail -5 >&2; exit 1; }
  echo "-- ${name}: killed by the matcher self-test"
}
if anchors_only; then run_mutant() { anchors_edit "${FILE}" "$2" "$3"; anchors_mutant "$1"; }; fi
run_mutant W1 '/\bstub\b|\bm1\b|\bweekly\b|\bsession limit\b|"kind"/i' '/stub|m1|weekly|session limit|"kind"/i'
run_mutant W2 '/\bstub\b|\bm1\b|\bweekly\b|\bsession limit\b|"kind"/i' '/stub\b|m1\b|weekly\b|session limit\b|"kind"/i'
run_mutant W3 '/\bstub\b|\bm1\b|\bweekly\b|\bsession limit\b|"kind"/i' '/\bstub|\bm1|\bweekly|\bsession limit|"kind"/i'
run_mutant W4 '/\bstub\b|\bm1\b|\bweekly\b|\bsession limit\b|"kind"/i' '/\bstub\b|\bm1\b|\bweekly\b|\bsession limit\b|"kind"/'
if anchors_only; then anchors_finish provider-quota "exactly once"; fi
completed=1
echo "PASS: every mutant killed"
