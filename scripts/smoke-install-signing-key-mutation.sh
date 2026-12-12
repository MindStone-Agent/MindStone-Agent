#!/usr/bin/env bash
# Mutation check for scripts/smoke-install-signing-key.sh (#394): each mutant breaks one piece of the key provisioning,
# and the smoke must fail a check named for the case it guards. A mutant of install-stack.sh or of the entrypoint runs
# as a copy (INSTALLER, ENTRYPOINT_ROOT); a mutant of the doctor is written into the source for a moment, built, and put
# back (checked by checksum, the built files too), however the run ends.
# Not a kill, and an error here: a mutant that doesn't parse (bash -n; node --check on the entrypoint's node block),
# a doctor mutant that doesn't reach the built files, or a smoke that stops before its end (a crash, not a failed check).
# Refuses to run, with a non-zero exit, unless the smoke passes whole first. ONLY=<regex of mutant ids> runs just those;
# MUTATION_EXPECT=<n> (default: every mutant, when ONLY is unset) fails a run that kills fewer, and a run of none fails.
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
#   K23 the image's lockout check (the backstop) removed  K24 the clone's lockout check removed
#   K25 Users' agents that can't be read let a Console that can't sign through
#   K26 the Console signer's marker check says yes for a checkout or GitHub files without it
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
T="$(mktemp -d "${TMPDIR:-/tmp}/mindstone-install-signing-key-mutation.XXXXXX")"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
DOCTOR="packages/mindstone-core/src/doctor/doctor.ts"
DOCTOR_JS="packages/mindstone-core/dist/doctor/doctor.js"
cp -p "${DOCTOR}" "${T}/doctor.ts.orig"
DOCTOR_SUM="$(shasum -a 256 "${DOCTOR}" | cut -d' ' -f1)"
build_core() { npx tsc -b packages/mindstone-core >/dev/null; }
build_core
CLEAN_JS_SUM="$(shasum -a 256 "${DOCTOR_JS}" | cut -d' ' -f1)"
completed=""
cleanup() {
  local status=$?
  cp "${T}/doctor.ts.orig" "${DOCTOR}"
  if [[ "$(shasum -a 256 "${DOCTOR}" | cut -d' ' -f1)" != "${DOCTOR_SUM}" ]]; then echo "ERROR: ${DOCTOR} was not put back" >&2; status=1; fi
  build_core || status=1
  if [[ "$(shasum -a 256 "${DOCTOR_JS}" | cut -d' ' -f1)" != "${CLEAN_JS_SUM}" ]]; then echo "ERROR: the built doctor differs from the clean build after the run" >&2; status=1; fi
  rm -rf "${T}"
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the mutation check stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT
# MUTATION_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if [[ "${MUTATION_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${MUTATION_SELFTEST_NOT_SET}"; fi

rc=0
base_out="$(bash scripts/smoke-install-signing-key.sh </dev/null 2>&1)" || rc=$?
if [[ "${rc}" != 0 || "${base_out}" != *"Install signing key smoke passed."* ]]; then
  printf '%s\n' "${base_out}" | tail -n 8 >&2
  echo "REFUSED: the smoke does not pass whole on the real files (exit ${rc}), so a killed mutant would prove nothing." >&2
  exit 1
fi
echo "base: the smoke passes whole on the real files"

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
selected() { [[ -z "${ONLY:-}" ]] || [[ "$1" =~ ^(${ONLY})$ ]]; }
installer_mutant() { # installer_mutant ID TAG OLD NEW [OLD NEW...]
  local id="$1" tag="$2" file="${T}/install-stack-$1.sh" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" install-stack.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  out="$(INSTALLER="${file}" bash scripts/smoke-install-signing-key.sh </dev/null 2>&1)" || mrc=$?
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
  out="$(ENTRYPOINT_ROOT="${T}/eroot" bash scripts/smoke-install-signing-key.sh </dev/null 2>&1)" || mrc=$?
  judge "${id}" "${tag}" "${out}" "${mrc}"
}
readme_mutant() { # readme_mutant ID TAG OLD NEW: a copy of README.md
  local id="$1" tag="$2" file="${T}/README-$1.md" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" README.md "${file}" "$@"
  out="$(README_FILE="${file}" bash scripts/smoke-install-signing-key.sh </dev/null 2>&1)" || mrc=$?
  judge "${id}" "${tag}" "${out}" "${mrc}"
}
doctor_mutant() { # doctor_mutant ID TAG OLD NEW: written into the source, built, put back
  local id="$1" tag="$2" out mrc=0; shift 2
  selected "${id}" || return 0
  total=$((total + 1))
  python3 "${T}/mutate.py" "${T}/doctor.ts.orig" "${DOCTOR}" "$@"
  build_core || { echo "INVALID: ${id} does not build" >&2; exit 1; }
  [[ "$(shasum -a 256 "${DOCTOR_JS}" | cut -d' ' -f1)" != "${CLEAN_JS_SUM}" ]] || { echo "INVALID: ${id} didn't reach the built doctor" >&2; exit 1; }
  out="$(bash scripts/smoke-install-signing-key.sh </dev/null 2>&1)" || mrc=$?
  cp "${T}/doctor.ts.orig" "${DOCTOR}"
  build_core
  judge "${id}" "${tag}" "${out}" "${mrc}"
}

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
entrypoint_mutant K8 entry '  if (entries.length > 2 || new Set(entries).size !== entries.length || !entries.every(publicKey)) {' '  if (false) {'
installer_mutant K9 guard '"${files}/${GATEWAY_IDENTITY_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200) printf yes ;;
    404) printf no ;;' '"${files}/${GATEWAY_IDENTITY_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200 | 404) printf yes ;;'
