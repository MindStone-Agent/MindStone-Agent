#!/usr/bin/env bash
# Mutation check for scripts/smoke-install-signing-key.sh (#394): each mutant breaks one piece of the key provisioning,
# and the smoke must fail a check named for the case it guards. A mutant of install-stack.sh or of the entrypoint runs
# as a copy (INSTALLER, ENTRYPOINT_ROOT); a mutant of the doctor is written into the source for a moment, built, and put
# back (checked by checksum, the built files too), however the run ends.
# Not a kill, and an error here: a mutant that doesn't parse (bash -n; node --check on the entrypoint's node block),
# a doctor mutant that doesn't reach the built files, or a smoke that stops before its end (a crash, not a failed check).
# Refuses to run, with a non-zero exit, unless the smoke passes whole first. ONLY=<regex of mutant ids> runs just those;
# MUTATION_EXPECT=<n> (default: every mutant, when ONLY is unset) fails a run that kills fewer, and a run of none fails.
# Temp folders (#868): each smoke run, the first on the real files included, gets a TMPDIR of its own under the run
# folder, removed after it; the run folder goes on exit, a stop included. The smoke on the real files must leave no
# rollback folder (mindstone-install-files.*) in its TMPDIR, and the run must leave no more in the caller's TMPDIR than
# were there when it started. Nothing outside the run folder is removed.
#   K1  a re-run replaces the signing key                 K2  the secrets count left at 7 (the key not counted)
#   K3  the Console signer's marker not checked           K4  the private key written to gateway.env
#   K5  the installer logs the private key                K6  the entrypoint doesn't set the key
#   K7  an empty variable doesn't remove the key          K8  a malformed variable accepted
#   K9  the marker check passes a GitHub ref without it   K10 the marker check passes a checkout without it
#   K11 the guard doesn't refuse                          K12 Users' agents read as off whatever the config says
#   K13 Users' agents that can't be read taken as off     K14 the entrypoint shows a malformed value
#   K15 a key set up for a gateway that doesn't verify    K16 the lockout refusal removed (Users' agents on)
#   K17 a signing Console with no readable key goes on    K18 an absent variable removes the key
#   K19 the doctor doesn't name the key ids               K20 the doctor's older-Console note missing
#   K21 README B5 step 7.2 drops the key already there (rotation would refuse the Console in between)
#   K22 the lockout checks before the build removed, and the Ollama stop back before the build (the check after a stop)
#   K23 the image's lockout check (the backstop) removed  K24 the clone's files check (before the swap) removed
#   K25 Users' agents that can't be read let a Console that can't sign through
#   K26 the Console signer's marker check says yes for a checkout or GitHub files without it
#   R1  a config.json that doesn't parse read as off     R2  any read error read as off (not only a missing file)
#   R3  the <project>-gateway fallback image never used R4  a git-URL Console's image check forced to "signs"
#   R4b a git-URL Console judged by GitHub's files (upstream without the marker)
#   R5  GitHub unreachable for the clone's Console check ignored
#   S3a the clone's GitHub check (before anything is written) removed
#   S3b the clone's files checked after they replace console-src
#   G1  the gateway image check only with a compose.override.yml  G2  only with a git-URL build context
#   G3  the key set up (and "the gateway verifies" said) from the files' marker, not the image built
#   RB1 a refusal after the build doesn't put the images back      RB2 nor .env
#   RB3 the rollback armed only after the build (a build that fails halfway isn't put back)
#   T2  no EXIT trap (a crash after the build isn't put back)    T3  an interrupt (status 130) not put back
#   S1  only the gateway and Console images recorded (sandbox and egress left as built)
#   S2  a service Compose names no image for left out           F1  compose.yml and librechat.yaml not put back
#   RB4 the first line of `config --images` taken as the service's image (the Console's dependencies come first)
#   RB5 the image: read past the end of the service's block   RB6 the service's image: (compose.override.yml) ignored
#   RB7 the tags not read back after the rollback (as they were said anyway)
#   RB8 a tag judged by docker tag's exit code, not read back  RB9 a tag the build added not checked after its rm
#   XC1 no cross-check of the chosen name against `config --images` (a reader that finds nothing says nothing)
#   RB10 a tag docker can't read back (the daemon not answering) counted as gone
#   RB11 an "image" key read at any depth in the service's block (a label keyed image)
#   RB12 a failing `config --format json` stops the run (set -e)  RB13 the cross-check matches a name inside a longer one
#   RB14 an image docker can't read before the build recorded as absent
#   RB15 the rollback can be cut short by INT or TERM       RB16 by INT (Ctrl-C): only TERM ignored
#   NE1 the config read resolves env_file (console.env's secrets)
#   R6  NO_SIGNER matched anywhere in a line                     X7  a gateway check that can't run taken as a verifier
#   X13 .env not put back when it was empty before the run
#   C1  the copy-back written in place (a failure leaves part of a file)
#   C2  the copy-back stops at the first file that fails     C3  the saved copies deleted after a failure
#   N1  the entrypoint's empty items dropped (a lone comma read as no key)
#   PB1 the file rollback never armed at the fetch (#590)   PB2 the EXIT trap's file rollback removed
#   PB3 a signal (TERM, INT) skips the file rollback        PB4 the file rollback armed only after the secrets count
#   PB5 the file rollback cleared only when the run ends, not before the stack starts (a later stop puts files back)
#   PB6 .env put back from text, not its saved bytes
#   PB7 .env saved at the fetch (after the run's own writes), not before them
#   PB8 the exit handler doesn't ignore INT, TERM and HUP (a signal there, or during the file rollback, skips it)
#   PB9 a crash in the window (bash 3.2: status 0) exits 0
#   PB10 the copy-back drops the files' modes (a stop under umask 077 leaves them 600)
#   PB11 the file rollback armed only after the downloads    PB12 "as they were" said after a file failed to go back
#   PB13 the file rollback cleared only after `up` (an up that fails puts files back under a half-started stack)
#   PB14 the file rollback skipped when the EXIT status is 0 (a bash 3.2 crash)
#   PB15 the exit handler ignores INT and TERM but not HUP (a HUP at its top skips the file rollback)
#   E1  the entrypoint's canonical base64 check removed
#   K27 README B5 step 8's block (the step's fifth) not run      K28 the step's expected block count back to 4
#   K29 a bash block removed from the README copy's step         K30 a bash block added to the README copy's step
#   K31 block 5 runs but isn't recorded as run (only the "every bash block ran" row can see it)
#   K32 the Users' agents switch doesn't write its users_agents_turned_on audit line (switch.ts, built, put back)
# K27 to K32 must fail the one row named for them (not only a row of their group). K27, K28 and K31 run a copy of the smoke
# (SMOKE_ROOT this checkout), which must parse; K28 to K30 must also print the sentence saying a block was added or
# removed. Each README copy's step blocks must parse as bash.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-signing-key-mutation.XXXXXX")"
# The run folder goes on exit from here on (#868), until the full cleanup below replaces this; a stop exits through the
# EXIT trap (on every bash).
trap 'rm -rf "${T}"' EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
DOCTOR_JS="packages/mindstone-core/dist/doctor/doctor.js"
cp -p "${DOCTOR}" "${T}/doctor.ts.orig"
DOCTOR_SUM="$(shasum -a 256 "${DOCTOR}" | cut -d' ' -f1)"
# The Users' agents switch (K32), written into the source and put back the same way.
SWITCH="packages/mindstone-core/src/multi-user/switch.ts"
SWITCH_JS="packages/mindstone-core/dist/multi-user/switch.js"
cp -p "${SWITCH}" "${T}/switch.ts.orig"
SWITCH_SUM="$(shasum -a 256 "${SWITCH}" | cut -d' ' -f1)"
build_core() { npx tsc -b packages/mindstone-core >/dev/null; }
anchors_only || build_core
anchors_only || CLEAN_JS_SUM="$(shasum -a 256 "${DOCTOR_JS}" | cut -d' ' -f1)"
anchors_only || CLEAN_SWITCH_JS_SUM="$(shasum -a 256 "${SWITCH_JS}" | cut -d' ' -f1)"
completed=""
cleanup() {
  local status=$?
  # A second stop must not cut the source put-back short.
  trap '' HUP INT TERM
  cp "${T}/doctor.ts.orig" "${DOCTOR}"
  cp "${T}/switch.ts.orig" "${SWITCH}"
  rm -rf "${T}"
  if [[ "$(shasum -a 256 "${DOCTOR}" | cut -d' ' -f1)" != "${DOCTOR_SUM}" ]]; then echo "ERROR: ${DOCTOR} was not put back" >&2; status=1; fi
  if [[ "$(shasum -a 256 "${SWITCH}" | cut -d' ' -f1)" != "${SWITCH_SUM}" ]]; then echo "ERROR: ${SWITCH} was not put back" >&2; status=1; fi
  build_core || status=1
  if [[ "$(shasum -a 256 "${DOCTOR_JS}" | cut -d' ' -f1)" != "${CLEAN_JS_SUM}" ]]; then echo "ERROR: the built doctor differs from the clean build after the run" >&2; status=1; fi
  if [[ "$(shasum -a 256 "${SWITCH_JS}" | cut -d' ' -f1)" != "${CLEAN_SWITCH_JS_SUM}" ]]; then echo "ERROR: the built switch differs from the clean build after the run" >&2; status=1; fi
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the mutation check stopped before its end" >&2; status=1; fi
  exit "${status}"
}
anchors_only || trap cleanup EXIT
# Each smoke run gets a TMPDIR of its own under the run folder (#868): a mutant's installer can keep its rollback folder
# (mindstone-install-files.*) or the smoke's temp folder, and those went to the caller's TMPDIR, about 61 a run.
RUN_TMP="${T}/tmp"
OUTER_TMP="${TMPDIR:-/tmp}"
mkdir -p "${RUN_TMP}"
count_rollback_dirs() { find -H "$1" -maxdepth 1 -type d -name 'mindstone-install-files.*' 2>/dev/null | wc -l | tr -d ' '; }
outer_before="$(count_rollback_dirs "${OUTER_TMP}")"
left_in_run_tmp=0
# run_smoke ID COMMAND...: one smoke run, its TMPDIR "${RUN_TMP}/ID", its output in `out` and exit status in `mrc`. The
# rollback folders it left there are counted, then the folder is removed.
run_smoke() {
  local id="$1" dir="${RUN_TMP}/$1"
  shift
  rm -rf "${dir}"
  mkdir -p "${dir}"
  mrc=0
  out="$(TMPDIR="${dir}" "$@" </dev/null 2>&1)" || mrc=$?
  left_in_run_tmp=$((left_in_run_tmp + $(count_rollback_dirs "${dir}")))
  rm -rf "${dir}"
}
# MUTATION_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if ! anchors_only && [[ "${MUTATION_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${MUTATION_SELFTEST_NOT_SET}"; fi

