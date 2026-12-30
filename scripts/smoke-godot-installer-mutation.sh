#!/usr/bin/env bash
# Mutation check for the Godot installer flag and the doctor's Godot line (#656): each mutant breaks one rule, and the
# smoke that guards it must fail a check named for its case.
#   smoke-godot-installer.sh  install-stack.sh's --with-godot/--without-godot (GM1-GM13, GM15-GM19, a copy run as
#                             INSTALLER) and compose.yml's build argument (GM14, a copy given as GODOT_COMPOSE_FILE)
#   smoke-doctor.sh           the doctor's sandbox.godot line (D6-D10): written into doctor.ts for a moment, core
#                             rebuilt, then put back and rebuilt, checked by checksum however the run ends
#   smoke-admin-api.sh        the gateway's GET /admin/doctor asking Godot within its own bound (GW1): written into the
#                             gateway's index.ts the same way (the smoke builds it)
# Not a kill, and an error here: a mutant that doesn't parse (bash -n, a TypeScript build), one that doesn't reach the
# built file, a smoke that stops before its end, or a failed check named for another case. Each smoke a mutant uses must
# first pass whole on the real files, or the run is refused. ONLY=<regex of mutant ids> runs just those; a full run must
# run and kill all 25. MUTATION_SMOKE_LIMIT=<seconds> (default 900): a smoke still running then is stopped (not a kill).
# Ports: the smokes' own (MINDSTONE_SMOKE_PORT_BASE).
# MUTATION_ANCHORS_ONLY=1 (npm run check:mutation-anchors): builds nothing and runs no smoke; each mutant's texts are
# checked against the file its run copies from, exactly once each, in order (scripts/lib/mutation-anchors.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
source "${ROOT}/scripts/lib/mutation-anchors.sh"
T="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-godot-installer-mutation.XXXXXX")" && pwd -P)"
export MINDSTONE_SMOKE_PORT_BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
sum() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
SOURCE=packages/mindstone-core/src/doctor/doctor.ts
BUILT=packages/mindstone-core/dist/doctor/doctor.js
GW_SOURCE=packages/mindstone-gateway/src/index.ts
GW_BUILT=packages/mindstone-gateway/dist/index.js
cp -p "${SOURCE}" "${T}/doctor.ts.orig"
cp -p "${GW_SOURCE}" "${T}/gateway-index.ts.orig"
build() { npx tsc -b packages/mindstone-core packages/mindstone-gateway >/dev/null; }
completed=""
if anchors_only; then
  trap 'rm -rf "${T}"' EXIT
else
  build
  SOURCE_SUM="$(sum "${SOURCE}")"; BUILT_SUM="$(sum "${BUILT}")"
  GW_SOURCE_SUM="$(sum "${GW_SOURCE}")"; GW_BUILT_SUM="$(sum "${GW_BUILT}")"
  # A fresh mtime (no cp -p): tsc -b rebuilds only sources newer than their outputs.
  put_back() { cp "${T}/doctor.ts.orig" "${SOURCE}"; cp "${T}/gateway-index.ts.orig" "${GW_SOURCE}"; }
  cleanup() {
    local status=$?
    put_back
    [[ "$(sum "${SOURCE}")" == "${SOURCE_SUM}" ]] || { echo "ERROR: ${SOURCE} was not put back" >&2; status=1; }
    [[ "$(sum "${GW_SOURCE}")" == "${GW_SOURCE_SUM}" ]] || { echo "ERROR: ${GW_SOURCE} was not put back" >&2; status=1; }
    build || status=1
    [[ "$(sum "${BUILT}")" == "${BUILT_SUM}" ]] || { echo "ERROR: ${BUILT} differs from the clean build after the run" >&2; status=1; }
    [[ "$(sum "${GW_BUILT}")" == "${GW_BUILT_SUM}" ]] || { echo "ERROR: ${GW_BUILT} differs from the clean build after the run" >&2; status=1; }
    rm -rf "${T}"
    # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
    if [[ -z "${completed}" ]]; then echo "ERROR: the mutation check stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
    exit "${status}"
  }
  trap cleanup EXIT
fi
echo "== Godot installer mutation check (bash ${BASH_VERSION}) =="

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

