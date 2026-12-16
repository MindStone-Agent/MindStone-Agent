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
# The last line is always the marker `SETUP_INCOMPLETE_MUTATION_DONE killed=<n> total=<n> selected=<n>`, printed after the
# trap has restored the build; a caller checks the marker and that all three numbers are equal (macOS bash 3.2 can lose an
# exit status through an EXIT trap, so the status alone is not trusted). A run that stops early (fewer mutants run than
# selected) or counts short fails, and the harness proves both refusals, and the zero-mutant one, before it mutates.
#   MUTANTS=name1,name2   run only those (names from `python3 scripts/smoke-setup-incomplete-mutants.py list`)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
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

# The one decision, used by the real loop and by the counting-only (dry) run the self-tests drive: every mutant killed AND
# as many run as were selected, or the run fails. A self-test of this function is a self-test of the real loop's end.
decide() { # decide <killed> <total>
  if [[ "$1" == "$2" && "$2" == "${selected_count}" ]]; then finish "$1" "$2" 0; fi
  finish "$1" "$2" 1
}
SELECTED_FOR_MARKER=0
finish() { # finish <killed> <total> <exit code>: prints the marker last
  cleanup
  trap - EXIT
  echo "SETUP_INCOMPLETE_MUTATION_DONE killed=$1 total=$2 selected=${SELECTED_FOR_MARKER}"
  exit "$3"
}

# In anchors-only mode the list's exit status counts: a list that printed every name and then failed is a crash of that
# helper, never a run over the names it managed to print. Without MUTATION_ANCHORS_ONLY the run is unchanged: the
# status is ignored and the run goes on over the names it printed, as it always did.
if anchors_only; then
  list_rc=0
  all_names="$(python3 "${MUTANTS_PY}" list 2>"${T}/list.err")" || list_rc=$?
  if [[ ${list_rc} -ne 0 ]]; then
    echo "MUTATION ANCHORS HELPER CRASHED: ${MUTANTS_PY} list exited ${list_rc}: $(tail -3 "${T}/list.err" | tr '\n' ' ')"
    exit 2
  fi
else
  all_names="$(python3 "${MUTANTS_PY}" list)"
fi
if anchors_only; then
  # Every mutant, whatever MUTANTS selects, through the mutants script's own apply, which in this mode only finds the text
  # in the build (restores, writes and parse-checks nothing).
  anchors_need_built setup-incomplete packages/mindstone-core/dist/routing/setup-incomplete.js packages/mindstone-core/dist/doctor/doctor.js packages/mindstone-core/dist/memory/sqlite-memory.js packages/mindstone-gateway/dist/webchat-ui.js packages/mindstone-gateway/dist/admin-api.js packages/mindstone-gateway/dist/index.js
  # The mutants script exits 3 for a stale anchor; any other failure is a crash, which is never a stale anchor.
  for name in ${all_names}; do
    apply_rc=0
    apply_out="$(MUTATION_ANCHORS_ONLY=1 python3 "${MUTANTS_PY}" apply "${name}" "${ORIG}" 2>&1)" || apply_rc=$?
    if [[ ${apply_rc} -eq 0 ]]; then anchors_ok
    elif [[ ${apply_rc} -eq 3 ]]; then anchors_stale "${name}" "${apply_out}"
    else
      echo "MUTATION ANCHORS HELPER CRASHED: ${MUTANTS_PY} apply ${name} exited ${apply_rc}: $(printf '%s' "${apply_out}" | tail -3 | tr '\n' ' ')"
      exit 2
    fi
  done
  anchors_finish setup-incomplete "first OLD within 3000 chars after ANCHOR; ANCHOR exactly once, OLD exactly once there or its recorded count"
fi
selected=""
selected_count=0
for name in ${all_names}; do
  if [[ -z "${MUTANTS:-}" || ",${MUTANTS}," == *",${name},"* ]]; then
    selected="${selected} ${name}"
    selected_count=$((selected_count + 1))
  fi