rc=0
if ! anchors_only; then
  run_smoke base bash scripts/smoke-install-signing-key.sh
  base_out="${out}"; rc="${mrc}"
fi
if ! anchors_only && [[ "${rc}" != 0 || "${base_out}" != *"Install signing key smoke passed."* ]]; then
  printf '%s\n' "${base_out}" | tail -n 8 >&2
  echo "REFUSED: the smoke does not pass whole on the real files (exit ${rc}), so a killed mutant would prove nothing." >&2
  [[ "${left_in_run_tmp}" == 0 ]] || echo "ERROR: (tmp) the smoke on the real files left ${left_in_run_tmp} rollback folder(s) in its TMPDIR" >&2
  exit 1
fi
if [[ "${left_in_run_tmp}" != 0 ]]; then echo "ERROR: (tmp) the smoke on the real files left ${left_in_run_tmp} rollback folder(s) in its TMPDIR" >&2; exit 1; fi
anchors_only || echo "base: the smoke passes whole on the real files"

cat >"${T}/mutate.py" <<'PY'
import sys
src, dst, *pairs = sys.argv[1:]
s = open(src).read()
for old, new in zip(pairs[0::2], pairs[1::2]):
    if s.count(old) != 1:
        sys.exit("mutant text must occur exactly once (found %d): %s" % (s.count(old), old[:120]))
    s = s.replace(old, new, 1)
