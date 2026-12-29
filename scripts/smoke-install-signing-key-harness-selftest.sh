#!/usr/bin/env bash
# Self-test for the install signing key harness (#394): each way the smoke or the mutation check can stop early or run
# short must exit non-zero, under the bash that runs this file (each run below uses "${BASH}", that same bash; macOS
# /bin/bash 3.2 included, where an unbound variable reports status 0 to an EXIT trap). The controls exit 0.
#   H1 the smoke stopped by an unbound variable                H2 the mutation check stopped by an unbound variable
#   H3 a mutation run of no mutants (ONLY matches nothing)     H4 a mutation run that kills fewer mutants than expected
#   H5 control: one mutant expected, one killed: exit 0        H6 the ps1 parity check, with its own self-test: exit 0
# Runs the smoke about four times (about a minute each, stubbed).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${SCRIPT_DIR}/.."
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
failed=0
expect_status() {
  local name="$1" want="$2"
  shift 2
  local status=0
  "$@" >/dev/null 2>&1 </dev/null || status=$?
  if [[ "${want}" == "nonzero" && "${status}" -ne 0 ]] || [[ "${want}" == "zero" && "${status}" -eq 0 ]]; then
    echo "ok ${name} (exit ${status})"
  else
    echo "FAIL ${name}: exit ${status}, wanted ${want}"
    failed=$((failed + 1))
  fi
}
echo "== Install signing key harness self-test (bash ${BASH_VERSION}) =="
expect_status "H1 the smoke stopped by an unbound variable exits non-zero" nonzero env SMOKE_SELFTEST_UNBOUND=1 "${BASH}" ./scripts/smoke-install-signing-key.sh
expect_status "H2 the mutation check stopped by an unbound variable exits non-zero" nonzero env MUTATION_SELFTEST_UNBOUND=1 "${BASH}" ./scripts/smoke-install-signing-key-mutation.sh
expect_status "H3 a mutation run of no mutants exits non-zero" nonzero env ONLY=NO_SUCH_MUTANT "${BASH}" ./scripts/smoke-install-signing-key-mutation.sh
expect_status "H4 a mutation run short of its expected count exits non-zero" nonzero env ONLY=K1 MUTATION_EXPECT=2 "${BASH}" ./scripts/smoke-install-signing-key-mutation.sh
expect_status "H5 control: one mutant expected and killed exits 0" zero env ONLY=K1 MUTATION_EXPECT=1 "${BASH}" ./scripts/smoke-install-signing-key-mutation.sh
expect_status "H6 the ps1 parity check and its self-test exit 0" zero node scripts/check-install-signing-key-parity.mjs --selftest
if [[ "${failed}" -gt 0 ]]; then
  echo "Install signing key harness self-test: ${failed} failed"
  exit 1
fi
echo "Install signing key harness self-test passed."