LIMIT="${MUTATION_SMOKE_LIMIT:-900}"
run_smoke() { # run_smoke KIND [ENV=VALUE...]: sets out and mrc (142: stopped at the time limit)
  local kind="$1" smoke; shift
  mrc=0
  case "${kind}" in
    installer) smoke=(env "$@" bash scripts/smoke-godot-installer.sh) ;;
    doctor) smoke=(env "$@" bash scripts/smoke-doctor.sh) ;;
    admin) smoke=(env "$@" bash scripts/smoke-admin-api.sh) ;;
  esac
  out="$(perl -e 'alarm shift; exec @ARGV' "${LIMIT}" "${smoke[@]}" </dev/null 2>&1)" || mrc=$?
}
FINAL_LINE_installer="Godot installer smoke passed."
FINAL_LINE_doctor="doctor smoke passed"
FINAL_LINE_admin="Admin API smoke test passed."
based=" "
base() { # base KIND: the smoke passes whole on the real files, once per run, or the run is refused
  local kind="$1" final
  [[ "${based}" != *" ${kind} "* ]] || return 0
  run_smoke "${kind}"
  final="FINAL_LINE_${kind}"
  if [[ "${mrc}" != 0 || "${out}" != *"${!final}"* ]]; then
    printf '%s\n' "${out}" | tail -n 6 >&2
    echo "REFUSED: the ${kind} smoke does not pass whole on the real files (exit ${mrc}), so a killed mutant would prove nothing." >&2
    exit 1
  fi
  echo "base: the ${kind} smoke passes whole on the real files"
  based+="${kind} "
}

killed=0; total=0
# judge ID KIND TAG: a kill is a smoke that failed a check named "TAG..." and, for the installer smoke (which counts its
# failures), ran to its end. The doctor smoke stops at its first failed check, which must be the named one.
judge() {
  local id="$1" kind="$2" tag="$3"
  if [[ "${mrc}" == 0 ]]; then echo "SURVIVED: ${id}" >&2; exit 1; fi
  if [[ "${mrc}" == 142 ]]; then echo "NOT A KILL: ${id} ran past the smoke's time limit (${LIMIT} s)" >&2; exit 1; fi
  case "${kind}" in
    installer)
      if [[ "${out}" != *"check(s) failed."* ]]; then printf '%s\n' "${out}" | tail -n 5 >&2; echo "NOT A KILL: ${id} stopped the smoke before its end (exit ${mrc})" >&2; exit 1; fi
      grep -qF -- "FAIL: ${tag}" <<<"${out}" || { echo "WRONG KILL: ${id} should fail a check named '${tag}'; it failed: $(grep -m1 '^FAIL' <<<"${out}" || echo 'nothing named')" >&2; exit 1; } ;;
    doctor | admin)
      [[ "$(grep -m1 '^FAIL: ' <<<"${out}" || true)" == "FAIL: ${tag}"* ]] || { printf '%s\n' "${out}" | tail -n 4 >&2; echo "WRONG KILL: ${id} should stop at a check named '${tag}'; it stopped at: $(grep -m1 '^FAIL' <<<"${out}" || echo 'no named check (a crash?)')" >&2; exit 1; } ;;
  esac
  echo "killed: ${id}  by  $(grep -m1 -F -- "FAIL: ${tag}" <<<"${out}" | cut -c1-150)"
  killed=$((killed + 1))
}
selected() { [[ -z "${ONLY:-}" ]] || [[ "$1" =~ ^(${ONLY})$ ]]; }