open(dst, "w").write(s)
PY
# A README copy's step blocks (the smoke's own slice: step 7 to the section's Check) must each parse as bash.
cat >"${T}/blocks.py" <<'PY'
import re, subprocess, sys, textwrap
text = open(sys.argv[1]).read()
start = text.index("7. **Signed identity**")
end = text.index("\n**Check:**", start)
for i, block in enumerate(re.findall(r"```bash\n(.*?)```", text[start:end], re.S), 1):
    r = subprocess.run(["bash", "-n"], input=textwrap.dedent(block), text=True, capture_output=True)
    if r.returncode:
        sys.exit("block %d does not parse: %s" % (i, r.stderr.strip()[:200]))
PY
# The entrypoint runs from a folder of its own with the two scripts it calls beside it.
mkdir -p "${T}/eroot/scripts"
cp scripts/env.sh scripts/init-runtime.sh "${T}/eroot/scripts/"

killed=0; total=0
# judge ID TAG OUT RC: a kill is a smoke that ran to its end and failed a check named "(TAG) ...".
judge() {
  local id="$1" tag="$2" out="$3" mrc="$4"
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${id}" >&2; exit 1; fi
  if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 5 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end (exit ${mrc})" >&2; exit 1; fi
  if ! grep -q "^FAIL: (${tag})" <<<"${out}"; then echo "WRONG KILL: ${id} should fail a (${tag}) check; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1; fi
  echo "killed: ${id}  by  $(grep -m1 "^FAIL: (${tag})" <<<"${out}" | cut -c1-140)"
  killed=$((killed + 1))
}
# judge_row ID ROW OUT RC [SAYS]: as judge, but the check that fails must be the row whose name starts with ROW, and
# the output must hold SAYS when it is given.
judge_row() {
  local id="$1" row="$2" out="$3" mrc="$4" says="${5:-}"
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${id}" >&2; exit 1; fi
  if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 5 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end (exit ${mrc})" >&2; exit 1; fi
  if ! awk -v p="FAIL: ${row}" 'index($0, p) == 1 { f = 1 } END { exit !f }' <<<"${out}"; then echo "WRONG KILL: ${id} should fail the row \"${row}\"; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1; fi
  if [[ -n "${says}" && "${out}" != *"${says}"* ]]; then echo "WRONG KILL: ${id} failed its row without saying \"${says}\"" >&2; exit 1; fi
  echo "killed: ${id}  by  $(awk -v p="FAIL: ${row}" 'index($0, p) == 1 { print; exit }' <<<"${out}" | cut -c1-140)"
  killed=$((killed + 1))
}
selected() { [[ -z "${ONLY:-}" ]] || [[ "$1" =~ ^(${ONLY})$ ]]; }
installer_mutant() { # installer_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/install-stack-$1.sh" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" install-stack.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  run_smoke "${id}" env INSTALLER="${file}" bash scripts/smoke-install-signing-key.sh
  judge "${id}" "${tag}" "${out}" "${mrc}"
}
entrypoint_mutant() { # entrypoint_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/eroot/scripts/docker-gateway-entrypoint.sh" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" scripts/docker-gateway-entrypoint.sh "${file}" "$@"
  chmod +x "${file}"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  awk '/^node - <<.NODE.$/ { on = 1; next } /^NODE$/ { on = 0 } on' "${file}" >"${T}/entry-node.js"
  [[ -s "${T}/entry-node.js" ]] && node --check "${T}/entry-node.js" || { echo "INVALID: ${id}'s node block does not parse" >&2; exit 1; }
  run_smoke "${id}" env ENTRYPOINT_ROOT="${T}/eroot" bash scripts/smoke-install-signing-key.sh
  judge "${id}" "${tag}" "${out}" "${mrc}"
}
readme_mutant() { # readme_mutant ID TAG OLD NEW: a copy of README.md
  local id="$1" tag="$2" file="${T}/README-$1.md" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" README.md "${file}" "$@"
  python3 "${T}/blocks.py" "${file}" || { echo "INVALID: ${id}'s README blocks do not parse" >&2; exit 1; }
  run_smoke "${id}" env README_FILE="${file}" bash scripts/smoke-install-signing-key.sh
  judge "${id}" "${tag}" "${out}" "${mrc}"
}
readme_row_mutant() { # readme_row_mutant ID ROW SAYS OLD NEW: a copy of README.md, killed by the row named ROW
  local id="$1" row="$2" says="$3" file="${T}/README-$1.md" out mrc=0; shift 3
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" README.md "${file}" "$@"
  python3 "${T}/blocks.py" "${file}" || { echo "INVALID: ${id}'s README blocks do not parse" >&2; exit 1; }
  run_smoke "${id}" env README_FILE="${file}" bash scripts/smoke-install-signing-key.sh
  judge_row "${id}" "${row}" "${out}" "${mrc}" "${says}"
}
smoke_row_mutant() { # smoke_row_mutant ID ROW SAYS OLD NEW: a copy of the smoke, run against this checkout
  local id="$1" row="$2" says="$3" file="${T}/smoke-$1.sh" out mrc=0; shift 3
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" scripts/smoke-install-signing-key.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  run_smoke "${id}" env SMOKE_ROOT="${ROOT}" bash "${file}"
  judge_row "${id}" "${row}" "${out}" "${mrc}" "${says}"
}
doctor_mutant() { # doctor_mutant ID TAG OLD NEW: written into the source, built, put back
  local id="$1" tag="$2" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" "${T}/doctor.ts.orig" "${DOCTOR}" "$@"
  build_core || { echo "INVALID: ${id} does not build" >&2; exit 1; }
  [[ "$(shasum -a 256 "${DOCTOR_JS}" | cut -d' ' -f1)" != "${CLEAN_JS_SUM}" ]] || { echo "INVALID: ${id} didn't reach the built doctor" >&2; exit 1; }
  run_smoke "${id}" bash scripts/smoke-install-signing-key.sh
  cp "${T}/doctor.ts.orig" "${DOCTOR}"
  build_core
  judge "${id}" "${tag}" "${out}" "${mrc}"
}
switch_row_mutant() { # switch_row_mutant ID ROW OLD NEW: written into switch.ts, built, put back; killed by the row ROW
  local id="$1" row="$2" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" "${T}/switch.ts.orig" "${SWITCH}" "$@"
  build_core || { echo "INVALID: ${id} does not build" >&2; exit 1; }
  [[ "$(shasum -a 256 "${SWITCH_JS}" | cut -d' ' -f1)" != "${CLEAN_SWITCH_JS_SUM}" ]] || { echo "INVALID: ${id} didn't reach the built switch" >&2; exit 1; }
  run_smoke "${id}" bash scripts/smoke-install-signing-key.sh
  cp "${T}/switch.ts.orig" "${SWITCH}"
  build_core
  judge_row "${id}" "${row}" "${out}" "${mrc}"
}
if anchors_only; then
  # Each kind's OLD NEW pairs, in order, on the file its real run copies from (the doctor's real run copies doctor.ts too).
  anchors_pairs() { local file="$1" id="$2"; shift 3; while (( $# >= 2 )); do anchors_edit "${file}" "$1" "$2"; shift 2; done; anchors_mutant "${id}"; }
  installer_mutant() { anchors_pairs install-stack.sh "$@"; }
  entrypoint_mutant() { anchors_pairs scripts/docker-gateway-entrypoint.sh "$@"; }
  readme_mutant() { anchors_pairs README.md "$@"; }
  doctor_mutant() { anchors_pairs "${DOCTOR}" "$@"; }
  switch_row_mutant() { anchors_pairs "${SWITCH}" "$@"; }
  # The row kinds carry ROW and SAYS before their pairs.
  anchors_row_pairs() { local file="$1" id="$2"; shift 4; anchors_pairs "${file}" "${id}" row "$@"; }
  readme_row_mutant() { anchors_row_pairs README.md "$@"; }
  smoke_row_mutant() { anchors_row_pairs scripts/smoke-install-signing-key.sh "$@"; }
fi

installer_mutant K1 rerun '    if [[ -z "$(env_get "$1" MINDSTONE_IDENTITY_SIGNING_KEY)" ]]; then
      seed=' '    if true; then
      seed='
installer_mutant K2 count \
  "  secret_count=\"\$(grep -cE '^((CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=.+|MINDSTONE_IDENTITY_SIGNING_KEY=ed25519-priv:[A-Za-z0-9+/]{43}=)\$' \"\${console_env}\" || true)\"" \
  "  secret_count=\"\$(grep -cE '^(CREDS_KEY|CREDS_IV|JWT_SECRET|JWT_REFRESH_SECRET|MINDSTONE_GATEWAY_TOKEN|MINDSTONE_ADMIN_TOKEN|MEILI_MASTER_KEY)=.+' \"\${console_env}\" || true)\"" \
  '[[ "${secret_count}" == "8" ]] || fail "console.env should have 8 secrets set' '[[ "${secret_count}" == "7" ]] || fail "console.env should have 7 secrets set'
installer_mutant K3 older 'if (!fs.existsSync("/app/packages/api/markers/signed-identity-signer-v1")) {' 'if (false) {'
installer_mutant K4 secrets "  printf '%s' \"\${identity_public_key}\" | env_set \"\${gateway_env}\" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS" '  env_get "${console_env}" MINDSTONE_IDENTITY_SIGNING_KEY | env_set "${gateway_env}" MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS'
installer_mutant K5 secrets '  fill_signing_key_if_empty "${console_env}"
' '  fill_signing_key_if_empty "${console_env}"
  log "Signing key: $(env_get "${console_env}" MINDSTONE_IDENTITY_SIGNING_KEY)"
'
entrypoint_mutant K6 entry 'if (consoleKeys !== undefined && consoleKeys.length > 0) gateway.consoleIdentity = { publicKeys: consoleKeys };' 'if (false) gateway.consoleIdentity = { publicKeys: consoleKeys };'
entrypoint_mutant K7 older 'else if (consoleKeys !== undefined) delete gateway.consoleIdentity;' 'else if (false) delete gateway.consoleIdentity;'
installer_mutant K9 guard '"${files}/${GATEWAY_IDENTITY_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200) printf yes ;;
    404) printf no ;;' '"${files}/${GATEWAY_IDENTITY_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200 | 404) printf yes ;;'
installer_mutant K10 guard '    if [[ -f "${files}/${GATEWAY_IDENTITY_MARKER}" ]]; then printf yes; else printf no; fi' '    printf yes'
installer_mutant K12 guard 'config.multiUser.enabled === true ? "on" : "off"' 'false ? "on" : "off"'
installer_mutant K13 guard '
    users_agents="$(users_agents_state)"
    case "${users_agents}" in
      off) ;;' '
    users_agents="$(users_agents_state)"
    case "${users_agents}" in
      off | unknown*) ;;'
