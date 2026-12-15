#!/usr/bin/env bash
# install-stack.sh and the approved project folder (#613, docs/operations/SANDBOX.md, Project folder), with docker,
# curl, git, uname, getent and the service managers stubbed, and stat wrapped so a folder can look owned by another
# account (the real stat answers everything else). Nothing starts a container; docker is never the real one.
#   (P1)  --project: .env holds the resolved folder, its owner's ids and whether it is case-insensitive;
#         compose.project.yml (and compose.project-caseless.yml on a case-insensitive folder) are in place
#   (P2)  nothing in the folder is created, changed or run (its tree, .git included, hashes the same)
#   (P3)  every docker compose call carries compose.yml, the override, then the project files, in that order, and
#         none of the new .env keys reaches Compose from the calling shell
#   (P4)  the summary names the folder, the ids and the engine
#   (P5)  a bare re-run keeps .env and the project files byte for byte
#   (P6)  every refusal, each naming its reason: fresh (the empty install folder stays empty) and on a re-run (.env
#         and the project files byte-equal)
#   (P7)  --no-project removes the files and keys; --uninstall does too, and never touches the folder
#   (P8)  the engine's class from docker info, per engine     (P9) the sandbox's ids per class
#   (P10) the compose files, read as text (docker compose config runs on a Docker host: smoke-project-folder-stack)
#   (P11) --with-godot: the version checked, stored as given, kept, removed by --without-godot
#   (P12) a stored folder that stopped being usable refuses the re-run, naming .env and --no-project
#   (P13) no shell variable sets the folder
# The folders it makes are under SMOKE_PROJECT_PARENT (default: your home folder), in a new folder whose name starts
# mindstone-project-smoke., removed at the end: the installer refuses /var, /tmp and hidden folders in a home, so a
# temporary folder can't stand in for a project. INSTALLER runs another copy of the installer (the mutation check
# does). Ports: base+90 and base+91. Exit 0: passed. Exit 2: SKIP, a port is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
REAL_HOME="${HOME}"
REAL_GIT="$(command -v git)"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-project-folder.XXXXXX")" && pwd -P)"
PARENT="$(cd -P "$(mktemp -d "${SMOKE_PROJECT_PARENT:-${REAL_HOME}}/mindstone-project-smoke.XXXXXX")" && pwd -P)"
completed=""
cleanup() {
  local status=$?
  chmod -R u+rwx "${PARENT}" "${TMP_DIR}" 2>/dev/null || true
  rm -rf "${TMP_DIR}" "${PARENT}"
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  if [[ -z "${completed}" && "${status}" -eq 0 ]]; then echo "ERROR: the smoke stopped before its end" >&2; status=1; fi
  exit "${status}"
}
trap cleanup EXIT
# SMOKE_SELFTEST_UNBOUND=1 (the harness self-test): stop here on an unbound variable, which must fail the run.
if [[ "${SMOKE_SELFTEST_UNBOUND:-}" == "1" ]]; then echo "${SMOKE_SELFTEST_NOT_SET}"; fi
cd "${ROOT}"

FAILED=0
check() {
  if eval "$2"; then echo "ok: $1"; return 0; fi
  echo "FAIL: $1"
  FAILED=$((FAILED + 1))
  if [[ -n "${SMOKE_DEBUG:-}" ]]; then printf '%s\n' "${out:-}" | tail -n 6; fi
}
in_use() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
BASE="${MINDSTONE_SMOKE_PORT_BASE:-45800}"
CPORT=$((BASE + 90)); GPORT=$((BASE + 91))
for port in "${CPORT}" "${GPORT}"; do
  if in_use "${port}"; then echo "SKIP: port ${port} is in use on this machine; nothing was checked." >&2; completed=1; exit 2; fi
done
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
# A folder's whole tree, .git included: names, kinds, modes, sizes and contents.
tree_hash() {
  (cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r f; do
    if [[ -L "${f}" ]]; then printf 'L %s %s\n' "${f}" "$(readlink "${f}")"
    elif [[ -d "${f}" ]]; then printf 'D %s %s\n' "${f}" "$(ls -ld "${f}" | cut -c1-10)"
    else printf 'F %s %s %s\n' "${f}" "$(ls -ld "${f}" | cut -c1-10)" "$(sha <"${f}")"; fi
  done) | sha
}
# The install folder's project files and .env, as one fingerprint.
files_hash() { local f; for f in .env compose.yml compose.project.yml compose.project-caseless.yml; do printf '%s %s\n' "${f}" "$( [[ -f "$1/${f}" ]] && sha <"$1/${f}" || echo none)"; done | sha; }
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "$1/.env"; }

# --- Stand-ins ---------------------------------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; ACCT="${TMP_DIR}/acct"; mkdir -p "${STUB}" "${ACCT}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
USERS_DB="${TMP_DIR}/users-db"; : >"${USERS_DB}"
ENGINES="${TMP_DIR}/engines"; mkdir -p "${ENGINES}"
FAKE_OWNERS="${TMP_DIR}/owners"; : >"${FAKE_OWNERS}"
ACCOUNTS="${TMP_DIR}/accounts"
export CALLS USERS_DB ENGINES FAKE_OWNERS ACCOUNTS
CON="${TMP_DIR}/console-checkout"
mkdir -p "${CON}/mindstone"
printf 'FROM scratch\n' >"${CON}/Dockerfile"
printf 'version: 1.2.8\n' >"${CON}/mindstone/librechat.yaml"
printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${CON}/mindstone/.env.example"