installer_mutant K10 guard '    if [[ -f "${files}/${GATEWAY_IDENTITY_MARKER}" ]]; then printf yes; else printf no; fi' '    printf yes'
installer_mutant K11 guard "      on) fail \"Users' agents are on in this install" "      on) : \"Users' agents are on in this install"
installer_mutant K12 guard 'config.multiUser.enabled === true ? "on" : "off"' 'false ? "on" : "off"'
installer_mutant K13 guard '
    users_agents="$(users_agents_state)"
    case "${users_agents}" in
      off) ;;' '
    users_agents="$(users_agents_state)"
    case "${users_agents}" in
      off | unknown) ;;'
entrypoint_mutant K14 entry 'fail("MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS must be' 'fail(consoleKeysVar + ": MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS must be'
installer_mutant K15 guard '  if [[ "${gateway_verifies}" == "yes" ]]; then
    derived=' '  if true; then
    derived='
installer_mutant K16 lockout "      on) fail \"Users' agents are on, but this Console can't sign requests" "      on) : \"Users' agents are on, but this Console can't sign requests"
installer_mutant K17 fresh '      fail "The Console in this stack signs identity, but its key in' '      : "The Console in this stack signs identity, but its key in'
entrypoint_mutant K18 entry 'const consoleKeysVar = process.env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS;' 'const consoleKeysVar = process.env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS ?? "";'
# The checks before the build gone, and the stop back before the build: the image's check then comes after the stop.
installer_mutant K22 lockout '  [[ "${console_signs}" != "no" ]] || refuse_console_lockout
' '  :
' '    [[ "$(console_signs_identity "${INSTALL_DIR}/${CONSOLE_CLONE_NAME}")" != "no" ]] || refuse_console_lockout
' '' '  # Nothing is stopped or started before the checks above.
  if [[ -z "${profiles}" ]]; then
    # Back from --with-ollama: the in-stack Ollama stops; its models volume stays.
    dc --profile ollama rm --stop --force ollama >/dev/null 2>&1 || true
  fi
' '' '  dc build
' '  if [[ -z "${profiles}" ]]; then
    dc --profile ollama rm --stop --force ollama >/dev/null 2>&1 || true
  fi
  dc build
'
installer_mutant K23 lockout '      refuse_console_lockout
      identity_note=' '      identity_note='
installer_mutant K24 lockout '    [[ "$(console_signs_identity "${INSTALL_DIR}/${CONSOLE_CLONE_NAME}")" != "no" ]] || refuse_console_lockout
' ''
installer_mutant K25 lockout "      *) fail \"Whether Users' agents are on in this install couldn't be read, and this Console" "      *) : \"Whether Users' agents are on in this install couldn't be read, and this Console"
installer_mutant K26 lockout '"${files}/${CONSOLE_SIGNER_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200) printf yes ;;
    404) printf no ;;' '"${files}/${CONSOLE_SIGNER_MARKER}" 2>/dev/null)" || code=""
  case "${code}" in
    200 | 404) printf yes ;;' '    if [[ -f "${files}/${CONSOLE_SIGNER_MARKER}" ]]; then printf yes; else printf no; fi' '    printf yes'
readme_mutant K21 readme 'const keys = process.env.ONLY_THIS_KEY ? [] : ((c.gateway.consoleIdentity || {}).publicKeys || []).filter((k) => k !== pub);' 'const keys = [];'
doctor_mutant K19 doctor '`key id${keyIds.length === 1 ? "" : "s"}: ${keyIds.join(", ")}`' 'undefined'
doctor_mutant K20 doctor 'const stackConsoleOlder = env.MINDSTONE_CONSOLE_IDENTITY_PUBLIC_KEYS === "";' 'const stackConsoleOlder = false;'

expect="${MUTATION_EXPECT:-}"
[[ -n "${expect}" || -n "${ONLY:-}" ]] || expect=26
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
if [[ -n "${expect}" && "${killed}" -lt "${expect}" ]]; then echo "ERROR: ${killed} mutants killed, ${expect} expected" >&2; exit 1; fi
echo "Install signing key mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
completed=1