installer_mutant() { # installer_mutant ID TAG OLD NEW [OLD NEW...]: a copy of install-stack.sh, run as INSTALLER
  local id="$1" tag="$2" file="${T}/install-stack-$1.sh"; shift 2
  selected "${id}" || return 0
  base installer
  total=$((total + 1))
  python3 "${T}/mutate.py" install-stack.sh "${file}" "$@"
  bash -n "${file}" || { echo "INVALID: ${id} does not parse" >&2; exit 1; }
  run_smoke installer INSTALLER="${file}"
  judge "${id}" installer "${tag}"
}
compose_mutant() { # compose_mutant ID TAG OLD NEW: a copy of compose.yml, given as GODOT_COMPOSE_FILE
  local id="$1" tag="$2" file="${T}/compose-$1.yml"; shift 2
  selected "${id}" || return 0
  base installer
  total=$((total + 1))
  python3 "${T}/mutate.py" deploy/docker/compose.yml "${file}" "$@"
  run_smoke installer GODOT_COMPOSE_FILE="${file}"
  judge "${id}" installer "${tag}"
}
doctor_mutant() { # doctor_mutant ID TAG OLD NEW: written into doctor.ts, core rebuilt, put back
  local id="$1" tag="$2"; shift 2
  selected "${id}" || return 0
  base doctor
  total=$((total + 1))
  python3 "${T}/mutate.py" "${T}/doctor.ts.orig" "${SOURCE}" "$@"
  build || { put_back; echo "INVALID: ${id} does not build" >&2; exit 1; }
  [[ "$(sum "${BUILT}")" != "${BUILT_SUM}" ]] || { put_back; echo "INVALID: ${id} didn't reach the built file" >&2; exit 1; }
  run_smoke doctor
  put_back
  build
  judge "${id}" doctor "${tag}"
}
gateway_mutant() { # gateway_mutant ID TAG OLD NEW: written into the gateway's index.ts, built, put back
  local id="$1" tag="$2"; shift 2
  selected "${id}" || return 0
  base admin
  total=$((total + 1))
  python3 "${T}/mutate.py" "${T}/gateway-index.ts.orig" "${GW_SOURCE}" "$@"
  build || { put_back; echo "INVALID: ${id} does not build" >&2; exit 1; }
  [[ "$(sum "${GW_BUILT}")" != "${GW_BUILT_SUM}" ]] || { put_back; echo "INVALID: ${id} didn't reach the built file" >&2; exit 1; }
  run_smoke admin
  put_back
  build
  judge "${id}" admin "${tag}"
}
if anchors_only; then
  anchors_pairs() { local file="$1" id="$2"; shift 3; while (( $# >= 2 )); do anchors_edit "${file}" "$1" "$2"; shift 2; done; anchors_mutant "${id}"; }
  installer_mutant() { selected "$1" || return 0; anchors_pairs install-stack.sh "$@"; }
  compose_mutant() { selected "$1" || return 0; anchors_pairs deploy/docker/compose.yml "$@"; }
  doctor_mutant() { selected "$1" || return 0; anchors_pairs "${SOURCE}" "$@"; }
  gateway_mutant() { selected "$1" || return 0; anchors_pairs "${GW_SOURCE}" "$@"; }
fi

# === install-stack.sh ==================================================================================================
installer_mutant GM1 "(GI7) a stored '4.8-stable'" '      [[ "${godot_version}" =~ ${GODOT_VERSION_RE} ]] || fail' '      true || fail'
installer_mutant GM2 "(GI7) a stored '04.8'" "GODOT_VERSION_RE='^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)(\\.(0|[1-9][0-9]*))?\$'" "GODOT_VERSION_RE='^[0-9]+\\.[0-9]+(\\.[0-9]+)?\$'"
installer_mutant GM3 "(GI1) .env holds MINDSTONE_GODOT_VERSION=4.8" '  if [[ -n "${godot_version}" ]]; then env_set "${ENV_FILE}" MINDSTONE_GODOT_VERSION' '  if false; then env_set "${ENV_FILE}" MINDSTONE_GODOT_VERSION'
installer_mutant GM4 "(GI2) a bare re-run keeps" '    godot_version="${godot_stored}"' '    godot_version=""'
installer_mutant GM5 "(GI2) and says it comes from .env" '      godot_line="Godot in the sandbox: ${godot_version} (MINDSTONE_GODOT_VERSION in ${ENV_FILE}, from an earlier run; --without-godot removes it)"' '      godot_line="Godot in the sandbox: ${godot_version}"'
installer_mutant GM6 "(GI5) --with-godot with --without-godot is refused" '  [[ "${with_godot}" == 0 || "${without_godot}" == 0 ]] || fail' '  true || fail'
installer_mutant GM7 "(GI6) --uninstall --with-godot is refused" '  if [[ "${uninstall}" == "1" && "${with_godot}${without_godot}" != "00" ]]; then' '  if false; then'
installer_mutant GM8 "(GI4) --without-godot removes the key" '  elif [[ "${without_godot}" != "1" ]]; then' '  elif true; then'
installer_mutant GM9 "(GI8) MINDSTONE_GODOT_VERSION exported in the shell never reaches Compose" ' | \
        MINDSTONE_GODOT_VERSION) unset+=' ') unset+='
installer_mutant GM10 "(GI9) a failed build with 4.8 stored" "%s%s\\n' \"\$*\" \"\${FAIL_NOTE}\"" "%s\\n' \"\$*\""
installer_mutant GM11 "(GI9) a failed build with the version from this run" '  elif [[ -n "${godot_version}" ]]; then
    FAIL_NOTE=' '  elif false; then
    FAIL_NOTE='
installer_mutant GM12 "(GI1) the log and the summary say Godot 4.8" $'  [[ -z "${godot_line}" ]] || printf \'  %s\\n\' "${godot_line}"' '  :'
installer_mutant GM13 "(GI6) --uninstall alone leaves" '    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID
    cat <<MSG' '    env_unset "${ENV_FILE}" MINDSTONE_PROJECT_ID
    env_unset "${ENV_FILE}" MINDSTONE_GODOT_VERSION
    cat <<MSG'
# --with-godot over a different stored version: "(was ...)" said, only for a different version, a non-version not printed.
installer_mutant GM15 "(GI11) a stored 4.7 and --with-godot" '        godot_line="Godot in the sandbox: ${godot_version} (was ${godot_stored}; --with-godot)"' '        godot_line="Godot in the sandbox: ${godot_version} (--with-godot)"'
installer_mutant GM16 "(GI11) a stored 4.8 and --with-godot" '    if [[ -n "${godot_stored}" && "${godot_stored}" != "${godot_version}" ]]; then' '    if [[ -n "${godot_stored}" ]]; then'
installer_mutant GM17 "(GI11) a stored value that isn't a version" '        godot_line="Godot in the sandbox: ${godot_version} (was a value that isn'"'"'t a version; --with-godot)"' '        godot_line="Godot in the sandbox: ${godot_version} (was ${godot_stored}; --with-godot)"'
# A .env line of the key in a form the installer doesn't read; the failed build's note over a stored non-version.
installer_mutant GM18 "(GI7) a .env line 'export MINDSTONE_GODOT_VERSION=4.8' refuses the run" '  if [[ -n "${godot_odd}" ]]; then' '  if false; then'
installer_mutant GM19 "(GI9) a failed build over a stored value that isn't a version" '  [[ "${godot_stored}" =~ ${GODOT_VERSION_RE} ]] || godot_stored_shown="a value that isn'"'"'t a version"' '  true || godot_stored_shown="a value that isn'"'"'t a version"'
# === compose.yml =======================================================================================================
compose_mutant GM14 "(GI10) the sandbox's build takes GODOT_VERSION" '      args:
        # Godot in the image (install-stack.sh --with-godot, #656): the version .env keeps, checked against
        # sandbox/godot-sha512.txt by the build. Empty: no Godot, the image as without it.
        GODOT_VERSION: ${MINDSTONE_GODOT_VERSION:-}
' ''
# === The doctor's sandbox.godot line ===================================================================================
doctor_mutant D6 "(DG1) the sandbox has Godot: its version" '    if (godot?.ok && godot.version !== null) {' '    if (godot?.ok && godot.version === "x") {'
doctor_mutant D7 "(DG2) the image has no Godot" '    if (exit === 127 && output.trim() === SANDBOX_GODOT_NONE) return { ok: true, version: null };' '    if (exit === -127) return { ok: true, version: null };'
# Couldn't be checked read as no Godot: exit 127 alone (D9), and the last fallback (D10).
doctor_mutant D9 "(DG11) exit 127 with bash's" '    if (exit === 127 && output.trim() === SANDBOX_GODOT_NONE) return { ok: true, version: null };' '    if (exit === 127) return { ok: true, version: null };'
doctor_mutant D10 "(DG9) another exit (2)" '    return { ok: false, error: exit === undefined ? `the sandbox'"'"'s answer ended before ${SANDBOX_GODOT_LABEL} did` : `${SANDBOX_GODOT_LABEL} exited ${exit} in the sandbox` };' '    return { ok: true, version: null };'
doctor_mutant D8 "(DG3) the sandbox refuses the command" '      check(checks, "warn", "sandbox.godot", `Whether the sandbox has Godot couldn'"'"'t be checked (${godot.error})`' '      check(checks, "info", "sandbox.godot", `No Godot in the sandbox image (install-stack.sh --with-godot adds it)`'
# === The gateway's GET /admin/doctor: Godot asked within the route's own bound =========================================
gateway_mutant GW1 "(GW1) a stalled sandbox" '    const sandboxGodotAsk = sandboxGodotDoctorResult(process.env, { timeoutMs: DOCTOR_GODOT_MS, commandSeconds: DOCTOR_GODOT_COMMAND_SECONDS });' '    const sandboxGodotAsk = sandboxGodotDoctorResult(process.env);'

if anchors_only; then anchors_finish godot-installer "exactly once"; fi
EXPECTED=25
if [[ "${total}" -eq 0 ]]; then echo "ERROR: no mutant ran (ONLY=${ONLY:-})" >&2; exit 1; fi
if [[ -z "${ONLY:-}" && "${total}" -ne "${EXPECTED}" ]]; then echo "ERROR: ${total} mutants ran, ${EXPECTED} expected" >&2; exit 1; fi
if [[ "${killed}" -lt "${total}" ]]; then echo "ERROR: ${killed} of ${total} mutants killed" >&2; exit 1; fi
echo "Godot installer mutation check passed: ${killed} of ${total} mutants killed by the check named for their case."
completed=1