# Engines: what `docker info --format` answers (OSType|Kernel|Name|OperatingSystem|SecurityOptions|Labels), the
# endpoint `docker context inspect` answers, and the host's `uname -s -r -n`. Values as those engines print them;
# QA confirms them on a native Linux host, on colima, and on Docker Desktop.
engine() { # engine NAME INFO ENDPOINT HOST_S HOST_R HOST_N
  printf '%s\n' "$2" >"${ENGINES}/$1.info"; printf '%s\n' "$3" >"${ENGINES}/$1.endpoint"; printf '%s\n%s\n%s\n' "$4" "$5" "$6" >"${ENGINES}/$1.uname"
}
SEC_NATIVE='["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]'
engine native "linux|6.8.0-49-generic|gatebox|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic gatebox
engine desktop-mac 'linux|6.10.14-linuxkit|docker-desktop|Docker Desktop|["name=seccomp,profile=unconfined","name=cgroupns"]|["com.docker.desktop.address=unix:///Users/dev/Library/Containers/com.docker.docker/Data/docker-cli.sock"]' unix:///Users/dev/.docker/run/docker.sock Darwin 25.6.0 devmac
engine desktop-linux 'linux|6.10.14-linuxkit|docker-desktop|Docker Desktop|["name=seccomp,profile=unconfined","name=cgroupns"]|["com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock"]' unix:///home/dev/.docker/desktop/docker.sock Linux 6.8.0-49-generic devlaptop
engine colima-mac 'linux|6.8.0-50-generic|colima|Ubuntu 24.04.1 LTS|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.colima/default/docker.sock Darwin 25.6.0 devmac
# colima (or Lima) on a Linux host: a guest kernel and host name, nothing that says Docker Desktop.
engine colima-linux 'linux|6.8.0-50-generic|colima|Ubuntu 24.04.1 LTS|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///home/dev/.colima/default/docker.sock Linux 6.8.0-49-generic devlaptop
engine orbstack 'linux|6.12.10-orbstack-00297-gf8f6e015b993|orbstack|OrbStack|["name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.orbstack/run/docker.sock Darwin 25.6.0 devmac
engine rootless "linux|6.8.0-49-generic|gatebox|Ubuntu 24.04.1 LTS|[\"name=seccomp,profile=builtin\",\"name=rootless\",\"name=cgroupns\"]|[]" unix:///run/user/1500/docker.sock Linux 6.8.0-49-generic gatebox
engine userns "linux|6.8.0-49-generic|gatebox|Ubuntu 24.04.1 LTS|[\"name=apparmor\",\"name=seccomp,profile=builtin\",\"name=userns\"]|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic gatebox
engine remote-tcp "linux|6.8.0-49-generic|buildhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" tcp://10.0.0.5:2376 Linux 6.8.0-49-generic gatebox
engine remote-ssh "linux|6.8.0-49-generic|buildhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" ssh://dev@buildhost Linux 6.8.0-49-generic gatebox
engine windows 'windows|10.0 26100 (26100.1.amd64fre.ge_release.240331-1435)|docker-desktop|Docker Desktop|["name=seccomp,profile=unconfined"]|[]' npipe:////./pipe/docker_engine Darwin 25.6.0 devmac
engine unreadable UNREADABLE unix:///var/run/docker.sock Linux 6.8.0-49-generic gatebox
engine no-endpoint "linux|6.8.0-49-generic|gatebox|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" UNREADABLE Linux 6.8.0-49-generic gatebox
# A native-looking engine whose kernel or name isn't this host's: a VM that copies one of the two.
engine kernel-differs "linux|6.8.0-50-generic|gatebox|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic gatebox
engine name-differs "linux|6.8.0-49-generic|lima-default|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic gatebox
# Docker Desktop's own marks with the host's kernel and name: the marks alone make it a VM.
engine desktop-marks "linux|6.8.0-49-generic|gatebox|Docker Desktop|${SEC_NATIVE}|[\"com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock\"]" unix:///home/dev/.docker/desktop/docker.sock Linux 6.8.0-49-generic gatebox
engine desktop-label "linux|6.8.0-49-generic|gatebox|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[\"com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock\"]" unix:///home/dev/.docker/desktop/docker.sock Linux 6.8.0-49-generic gatebox

cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
e="${ENGINES}/${STUB_ENGINE:-desktop-mac}"
case "$1 $2" in
  "info --format") [[ "$(cat "${e}.info")" != UNREADABLE ]] || exit 1; cat "${e}.info"; exit 0 ;;
  "context inspect") [[ "$(cat "${e}.endpoint")" != UNREADABLE ]] || exit 1; cat "${e}.endpoint"; exit 0 ;;
