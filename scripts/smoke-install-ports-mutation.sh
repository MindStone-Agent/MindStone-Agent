#!/usr/bin/env bash
# Mutation check for scripts/smoke-install-ports.sh (#525): each mutant is a copy of install-stack.sh
# with one behaviour broken, and the smoke must fail on the check that names the case it guards. A
# mutant that is killed by a crash (it no longer parses) or by another case's check doesn't count.
# Refuses to run, with a non-zero exit, unless the smoke passes whole on the real installer first
# (a SKIP, exit 2, is refused too). It proves its own refusal first: with a port the smoke needs held,
# it must exit non-zero without running a mutant.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-ports-mutation.XXXXXX")"
holder=""
trap 'if [[ -n "${holder}" ]]; then kill "${holder}" >/dev/null 2>&1 || true; fi; rm -rf "${T}"' EXIT

if ! anchors_only && [[ "${MUTATION_SELFTEST:-1}" == 1 ]]; then
  python3 -c 'import socket
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 3085)); s.listen(5)
while True:
    s.accept()[0].close()' &
  holder=$!
  for _ in $(seq 1 50); do
    (exec 3<>"/dev/tcp/127.0.0.1/3085") 2>/dev/null && break
    sleep 0.1
  done
  (exec 3<>"/dev/tcp/127.0.0.1/3085") 2>/dev/null || { echo "the 3085 listener did not start" >&2; exit 1; }
  refused_rc=0
  refused_out="$(MUTATION_SELFTEST=0 bash "${BASH_SOURCE[0]}" 2>&1)" || refused_rc=$?
  kill "${holder}" >/dev/null 2>&1 || true; wait "${holder}" >/dev/null 2>&1 || true; holder=""
  if [[ "${refused_rc}" == 0 || "${refused_out}" != *"REFUSED"* ]]; then
    echo "SELFTEST FAILED: a refused run exited ${refused_rc}; it must exit non-zero" >&2
    exit 1
  fi
  echo "refused run: with 3085 held the harness refuses and exits ${refused_rc} (non-zero)"
fi

rc=0
anchors_only || base_out="$(bash scripts/smoke-install-ports.sh 2>&1)" || rc=$?
if [[ "${rc}" != 0 ]]; then
  printf '%s\n' "${base_out}" | tail -n 5 >&2
  echo "REFUSED: the smoke does not pass whole on the real installer (exit ${rc}), so a killed mutant would prove nothing." >&2
  exit "${rc}"
fi
anchors_only || echo "base: the smoke passes whole on the real installer"

killed=0; total=0
MUTATE_PY="${T}/mutate.py"
cat >"${MUTATE_PY}" <<'PY'
import sys
src, dst, *pairs = sys.argv[1:]
s = open(src).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    if old not in s:
        sys.exit("mutant text not found: " + old)
    s = s.replace(old, new, 1)
