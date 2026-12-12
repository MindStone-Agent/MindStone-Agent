#!/usr/bin/env bash
# Mutation check for scripts/smoke-setup-incomplete.sh and scripts/smoke-setup-incomplete-connectors.sh (#561).
# Each mutant (scripts/smoke-setup-incomplete-mutants.py) changes the built output once: the detection, each entry point's
# answer, the doctor line, the configured-install control, the connectors' reply. The smoke must fail on the check that
# names the rule: every expected `FAIL[tag]` must be in its output. A mutant is NOT killed when it
#   - is not in the build (the mutants script refuses it),
#   - no longer parses (node --check, in the mutants script),
#   - dies by crash (the smoke's `CHECKS_DONE` line never printed, or the gateway never came up), or
#   - fails on another rule's check only.
# Refuses to run, with a non-zero exit, unless both smokes pass whole on the unmutated build first. A selection that
# matches zero mutants is a failure, and this harness proves that refusal first (MUTATION_SELFTEST=0 skips it).
# The last line is always the marker `SETUP_INCOMPLETE_MUTATION_DONE killed=<n> total=<n>`, printed after the trap has
# restored the build; a caller checks the marker and that both numbers equal the number selected (macOS bash 3.2 can
# lose an exit status through an EXIT trap, so the status alone is not trusted).
#   MUTANTS=name1,name2   run only those (names from `python3 scripts/smoke-setup-incomplete-mutants.py list`)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
MUTANTS_PY="scripts/smoke-setup-incomplete-mutants.py"
T="$(mktemp -d)"
ORIG="${T}/orig"
backed_up=0
restore_build() {
  if [[ "${backed_up}" == 1 ]]; then python3 "${MUTANTS_PY}" restore "${ORIG}" >/dev/null 2>&1 || true; fi
}
cleanup() {
  restore_build
  rm -rf "${T}"
}
trap cleanup EXIT

finish() { # finish <killed> <total> <exit code>: prints the marker last
  cleanup
  trap - EXIT
  echo "SETUP_INCOMPLETE_MUTATION_DONE killed=$1 total=$2"
  exit "$3"
}

all_names="$(python3 "${MUTANTS_PY}" list)"
selected=""
selected_count=0
for name in ${all_names}; do
  if [[ -z "${MUTANTS:-}" || ",${MUTANTS}," == *",${name},"* ]]; then
    selected="${selected} ${name}"
    selected_count=$((selected_count + 1))
  fi
done
if [[ "${selected_count}" == 0 ]]; then
  echo "ZERO MUTANTS matched MUTANTS='${MUTANTS:-}': a run that mutates nothing proves nothing. Known: $(tr '\n' ' ' <<<"${all_names}")" >&2
  finish 0 0 3
fi

if [[ "${MUTATION_SELFTEST:-1}" == 1 ]]; then
  st_rc=0
  st_out="$(MUTATION_SELFTEST=0 MUTANTS=no-such-mutant "${BASH}" "${BASH_SOURCE[0]}" 2>&1)" || st_rc=$?
  last_line="$(tail -n 1 <<<"${st_out}")"
  if [[ "${st_rc}" == 0 || "${st_out}" != *"ZERO MUTANTS"* || "${last_line}" != "SETUP_INCOMPLETE_MUTATION_DONE killed=0 total=0" ]]; then
    echo "SELFTEST FAILED: a run matching no mutant exited ${st_rc} with last line '${last_line}'; it must refuse and exit non-zero" >&2
    finish 0 "${selected_count}" 1
  fi
  echo "selftest: a selection matching no mutant is refused (exit ${st_rc}, marker line present)"
fi

run_smoke() { # run_smoke <script> -> output in ${OUT}, status in ${RC}
  RC=0
  OUT="$(MINDSTONE_SMOKE_NO_BUILD=1 "${BASH}" "$1" </dev/null 2>&1)" || RC=$?
}

if [[ "${MINDSTONE_SMOKE_NO_BUILD:-0}" != 1 ]]; then npm run build:mindstone >/dev/null || { echo "REFUSED: the build failed" >&2; finish 0 "${selected_count}" 1; }; fi
for smoke in scripts/smoke-setup-incomplete.sh scripts/smoke-setup-incomplete-connectors.sh; do
  run_smoke "${smoke}"
  if [[ "${RC}" != 0 || "${OUT}" != *"_SMOKE_DONE"* ]]; then
    printf '%s\n' "${OUT}" | tail -n 8 >&2
    echo "REFUSED: ${smoke} does not pass whole on the real build (exit ${RC}), so a killed mutant would prove nothing." >&2
    finish 0 "${selected_count}" 1
  fi
  echo "base: ${smoke} passes whole on the real build"
done

python3 "${MUTANTS_PY}" backup "${ORIG}" || finish 0 "${selected_count}" 1
backed_up=1
killed=0
total=0
for name in ${selected}; do
  total=$((total + 1))
  info="$(python3 "${MUTANTS_PY}" info "${name}")"
  smoke="$(sed -n 1p <<<"${info}")"
  expected="$(sed -n 2p <<<"${info}")"
  if ! apply_out="$(python3 "${MUTANTS_PY}" apply "${name}" "${ORIG}" 2>&1)"; then
    echo "NOT KILLED  ${name}: it could not be applied, so it proves nothing: ${apply_out}"
    continue
  fi
  run_smoke "${smoke}"
  restore_build
  missing=""
  old_ifs="${IFS}"
  IFS=","
  for tag in ${expected}; do
    [[ "${OUT}" == *"FAIL[${tag}]"* ]] || missing="${missing} ${tag}"
  done
  IFS="${old_ifs}"
  if [[ "${RC}" == 0 ]]; then
    echo "NOT KILLED  ${name}: the smoke passed with the mutant in"
  elif [[ "${OUT}" != *"CHECKS_DONE"* || "${OUT}" == *"never came up"* ]]; then
    echo "NOT KILLED  ${name}: the smoke died by crash, not by a check: $(tail -n 2 <<<"${OUT}" | tr '\n' ' ')"
  elif [[ -n "${missing}" ]]; then
    echo "NOT KILLED  ${name}: it failed, but not on the expected check(s):${missing} (saw: $(grep -o 'FAIL\[[A-Z_]*\]' <<<"${OUT}" | sort -u | tr '\n' ' '))"
  else
    killed=$((killed + 1))
    echo "KILLED      ${name} (by ${expected})"
  fi
done

if [[ "${killed}" == "${total}" && "${total}" == "${selected_count}" ]]; then finish "${killed}" "${total}" 0; fi
finish "${killed}" "${total}" 1