esac
if [[ "$1" == compose ]]; then
  # What Compose would read from the calling shell: each new key, or "-" when it isn't set there.
  echo "docker $* | shell: PD=${MINDSTONE_PROJECT_DIR--} SU=${MINDSTONE_SANDBOX_UID--} SG=${MINDSTONE_SANDBOX_GID--} GV=${MINDSTONE_GODOT_VERSION--} CL=${MINDSTONE_PROJECT_CASELESS--} SS=${MINDSTONE_SANDBOX_SCRATCH_SIZE--}" >>"${CALLS}"
else
  echo "docker $*" >>"${CALLS}"
fi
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
case "$1" in --version) echo "git version 2.40.0"; exit 0 ;; check-ref-format) exit 0 ;; esac
exit 1
EOF
cat >"${STUB}/uname" <<'EOF'
#!/usr/bin/env bash
f="${ENGINES}/${STUB_ENGINE:-desktop-mac}.uname"
case "$1" in -s) sed -n 1p "${f}" ;; -r) sed -n 2p "${f}" ;; -n) sed -n 3p "${f}" ;; *) sed -n 1p "${f}" ;; esac
EOF
# stat: an owner from FAKE_OWNERS (path<TAB>uid<TAB>gid) for a path listed there; the real stat otherwise.
cat >"${STUB}/stat" <<'EOF'
#!/usr/bin/env bash
last="${*: -1}"
if [[ "$1 $2" == "-c %u %g" || "$1 $2" == "-f %u %g" ]]; then
  ids="$(awk -F'\t' -v p="${last}" '$1 == p { print $2 " " $3; exit }' "${FAKE_OWNERS}")"
  if [[ -n "${ids}" ]]; then echo "${ids}"; exit 0; fi
fi
for s in /usr/bin/stat /bin/stat; do [[ -x "${s}" ]] && exec "${s}" "$@"; done
exit 1
EOF
# getent: the account database, ACCOUNTS (uid<TAB>home). In its own folder: a leg runs without it.
cat >"${ACCT}/getent" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == passwd ]] || exit 2
line="$(awk -F'\t' -v u="$2" '$1 == u { print; exit }' "${ACCOUNTS}")"
[[ -n "${line}" ]] || exit 2
printf 'user%s:x:%s:%s::%s:/bin/bash\n' "$2" "$2" "$2" "$(cut -f2 <<<"${line}")"
EOF
for tool in launchctl systemctl loginctl; do printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB}/${tool}"; done
chmod +x "${STUB}"/* "${ACCT}/getent"

# --- The folders ------------------------------------------------------------------------------------------------------
export HOME="${PARENT}/home"; mkdir -p "${HOME}/.ssh/keys" "${HOME}/.config/game" "${HOME}/Library/game" "${HOME}/game"
REALHOME="${PARENT}/realhome"; mkdir -p "${REALHOME}"
ME="$(id -u)"; MYGID="$(id -g)"
printf '%s\t%s\n' "${ME}" "${REALHOME}" 1500 /home/uat-dev 999 /var/lib/svc 1000 /home/first 65534 /nonexistent >"${ACCOUNTS}"
unset XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF MINDSTONE_PROJECT DOCKER_HOST
unset MINDSTONE_PROJECT_DIR MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID MINDSTONE_GODOT_VERSION MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_SCRATCH_SIZE
P="${PARENT}/projects"; mkdir -p "${P}"
mkrepo() { mkdir -p "$1"; "${REAL_GIT}" -C "$1" -c init.defaultBranch=main init -q; printf 'extends Node\n' >"$1/main.gd"; "${REAL_GIT}" -C "$1" add main.gd; "${REAL_GIT}" -C "$1" -c user.name=t -c user.email=t@example.com commit -qm init; }
GAME="${P}/game"; mkrepo "${GAME}"
# How this machine's file system treats the folder: the installer probes the same way.
CASELESS=""; [[ -e "${GAME}/.GIT" && "${GAME}/.GIT" -ef "${GAME}/.git" ]] && CASELESS=1
owner() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"${FAKE_OWNERS}"; }

SHA=1111111111111111111111111111111111111111
# run DIR [ARGS...]: the installer on DIR, stubs first on PATH; sets out and rc.
run() {
  local dir="$1"; shift
  : >"${CALLS}"
  rc=0
  out="$(PATH="${STUB}:${ACCT}:${PATH}" bash "${INSTALLER}" --dir "${dir}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" "$@" </dev/null 2>&1)" || rc=$?
}
S="${PARENT}/stacks"; mkdir -p "${S}"

echo "== the stub is the docker this smoke runs =="
check "(P0) docker, uname and getent on the installer's PATH are this smoke's stand-ins" '[[ "$(PATH="${STUB}:${ACCT}:${PATH}" command -v docker)" == "${STUB}/docker" && "$(PATH="${STUB}:${ACCT}:${PATH}" command -v uname)" == "${STUB}/uname" && "$(PATH="${STUB}:${ACCT}:${PATH}" command -v getent)" == "${ACCT}/getent" ]]'

echo "== (P1) (P2) (P4) a fresh install with --project =="
A="${S}/a"
before_game="$(tree_hash "${GAME}")"
ln -s "${GAME}" "${P}/game-link"
run "${A}" --project "${P}/game-link"
check "(P1) the install goes ahead" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* ]]'
check "(P1) .env holds the resolved folder, not the link" '[[ "$(value "${A}" MINDSTONE_PROJECT_DIR)" == "${GAME}" ]]'
check "(P1) .env holds the folder owner's uid and gid" '[[ "$(value "${A}" MINDSTONE_SANDBOX_UID)" == "${ME}" && "$(value "${A}" MINDSTONE_SANDBOX_GID)" == "${MYGID}" ]]'
check "(P1) compose.project.yml is this checkout's" 'cmp -s "${A}/compose.project.yml" "${ROOT}/deploy/docker/compose.project.yml"'
if [[ -n "${CASELESS}" ]]; then
  check "(P1) a case-insensitive folder: MINDSTONE_PROJECT_CASELESS=1 and compose.project-caseless.yml" '[[ "$(value "${A}" MINDSTONE_PROJECT_CASELESS)" == 1 ]] && cmp -s "${A}/compose.project-caseless.yml" "${ROOT}/deploy/docker/compose.project-caseless.yml"'
else
  check "(P1) a case-sensitive folder: no caseless key and no compose.project-caseless.yml" '[[ -z "$(value "${A}" MINDSTONE_PROJECT_CASELESS)" && ! -e "${A}/compose.project-caseless.yml" ]]'
fi
check "(P2) nothing in the folder was created, changed or run" '[[ "$(tree_hash "${GAME}")" == "${before_game}" ]] && ! grep -q "${GAME}" <(grep "^git " "${CALLS}")'
check "(P4) the summary names the folder, the mount, .git read-only, the ids and the engine" '[[ "${out##*MindStone is running.}" == *"Project folder: ${GAME}, read-write at /workspace/project in the sandbox (.git read-only); the sandbox runs as ${ME}:${MYGID} (vm engine)"* ]]'

echo "== (P3) every compose call carries the file set, and no key from the shell =="
files_order() { grep "^docker compose --project-directory " "${CALLS}" | sed 's/ | shell:.*//' | while IFS= read -r line; do
  printf '%s\n' "$(grep -o -- "-f [^ ]*" <<<"${line}" | sed 's/^-f //' | xargs -n1 basename | tr '\n' ' ')"; done | sort -u; }
