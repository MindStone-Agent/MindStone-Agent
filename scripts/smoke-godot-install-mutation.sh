#!/usr/bin/env bash
# Mutation check for the sandbox's Godot installer (#443, #449): each rule of sandbox/install-godot.sh and of its pin file
# is broken in a copy, and scripts/smoke-godot-install.sh must fail on the check named for that mutant (a failure on
# another check does not count as a kill). Every mutant is parse-swept with `bash -n` first, so a mutant that doesn't
# parse can't read as killed by a refusal; the run counts its mutants and refuses a pass with fewer than there are; it
# runs the smoke under the same bash it runs under, and prints that version. The working tree is never changed.
#
# Not mutated, and why: the non-empty-download test in verify_archive. An empty file has a valid hash only if it is
# pinned, and unzip refuses an empty file right after, so removing the test changes no outcome (the smoke's empty case
# is refused either way). It is a message, not a control.
#
# MUTATION_ANCHORS_ONLY=1 (scripts/lib/mutation-anchors.sh, #610): runs no smoke; each mutant's text and each self-test's
# injection text must still be in its file exactly once, as the full run requires.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
source "${SCRIPT_DIR}/lib/mutation-anchors.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-agent-godot-install-mutation.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
cd "${PROJECT_ROOT}"
echo "== Godot install mutation check (bash ${BASH_VERSION}) =="

SCRIPT="sandbox/install-godot.sh"
DOCKERFILE="sandbox/Dockerfile"
PIN="sandbox/godot-sha512.txt"
run_smoke() { # <script path> <pin path> [<Dockerfile path>]
  GODOT_INSTALL_SCRIPT="$1" GODOT_PIN_FILE_UNDER_TEST="$2" GODOT_DOCKERFILE="${3:-${PROJECT_ROOT}/sandbox/Dockerfile}" "${BASH}" scripts/smoke-godot-install.sh </dev/null >"${WORK}/smoke.log" 2>&1
}

# The baseline must reach the smoke's own final line: bash 3.2 can exit 0 after a crash, and an exit status alone is not a pass.
if ! anchors_only; then
  if ! run_smoke "${PROJECT_ROOT}/${SCRIPT}" "${PROJECT_ROOT}/${PIN}" || ! grep -qx 'PASS: godot install smoke test' "${WORK}/smoke.log"; then echo "the unmutated files fail the smoke:"; tail -30 "${WORK}/smoke.log"; exit 1; fi
  echo "unmutated files: smoke passes (final PASS line seen)"
fi

# Self-test (runs under the same bash): a copy of each smoke with an unset variable injected must exit non-zero and print
# no final PASS line. Without the smokes' end marker, bash 3.2 exits 0 here.
selftest() { # <name> <smoke file> <injection: text to find, exactly once> <replacement>
  local name="$1" src="$2" find_text="$3" repl="$4" dir="${WORK}/selftest-${1}" rc=0
  mkdir -p "${dir}/scripts"; ln -s "${PROJECT_ROOT}/scripts/lib" "${dir}/scripts/lib"; ln -s "${PROJECT_ROOT}/scripts/fixtures" "${dir}/scripts/fixtures"
  ln -s "${PROJECT_ROOT}/sandbox" "${dir}/sandbox"; ln -s "${PROJECT_ROOT}/deploy" "${dir}/deploy"
  FILE="${dir}/scripts/$(basename "${src}")" SRC="${src}" FIND="${find_text}" REPL="${repl}" python3 -I - <<'PY' || { if anchors_only; then anchors_stale "self-test ${name}" "its text is not in the smoke exactly once"; return 0; fi; echo "FAIL: self-test ${name}: its text is not in the smoke exactly once" >&2; exit 1; }
import os, sys
s = open(os.environ["SRC"]).read()
if s.count(os.environ["FIND"]) != 1:
    sys.exit(1)
open(os.environ["FILE"], "w").write(s.replace(os.environ["FIND"], os.environ["REPL"]))
PY
  if anchors_only; then anchors_ok; return 0; fi
  "${BASH}" -n "${dir}/scripts/$(basename "${src}")" || { echo "FAIL: self-test ${name}: the crash copy does not parse" >&2; exit 1; }
  (cd "${dir}" && "${BASH}" "scripts/$(basename "${src}")" </dev/null >"${WORK}/selftest.log" 2>&1) || rc=$?
  if [[ "${rc}" == "0" ]] || grep -q '^PASS: godot .* smoke test$' "${WORK}/selftest.log"; then echo "FAIL: self-test ${name}: a smoke that crashed on an unset variable exited ${rc} or printed its PASS line" >&2; tail -5 "${WORK}/selftest.log" >&2; exit 1; fi
  echo "  self-test ok: the ${name} smoke exits ${rc} after a crash on an unset variable"
}
selftest install "${PROJECT_ROOT}/scripts/smoke-godot-install.sh" 'echo "== Godot install smoke test (bash ${BASH_VERSION}) =="' 'echo "== Godot install smoke test (bash ${BASH_VERSION}) =="; echo "${SELFTEST_UNSET_VARIABLE}"'
selftest fixture "${PROJECT_ROOT}/scripts/smoke-godot-fixture.sh" 'echo "== Godot fixture smoke test =="' 'echo "== Godot fixture smoke test =="; echo "${SELFTEST_UNSET_VARIABLE}"'