entrypoint_mutant K14 entry 'fail("MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS must be' 'fail(consoleKeysVar + ": MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS must be'
installer_mutant K16 lockout "      on) fail \"Users' agents are on, but this Console can't sign requests" "      on) : \"Users' agents are on, but this Console can't sign requests"
installer_mutant K17 fresh '      fail "The Console in this stack signs identity, but its key in' '      : "The Console in this stack signs identity, but its key in'
entrypoint_mutant K18 entry 'const consoleKeysVar = process.env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS;' 'const consoleKeysVar = process.env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS ?? "";'
installer_mutant K23 lockout '      refuse_console_lockout
      identity_note=' '      identity_note='
installer_mutant K26 lockout '"${files}/${CONSOLE_SIGNER_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200) printf yes ;;
    404) printf no ;;' '"${files}/${CONSOLE_SIGNER_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200 | 404) printf yes ;;' '    if [[ -f "${files}/${CONSOLE_SIGNER_MARKER}" ]]; then printf yes; else printf no; fi' '    printf yes'
entrypoint_mutant K8 entry '  if (entries.length > 2 || entries.some((entry) => entry === "") || new Set(entries).size !== entries.length || !entries.every(publicKey)) {' '  if (false) {'
installer_mutant K11 guard '      on) fail "MindStone-Agent at ${MINDSTONE_REF_NAME} predates signed identity' '      on) : "MindStone-Agent at ${MINDSTONE_REF_NAME} predates signed identity'
installer_mutant K15 guard '  if [[ "${gateway_built}" == "yes" ]]; then
    derived=' '  if true; then
    derived='