want_files="compose.yml compose.project.yml ${CASELESS:+compose.project-caseless.yml }"
check "(P3) every docker compose call has -f compose.yml then the project files (${want_files})" '[[ "$(files_order)" == "${want_files}" && "$(grep -c "^docker compose " "${CALLS}")" -ge 3 ]]'
# (Setup steps that need an earlier install to have worked don't stop the smoke when it didn't: its checks fail.)
printf 'services: {}\n' >"${A}/compose.override.yml" 2>/dev/null || true
MINDSTONE_PROJECT_DIR=/evil MINDSTONE_SANDBOX_UID=0 MINDSTONE_SANDBOX_GID=0 MINDSTONE_GODOT_VERSION=9.9 MINDSTONE_PROJECT_CASELESS=0 MINDSTONE_SANDBOX_SCRATCH_SIZE=64g run "${A}"
check "(P3) with compose.override.yml: compose.yml, the override, then the project files" '[[ "$(files_order)" == "compose.yml compose.override.yml compose.project.yml ${CASELESS:+compose.project-caseless.yml }" ]]'
check "(P3) the new keys exported in the shell never reach Compose (it reads them from .env)" '[[ "${rc}" == 0 ]] && grep -q "^docker compose --project-directory " "${CALLS}" && ! grep "^docker compose --project-directory " "${CALLS}" | grep -vq "shell: PD=- SU=- SG=- GV=- CL=- SS=-$"'
check "(P13) and the folder in the shell isn't taken for one: .env keeps the approved folder" '[[ "$(value "${A}" MINDSTONE_PROJECT_DIR)" == "${GAME}" && "$(value "${A}" MINDSTONE_SANDBOX_UID)" == "${ME}" && -z "$(value "${A}" MINDSTONE_GODOT_VERSION)" ]]'
rm -f "${A}/compose.override.yml"

echo "== (P5) a bare re-run keeps everything =="
run "${A}"
kept="$(files_hash "${A}")"
run "${A}"
check "(P5) a bare re-run keeps .env and the project files byte for byte" '[[ "${rc}" == 0 && "$(files_hash "${A}")" == "${kept}" ]]'
check "(P5) and says the folder again" '[[ "${out}" == *"Project folder: ${GAME}"* ]]'

echo "== (P13) no shell variable sets the folder =="
B13="${S}/p13"
MINDSTONE_PROJECT_DIR="${GAME}" run "${B13}"
check "(P13) MINDSTONE_PROJECT_DIR in the shell sets no folder" '[[ "${rc}" == 0 && -z "$(value "${B13}" MINDSTONE_PROJECT_DIR)" && ! -e "${B13}/compose.project.yml" ]]'