# name | check that must fail | target (script, pin or docker) | text to find (exactly once; {PIPE} is a "|") | replacement
MUTANTS=""
IFS= read -r -d '' MUTANTS <<'EOT' || true
the compare is skipped|I7|script|  if [[ "${actual}" != "${expected}" ]]; then|  if false; then
only half the hash is compared|I7|script|  if [[ "${actual}" != "${expected}" ]]; then|  if [[ "${actual:0:64}" != "${expected:0:64}" ]]; then
a mismatch is only printed|I7|script|    fail "SHA-512 mismatch for|    echo "SHA-512 mismatch for
the archive is opened before it is checked|I8|script|  verify_archive "${TMP_DIR}/${name}" "${expected}"\n  install_archive "${TMP_DIR}/${name}" "Godot_v${GODOT_VERSION}-stable_linux.${garch}" "${GODOT_VERSION}"|  install_archive "${TMP_DIR}/${name}" "Godot_v${GODOT_VERSION}-stable_linux.${garch}" "${GODOT_VERSION}"\n  verify_archive "${TMP_DIR}/${name}" "${expected}"
an empty hash is a valid pin|I5|script|PIN_LINE_RE='^([0-9a-f]{128})  ([A-Za-z0-9._-]+)$'|PIN_LINE_RE='^([0-9a-f]{0,128})  ([A-Za-z0-9._-]+)$'
a duplicate pin is accepted|I5|script|  [[ "${count}" -eq 1 ]] {PIPE}{PIPE}|  [[ "${count}" -ge 1 ]] {PIPE}{PIPE}
a malformed pin line is skipped|I5|script| {PIPE}{PIPE} fail "the pin file has a line that is not '<128 lowercase hex>  <name>'"| {PIPE}{PIPE} continue
the hash is taken from the last well-formed line|I6|script|    if [[ "${BASH_REMATCH[2]}" == "${name}" ]]; then\n      count=$((count + 1))\n      hash="${BASH_REMATCH[1]}"\n    fi|    hash="${BASH_REMATCH[1]}"\n    if [[ "${BASH_REMATCH[2]}" == "${name}" ]]; then\n      count=$((count + 1))\n    fi
the hash is taken from the first well-formed line|I6|script|    if [[ "${BASH_REMATCH[2]}" == "${name}" ]]; then\n      count=$((count + 1))\n      hash="${BASH_REMATCH[1]}"\n    fi|    hash="${hash:-${BASH_REMATCH[1]}}"\n    if [[ "${BASH_REMATCH[2]}" == "${name}" ]]; then\n      count=$((count + 1))\n    fi
a name that only ends the same is a match|I5|script|    if [[ "${BASH_REMATCH[2]}" == "${name}" ]]; then|    if [[ "${BASH_REMATCH[2]}" == *"${name}" ]]; then
the version pattern allows path and shell characters|I3|script|VERSION_RE='^(0{PIPE}[1-9][0-9]*)\.(0{PIPE}[1-9][0-9]*)(\.(0{PIPE}[1-9][0-9]*))?$'|VERSION_RE='^[0-9a-z./;$ -]+$'
the version pattern allows leading zeros|I3|script|VERSION_RE='^(0{PIPE}[1-9][0-9]*)\.(0{PIPE}[1-9][0-9]*)(\.(0{PIPE}[1-9][0-9]*))?$'|VERSION_RE='^[0-9]+\.[0-9]+(\.[0-9]+)?$'
an empty version goes on to install|I1|script|  if [[ -z "${GODOT_VERSION}" ]]; then|  if false; then
arm64 takes the x86_64 archive|I4|script|    arm64) echo "arm64" ;;|    arm64) echo "x86_64" ;;
an unknown architecture takes the x86_64 archive|I4|script|    *) return 1 ;;|    *) echo "x86_64" ;;
a second member is accepted|I9|script|  [[ "${listing}" == "${member}" ]] {PIPE}{PIPE} fail "the archive holds more or other than the one file ${member}"|  :
the download is left behind|I7|script|  [[ -z "${TMP_DIR}" ]] {PIPE}{PIPE} rm -rf "${TMP_DIR}"|  :
a failed install keeps the binary|I10|script|    rm -rf "${INSTALL_DIR}"|    :
a failed install keeps the link|I10|script|    rm -f "${LINK_PATH}"|    :
the version check is skipped|I10|script|  if [[ "${rest}" == "${out}" {PIPE}{PIPE} ! "${rest}" =~ ^[0-9a-f]+$ ]]; then|  if false; then
the exit status is lost in the trap|I7|script|  exit "${rc}"|  exit 0
a missing library passes|I13|script|  if [[ "${libs}" == *"not found"* ]]; then|  if false; then
the binary is installed world-writable|I6|script|  install -m 0755 "${TMP_DIR}/godot"|  install -m 0777 "${TMP_DIR}/godot"
the download may fall back to http|I11|script| --proto '=https' --proto-redir '=https'| 
the base URL is plain http|I11|script|BASE_URL="https://|BASE_URL="http://
the download is from another repository|I2|script|releases/download"|releases/download-mirror"
a pin digit is changed|I12|pin|3b56f9fe8f0ea24c9af9ed820d6f7897664aef4aa0fba5fa8cfc2ed6022782bba1a7a1ca69b940e680b0e942b3e154c651db1609c9eb9c96f31f2fad8352193b  Godot_v4.8|3b56f9fe8f0ea24c9af9ed820d6f7897664aef4aa0fba5fa8cfc2ed6022782bba1a7a1ca69b940e680b0e942b3e154c651db1609c9eb9c96f31f2fad8352193c  Godot_v4.8
the arm64 pin is removed|I12|pin|c137be7214ece88592209cb92d9b6e23c841941a2ddd919469232cff6acd284d9122cdec958bc791277da62b0520d828c370894601cbffc087054bcfa90a289c  Godot_v4.8-stable_linux.arm64.zip|# removed
the build arg gets a default version|I15|docker|ARG GODOT_VERSION=\nCOPY|ARG GODOT_VERSION=4.8\nCOPY
the install script is not run|I15|docker|RUN bash /opt/mindstone-sandbox/godot/install-godot.sh|RUN true
Godot is fetched in the Dockerfile itself|I15|docker|RUN bash /opt/mindstone-sandbox/godot/install-godot.sh|RUN curl -fsSL https://github.com/godotengine/godot-builds/releases/download/4.8-stable/x.zip -o /g.zip && bash /opt/mindstone-sandbox/godot/install-godot.sh
the install runs twice|I15|docker|RUN bash /opt/mindstone-sandbox/godot/install-godot.sh|RUN bash /opt/mindstone-sandbox/godot/install-godot.sh\nRUN bash /opt/mindstone-sandbox/godot/install-godot.sh
USER is set before the block|I15|docker|ARG GODOT_VERSION=\nCOPY|USER 1000:1000\nARG GODOT_VERSION=\nCOPY
a third line is pinned|I12|pin|# To add a version:|0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000a  Godot_v4.9-stable_linux.x86_64.zip\n# To add a version:
EOT

