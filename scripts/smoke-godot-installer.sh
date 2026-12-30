#!/usr/bin/env bash
# install-stack.sh's --with-godot and --without-godot (#443, #449, #656; docs/operations/SANDBOX.md, Godot), with
# docker, curl, git and the service managers stubbed. Nothing starts a container; docker is never the real one. The
# image's own build (the download, the pinned SHA-512) is smoke-godot-install.sh's and, on a Docker host,
# smoke-sandbox-godot.sh's and smoke-godot-stack.sh's.
#   (GI0)  the docker, curl and git the installer runs are this smoke's stand-ins
#   (GI1)  --with-godot on a fresh install: .env holds the version this release pins (4.8), and the run says so
#   (GI2)  a bare re-run keeps it, saying it comes from .env and that --without-godot removes it
#   (GI3)  run as the host updater runs it (--dir, --ref and --console-ref only): kept
#   (GI4)  --without-godot removes it and says nothing of Godot; a bare re-run after it has none
#   (GI5)  --with-godot with --without-godot is refused, .env unchanged
#   (GI6)  --uninstall with either flag is refused, naming the choice that stays; --uninstall alone leaves the key
#   (GI7)  each stored value that isn't a version refuses the re-run before anything is changed, naming .env and
#          --without-godot; --without-godot then clears it, and --with-godot after that stores 4.8 again; a line of the
#          key in a form the installer doesn't read (export, indented, spaces around =, a colon) refuses the run, with or
#          without --without-godot, before anything is changed, naming the form
#   (GI8)  MINDSTONE_GODOT_VERSION exported in the shell never reaches Compose, and isn't taken for a choice
#   (GI9)  a failed build with a version stored: the error line names it, .env and --without-godot, and .env still holds
#          it; with the version from this run's --with-godot only: the line says .env keeps none and to run without
#          --with-godot, and .env has none; over a stored value that isn't a version: named as such, not printed; with no
#          Godot: no Godot note
#   (GI10) compose.yml's sandbox build takes GODOT_VERSION from MINDSTONE_GODOT_VERSION, empty by default, and nothing
#          else; the installed compose.yml is the checkout's
#   (GI11) --with-godot over a different stored version (4.7) stores 4.8 and says "(was 4.7)" in the log and the summary;
#          over the same version, or none, it says no "(was"; over a stored value that isn't a version, it names it as
#          such without printing it
# INSTALLER runs another copy of the installer, GODOT_COMPOSE_FILE another compose.yml for GI10 (the mutation check
# does). Ports: base+174 and base+175. Exit 0: passed. Exit 2: SKIP, a port is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
COMPOSE_FILE_UT="${GODOT_COMPOSE_FILE:-${ROOT}/deploy/docker/compose.yml}"
REAL_GIT="$(command -v git)"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-godot-installer.XXXXXX")" && pwd -P)"
completed=""
cleanup() {
  local status=$?
  chmod -R u+rwx "${TMP_DIR}" 2>/dev/null || true
  rm -rf "${TMP_DIR}"
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
  exit "${status}"
}
trap cleanup EXIT
# SMOKE_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if [[ "${SMOKE_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${SMOKE_SELFTEST_NOT_SET}"; fi
cd "${ROOT}"
echo "== Godot installer smoke test (bash ${BASH_VERSION}) =="

FAILED=0
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1"
  FAILED=$((FAILED + 1))
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then printf '%s\n' "${out:-}" | tail -n 6; fi
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
CPORT=$((BASE + 174)); GPORT=$((BASE + 175))
for port in "${CPORT}" "${GPORT}"; do
  if in_use "${port}"; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; completed=1; exit 2; fi
done
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "$1/.env"; }
keys() { grep -c "^$2=" "$1/.env" 2>/dev/null || true; }
# setv DIR VALUE: .env's MINDSTONE_GODOT_VERSION line set to VALUE (any other line of the key removed), mode 600.
setv() { { grep -v '^MINDSTONE_GODOT_VERSION=' "$1/.env"; printf 'MINDSTONE_GODOT_VERSION=%s\n' "$2"; } >"$1/.env.new" && mv "$1/.env.new" "$1/.env" && chmod 600 "$1/.env"; }

# --- Stand-ins ---------------------------------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; mkdir -p "${STUB}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
USERS_DB="${TMP_DIR}/users-db"; : >"${USERS_DB}"
export CALLS USERS_DB REAL_GIT
CON="${TMP_DIR}/console-checkout"
mkdir -p "${CON}/mindstone"
printf 'FROM scratch\n' >"${CON}/Dockerfile"
printf 'version: 1.2.8\n' >"${CON}/mindstone/librechat.yaml"
printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${CON}/mindstone/.env.example"

cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "info --format") echo 'linux|6.8.0-49-generic|linuxhost|Ubuntu 24.04.1 LTS|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]'; exit 0 ;;
  "context inspect") echo unix:///var/run/docker.sock; exit 0 ;;
esac
if [[ "$1" == compose ]]; then
  # What Compose would read from the calling shell: Godot's key, or "-" when it isn't set there.
  echo "docker $* | shell: GV=${MINDSTONE_GODOT_VERSION--}" >>"${CALLS}"
else
  echo "docker $*" >>"${CALLS}"
fi
# docker compose build: what the install's .env holds for Godot as the build reads it (compose.yml passes it on).
if [[ "$1" == compose && "${!#}" == build ]]; then
  a=("$@"); dir=""
  for ((i = 0; i < ${#a[@]} - 1; i++)); do [[ "${a[i]}" != --project-directory ]] || dir="${a[i + 1]}"; done
  echo "build: .env GV=$(awk -F= '$1 == "MINDSTONE_GODOT_VERSION" { sub(/^[^=]*=/, ""); print }' "${dir}/.env" 2>/dev/null)" >>"${CALLS}"
fi
# STUB_BUILD_FAILS=1: docker compose build fails, as a sandbox build whose Godot download or checksum failed would.
if [[ "$1" == compose && "${!#}" == build && -n "${STUB_BUILD_FAILS:-}" ]]; then echo "failed to solve: process \"/bin/sh -c bash /opt/mindstone-sandbox/godot/install-godot.sh\" did not complete successfully: exit code: 1" >&2; exit 1; fi
arg() { printf '%s' "$*" | sed -n "s/.*$1: '\([^']*\)'.*/\1/p"; }
case "$*" in
  info*) exit 0 ;;
  "compose version --short") echo 2.33.1 ;;
  "volume inspect "*) exit 1 ;;
  ps\ *) : ;;
  *" run --rm --no-deps -T --entrypoint node console -") echo NO_SIGNER ;;
  *" run --rm --no-deps -T --entrypoint node gateway -") echo HAS_VERIFIER ;;
  *mongosh*"findOne({ email:"*) echo "OK:$(awk -v e="$(arg email "$*")" '$1 == e { print $3 }' "${USERS_DB}" | grep . || echo none)" ;;
  *mongosh*"countDocuments({})"*) echo "OK:$(wc -l <"${USERS_DB}" | tr -d ' ')" ;;
  *mongosh*"countDocuments({ username:"*) echo "OK:0" ;;
  *" exec -T console npm run --silent create-user -- "*)
    IFS= read -r _password
    args="$*"; set -- ${args##*create-user -- }
    echo "$1 $3 ADMIN" >>"${USERS_DB}"; echo "User created successfully!" ;;
esac
exit 0
EOF
cat >"${STUB}/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"${CALLS}"
case " $* " in *" http://127.0.0.1:"*) exit 0 ;; esac
exit 22
EOF
cat >"${STUB}/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >>"${CALLS}"
a=("$@"); while [[ "${a[0]:-}" == -c && ${#a[@]} -ge 2 ]]; do a=("${a[@]:2}"); done
case " ${a[*]} " in *" config --file "* | *" config --system "* | " --exec-path ") exec "${REAL_GIT}" "$@" ;; esac
case "${a[0]:-}" in --version) echo "git version 2.50.0"; exit 0 ;; check-ref-format) exit 0 ;; esac
exit 1
EOF
for tool in launchctl systemctl loginctl; do printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/${tool}"; done
chmod +x "${STUB}"/*

export HOME="${TMP_DIR}/home"; mkdir -p "${HOME}"
unset XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF MINDSTONE_PROJECT DOCKER_HOST
unset MINDSTONE_PROJECT_DIR MINDSTONE_GODOT_VERSION
SHA=1111111111111111111111111111111111111111
# run DIR [ARGS...]: the installer on DIR, stubs first on PATH; sets out and rc.
run() {
  local dir="$1"; shift
  : >"${CALLS}"
  rc=0
  out="$(PATH="${STUB}:${PATH}" bash "${INSTALLER}" --dir "${dir}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" "$@" </dev/null 2>&1)" || rc=$?
}
S="${TMP_DIR}/stacks"; mkdir -p "${S}"
GODOT_LINE="Godot in the sandbox: 4.8 (--with-godot)"
STORED_LINE() { printf 'Godot in the sandbox: 4.8 (MINDSTONE_GODOT_VERSION in %s/.env, from an earlier run; --without-godot removes it)' "$1"; }

echo "== (GI0) the stubs are what the installer runs =="
check "(GI0) docker, curl and git on the installer's PATH are this smoke's stand-ins" '[[ "$(PATH="${STUB}:${PATH}" command -v docker)" == "${STUB}/docker" && "$(PATH="${STUB}:${PATH}" command -v curl)" == "${STUB}/curl" && "$(PATH="${STUB}:${PATH}" command -v git)" == "${STUB}/git" ]]'

echo "== (GI1) --with-godot on a fresh install =="
G="${S}/g"
run "${G}" --with-godot
check "(GI1) the install goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
check "(GI1) .env holds MINDSTONE_GODOT_VERSION=4.8, once" '[[ "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 && "$(keys "${G}" MINDSTONE_GODOT_VERSION)" == 1 ]]'
check "(GI1) the log and the summary say Godot 4.8, from --with-godot" '[[ "${out}" == *"[MindStone]"*"${GODOT_LINE}"* && "${out##*MindStone is running.}" == *"  ${GODOT_LINE}"* ]]'
check "(GI1) the build ran with .env holding it (compose.yml reads it from there)" '[[ "$(grep -c "^build: .env GV=" "${CALLS}")" == 1 ]] && grep -qx "build: .env GV=4.8" "${CALLS}"'

echo "== (GI2) a bare re-run keeps it, and says where it comes from =="
run "${G}"
check "(GI2) a bare re-run keeps MINDSTONE_GODOT_VERSION=4.8" '[[ "${rc}" == 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 && "$(keys "${G}" MINDSTONE_GODOT_VERSION)" == 1 ]]'
check "(GI2) and says it comes from .env, an earlier run, and that --without-godot removes it" '[[ "${out}" == *"$(STORED_LINE "${G}")"* && "${out##*MindStone is running.}" == *"$(STORED_LINE "${G}")"* ]]'

echo "== (GI3) run as the host updater runs it =="
# The host updater runs the installer with --dir, --ref and --console-ref only (deploy/updater/mindstone-updater.sh).
: >"${CALLS}"; rc=0
out="$(PATH="${STUB}:${PATH}" MINDSTONE_UPDATER_RUNNING=1 bash "${INSTALLER}" --dir "${G}" --ref "${SHA}" --console-ref main </dev/null 2>&1)" || rc=$?
check "(GI3) run as the host updater runs it, the installer keeps Godot's version" '[[ "${rc}" == 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"$(STORED_LINE "${G}")"* ]]'

echo "== (GI8) the key in the shell never reaches Compose =="
MINDSTONE_GODOT_VERSION=9.9 run "${G}"
# Every docker compose run on the install (its --project-directory): `docker compose version` reads no compose file.
check "(GI8) MINDSTONE_GODOT_VERSION exported in the shell never reaches Compose (it reads .env)" '[[ "${rc}" == 0 ]] && grep -q "^docker compose --project-directory " "${CALLS}" && ! grep "^docker compose --project-directory " "${CALLS}" | grep -vq "shell: GV=-$"'
check "(GI8) and isn't taken for a choice: .env keeps 4.8" '[[ "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 ]]'
N8="${S}/n8"
MINDSTONE_GODOT_VERSION=4.8 run "${N8}"
check "(GI8) on an install without Godot, the shell's key adds none" '[[ "${rc}" == 0 && "$(keys "${N8}" MINDSTONE_GODOT_VERSION)" == 0 && "${out}" != *"Godot in the sandbox"* ]]'

echo "== (GI5) --with-godot with --without-godot =="
before="$(sha <"${G}/.env")"
run "${G}" --with-godot --without-godot
check "(GI5) --with-godot with --without-godot is refused, .env unchanged" '[[ "${rc}" != 0 && "${out}" == *"--with-godot and --without-godot can'"'"'t be combined."* && "$(sha <"${G}/.env")" == "${before}" ]]'

echo "== (GI6) --uninstall and the Godot choice =="
for flag in --with-godot --without-godot; do
  run "${G}" --uninstall "${flag}"
  check "(GI6) --uninstall ${flag} is refused, saying the choice stays in .env" '[[ "${rc}" != 0 && "${out}" == *"--uninstall can'"'"'t be combined with --with-godot or --without-godot (the Godot choice stays in .env for a reinstall)."* && "$(sha <"${G}/.env")" == "${before}" ]]'
done
run "${G}" --uninstall
check "(GI6) --uninstall alone leaves MINDSTONE_GODOT_VERSION=4.8 in .env" '[[ "${rc}" == 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 ]]'
run "${G}"
check "(GI6) and a reinstall in the same folder builds with it again" '[[ "${rc}" == 0 && "${out}" == *"$(STORED_LINE "${G}")"* ]]'

echo "== (GI4) --without-godot =="
run "${G}" --without-godot
check "(GI4) --without-godot removes the key and says nothing of Godot" '[[ "${rc}" == 0 && "$(keys "${G}" MINDSTONE_GODOT_VERSION)" == 0 && "${out}" != *"Godot in the sandbox"* ]]'
check "(GI4) and the build ran with no version in .env" 'grep -qx "build: .env GV=" "${CALLS}"'
run "${G}"
check "(GI4) a bare re-run after it has no Godot" '[[ "${rc}" == 0 && "$(keys "${G}" MINDSTONE_GODOT_VERSION)" == 0 && "${out}" != *"Godot in the sandbox"* ]]'

echo "== (GI7) a stored value that isn't a version =="
for bad in 4.8-stable v4.8 4 4.8.1.2 "4.8 " 4.x "4.8;id" 04.8 4.08; do
  { grep -v '^MINDSTONE_GODOT_VERSION=' "${G}/.env"; printf 'MINDSTONE_GODOT_VERSION=%s\n' "${bad}"; } >"${G}/.env.new" && mv "${G}/.env.new" "${G}/.env" && chmod 600 "${G}/.env"
  before="$(sha <"${G}/.env")"
  run "${G}"
  check "(GI7) a stored '${bad}' refuses the re-run before anything is changed, naming .env and --without-godot" '[[ "${rc}" != 0 && "${out}" == *"MINDSTONE_GODOT_VERSION in ${G}/.env (from an earlier run; --without-godot removes it) isn'"'"'t a Godot version, as 4.8 or 4.8.1. Nothing was changed."* && "$(sha <"${G}/.env")" == "${before}" ]] && ! grep -qE "^docker compose .* (build|up -d)" "${CALLS}"'
done
run "${G}" --without-godot
check "(GI7) --without-godot clears a stored value that isn't one" '[[ "${rc}" == 0 && "$(keys "${G}" MINDSTONE_GODOT_VERSION)" == 0 ]]'
run "${G}" --with-godot
check "(GI7) and --with-godot then stores 4.8 again" '[[ "${rc}" == 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"${GODOT_LINE}"* ]]'
# A line of the key in a form the installer doesn't read but Compose does: refused before anything is changed, naming the
# form, with or without --without-godot (whose env_unset removes only the form the installer writes).
for form in "export MINDSTONE_GODOT_VERSION=4.8|an export line (export MINDSTONE_GODOT_VERSION=...)" "  MINDSTONE_GODOT_VERSION=4.8|an indented line (spaces before MINDSTONE_GODOT_VERSION)" "MINDSTONE_GODOT_VERSION = 4.8|spaces around = (MINDSTONE_GODOT_VERSION = ...)" "MINDSTONE_GODOT_VERSION: 4.8|a colon in place of = (MINDSTONE_GODOT_VERSION: ...)"; do
  odd="${form%%|*}"; named="${form#*|}"
  printf '%s\n' "${odd}" >>"${G}/.env"
  before="$(sha <"${G}/.env")"
  for flag in "" --without-godot; do
    run "${G}" ${flag:+"${flag}"}
    check "(GI7) a .env line '${odd}' refuses the run${flag:+ with ${flag}} before anything is changed, naming the form" '[[ "${rc}" != 0 && "${out}" == *"MINDSTONE_GODOT_VERSION in ${G}/.env is written as ${named}, a form this installer doesn'"'"'t read but Docker Compose does. Write it as MINDSTONE_GODOT_VERSION=<version> at the start of its line, or delete that line. Nothing was changed."* && "$(sha <"${G}/.env")" == "${before}" ]] && ! grep -qE "^docker compose .* (build|up -d)" "${CALLS}"'
  done
  grep -vxF -- "${odd}" "${G}/.env" >"${G}/.env.new" && mv "${G}/.env.new" "${G}/.env" && chmod 600 "${G}/.env"
done

echo "== (GI9) a failed build with Godot =="
STUB_BUILD_FAILS=1 run "${G}"
check "(GI9) a failed build with 4.8 stored names it, .env and --without-godot" '[[ "${rc}" != 0 && "${out}" == *"docker compose build failed (see above). Run this again. The sandbox image was being built with Godot 4.8; .env keeps Godot 4.8 from an earlier run (MINDSTONE_GODOT_VERSION in ${G}/.env). If Godot'"'"'s download or its checksum failed, run the installer again with --without-godot to build without Godot."* ]]'
check "(GI9) and .env still holds it" '[[ "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 ]]'
F9="${S}/f9"
run "${F9}"
STUB_BUILD_FAILS=1 run "${F9}" --with-godot
check "(GI9) a failed build with the version from this run's --with-godot only: .env keeps none, run again without --with-godot" '[[ "${rc}" != 0 && "${out}" == *"Run this again. The sandbox image was being built with Godot 4.8 (--with-godot); .env keeps no Godot choice from this run. If Godot'"'"'s download or its checksum failed, run the installer again without --with-godot."* && "$(keys "${F9}" MINDSTONE_GODOT_VERSION)" == 0 ]]'
setv "${F9}" "4.8;id"
STUB_BUILD_FAILS=1 run "${F9}" --with-godot
check "(GI9) a failed build over a stored value that isn't a version names it as such, not printed" '[[ "${rc}" != 0 && "${out}" == *"The sandbox image was being built with Godot 4.8; .env keeps a value that isn'"'"'t a version from an earlier run (MINDSTONE_GODOT_VERSION in ${F9}/.env)."* && "${out}" != *"4.8;id"* ]]'
grep -v '^MINDSTONE_GODOT_VERSION=' "${F9}/.env" >"${F9}/.env.new" && mv "${F9}/.env.new" "${F9}/.env" && chmod 600 "${F9}/.env"
STUB_BUILD_FAILS=1 run "${F9}"
check "(GI9) a failed build with no Godot has no Godot note" '[[ "${rc}" != 0 && "${out}" == *"docker compose build failed (see above). Run this again."* && "${out}" != *"built with Godot"* ]]'

echo "== (GI11) --with-godot over another stored version moves it, and says so =="
W="${S}/w11"
run "${W}"
setv "${W}" 4.7
run "${W}" --with-godot
check "(GI11) a stored 4.7 and --with-godot: 4.8 is stored, and the log and the summary say (was 4.7)" '[[ "${rc}" == 0 && "$(value "${W}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out%%MindStone is running.*}" == *"[MindStone]"*"Godot in the sandbox: 4.8 (was 4.7; --with-godot)"* && "${out##*MindStone is running.}" == *"  Godot in the sandbox: 4.8 (was 4.7; --with-godot)"* ]]'
run "${W}" --with-godot
check "(GI11) a stored 4.8 and --with-godot: no (was ...)" '[[ "${rc}" == 0 && "$(value "${W}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"${GODOT_LINE}"* && "${out}" != *"(was "* ]]'
run "${W}" --without-godot
run "${W}" --with-godot
check "(GI11) none stored and --with-godot: no (was ...)" '[[ "${rc}" == 0 && "$(value "${W}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"${GODOT_LINE}"* && "${out}" != *"(was "* ]]'
setv "${W}" "4.8;id"
run "${W}" --with-godot
check "(GI11) a stored value that isn't a version and --with-godot: 4.8 is stored, and the value is named as such, not printed" '[[ "${rc}" == 0 && "$(value "${W}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"Godot in the sandbox: 4.8 (was a value that isn'"'"'t a version; --with-godot)"* && "${out}" != *"4.8;id"* ]]'

echo "== (GI10) compose.yml passes the version to the sandbox's build =="
sandbox_block="$(awk '/^  sandbox:$/{on=1; next} on && /^  [a-z]/{exit} on' "${COMPOSE_FILE_UT}")"
build_args="$(awk '/^      args:$/{on=1; next} on && !/^        /{exit} on && /^        [A-Za-z_]+:/' <<<"${sandbox_block}")"
check "(GI10) the sandbox's build takes GODOT_VERSION from MINDSTONE_GODOT_VERSION, empty by default, and no other argument" '[[ "${build_args}" == "        GODOT_VERSION: \${MINDSTONE_GODOT_VERSION:-}" ]]'
check "(GI10) only the sandbox's build takes it" '[[ "$(grep -c "GODOT_VERSION: \${MINDSTONE_GODOT_VERSION:-}" "${COMPOSE_FILE_UT}")" == 1 ]]'
if [[ -z "${GODOT_COMPOSE_FILE:-}" ]]; then
  check "(GI10) the installed compose.yml is the checkout's" 'cmp -s "${G}/compose.yml" "${ROOT}/deploy/docker/compose.yml"'
fi

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
echo "Godot installer smoke passed."
completed=1