echo "== (P6) refusals, on a fresh install folder and on a re-run =="
# refused LABEL WANT ARGS...: fresh (an empty install folder stays empty) and on the install A (byte-equal). @INSTALL@
# in WANT and ARGS is the install folder of that run. REFUSED_RERUN_ONLY=1: only on A (a folder inside an install
# exists only in one).
refused() {
  local label="$1" want_t="$2" fresh="${S}/fresh-$1" want dir arg args=(); shift 2
  for dir in "${fresh}" "${A}"; do
    [[ "${dir}" == "${A}" || -z "${REFUSED_RERUN_ONLY:-}" ]] || continue
    want="${want_t//@INSTALL@/${dir}}"; args=()
    for arg in "$@"; do args+=("${arg//@INSTALL@/${dir}}"); done
    if [[ "${dir}" == "${fresh}" ]]; then
      rm -rf "${fresh}"; mkdir -p "${fresh}"
      run "${fresh}" "${args[@]}"
      check "(P6) ${label}: refused, naming it: ${want}" '[[ "${rc}" != 0 && "${out}" == *"Refusing "*"${want}"*"Nothing was changed."* ]]'
      check "(P6) ${label}: the fresh install folder is left empty, nothing built" '[[ -z "$(ls -A "${fresh}")" ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
    else
      local before; before="$(files_hash "${A}")"
      run "${A}" "${args[@]}"
      check "(P6) ${label}: on a re-run, refused naming it, .env and the project files byte-equal" '[[ "${rc}" != 0 && "${out}" == *"Refusing "*"${want}"*"Nothing was changed."* && "$(files_hash "${A}")" == "${before}" ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
    fi
  done
}
printf 'not a folder\n' >"${P}/a-file"
mkdir -p "${P}/locked"; chmod 000 "${P}/locked"
mkrepo "${P}/game#1"
refused missing "it doesn't exist" --project "${P}/missing"
refused file "it isn't a folder" --project "${P}/a-file"
if [[ "$(id -u)" != 0 ]]; then refused unreadable "it can't be read by" --project "${P}/locked"; fi
refused characters "the path may hold only letters, digits, spaces" --project "${P}/game#1"
refused root "it is the root folder" --project /
refused etc "it is a system folder ($(cd -P /etc && pwd -P)), or inside one" --project /etc
refused usr-bin "it is a system folder (/usr), or inside one" --project /usr/bin
refused var-tmp "a system folder" --project /var/tmp
refused home "it is a home folder (${HOME})" --project "${HOME}"
refused account-home "it is a home folder (${REALHOME})" --project "${REALHOME}"
refused contains-home "or contains one" --project "${PARENT}"
refused tilde-home "it is a home folder" --project "~"
refused ssh "it is inside a hidden folder of ${HOME}" --project "${HOME}/.ssh/keys"
refused config "it is inside a hidden folder of ${HOME}" --project "${HOME}/.config/game"
refused library "it is ${HOME}/Library, or inside it" --project "${HOME}/Library/game"
mkdir -p "${A}/updater" "${A}/data/workspaces"
refused install-folder "it is the install folder (@INSTALL@)" --project "@INSTALL@"
REFUSED_RERUN_ONLY=1 refused inside-install "it is inside the install folder (@INSTALL@)" --project "@INSTALL@/updater"
REFUSED_RERUN_ONLY=1 refused data-folder "it is inside the install folder (@INSTALL@)" --project "@INSTALL@/data"
REFUSED_RERUN_ONLY=1 refused workspaces-itself "it is inside the install folder (@INSTALL@)" --project "@INSTALL@/data/workspaces"
refused parent-of-install "it is the install folder (@INSTALL@), or contains it" --project "${S}"
mkrepo "${P}/rootowned"; owner "${P}/rootowned" 0 0
refused root-owned "it is owned by root (uid 0)" --project "${P}/rootowned"
mkrepo "${P}/rootgroup"; owner "${P}/rootgroup" 1500 0
refused root-group "its group is root's (gid 0)" --project "${P}/rootgroup"
mkrepo "${P}/orphan"; owner "${P}/orphan" 4242 4242
refused no-account "owned by uid 4242, which has no account here" --project "${P}/orphan"
mkrepo "${P}/svc"; owner "${P}/svc" 999 999
STUB_ENGINE=native refused below-uid-min "owned by uid 999, below UID_MIN (1000" --project "${P}/svc"
mkrepo "${P}/nobody"; owner "${P}/nobody" 65534 65534
STUB_ENGINE=native refused above-uid-max "owned by uid 65534, above UID_MAX (60000" --project "${P}/nobody"
mkdir -p "${P}/nogit"
refused no-git "it has no .git: run git init there first" --project "${P}/nogit"
mkdir -p "${P}/worktree"; printf 'gitdir: /elsewhere/.git/worktrees/w\n' >"${P}/worktree/.git"
refused git-file "its .git is a file (a worktree checkout or a submodule): use a full clone" --project "${P}/worktree"
mkdir -p "${P}/gitlink"; ln -s "${GAME}/.git" "${P}/gitlink/.git"
refused git-link "its .git is a symbolic link" --project "${P}/gitlink"
mkrepo "${P}/gitlocked"; chmod 000 "${P}/gitlocked/.git"
if [[ "$(id -u)" != 0 ]]; then refused git-unreadable "its .git can't be read" --project "${P}/gitlocked"; fi
chmod 755 "${P}/gitlocked/.git"
# The engines a project folder can't be used with.
STUB_ENGINE=rootless refused rootless "rootless Docker isn't supported with a project folder yet" --project "${GAME}"
STUB_ENGINE=userns refused userns "Docker remaps user ids (userns-remap)" --project "${GAME}"
STUB_ENGINE=remote-tcp refused remote-tcp "Docker runs on another machine (tcp://10.0.0.5:2376)" --project "${GAME}"
STUB_ENGINE=remote-ssh refused remote-ssh "Docker runs on another machine (ssh://dev@buildhost)" --project "${GAME}"
DOCKER_HOST=tcp://10.9.9.9:2375 refused docker-host "Docker runs on another machine (tcp://10.9.9.9:2375)" --project "${GAME}"
STUB_ENGINE=windows refused windows-containers "Docker is running windows containers" --project "${GAME}"
STUB_ENGINE=unreadable refused engine-unreadable "Docker's engine couldn't be described" --project "${GAME}"
STUB_ENGINE=no-endpoint refused endpoint-unreadable "Docker's endpoint couldn't be read" --project "${GAME}"
# The flags.
run "${S}/combo" --project "${GAME}" --no-project
check "(P6) --project with --no-project is refused, nothing made" '[[ "${rc}" != 0 && "${out}" == *"--project and --no-project can'"'"'t be combined."* && ! -e "${S}/combo" ]]'
run "${A}" --uninstall --project "${GAME}"
check "(P6) --uninstall with --project is refused, nothing stopped" '[[ "${rc}" != 0 && "${out}" == *"--uninstall can'"'"'t be combined"* ]] && ! grep -q "compose.* down" "${CALLS}"'
# The owner's own home, from the real account database (getent on Linux, dscl on macOS): no stand-in.
rc=0; out="$(PATH="${STUB}:${PATH}" HOME="${TMP_DIR}" bash "${INSTALLER}" --dir "${S}/realdb" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" --project "${REAL_HOME}" </dev/null 2>&1)" || rc=$?
check "(P6) your own home, read from this machine's account database, is refused" '[[ "${rc}" != 0 && "${out}" == *"it is a home folder ($(cd -P "${REAL_HOME}" && pwd -P))"* && ! -e "${S}/realdb" ]]'