tried=0; killed=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  tried=$((tried + 1))
  name="${line%%|*}"; rest="${line#*|}"; id="${rest%%|*}"; rest="${rest#*|}"; target="${rest%%|*}"; rest="${rest#*|}"
  find_text="${rest%%|*}"; replace_text="${rest#*|}"
  mkdir -p "${WORK}/m${tried}"
  cp "${SCRIPT}" "${WORK}/m${tried}/install-godot.sh"; cp "${PIN}" "${WORK}/m${tried}/godot-sha512.txt"; cp "${DOCKERFILE}" "${WORK}/m${tried}/Dockerfile"
  file="${WORK}/m${tried}/install-godot.sh"; orig="${SCRIPT}"
  [[ "${target}" == "pin" ]] && { file="${WORK}/m${tried}/godot-sha512.txt"; orig="${PIN}"; }
  [[ "${target}" == "docker" ]] && { file="${WORK}/m${tried}/Dockerfile"; orig="${DOCKERFILE}"; }
  FIND="${find_text}" REPL="${replace_text}" FILE="${file}" python3 -I - <<'PY' || { if anchors_only; then anchors_stale "${name}" "its text is not in ${orig} exactly once"; continue; fi; echo "FAIL: mutant ${tried} (${name}): its text is not in the file exactly once" >&2; exit 1; }