open(dst, "w").write(s)
PY
mutant() { # mutant CASE_TAG NAME OLD NEW [OLD NEW ...]: in each pair, OLD must occur, and its first occurrence becomes NEW
  local tag="$1" name="$2" file="${T}/${2}.sh" mrc=0 out
  shift 2
  python3 "${MUTATE_PY}" "${ROOT}/install-stack.sh" "${file}" "$@"
  total=$((total + 1))
  # A mutant that doesn't parse would "fail" the smoke by crashing: not a kill.
  bash -n "${file}" || { echo "INVALID: ${name} does not parse" >&2; exit 1; }
  out="$(INSTALLER="${file}" SMOKE_KEEP_GOING="${MUTANT_EXPECT:+1}" bash scripts/smoke-install-ports.sh 2>&1)" || mrc=$?
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${name}" >&2; exit 1; fi
  # MUTANT_EXPECT: "text|text": each must be in a failed check's name too, so a check an older one hides is still shown to bite.
  local want
  if [[ -n "${MUTANT_EXPECT:-}" ]]; then
    while IFS= read -r want; do
      grep -q "^FAIL: .*${want}" <<<"${out}" || { echo "NOT PROTECTED: ${name}: no failed check named '${want}'" >&2; exit 1; }
    done < <(tr '|' '\n' <<<"${MUTANT_EXPECT}")
  fi
  if ! grep -q "^FAIL: (${tag})" <<<"${out}"; then
    echo "WRONG KILL: ${name} (exit ${mrc}) should fail a (${tag}) check; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1
  fi
  echo "killed: ${name}  (smoke exit ${mrc})  by  $(grep -m1 '^FAIL' <<<"${out}" | cut -c1-110)"
  killed=$((killed + 1))
}
if anchors_only; then mutant() { local name="$2"; shift 2; while (( $# >= 2 )); do anchors_edit "${ROOT}/install-stack.sh" "$1" "$2" first; shift 2; done; anchors_mutant "${name}"; }; fi

CONSOLE_CALL='  choose_port CONSOLE_PORT Console --console-port CONSOLE_PORT "${arg_console_port}" 3080 3081 3099 "$((10#${gateway_first}))" gateway "${gateway_given}"'
GATEWAY_CALL='  choose_port MINDSTONE_GATEWAY_PORT gateway --gateway-port MINDSTONE_GATEWAY_PORT "${arg_gateway_port}" 19789 19790 19809 "${CONSOLE_PORT}" Console "${console_given}"'

# (a) not interactive, port not given
mutant a a-keeps-busy-port 'printf -v "${var}" '"'"'%s'"'"' "${suggestion}"' 'printf -v "${var}" '"'"'%s'"'"' "${stored}"'
mutant a a-gateway-range-wrong '"${arg_gateway_port}" 19789 19790 19809' '"${arg_gateway_port}" 19789 19700 19700'
mutant a a-summary-silent 'printf '"'"'  %s\n'"'"' "${PORT_NOTES[note_index]}"' ':'
# (b) a port given and busy, and checked first
mutant b b-explicit-bumped 'port_usable "${value}" || fail "Port ${value} on 127.0.0.1 is already in use (${explicit_via})' 'port_usable "${value}" || true; : "Port ${value} on 127.0.0.1 is already in use (${explicit_via})'
mutant b b-variable-not-explicit 'elif [[ -n "${!env_name:-}" ]]; then explicit_via="${env_name}"' 'elif false; then explicit_via=""'
# (the two variables stay defined, empty, so nothing before the late check crashes on an unset variable)
mutant b b-checked-late "${CONSOLE_CALL}"$'\n'"${GATEWAY_CALL}"$'\n' $'  CONSOLE_PORT=""\n  MINDSTONE_GATEWAY_PORT=""\n' $'  make_install_dir\n' "${CONSOLE_CALL}"$'\n'"${GATEWAY_CALL}"$'\n  make_install_dir\n'
# The calls put back just before the folder is made (after the ref lookup and the admin's questions): the GitHub-path
# check and the terminal check must both fail on it, not only an older check.
MUTANT_EXPECT="GitHub path|at a terminal with no --admin-email" mutant b b-moved-before-install-folder "${CONSOLE_CALL}"$'\n'"${GATEWAY_CALL}"$'\n' $'  CONSOLE_PORT=""\n  MINDSTONE_GATEWAY_PORT=""\n' $'  # The install folder and its settings\n' "${CONSOLE_CALL}"$'\n'"${GATEWAY_CALL}"$'\n  # The install folder and its settings\n'
mutant b b-no-digit-limit '[[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1' '[[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1'
mutant b b-gateway-abc-unnamed '"Not a port number: ${gateway_first}${gateway_via}"' '"Not a port number: ${gateway_first}"'
# (c) a terminal, and the two ports meeting
mutant c c-no-prompt 'if have_tty; then
      while :; do' 'if false; then
      while :; do'
mutant c c-other-port-accepted 'elif [[ "$((10#${answer}))" == "${other}" ]]; then' 'elif false; then'
mutant c c-low-port-accepted '(( 10#${answer} < 1024 || 10#${answer} > 65535 ))' '(( 10#${answer} < 1 || 10#${answer} > 65535 ))'
mutant c c-busy-accepted 'elif ! port_usable "$((10#${answer}))"; then' 'elif false; then'
mutant c c-conflict-stops-run '[[ "${value}" != "${other}" || "${other_explicit}" != 1 ]] ||' '[[ "${value}" != "${other}" ]] ||'
mutant c c-conflict-reason-wrong 'reason="${stored} is the ${other_label}'"'"'s port"' 'reason="${stored} is in use"'
# (d) a re-run keeps the stored port
mutant d d-ours-counts-busy '! port_in_use "$1" || port_is_ours "$1"' '! port_in_use "$1"'
mutant d d-stored-ignored 'value="$(setting "${env_name}" "${arg}"' 'value="$(setting NO_SUCH_KEY "${arg}"'
# (f) the Console's whole range busy
mutant f f-no-terminal-picks-nothing '[[ -n "${suggestion}" ]] || fail "${heading} No port from' '[[ -n "${suggestion}" ]] || suggestion=3081; [[ -n "${suggestion}" ]] || fail "${heading} No port from'
mutant f f-terminal-stops-at-full-range 'if have_tty; then
      while :; do' 'if have_tty && [[ -n "${suggestion}" ]]; then
      while :; do'

if anchors_only; then anchors_finish install-ports "first occurrence of each OLD, which occurs exactly once"; fi
echo "Install ports mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