echo "== (P6) allowed: the install folder's data/workspaces, and an owner who isn't you =="
# The default install folder is a hidden one in the home (~/.mindstone-stack): its data/workspaces/ is allowed.
D="${HOME}/.mindstone-stack"
run "${D}"
mkrepo "${D}/data/workspaces/game"
run "${D}" --project "${D}/data/workspaces/game"
check "(P6) a folder strictly inside the default install folder's data/workspaces/ is allowed" '[[ "${rc}" == 0 && "$(value "${D}" MINDSTONE_PROJECT_DIR)" == "${D}/data/workspaces/game" ]]'
mkrepo "${HOME}/.other/data/workspaces/game"
run "${S}/fresh-other" --project "${HOME}/.other/data/workspaces/game"
check "(P6) another install's data/workspaces/ in a hidden folder is still refused" '[[ "${rc}" != 0 && "${out}" == *"it is inside a hidden folder of ${HOME}"* ]]'
mkrepo "${P}/teammate"; owner "${P}/teammate" 1500 1500
run "${S}/teammate" --project "${P}/teammate"
check "(P9) a folder another account owns: the sandbox runs as that owner (1500:1500)" '[[ "${rc}" == 0 && "$(value "${S}/teammate" MINDSTONE_SANDBOX_UID)" == 1500 && "$(value "${S}/teammate" MINDSTONE_SANDBOX_GID)" == 1500 ]]'
mkrepo "${HOME}/game"
run "${S}/in-home" --project "${HOME}/game"
check "(P6) a folder in your home (not hidden) is allowed" '[[ "${rc}" == 0 && "$(value "${S}/in-home" MINDSTONE_PROJECT_DIR)" == "${HOME}/game" ]]'

echo "== (P8) (P9) the engine's class, and the sandbox's ids =="
mkrepo "${P}/native"; owner "${P}/native" 1500 1501
classify() { # classify ENGINE CLASS
  local dir="${S}/class-$1" class="$2"
  STUB_ENGINE="$1" run "${dir}" --project "${P}/native"
  check "(P8) $1: classified ${class}" '[[ "${rc}" == 0 && "${out}" == *"the sandbox runs as 1500:1501 (${class} engine)"* ]]'
  check "(P9) $1: the sandbox's ids are the folder owner's on every engine (1500:1501)" '[[ "$(value "${dir}" MINDSTONE_SANDBOX_UID)" == 1500 && "$(value "${dir}" MINDSTONE_SANDBOX_GID)" == 1501 ]]'
}
classify native native-linux
classify desktop-mac vm
classify desktop-linux vm
classify colima-mac vm
classify colima-linux vm
classify orbstack vm
classify kernel-differs vm
classify name-differs vm
classify desktop-marks vm
classify desktop-label vm
STUB_ENGINE=desktop-mac run "${S}/vm-floor" --project "${P}/svc"
check "(P9) on a VM-backed engine a low uid is allowed (no UID_MIN floor there)" '[[ "${rc}" == 0 && "$(value "${S}/vm-floor" MINDSTONE_SANDBOX_UID)" == 999 ]]'
mkrepo "${P}/first"; owner "${P}/first" 1000 1000
STUB_ENGINE=native run "${S}/at-min" --project "${P}/first"
check "(P9) on native Linux uid 1000 (UID_MIN) is allowed" '[[ "${rc}" == 0 && "$(value "${S}/at-min" MINDSTONE_SANDBOX_UID)" == 1000 ]]'

