#!/usr/bin/env bash
# Mutation check for smoke:updater (#825): the smoke's mode checks must be able to fail.
#   R1 a status folder at 775 where 755 is expected fails the smoke: the smoke run with a copy of the updater that
#      leaves the folder at 775 (SMOKE_UPDATER) must exit non-zero with "the status folder should be 755"
#   M1 the status folder's mode check dropped, in a copy of the smoke (SMOKE_ROOT this checkout): killed by R1 (with
#      the mutant, the smoke no longer fails on a folder at 775)
# Not a kill, and an error here: a copy that doesn't parse (bash -n), or a run that fails with any other message.
# Refuses to run unless the smoke passes whole first, and unless R1 holds on the real smoke. Nothing in the checkout
# is changed.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"
# The copies are chosen here, never from the caller's shell, so the unmutated run tests this checkout's smoke and updater.
unset SMOKE_ROOT SMOKE_UPDATER
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
SMOKE="scripts/smoke-updater.sh"
UPDATER="deploy/updater/mindstone-updater.sh"
R1_ROW="the status folder should be 755"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-updater-mutation.XXXXXX")"
trap 'rm -rf "${T}"' EXIT
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-19800}"
# mutate SRC DST OLD NEW: DST is SRC with OLD (exactly once) replaced by NEW.
mutate() {
  SRC="$1" DST="$2" OLD="$3" NEW="$4" python3 - <<'PY'
import os, sys
text = open(os.environ["SRC"]).read()
old, new = os.environ["OLD"], os.environ["NEW"]
if text.count(old) != 1: sys.exit(f"anchor found {text.count(old)} times: {old!r}")
open(os.environ["DST"], "w").write(text.replace(old, new))
PY
}
# r1 SMOKE_FILE: R1 on that copy of the smoke. Sets r1_out and r1_rc; true when R1 holds.
r1() {
  r1_rc=0
  r1_out="$(SMOKE_ROOT="${PROJECT_ROOT}" SMOKE_UPDATER="${T}/updater-775.sh" bash "$1" </dev/null 2>&1)" || r1_rc=$?
  [[ "${r1_rc}" != 0 ]] && grep -qxF -- "${R1_ROW}" <<<"${r1_out}"
}
echo "== Host updater smoke mutation check =="
if anchors_only; then
  anchors_edit "${UPDATER}" 'chmod 755 "${STATUS_DIR}"' 'chmod 775 "${STATUS_DIR}"'; anchors_mutant R1
else
  rc=0
  base_out="$(bash "${SMOKE}" </dev/null 2>&1)" || rc=$?
  if [[ "${rc}" != 0 || "${base_out}" != *"Host updater smoke test passed."* ]]; then
    printf '%s\n' "${base_out}" | tail -n 8 >&2
    echo "REFUSED: the smoke does not pass whole on the real files (exit ${rc}), so a killed mutant would prove nothing." >&2
    exit 1
  fi
  echo "-- unmutated: passes"
  # The updater sets the status folder to 755 on every run; this copy leaves it at 775.
  mutate "${UPDATER}" "${T}/updater-775.sh" 'chmod 755 "${STATUS_DIR}"' 'chmod 775 "${STATUS_DIR}"'
  bash -n "${T}/updater-775.sh" || { echo "INVALID: the 775 updater does not parse" >&2; exit 1; }
  if ! r1 "${SMOKE}"; then
    printf '%s\n' "${r1_out}" | tail -n 5 >&2
    echo "REFUSED: R1 doesn't hold on the real smoke (exit ${r1_rc}): a status folder at 775 should fail it with \"${R1_ROW}\"" >&2
    exit 1
  fi
  echo "-- R1: a status folder at 775 where 755 is expected fails the smoke with \"${R1_ROW}\""
fi
killed=0; total=0
run_mutant() { # run_mutant NAME OLD NEW: a copy of the smoke, killed when R1 fails on it
  local name="$1" file="${T}/smoke-$1.sh"
  total=$((total + 1))
  mutate "${SMOKE}" "${file}" "$2" "$3"
  bash -n "${file}" || { echo "INVALID: ${name} does not parse" >&2; exit 1; }
  if r1 "${file}"; then echo "SURVIVED: ${name} (R1 still holds)" >&2; exit 1; fi
  # A kill is the smoke running past the check: it must not stop on anything else before its end.
  if [[ "${r1_rc}" != 0 ]]; then printf '%s\n' "${r1_out}" | tail -n 5 >&2; echo "NOT A KILL: ${name}'s copy failed on something else (exit ${r1_rc})" >&2; exit 1; fi
  echo "-- ${name}: killed by R1 (the copy passes with the status folder at 775)"
  killed=$((killed + 1))
}
if anchors_only; then run_mutant() { anchors_edit "${SMOKE}" "$2" "$3"; anchors_mutant "$1"; }; fi
run_mutant M1 '[[ "$(stat -c '"'"'%a'"'"' "${S}" 2>/dev/null || stat -f '"'"'%Lp'"'"' "${S}")" == 755 ]] || { echo "the status folder should be 755" >&2; exit 1; }' ':'
if anchors_only; then anchors_finish updater "exactly once"; fi
if [[ "${total}" -eq 0 || "${killed}" -ne "${total}" ]]; then echo "ERROR: ${killed} of ${total} mutants killed" >&2; exit 1; fi
echo "PASS: every mutant killed (${killed} of ${total})"