installer_mutant K24 clone '  if [[ "$(console_signs_identity "${next}")" == "no" ]]; then
    (refuse_console_lockout) || { rm -rf "${next}"; exit 1; }
  fi
' ''
installer_mutant K25 flag '      *) refuse_unreadable_flag "${users_agents}" "This Console can'"'"'t sign requests" "install a Console release that signs (CONSOLE_REF)" ;;' '      *) ;;'
installer_mutant R1 flag '  console.log("unknown: it doesn'"'"'t parse as JSON");' '  console.log("off");'
installer_mutant R2 flag '  console.log(error && error.code === "ENOENT" ? "off" : "unknown: it couldn'"'"'t be opened (" + ((error && error.code) || "error") + ")");' '  console.log("off");'
installer_mutant R3 flag '  if [[ -z "${image}" ]] && docker image inspect "${COMPOSE_PROJECT_NAME}-gateway" >/dev/null 2>&1; then' '  if false && docker image inspect "${COMPOSE_PROJECT_NAME}-gateway" >/dev/null 2>&1; then'
installer_mutant R4 fork '      # The backstop: a Console image that can'"'"'t sign, with Users'"'"' agents on, is refused before anything stops.
      refuse_console_lockout
' '      [[ -n "${console_other_context}" ]] || refuse_console_lockout
'
installer_mutant R4b fork '  elif [[ "${console_clone}" == "1" ]]; then
    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || fail' '  elif [[ -n "${console_other_context}" ]]; then
    console_signs="no"
  elif [[ "${console_clone}" == "1" ]]; then
    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || fail'
