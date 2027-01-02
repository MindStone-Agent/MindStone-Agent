#!/usr/bin/env bash
# Self-test for the project folder harness (#613): each way the smokes or the mutation check can stop early, run short
# or run on a broken base must exit non-zero, under the bash that runs this file (each run below uses "${BASH}", that
# same bash; macOS /bin/bash 3.2 included, where an unbound variable reports status 0 to an EXIT trap). The controls
# exit 0.
# Each leg also needs the line that names its stop, so a skip or another failure can't pass for it.
#   H1 the installer smoke stopped by an unbound variable       H2 the confinement smoke stopped by one
#   H3 the mutation check stopped by an unbound variable        H4 a mutation run of no mutants (ONLY matches nothing)
#   H5 a mutation run that kills fewer mutants than expected    H6 a mutation run whose base smoke fails (refused)
#   H7 control: one mutant expected, one killed: exit 0         H8 the ps1 parity check, with its own self-test: exit 0
#   H9 the ps1's per-agent sandboxes parity check (#396, S5b2; its project approval keys included), with its own
#      self-test: exit 0, with its passed line
# Runs the installer smoke about four times (half a minute each, stubbed) and the confinement smoke twice.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}/.."
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
failed=0
# expect_status NAME WANT [LINE=<text>] COMMAND...: WANT is zero or nonzero; with LINE, the output must also hold that
# line, so a skip (exit 2, a port in use) or another failure doesn't pass for the stop being tested.
expect_status() {
  local name="$1" want="$2" line="" out
  shift 2
  if [[ "$1" == LINE=* ]]; then line="${1#LINE=}"; shift; fi
  local status=0
  out="$("$@" 2>&1 </dev/null)" || status=$?
  if [[ -n "${line}" && "${out}" != *"${line}"* ]]; then
    echo "FAIL ${name}: exit ${status}, without the line: ${line}"
    failed=$((failed + 1))
    return 0
  fi
  if [[ "${want}" == "nonzero" && "${status}" -ne 0 ]] || [[ "${want}" == "zero" && "${status}" -eq 0 ]]; then
    echo "ok ${name} (exit ${status})"
  else
    echo "FAIL ${name}: exit ${status}, wanted ${want}"
    failed=$((failed + 1))
  fi
}
echo "== Project folder harness self-test (bash ${BASH_VERSION}) =="
expect_status "H1 the installer smoke stopped by an unbound variable exits non-zero" nonzero LINE="ERROR: the smoke stopped before its end" env SMOKE_SELFTEST_UNBOUND=1 "${BASH}" ./scripts/smoke-project-folder.sh
expect_status "H2 the confinement smoke stopped by an unbound variable exits non-zero" nonzero LINE="ERROR: the smoke stopped before its end" env SMOKE_SELFTEST_UNBOUND=1 "${BASH}" ./scripts/smoke-sandbox-confinement.sh
expect_status "H3 the mutation check stopped by an unbound variable exits non-zero" nonzero LINE="ERROR: the mutation check stopped before its end" env MUTATION_SELFTEST_UNBOUND=1 "${BASH}" ./scripts/smoke-project-folder-mutation.sh
expect_status "H4 a mutation run of no mutants exits non-zero" nonzero LINE="ERROR: no mutant ran" env ONLY=NO_SUCH_MUTANT "${BASH}" ./scripts/smoke-project-folder-mutation.sh
expect_status "H5 a mutation run short of its expected count exits non-zero" nonzero LINE="ERROR: 1 mutants killed, 2 expected" env ONLY=S1 MUTATION_EXPECT=2 "${BASH}" ./scripts/smoke-project-folder-mutation.sh
expect_status "H6 a mutation run on a base smoke that fails is refused, non-zero" nonzero LINE="REFUSED: the installer smoke does not pass whole" env ONLY=I1 MUTATION_SELFTEST_BROKEN_BASE=1 "${BASH}" ./scripts/smoke-project-folder-mutation.sh
expect_status "H7 control: one mutant expected and killed exits 0" zero LINE="Project folder mutation check passed: 1 of 1" env ONLY=I1 MUTATION_EXPECT=1 "${BASH}" ./scripts/smoke-project-folder-mutation.sh
expect_status "H8 the ps1 parity check and its self-test exit 0" zero node scripts/check-install-project-parity.mjs --selftest
expect_status "H9 the ps1 per-agent sandboxes parity check and its self-test exit 0" zero LINE="Install agent sandboxes parity check passed." node scripts/check-install-agent-sandboxes-parity.mjs --selftest
if [[ "${failed}" -gt 0 ]]; then
  echo "Project folder harness self-test: ${failed} failed"
  exit 1
fi
echo "Project folder harness self-test passed."
