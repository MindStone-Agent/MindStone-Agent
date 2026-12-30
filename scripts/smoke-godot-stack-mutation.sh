#!/usr/bin/env bash
# Mutation check for Godot through the installer on a real stack (#656): each mutant is written into a copy of the
# checkout, and scripts/smoke-godot-stack.sh, run from that copy (STACK_SOURCE) on only the legs it needs, must fail the
# check named for it.
#   K1  compose.yml's sandbox build loses GODOT_VERSION    leg with    (N2) godot --version in the sandbox is the pinned build
#   K2  install-godot.sh no longer compares the SHA-512     leg tamper  (N5) the install fails at the sandbox's build
# The smoke must first pass whole on the real files: this run does that, or MUTATION_BASE_DONE=stack says the caller ran
# it whole on this same tree and it passed (said, never silent). Not a kill: a smoke that stops before its end, or one
# that fails only checks named for another case. Needs what the smoke needs (a native Docker engine, a route to
# github.com). Each run's Compose project is GODOT_STACK_PROJECT (default msagodotmut<pid>) with -base, -k1 or -k2, which
# its smoke takes down. ONLY=<regex of mutant ids> runs just those. Ports: the smoke's own (MINDSTONE_SMOKE_PORT_BASE).
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): copies nothing and runs no smoke; each mutant's text must be
# in its file exactly once (scripts/lib/mutation-anchors.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
T="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-godot-stack-mutation.XXXXXX")" && pwd -P)"
PROJECT="${GODOT_STACK_PROJECT:-msagodotmut$$}"
completed=""
cleanup() {
  local status=$?
  chmod -R u+rwx "${T}" 2>/dev/null || true
  rm -rf "${T}"
  if ! anchors_only && [[ -z "${completed}" ]]; then echo "ERROR: the mutation check stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
echo "== Godot stack mutation check (bash ${BASH_VERSION}) =="

cat >"${T}/mutate.py" <<'PY'
import sys
path, old, new = sys.argv[1:]
s = open(path).read()
if s.count(old) != 1:
    sys.exit("mutant text must occur exactly once (found %d): %s" % (s.count(old), old[:120]))
open(path, "w").write(s.replace(old, new, 1))
PY

run_smoke() { # run_smoke SOURCE LEGS SUFFIX: sets out and mrc
  mrc=0
  out="$(env STACK_SOURCE="$1" GODOT_STACK_LEGS="$2" GODOT_STACK_PROJECT="${PROJECT}-$3" bash "$1/scripts/smoke-godot-stack.sh" </dev/null 2>&1)" || mrc=$?
  printf '%s\n' "${out}" >"${T}/smoke-$3.log"
}
based=""
base() {
  [[ -z "${based}" ]] || return 0
  based=1
  if [[ " ${MUTATION_BASE_DONE:-} " == *" stack "* ]]; then echo "base: the stack smoke was run whole on these files by the caller (MUTATION_BASE_DONE)"; return 0; fi
  run_smoke "${ROOT}" "without with rerun off spoof tamper" base
  if [[ "${mrc}" != 0 || "${out}" != *"Godot stack smoke passed."* ]]; then
    printf '%s\n' "${out}" | tail -n 8 >&2
    echo "REFUSED: the stack smoke does not pass whole on the real files (exit ${mrc}), so a killed mutant would prove nothing." >&2
    exit 1
  fi
  echo "base: the stack smoke passes whole on the real files"
}
copy_checkout() { # copy_checkout DIR: the checkout's files as they are, without what a build makes or git keeps
  mkdir -p "$1"
  tar -cf - --exclude=node_modules --exclude='./packages/*/dist' --exclude=./.git . | (cd "$1" && tar -xf -)
}
selected() { [[ -z "${ONLY:-}" ]] || [[ "$1" =~ ^(${ONLY})$ ]]; }
killed=0; total=0
stack_mutant() { # stack_mutant ID LEGS TAG FILE OLD NEW
  local id="$1" legs="$2" tag="$3" file="$4" old="$5" new="$6" copy
  selected "${id}" || return 0
  if anchors_only; then anchors_edit "${file}" "${old}" "${new}"; anchors_mutant "${id}"; return 0; fi
  base
  total=$((total + 1))
  copy="${T}/copy-${id}"
  copy_checkout "${copy}"
  python3 "${T}/mutate.py" "${copy}/${file}" "${old}" "${new}"
  case "${file}" in *.sh) bash -n "${copy}/${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; } ;; esac
  run_smoke "${copy}" "${legs}" "$(tr '[:upper:]' '[:lower:]' <<<"${id}")"
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${id}" >&2; exit 1; fi
  if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 6 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end (exit ${mrc})" >&2; exit 1; fi
  grep -qF -- "FAIL: ${tag}" <<<"${out}" || { echo "WRONG KILL: ${id} should fail a check named '${tag}'; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1; }
  echo "killed: ${id}  by  $(grep -m1 -F -- "FAIL: ${tag}" <<<"${out}" | cut -c1-150)"
  killed=$((killed + 1))
  rm -rf "${copy}"
}

stack_mutant K1 with "(N2) godot --version in the sandbox is the pinned build" deploy/docker/compose.yml '      args:
        # Godot in the image (install-stack.sh --with-godot, #656): the version .env keeps, checked against
        # sandbox/godot-sha512.txt by the build. Empty: no Godot, the image as without it.
        GODOT_VERSION: ${MINDSTONE_GODOT_VERSION:-}
' ''
stack_mutant K2 tamper "(N5) the install fails at the sandbox's build" sandbox/install-godot.sh '  if [[ "${actual}" != "${expected}" ]]; then' '  if false; then'

if anchors_only; then anchors_finish godot-stack "exactly once"; fi
EXPECTED=2
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
if [[ -z "${ONLY:-}" && "${total}" -ne "${EXPECTED}" ]]; then echo "ERROR: ${total} mutants ran, ${EXPECTED} expected" >&2; exit 1; fi
if [[ "${killed}" -lt "${total}" ]]; then echo "ERROR: ${killed} of ${total} mutants killed" >&2; exit 1; fi
echo "Godot stack mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
completed=1