installer_mutant R5 clone '    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || fail "github.com/${CONSOLE_REPO}' '    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || : "github.com/${CONSOLE_REPO}'
installer_mutant S3a clone '  elif [[ "${console_clone}" == "1" ]]; then
    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || fail' '  elif false; then
    console_signs="$(console_signs_identity "${RAW_CONSOLE}/${console_ref_check}")" || fail'
installer_mutant S3b clone '  if [[ "$(console_signs_identity "${next}")" == "no" ]]; then
    (refuse_console_lockout) || { rm -rf "${next}"; exit 1; }
  fi
' '' '  [[ "$(sgit -C "${dir}" rev-parse HEAD 2>/dev/null)" == "${commit}" ]] || fail "The Console'"'"'s clone in ${dir} is not at ${commit}."
' '  [[ "$(sgit -C "${dir}" rev-parse HEAD 2>/dev/null)" == "${commit}" ]] || fail "The Console'"'"'s clone in ${dir} is not at ${commit}."
  [[ "$(console_signs_identity "${dir}")" != "no" ]] || refuse_console_lockout
'
installer_mutant G1 verifier '  elif [[ "${gateway_built}" != "yes" ]]; then
    [[ -n "${users_agents}" ]]' '  elif [[ "${gateway_built}" != "yes" && -f "${INSTALL_DIR}/compose.override.yml" ]]; then
    [[ -n "${users_agents}" ]]'
installer_mutant G2 verifier '  elif [[ "${gateway_built}" != "yes" ]]; then
    [[ -n "${users_agents}" ]]' '  elif [[ "${gateway_built}" != "yes" && -n "${msa_other_context}" ]]; then
    [[ -n "${users_agents}" ]]'
installer_mutant G3 verifier '  if [[ "${gateway_built}" == "yes" ]]; then
    derived=' '  if [[ "${gateway_verifies}" == "yes" ]]; then
    derived='
installer_mutant RB1 rollback '      docker tag "${id}" "${name}" >/dev/null 2>&1 </dev/null || true' '      : "${id}" "${name}" || true'
entrypoint_mutant N1 entry '  const entries = consoleKeysVar === "" ? [] : consoleKeysVar.split(",").map((entry) => entry.trim());' '  const entries = consoleKeysVar.split(",").map((entry) => entry.trim()).filter((entry) => entry !== "");'
entrypoint_mutant E1 entry '    return raw.length === 32 && raw.toString("base64") === match[1];' '    return raw.length === 32;'
installer_mutant K22 lockout '  [[ "${console_signs}" != "no" ]] || refuse_console_lockout
' '  :
' '  if [[ "$(console_signs_identity "${next}")" == "no" ]]; then
    (refuse_console_lockout) || { rm -rf "${next}"; exit 1; }
  fi
' '' '  # Nothing is stopped or started before the checks above.
  if [[ -z "${profiles}" ]]; then
    # Back from --with-ollama: the in-stack Ollama stops; its models volume stays.
    dc --profile ollama rm --stop --force ollama >/dev/null 2>&1 || true
  fi
' '' '  ROLLBACK_ARMED=1
  dc build || fail "docker compose build failed (see above). Run this again."
' '  if [[ -z "${profiles}" ]]; then
    dc --profile ollama rm --stop --force ollama >/dev/null 2>&1 || true
  fi
  ROLLBACK_ARMED=1
  dc build || fail "docker compose build failed (see above). Run this again."
'
installer_mutant RB3 stop '  ROLLBACK_ARMED=1
  dc build || fail "docker compose build failed (see above). Run this again."
' '  dc build || fail "docker compose build failed (see above). Run this again."
  ROLLBACK_ARMED=1
'
installer_mutant T2 stop 'trap on_exit_rollback EXIT
' ': on_exit_rollback EXIT
'
installer_mutant T3 stop '  if [[ -n "${ROLLBACK_ARMED:-}" ]]; then
    rollback_refused_build
' '  if [[ -n "${ROLLBACK_ARMED:-}" && "${status}" -ne 130 ]]; then
    rollback_refused_build