done
SELECTED_FOR_MARKER="${selected_count}"
if [[ "${selected_count}" == 0 ]]; then
  echo "ZERO MUTANTS matched MUTANTS='${MUTANTS:-}': a run that mutates nothing proves nothing. Known: $(tr '\n' ' ' <<<"${all_names}")" >&2
  finish 0 0 3
fi

if [[ "${MUTATION_SELFTEST:-1}" == 1 && "${MUTATION_DRY:-0}" != 1 ]]; then
  # Three refusals, each run in a child under "${BASH}": no mutant matched, a run that stopped early, a run that counted short.
  # MUTATION_DRY=1 skips the build, the smokes and the mutating: only the counting is real.
  first="$(sed -n 1p <<<"${all_names}")"
  second="$(sed -n 2p <<<"${all_names}")"
  selftest() { # selftest <label> <expected exit: zero|nonzero> <expected marker> <env...>
    local label="$1" want="$2" marker="$3" st_rc=0 st_out last
    shift 3
    st_out="$(env MUTATION_SELFTEST=0 "$@" "${BASH}" "${BASH_SOURCE[0]}" 2>&1)" || st_rc=$?
    last="$(tail -n 1 <<<"${st_out}")"
    if [[ "${last}" != "${marker}" ]] || { [[ "${want}" == zero && "${st_rc}" != 0 ]]; } || { [[ "${want}" == nonzero && "${st_rc}" == 0 ]]; }; then
      echo "SELFTEST FAILED (${label}): exit ${st_rc}, last line '${last}', wanted exit ${want} and '${marker}'" >&2
      finish 0 "${selected_count}" 1
    fi
    echo "selftest: ${label} (exit ${st_rc}, '${last}')"
  }
  selftest "a selection matching no mutant is refused" nonzero "SETUP_INCOMPLETE_MUTATION_DONE killed=0 total=0 selected=0" MUTANTS=no-such-mutant
  selftest "a counted run of two passes (control)" zero "SETUP_INCOMPLETE_MUTATION_DONE killed=2 total=2 selected=2" MUTATION_DRY=1 "MUTANTS=${first},${second}"
  selftest "a run that stops early is refused" nonzero "SETUP_INCOMPLETE_MUTATION_DONE killed=1 total=1 selected=2" MUTATION_DRY=1 MUTATION_TEST_STOP_AFTER=1 "MUTANTS=${first},${second}"
  selftest "a run that counts one short is refused" nonzero "SETUP_INCOMPLETE_MUTATION_DONE killed=1 total=1 selected=2" MUTATION_DRY=1 "MUTATION_TEST_SKIP=${first}" "MUTANTS=${first},${second}"
fi

run_smoke() { # run_smoke <script> -> output in ${OUT}, status in ${RC}
  RC=0
  # A mutated run waits at most 5 s for a reply that should already be there (the real run keeps the smoke's own 20 s).
  OUT="$(MINDSTONE_SMOKE_NO_BUILD=1 SETUP_REPLY_BUDGET_MS="${MUTANT_REPLY_BUDGET_MS:-5000}" "${BASH}" "$1" </dev/null 2>&1)" || RC=$?
}

if [[ "${MUTATION_DRY:-0}" == 1 ]]; then
  # Counting only: no build, no smokes, no mutating. Each selected mutant counts as killed, so a refusal can only come from the count.
  total=0
  killed=0
  for name in ${selected}; do
    if [[ "${MUTATION_TEST_SKIP:-}" == "${name}" ]]; then continue; fi
    total=$((total + 1))
    killed=$((killed + 1))
    if [[ -n "${MUTATION_TEST_STOP_AFTER:-}" && "${total}" -ge "${MUTATION_TEST_STOP_AFTER}" ]]; then break; fi
  done
  decide "${killed}" "${total}"
fi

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
  if [[ "${MUTATION_TEST_SKIP:-}" == "${name}" ]]; then continue; fi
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

decide "${killed}" "${total}"
