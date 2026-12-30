#!/usr/bin/env bash
# Self-test for the install signing key harness (#394): each way the smoke or the mutation check can stop early or run
# short must exit non-zero, under the bash that runs this file (each run below uses "${BASH}", that same bash; macOS
# /bin/bash 3.2 included, where an unbound variable reports status 0 to an EXIT trap). The controls exit 0.
#   H1 the smoke stopped by an unbound variable                H2 the mutation check stopped by an unbound variable
#   H3 a mutation run of no mutants (ONLY matches nothing)     H4 a mutation run that kills fewer mutants than expected
#   H5 control: one mutant expected, one killed: exit 0        H6 the ps1 parity check, with its own self-test: exit 0
#   H7 a TERM sent to the mutation run during K1's smoke is honored when that smoke ends: the run exits non-zero and
#      leaves nothing in its TMPDIR but Node's node-compile-cache (#868)
# Runs the smoke about seven times (about a minute each, stubbed).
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
# H7: a fresh TMPDIR; TERM goes to the run (its own process, not the smoke) once K1's smoke has made its temp folder in
# K1's own TMPDIR, so there is something of the run's to remove. The run waits for that smoke, then must exit non-zero
# with nothing left in the TMPDIR but node-compile-cache (Node's own cache, as C15 of smoke-mutation-anchors-check.sh
# allows). Its output goes to a log in a folder of its own.
h7_dir="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-signing-key-h7.XXXXXX")"
h7_log_dir="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-signing-key-h7-log.XXXXXX")"
env TMPDIR="${h7_dir}" ONLY=K1 MUTATION_EXPECT=1 "${BASH}" ./scripts/smoke-install-signing-key-mutation.sh >"${h7_log_dir}/run.txt" 2>&1 </dev/null &
h7_pid=$!
h7_reached=0
for _ in $(seq 1 1500); do
  if compgen -G "${h7_dir}/mindstone-install-signing-key-mutation.*/tmp/K1/mindstone-install-signing-key.*" >/dev/null; then h7_reached=1; break; fi
  kill -0 "${h7_pid}" 2>/dev/null || break
  sleep 0.2
done
kill -TERM "${h7_pid}" 2>/dev/null || true
h7_status=0
wait "${h7_pid}" || h7_status=$?
h7_left="$(find "${h7_dir}" -mindepth 1 -maxdepth 1 ! -name node-compile-cache | wc -l | tr -d ' ')"
if [[ "${h7_reached}" == 1 && "${h7_status}" -ne 0 && "${h7_left}" == 0 ]]; then
  echo "ok H7 a stopped mutation run exits non-zero and leaves nothing but node-compile-cache in its TMPDIR (exit ${h7_status})"
else
  echo "FAIL H7 a stopped mutation run exits non-zero and leaves nothing but node-compile-cache in its TMPDIR: reached K1's smoke ${h7_reached}, exit ${h7_status}, ${h7_left} entries left"
  find "${h7_dir}" -mindepth 1 -maxdepth 3 ! -path "${h7_dir}/node-compile-cache*" | sed -n 1,5p
  sed -n '$p' "${h7_log_dir}/run.txt"
  failed=$((failed + 1))
fi
rm -rf "${h7_dir}" "${h7_log_dir}"
if [[ "${failed}" -gt 0 ]]; then
  echo "Install signing key harness self-test: ${failed} failed"
  exit 1
fi
echo "Install signing key harness self-test passed."