echo "== (P12) a stored folder that stopped being usable =="
mkrepo "${P}/moving"
M="${S}/moving"
run "${M}" --project "${P}/moving"
kept="$(files_hash "${M}")"
mv "${P}/moving/.git" "${P}/moving/.git-away" 2>/dev/null || true
run "${M}"
check "(P12) a re-run is refused, naming .env and --no-project" '[[ "${rc}" != 0 && "${out}" == *"Refusing MINDSTONE_PROJECT_DIR in ${M}/.env (from an earlier run; --no-project removes it): ${P}/moving"*"it has no .git"* && "$(files_hash "${M}")" == "${kept}" ]] && ! grep -qE "compose.* (build|up)" "${CALLS}"'
mv "${P}/moving/.git-away" "${P}/moving/.git" 2>/dev/null || true
mv "${P}/moving" "${P}/moved" 2>/dev/null || true
run "${M}"
check "(P12) a folder that was moved: refused, it doesn't exist" '[[ "${rc}" != 0 && "${out}" == *"${P}/moving"*"it doesn'"'"'t exist"* && "$(files_hash "${M}")" == "${kept}" ]]'

echo "== (P7) --no-project and --uninstall =="
run "${M}" --no-project
check "(P7) --no-project goes ahead even though the stored folder is gone" '[[ "${rc}" == 0 ]]'
check "(P7) --no-project removes compose.project.yml, the caseless file and the four keys" '[[ ! -e "${M}/compose.project.yml" && ! -e "${M}/compose.project-caseless.yml" && -z "$(value "${M}" MINDSTONE_PROJECT_DIR)$(value "${M}" MINDSTONE_SANDBOX_UID)$(value "${M}" MINDSTONE_SANDBOX_GID)$(value "${M}" MINDSTONE_PROJECT_CASELESS)" ]]'
check "(P7) and the compose calls no longer carry it" '! grep "^docker compose " "${CALLS}" | grep -q "compose.project"'
before_game="$(tree_hash "${GAME}")"
run "${A}" --uninstall
check "(P7) --uninstall stops the stack with the project's files, so the sandbox is found" '[[ "${rc}" == 0 ]] && grep "^docker compose " "${CALLS}" | grep -q "compose.project.yml.* down"'
check "(P7) --uninstall removes compose.project.yml and the four keys, and says a reinstall needs --project" '[[ ! -e "${A}/compose.project.yml" && ! -e "${A}/compose.project-caseless.yml" && -z "$(value "${A}" MINDSTONE_PROJECT_DIR)$(value "${A}" MINDSTONE_SANDBOX_UID)$(value "${A}" MINDSTONE_SANDBOX_GID)$(value "${A}" MINDSTONE_PROJECT_CASELESS)" && "${out}" == *"a reinstall"*"needs --project again"* ]]'
check "(P7) --uninstall never touches the folder" '[[ "$(tree_hash "${GAME}")" == "${before_game}" ]]'

echo "== (P11) --with-godot =="
G="${S}/godot"
for bad in 4.8-stable v4.8 4 4.8.1.2 "4.8 " 4.x "4.8;id" ""; do
  run "${S}/godot-bad" --with-godot "${bad}"
  check "(P11) --with-godot '${bad}' is refused before anything is made" '[[ "${rc}" != 0 && ! -e "${S}/godot-bad" ]]'
done
run "${G}" --with-godot 4.8
check "(P11) --with-godot 4.8 is stored exactly as given" '[[ "${rc}" == 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 && "${out}" == *"Godot in the sandbox: 4.8"* ]]'
run "${G}"
check "(P11) a bare re-run keeps it" '[[ "${rc}" == 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8 ]]'
run "${G}" --with-godot 4.8.1
check "(P11) another version replaces it" '[[ "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8.1 ]]'
run "${G}" --with-godot 4.8 --without-godot
check "(P11) --with-godot with --without-godot is refused" '[[ "${rc}" != 0 && "$(value "${G}" MINDSTONE_GODOT_VERSION)" == 4.8.1 ]]'
{ sed -i.bak 's/^MINDSTONE_GODOT_VERSION=.*/MINDSTONE_GODOT_VERSION=4.8;id/' "${G}/.env" && rm -f "${G}/.env.bak"; } 2>/dev/null || true
run "${G}"
check "(P11) a stored version that isn't one refuses the re-run, naming .env and --without-godot" '[[ "${rc}" != 0 && "${out}" == *"MINDSTONE_GODOT_VERSION in ${G}/.env (from an earlier run; --without-godot removes it)"* ]]'
run "${G}" --without-godot
check "(P11) --without-godot removes it" '[[ "${rc}" == 0 && -z "$(value "${G}" MINDSTONE_GODOT_VERSION)" && "${out}" != *"Godot in the sandbox"* ]]'