'
installer_mutant S1 rollback '  for service in gateway sandbox egress console; do' '  for service in gateway console; do'
installer_mutant S2 stop '    [[ -n "${image_name}" ]] || image_name="${COMPOSE_PROJECT_NAME}-${service}"' '    [[ -n "${image_name}" ]] || continue'
installer_mutant RB4 rollback '    image_name="$(service_image "${service}" <<<"${config_json}")"' '    image_name="$(dc config --images "${service}" 2>/dev/null | head -n 1)" || image_name=""'
installer_mutant RB5 rollback '    /^    [}]/ { exit }
' ''
installer_mutant RB6 rollback '    image_name="$(service_image "${service}" <<<"${config_json}")"' '    image_name=""'
installer_mutant RB7 retag '    [[ "${now}" != "${id}" ]] || continue' '    continue'
installer_mutant RB8 retag '    now="$(image_id "${name}")" || now="(unreadable)"' '    if [[ -n "${id}" ]]; then docker tag "${id}" "${name}" >/dev/null 2>&1 </dev/null && now="${id}" || now=""; else now=""; fi'
installer_mutant RB9 retag '    [[ "${now}" != "${id}" ]] || continue' '    [[ -n "${id}" && "${now}" != "${id}" ]] || continue'
installer_mutant RB10 daemon '    now="$(image_id "${name}")" || now="(unreadable)"' '    now="$(image_id "${name}")" || now=""'
installer_mutant RB11 rollback '    /^      "image": "/ { sub(/^      "image": "/, ""); sub(/",?$/, ""); print; exit }' '    /"image": "/ { sub(/^.*"image": "/, ""); sub(/",?$/, ""); print; exit }'
installer_mutant RB12 fallback '  config_json="$(dc config --format json --no-env-resolution 2>/dev/null)" || config_json=""' '  config_json="$(dc config --format json --no-env-resolution 2>/dev/null)"'
installer_mutant RB13 crosscheck '    if [[ -n "${listed}" ]] && ! grep -qxF "${image_name}" <<<"${listed}"; then' '    if [[ -n "${listed}" ]] && ! grep -qF "${image_name}" <<<"${listed}"; then'
installer_mutant RB14 daemon '    image_id_before="$(image_id "${image_name}")" || fail "' '    image_id_before="$(image_id "${image_name}")" || : "'
installer_mutant RB15 interrupt "  trap '' INT TERM
  ROLLBACK_ARMED=\"\"
" "  ROLLBACK_ARMED=\"\"
"
installer_mutant RB16 interrupt "  trap '' INT TERM
  ROLLBACK_ARMED=\"\"
" "  trap '' TERM
  ROLLBACK_ARMED=\"\"
"
installer_mutant NE1 secrets ' config --format json --no-env-resolution 2>/dev/null)' ' config --format json 2>/dev/null)'
installer_mutant XC1 crosscheck '    if [[ -n "${listed}" ]] && ! grep -qxF "${image_name}" <<<"${listed}"; then' '    if false; then'
installer_mutant F1 stop '  if [[ -n "${ROLLBACK_FILES_DIR}" && -n "${INSTALL_DIR:-}" ]]; then' '  if false; then'
installer_mutant R6 stop '    elif grep -qx "NO_SIGNER" <<<"${derived}"; then' '    elif grep -q "NO_SIGNER" <<<"${derived}"; then'
installer_mutant X7 unchecked '  else gateway_built=unchecked
' '  else gateway_built=yes
'
installer_mutant RB2 rollback '    if cp -p "${ROLLBACK_FILES_DIR}/.env" "${ENV_FILE}.rollback" && mv -f "${ENV_FILE}.rollback" "${ENV_FILE}"; then :
    else rm -f "${ENV_FILE}.rollback"; failed+=" .env"; fi
' '    :
'
installer_mutant X13 unchecked '&& -f "${ROLLBACK_FILES_DIR}/.env" ]]; then' '&& -s "${ROLLBACK_FILES_DIR}/.env" ]]; then'
installer_mutant PB1 prebuild '  ROLLBACK_FILES_ARMED=1
' ''
installer_mutant PB2 prebuild '  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" ]]; then
    rollback_fetched_files
    [[ "${status}" -ne 0 ]] || status=1
' ''
installer_mutant PB3 prebuild '  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" ]]; then' '  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" && "${status}" -lt 128 ]]; then'
installer_mutant PB4 prebuild '  ROLLBACK_FILES_ARMED=1
' '' '  log "Secrets are in ' '  ROLLBACK_FILES_ARMED=1
  log "Secrets are in '
installer_mutant PB5 prebuild '  ROLLBACK_ARMED=""
  ROLLBACK_FILES_ARMED=""
  # Nothing is stopped' '  ROLLBACK_ARMED=""
  # Nothing is stopped' '
main "$@"
' '
main "$@"
ROLLBACK_FILES_ARMED=""
'
installer_mutant PB7 prebuild '  cp -p "${ENV_FILE}" "${ROLLBACK_FILES_DIR}/.env"
' '' '  ROLLBACK_FILES_ARMED=1
' '  cp -p "${ENV_FILE}" "${ROLLBACK_FILES_DIR}/.env"
  ROLLBACK_FILES_ARMED=1
'
installer_mutant PB8 prebuild "  local status=\$?
  trap '' INT TERM HUP
" "  local status=\$?
"
installer_mutant PB9 prebuild '    rollback_fetched_files
    [[ "${status}" -ne 0 ]] || status=1