import os, sys
f = os.environ["FILE"]
s = open(f).read()
find = os.environ["FIND"].replace("{PIPE}", "|").replace("\\n", "\n")
repl = os.environ["REPL"].replace("{PIPE}", "|").replace("\\n", "\n")
if s.count(find) != 1:
    sys.exit(1)
open(f, "w").write(s.replace(find, repl))
PY
  if cmp -s "${file}" "${orig}"; then
    if anchors_only; then anchors_stale "${name}" "the mutant changed nothing"; continue; fi
    echo "FAIL: mutant ${tried} (${name}) changed nothing" >&2; exit 1
  fi
  if anchors_only; then anchors_ok; continue; fi
  "${BASH}" -n "${WORK}/m${tried}/install-godot.sh" || { echo "FAIL: mutant ${tried} (${name}) does not parse" >&2; exit 1; }
  if run_smoke "${WORK}/m${tried}/install-godot.sh" "${WORK}/m${tried}/godot-sha512.txt" "${WORK}/m${tried}/Dockerfile"; then
    echo "FAIL: mutant survived (the smoke passed): ${name}" >&2; exit 1
  fi
  if grep -q "^FAIL: ${id} " "${WORK}/smoke.log"; then killed=$((killed + 1)); echo "  killed: ${name} (${id})"
  else echo "FAIL: mutant ${name} failed the smoke, but not on ${id}:" >&2; grep '^FAIL' "${WORK}/smoke.log" >&2; exit 1; fi
done <<<"${MUTANTS}"
if anchors_only; then anchors_finish godot-install "exactly once"; fi

EXPECTED=34
[[ "${tried}" == "${EXPECTED}" && "${killed}" == "${EXPECTED}" ]] || { echo "FAIL: ${tried} mutants tried and ${killed} killed, expected ${EXPECTED}" >&2; exit 1; }
echo "PASS: all ${killed} mutants of the Godot installer fail their named check"