echo "== (P10) the compose files, read as text =="
CY="${ROOT}/deploy/docker/compose.yml"; PY_="${ROOT}/deploy/docker/compose.project.yml"; CL="${ROOT}/deploy/docker/compose.project-caseless.yml"
sandbox_block="$(awk '/^  sandbox:$/{on=1; next} on && /^  [a-z]/{exit} on' "${CY}")"
gateway_block="$(awk '/^  gateway:$/{on=1; next} on && /^  [a-z]/{exit} on' "${CY}")"
check "(P10) the sandbox runs as MINDSTONE_SANDBOX_UID:GID, 1000 by default" 'grep -qxF "    user: \"\${MINDSTONE_SANDBOX_UID:-1000}:\${MINDSTONE_SANDBOX_GID:-1000}\"" <<<"${sandbox_block}"'
check "(P10) it joins the gateway's group 1000" 'grep -qxF "    group_add: [\"1000\"]" <<<"${sandbox_block}"'
check "(P10) its /workspace tmpfs belongs to the same ids" 'grep -qF "/workspace:size=\${MINDSTONE_SANDBOX_WORKSPACE_SIZE:-1g},uid=\${MINDSTONE_SANDBOX_UID:-1000},gid=\${MINDSTONE_SANDBOX_GID:-1000}," <<<"${sandbox_block}"'
check "(P10) its limits are unchanged: read-only root, no capabilities, no new privileges, the sandbox network only" 'grep -qxF "    read_only: true" <<<"${sandbox_block}" && grep -qxF "    cap_drop: [ALL]" <<<"${sandbox_block}" && grep -qxF "      - no-new-privileges:true" <<<"${sandbox_block}" && grep -qxF "    networks: [sandbox]" <<<"${sandbox_block}"'
check "(P10) the build takes GODOT_VERSION from MINDSTONE_GODOT_VERSION, empty by default" 'grep -qxF "        GODOT_VERSION: \${MINDSTONE_GODOT_VERSION:-}" <<<"${sandbox_block}"'
check "(P10) the gateway is told the folder and the Godot version" 'grep -qxF "      MINDSTONE_PROJECT_DIR: \${MINDSTONE_PROJECT_DIR:-}" <<<"${gateway_block}" && grep -qxF "      MINDSTONE_GODOT_VERSION: \${MINDSTONE_GODOT_VERSION:-}" <<<"${gateway_block}"'
check "(P10) the overlay binds the folder in long syntax at /workspace/project, never creating it" '[[ "$(grep -cE "^ +- type: bind$" "${PY_}")" == 2 && "$(grep -cE "^ +create_host_path: false$" "${PY_}")" == 2 ]] && grep -qxF "        target: /workspace/project" "${PY_}" && grep -qF "source: \${MINDSTONE_PROJECT_DIR:?" "${PY_}"'
check "(P10) and its .git read-only over it" 'awk "/target: \\/workspace\\/project\\/.git\$/{t=1} t && /read_only: true/{print; exit}" "${PY_}" | grep -q read_only && grep -qF "source: \${MINDSTONE_PROJECT_DIR:?no project folder in .env}/.git" "${PY_}"'
check "(P10) the overlay adds /scratch and the exec server's two variables, nothing else" '[[ "$(grep -cE "^      - /scratch:" "${PY_}")" == 1 && "$(grep -cE "^    [a-z_]+:" "${PY_}")" == 3 ]] && grep -qxF "      SANDBOX_PROJECT_DIR: /workspace/project" "${PY_}" && grep -qxF "      SANDBOX_SCRATCH_DIR: /scratch" "${PY_}" && ! grep -qE "^  [a-z]" <(sed -n "/^services:/,\$p" "${PY_}" | tail -n +2 | grep -v "^  sandbox:")'
check "(P10) the caseless file binds the seven other spellings of .git, each read-only, never creating them" '[[ "$(grep -cE "^ +read_only: true$" "${CL}")" == 7 && "$(grep -cE "^ +create_host_path: false$" "${CL}")" == 7 && "$(grep -oE "target: /workspace/project/\.[gG][iI][tT]$" "${CL}" | sort -u | wc -l | tr -d " ")" == 7 ]] && ! grep -q "target: /workspace/project/.git$" "${CL}"'
check "(P10) no compose file mounts the Docker socket" '! grep -q "docker.sock" "${CY}" "${PY_}" "${CL}"'
check "(P10) sandbox/Dockerfile trusts /workspace/project for git and has a /scratch mount point" 'grep -qxF "RUN git config --system --add safe.directory /workspace/project" "${ROOT}/sandbox/Dockerfile" && grep -qE "mkdir -p .* /scratch( |$)" "${ROOT}/sandbox/Dockerfile"'

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
echo "Project folder smoke passed."
completed=1