' '    rollback_fetched_files
'
installer_mutant PB10 prebuild '        if cp -p "${ROLLBACK_FILES_DIR}/${file}" "${INSTALL_DIR}/${file}.rollback"' '        if cp "${ROLLBACK_FILES_DIR}/${file}" "${INSTALL_DIR}/${file}.rollback"'
installer_mutant PB11 prebuild '  ROLLBACK_FILES_ARMED=1
' '' '  download "${console_files}/mindstone/.env.example" "${INSTALL_DIR}/console.env.example"
' '  download "${console_files}/mindstone/.env.example" "${INSTALL_DIR}/console.env.example"
  ROLLBACK_FILES_ARMED=1
'
installer_mutant PB12 prebuild '  if put_back_files; then
' '  put_back_files || true
  if true; then
'
installer_mutant PB13 prebuild '  ROLLBACK_FILES_ARMED=""
  # Nothing is stopped' '  # Nothing is stopped' '  dc up -d --remove-orphans
' '  dc up -d --remove-orphans
  ROLLBACK_FILES_ARMED=""
'
installer_mutant PB14 prebuild '  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" ]]; then' '  elif [[ -n "${ROLLBACK_FILES_ARMED:-}" && "${status}" -ne 0 ]]; then'
installer_mutant PB15 prebuild "  trap '' INT TERM HUP
" "  trap '' INT TERM
"
installer_mutant PB6 prebuild '    if cp -p "${ROLLBACK_FILES_DIR}/.env" "${ENV_FILE}.rollback" && mv' '    if (umask 077; text="$(cat "${ROLLBACK_FILES_DIR}/.env")"; if [[ -n "${text}" ]]; then printf '"'"'%s\n'"'"' "${text}" >"${ENV_FILE}.rollback"; else : >"${ENV_FILE}.rollback"; fi) && mv'
installer_mutant C1 copyback '        if cp -p "${ROLLBACK_FILES_DIR}/${file}" "${INSTALL_DIR}/${file}.rollback" && mv -f "${INSTALL_DIR}/${file}.rollback" "${INSTALL_DIR}/${file}"; then :' '        if cp -p "${ROLLBACK_FILES_DIR}/${file}" "${INSTALL_DIR}/${file}"; then :'
installer_mutant C2 copyback '        else rm -f "${INSTALL_DIR}/${file}.rollback"; failed+=" ${file}"; fi' '        else rm -f "${INSTALL_DIR}/${file}.rollback"; failed+=" ${file}"; break; fi'
installer_mutant C3 copyback '    # Kept: on_exit_rollback removes the folder only while this names it.
    ROLLBACK_FILES_DIR=""
' '    :
'
readme_mutant K21 readme 'const keys = process.env.ONLY_THIS_KEY ? [] : ((c.gateway.consoleIdentity || {}).publicKeys || []).filter((k) => k !== pub);' 'const keys = [];'
doctor_mutant K19 doctor '`key id${keyIds.length === 1 ? "" : "s"}: ${keyIds.join(", ")}`' 'undefined'
doctor_mutant K20 doctor 'const stackConsoleOlder = env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS === "";' 'const stackConsoleOlder = false;'
smoke_row_mutant K27 "(readme) block 5 (step 8) as written turns Users' agents on" "" '    readme_run "${README_DIR}/block5.sh" || readme_ok=0' '    :'
smoke_row_mutant K31 "(readme) every bash block of the step ran as written" "" '  basename "$1" >>"${README_DIR}/ran"' '  [[ "$1" == */block5.sh ]] || basename "$1" >>"${README_DIR}/ran"'
switch_row_mutant K32 "(readme) block 5 (step 8) as written records the switch" 'if (action === "turned_on") input.audit(' 'if (action === "turned_on") void ('
smoke_row_mutant K28 "(readme) README B5 step 7 has the 4 bash blocks this group runs (5 found)" "a block was added" 'readme_expected="${#README_BLOCKS[@]}"' 'readme_expected=4'
readme_row_mutant K29 "(readme) README B5 step 7 has the 5 bash blocks this group runs (4 found)" "a block was removed" '   ```bash
   mindstone config --section multiUser --users-agents on --yes
   mindstone gateway restart
   ```
' ''
readme_row_mutant K30 "(readme) README B5 step 7 has the 5 bash blocks this group runs (6 found)" "a block was added" '   mindstone gateway restart
   ```
' '   mindstone gateway restart
   ```
   ```bash
   mindstone doctor
   ```
'

if anchors_only; then anchors_finish install-signing-key "exactly once"; fi
expect="${MUTATION_EXPECT:-}"
[[ -n "${expect}" || -n "${ONLY:-}" ]] || expect=89
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
if [[ -n "${expect}" && "${killed}" -lt "${expect}" ]]; then echo "ERROR: ${killed} mutants killed, ${expect} expected" >&2; exit 1; fi
outer_after="$(count_rollback_dirs "${OUTER_TMP}")"
if [[ "${outer_after}" -gt "${outer_before}" ]]; then echo "ERROR: (tmp) the run left $((outer_after - outer_before)) rollback folder(s) (mindstone-install-files.*) in ${OUTER_TMP}" >&2; exit 1; fi
echo "ok (tmp) no rollback folder left in ${OUTER_TMP} (${outer_before} before, ${outer_after} after); the mutants' runs left ${left_in_run_tmp} in their own TMPDIRs, removed with them"
echo "Install signing key mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
completed=1
