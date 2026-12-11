#!/usr/bin/env bash
# Mutation check for scripts/smoke-install-ports.sh (#525): each mutant is a copy of install-stack.sh
# with one behaviour broken, and the smoke must fail on the check that names the case it guards. A
# mutant that is killed by a crash (it no longer parses) or by another case's check doesn't count.
# Refuses to run unless the smoke passes whole on the real installer first (a SKIP, exit 2, is refused too).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
T="$(mktemp -d)"
trap 'rm -rf "${T}"' EXIT

if ! base_out="$(bash scripts/smoke-install-ports.sh 2>&1)"; then
  rc=$?
  printf '%s\n' "${base_out}" | tail -n 5 >&2
  echo "REFUSED: the smoke does not pass whole on the real installer (exit ${rc}), so a killed mutant would prove nothing." >&2
  exit "${rc}"
fi
echo "base: the smoke passes whole on the real installer"

killed=0; total=0
mutant() { # mutant CASE_TAG NAME OLD NEW [NTH]: OLD must occur; its first occurrence becomes NEW
  local tag="$1" name="$2" old="$3" new="$4" file="${T}/${2}.sh" rc=0 out
  python3 - "${ROOT}/install-stack.sh" "${file}" "${old}" "${new}" <<'EOF'
import sys
src, dst, old, new = sys.argv[1:5]
s = open(src).read()
if old not in s:
    sys.exit("mutant text not found: " + old)
open(dst, "w").write(s.replace(old, new, 1))
EOF
  total=$((total + 1))
  # A mutant that doesn't parse would "fail" the smoke by crashing: not a kill.
  bash -n "${file}" || { echo "INVALID: ${name} does not parse" >&2; exit 1; }
  out="$(INSTALLER="${file}" bash scripts/smoke-install-ports.sh 2>&1)" || rc=$?
  if [[ "${rc}" == 0 ]]; then echo "SURVIVED: ${name}" >&2; exit 1; fi
  if ! grep -q "^FAIL: (${tag})" <<<"${out}"; then
    echo "WRONG KILL: ${name} (exit ${rc}) should fail a (${tag}) check; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1
  fi
  echo "killed: ${name}  by  $(grep -m1 '^FAIL' <<<"${out}" | cut -c1-110)"
  killed=$((killed + 1))
}

# (a) not interactive, port not given
mutant a a-keeps-busy-port 'printf -v "${var}" '"'"'%s'"'"' "${suggestion}"' 'printf -v "${var}" '"'"'%s'"'"' "${stored}"'
mutant a a-gateway-range-wrong '"${arg_gateway_port}" 19789 19790 19809' '"${arg_gateway_port}" 19789 19700 19700'
mutant a a-summary-silent 'printf '"'"'  %s\n'"'"' "${PORT_NOTES[note_index]}"' ':'
# (b) a port given and busy
mutant b b-explicit-bumped 'elif [[ -n "${explicit_via}" ]]; then' 'elif false; then'
mutant b b-variable-not-explicit 'elif [[ -n "${!env_name:-}" ]]; then explicit_via="${env_name}"' 'elif false; then explicit_via=""'
mutant b b-checked-late 'fail "Port ${value} on 127.0.0.1 is already in use (${explicit_via}).' 'sleep 0; mkdir -p "${INSTALL_DIR}"; fail "Port ${value} on 127.0.0.1 is already in use (${explicit_via}).'
# (c) a terminal
mutant c c-no-prompt 'if have_tty; then
      while :; do' 'if false; then
      while :; do'
mutant c c-other-port-accepted 'elif [[ "$((10#${answer}))" == "${other}" ]]; then' 'elif false; then'
mutant c c-low-port-accepted '(( 10#${answer} < 1024 || 10#${answer} > 65535 ))' '(( 10#${answer} < 1 || 10#${answer} > 65535 ))'
mutant c c-busy-accepted 'elif ! port_usable "$((10#${answer}))"; then' 'elif false; then'
# (d) a re-run keeps the stored port
mutant d d-ours-counts-busy '! port_in_use "$1" || port_is_ours "$1"' '! port_in_use "$1"'
mutant d d-stored-ignored 'value="$(setting "${env_name}" "${arg}"' 'value="$(setting NO_SUCH_KEY "${arg}"'

echo "Install ports mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
