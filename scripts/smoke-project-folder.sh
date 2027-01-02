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
#   (P6h) hook managers in .git/hooks: accepted, each named with the file whose commands it runs
#   (P7)  --no-project removes the files and keys; --uninstall does too, and never touches the folder
#   (P8)  the engine's class from docker info, per engine     (P9) the sandbox's ids per class
#   (P10) the compose files, read as text (docker compose config runs on a Docker host: smoke-project-folder-stack)
#   (P12) a stored folder that stopped being usable refuses the re-run, naming .env and --no-project
#   (P14) a git that ignores GIT_NO_LAZY_FETCH (from its version): a warning when a checkout is described, never a refusal
#   (P15) docker compose build runs no git: buildx's git info and labels off (a stand-in docker that runs git as buildx
#         does unless both are 0; the real buildx is a Docker host's check)
#   (P13) no shell variable sets the folder
#   (P17) a git whose --version fails: the install goes on with no lazy-fetch warning, and an unreadable configuration
#         is refused for itself, not stopped without a reason
#   (P16) a run stopped after the stack's files are fetched and before the build (here: the images can't be read) puts
#         back .env and the project files byte for byte, the project keys and compose.project.yml included
# SMOKE_REAL_HFS and SMOKE_REAL_EXFAT name git repos on real HFS+ and exFAT volumes, refused by real detection.
# The folders it makes are under SMOKE_PROJECT_PARENT (default: your home folder), in a new folder whose name starts
# mindstone-project-smoke., removed at the end: the installer refuses /var, /tmp and hidden folders in a home, so a
# temporary folder can't stand in for a project. The leg that reads your own home from the account database runs the
# installer with HOME set to a new folder under /var/tmp, outside your home wherever TMPDIR is (and again with TMPDIR
# inside your home), removed at the end. INSTALLER runs another copy of the installer (the mutation check
# does). Ports: base+90 and base+91. Exit 0: passed. Exit 2: SKIP, a port is in use. Anything else: a check failed.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${INSTALLER:-${ROOT}/install-stack.sh}"
REAL_HOME="${HOME}"
REAL_GIT="$(command -v git)"
# PATH's absolute entries only: a relative entry (".", or "~/x" written without its home) is a folder in each project,
# where a program a leg's setting names would be looked for; one leg puts a relative entry back on purpose.
PATH="$(printf '%s' "${PATH}" | tr ':' '\n' | grep '^/' | paste -sd: -)"
TMP_DIR="$(cd -P "$(mktemp -d "${TMPDIR:-/tmp}/mindstone-project-folder.XXXXXX")" && pwd -P)"
PARENT="$(cd -P "$(mktemp -d "${SMOKE_PROJECT_PARENT:-${REAL_HOME}}/mindstone-project-smoke.XXXXXX")" && pwd -P)"
# The account-database leg's stand-in homes, and the TMPDIR inside your home its second row uses (made by that leg).
STANDINS=(); IN_HOME_TMP=""
completed=""
cleanup() {
  local status=$?
  chmod -R u+rwx "${PARENT}" "${TMP_DIR}" 2>/dev/null || true
  rm -rf "${TMP_DIR}" "${PARENT}" ${IN_HOME_TMP:+"${IN_HOME_TMP}"} ${STANDINS[@]+"${STANDINS[@]}"}
  # bash 3.2 reports an unbound variable to an EXIT trap as status 0: only reaching the end counts.
  # Said whatever the status: bash 3.2 reports it as 0, newer bash as 1.
  if [[ -z "${completed}" ]]; then echo "ERROR: the smoke stopped before its end" >&2; [[ "${status}" -ne 0 ]] || status=1; fi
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
# The install folder's project files alone, without .env.
project_files_hash() { local f; for f in compose.yml compose.project.yml compose.project-caseless.yml; do printf '%s %s\n' "${f}" "$( [[ -f "$1/${f}" ]] && sha <"$1/${f}" || echo none)"; done | sha; }
value() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print }' "$1/.env"; }

# --- Stand-ins ---------------------------------------------------------------------------------------------------------
STUB="${TMP_DIR}/bin"; ACCT="${TMP_DIR}/acct"; mkdir -p "${STUB}" "${ACCT}"
CALLS="${TMP_DIR}/calls"; : >"${CALLS}"
USERS_DB="${TMP_DIR}/users-db"; : >"${USERS_DB}"
ENGINES="${TMP_DIR}/engines"; mkdir -p "${ENGINES}"
FAKE_OWNERS="${TMP_DIR}/owners"; : >"${FAKE_OWNERS}"
FAKE_FS="${TMP_DIR}/file-systems"; : >"${FAKE_FS}"
FAKE_ATTRS="${TMP_DIR}/attributes"; : >"${FAKE_ATTRS}"
ACCOUNTS="${TMP_DIR}/accounts"
export CALLS USERS_DB ENGINES FAKE_OWNERS ACCOUNTS FAKE_FS FAKE_ATTRS REAL_GIT
CON="${TMP_DIR}/console-checkout"
mkdir -p "${CON}/mindstone"
printf 'FROM scratch\n' >"${CON}/Dockerfile"
printf 'version: 1.2.8\n' >"${CON}/mindstone/librechat.yaml"
printf 'APP_TITLE=MindStone Console\nCREDS_KEY=\nCREDS_IV=\nJWT_SECRET=\nJWT_REFRESH_SECRET=\nMINDSTONE_GATEWAY_URL=http://host.docker.internal:19789/v1\nMINDSTONE_GATEWAY_TOKEN=\nMINDSTONE_ADMIN_TOKEN=\nALLOW_REGISTRATION=false\n' >"${CON}/mindstone/.env.example"

# Engines: what `docker info --format` answers (OSType|Kernel|Name|OperatingSystem|SecurityOptions|Labels), the
# endpoint `docker context inspect` answers, and the host's `uname -s -r -n`. Values as those engines print them;
# To be confirmed against real output on a native Linux host, on colima, and on Docker Desktop.
engine() { # engine NAME INFO ENDPOINT HOST_S HOST_R HOST_N
  printf '%s\n' "$2" >"${ENGINES}/$1.info"; printf '%s\n' "$3" >"${ENGINES}/$1.endpoint"; printf '%s\n%s\n%s\n' "$4" "$5" "$6" >"${ENGINES}/$1.uname"
}
SEC_NATIVE='["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]'
engine native "linux|6.8.0-49-generic|linuxhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic linuxhost
engine desktop-mac 'linux|6.10.14-linuxkit|docker-desktop|Docker Desktop|["name=seccomp,profile=unconfined","name=cgroupns"]|["com.docker.desktop.address=unix:///Users/dev/Library/Containers/com.docker.docker/Data/docker-cli.sock"]' unix:///Users/dev/.docker/run/docker.sock Darwin 25.6.0 devmac
engine desktop-linux 'linux|6.10.14-linuxkit|docker-desktop|Docker Desktop|["name=seccomp,profile=unconfined","name=cgroupns"]|["com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock"]' unix:///home/dev/.docker/desktop/docker.sock Linux 6.8.0-49-generic devlaptop
engine colima-mac 'linux|6.8.0-50-generic|colima|Ubuntu 24.04.1 LTS|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.colima/default/docker.sock Darwin 25.6.0 devmac
# colima (or Lima) on a Linux host: a guest kernel and host name, nothing that says Docker Desktop.
engine colima-linux 'linux|6.8.0-50-generic|colima|Ubuntu 24.04.1 LTS|["name=apparmor","name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///home/dev/.colima/default/docker.sock Linux 6.8.0-49-generic devlaptop
engine orbstack 'linux|6.12.10-orbstack-00297-gf8f6e015b993|orbstack|OrbStack|["name=seccomp,profile=builtin","name=cgroupns"]|[]' unix:///Users/dev/.orbstack/run/docker.sock Darwin 25.6.0 devmac
engine rootless "linux|6.8.0-49-generic|linuxhost|Ubuntu 24.04.1 LTS|[\"name=seccomp,profile=builtin\",\"name=rootless\",\"name=cgroupns\"]|[]" unix:///run/user/1500/docker.sock Linux 6.8.0-49-generic linuxhost
engine userns "linux|6.8.0-49-generic|linuxhost|Ubuntu 24.04.1 LTS|[\"name=apparmor\",\"name=seccomp,profile=builtin\",\"name=userns\"]|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic linuxhost
engine remote-tcp "linux|6.8.0-49-generic|buildhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" tcp://10.0.0.5:2376 Linux 6.8.0-49-generic linuxhost
engine remote-ssh "linux|6.8.0-49-generic|buildhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" ssh://dev@buildhost Linux 6.8.0-49-generic linuxhost
engine windows 'windows|10.0 26100 (26100.1.amd64fre.ge_release.240331-1435)|docker-desktop|Docker Desktop|["name=seccomp,profile=unconfined"]|[]' npipe:////./pipe/docker_engine Darwin 25.6.0 devmac
engine unreadable UNREADABLE unix:///var/run/docker.sock Linux 6.8.0-49-generic linuxhost
engine no-endpoint "linux|6.8.0-49-generic|linuxhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" UNREADABLE Linux 6.8.0-49-generic linuxhost
# A native-looking engine whose kernel or name isn't this host's: a VM that copies one of the two.
engine kernel-differs "linux|6.8.0-50-generic|linuxhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic linuxhost
engine name-differs "linux|6.8.0-49-generic|lima-default|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[]" unix:///var/run/docker.sock Linux 6.8.0-49-generic linuxhost
# Docker Desktop's own marks with the host's kernel and name: the marks alone make it a VM.
engine desktop-marks "linux|6.8.0-49-generic|linuxhost|Docker Desktop|${SEC_NATIVE}|[\"com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock\"]" unix:///home/dev/.docker/desktop/docker.sock Linux 6.8.0-49-generic linuxhost
engine desktop-label "linux|6.8.0-49-generic|linuxhost|Ubuntu 24.04.1 LTS|${SEC_NATIVE}|[\"com.docker.desktop.address=unix:///home/dev/.docker/desktop/docker-cli.sock\"]" unix:///home/dev/.docker/desktop/docker.sock Linux 6.8.0-49-generic linuxhost

cat >"${STUB}/docker" <<'EOF'
#!/usr/bin/env bash
e="${ENGINES}/${STUB_ENGINE:-desktop-mac}"
case "$1 $2" in
  "info --format") [[ "$(cat "${e}.info")" != UNREADABLE ]] || exit 1; cat "${e}.info"; exit 0 ;;
  "context inspect") [[ "$(cat "${e}.endpoint")" != UNREADABLE ]] || exit 1; cat "${e}.endpoint"; exit 0 ;;
esac
if [[ "$1" == compose ]]; then
  # What Compose would read from the calling shell: each new key, or "-" when it isn't set there.
  echo "docker $* | shell: PD=${MINDSTONE_PROJECT_DIR--} SU=${MINDSTONE_SANDBOX_UID--} SG=${MINDSTONE_SANDBOX_GID--} CL=${MINDSTONE_PROJECT_CASELESS--} SS=${MINDSTONE_SANDBOX_SCRATCH_SIZE--}" >>"${CALLS}"
else
  echo "docker $*" >>"${CALLS}"
fi
# docker compose build as buildx runs it: unless BUILDX_GIT_INFO and BUILDX_GIT_LABELS are both 0, buildx asks git which
# commit the build context is at (the git on PATH, this smoke's stand-in, which records every call).
if [[ "$1" == compose && "${!#}" == build ]]; then
  echo "build: BUILDX_GIT_INFO=${BUILDX_GIT_INFO--} BUILDX_GIT_LABELS=${BUILDX_GIT_LABELS--}" >>"${CALLS}"
  [[ "${BUILDX_GIT_INFO:-}" == 0 && "${BUILDX_GIT_LABELS:-}" == 0 ]] || git -C "${PWD}" rev-parse HEAD >/dev/null 2>&1 || true
  echo "build: end" >>"${CALLS}"
fi
arg() { printf '%s' "$*" | sed -n "s/.*$1: '\([^']*\)'.*/\1/p"; }
case "$*" in
  info*) exit 0 ;;
  # STUB_IMAGE_INSPECT_FAILS=1: the daemon doesn't answer an image read (an error other than "No such image").
  "image inspect "*) [[ -z "${STUB_IMAGE_INSPECT_FAILS:-}" ]] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; } ;;
  "compose version --short") echo 2.33.1 ;;
  # A project whose stack was started (compose up) has its gateway's volume, with a config in it, and an image its
  # gateway container runs (#396: the installer reads the volume to tell a fresh install from a kept one, and a kept
  # one gets no per-agent record in .env). The reads of the volume run with that image; each answers by its script.
  "volume inspect "*) v="${*: -1}"; [[ -e "$(dirname "${CALLS}")/started-${v%_gateway-runtime}" ]]; exit $? ;;
  "compose --project-directory "*" images -q gateway")
    [[ ! -e "$(dirname "${CALLS}")/started-$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$3/.env" | tail -n 1)" ]] || echo sha256:5a1e0f
    exit 0 ;;
  "compose --project-directory "*" up "*) : >"$(dirname "${CALLS}")/started-$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$3/.env" | tail -n 1)" ;;
  "run --rm -i --network none --entrypoint node "*)
    script="$(cat)"
    case "${script}" in
      *'lstatSync("/v/data/config.json")'*) echo present ;;
      *'=== "ENOENT" ? "off"'*) echo off ;;
    esac
    exit 0 ;;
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
# The installer runs git sealed (sgit: -c settings first). It reads a project folder's index for submodules, reads each
# git configuration file used in it (git config --file, and --system for the system file's name) and git's own folder
# (--exec-path): the real git does that.
a=("$@"); while [[ "${a[0]:-}" == -c && ${#a[@]} -ge 2 ]]; do a=("${a[@]:2}"); done
case " ${a[*]} " in *" ls-files --stage "* | *" config --file "* | *" config --system "* | " --exec-path ") exec "${REAL_GIT}" "$@" ;; esac
# STUB_GIT_VERSION_FAILS=1: a git that can't say its version (--version exits non-zero, printing nothing).
[[ -z "${STUB_GIT_VERSION_FAILS:-}" || "${a[0]:-}" != --version ]] || exit 1
case "${a[0]:-}" in --version) echo "git version ${STUB_GIT_VERSION:-2.50.0}"; exit 0 ;; check-ref-format) exit 0 ;; esac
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
# STUB_STAT_INO_FAILS=<path>: the device and inode of that path can't be read.
if [[ -n "${STUB_STAT_INO_FAILS:-}" && "${last}" == "${STUB_STAT_INO_FAILS}" && ( "$1 $2" == "-c %d:%i" || "$1 $2" == "-f %d:%i" ) ]]; then exit 1; fi
if [[ "$1 $2" == "-c %u %g" || "$1 $2" == "-f %u %g" ]]; then
  ids="$(awk -F'\t' -v p="${last}" '$1 == p { print $2 " " $3; exit }' "${FAKE_OWNERS}")"
  # "UNREADABLE": the owner can't be read.
  if [[ "${ids}" == "UNREADABLE UNREADABLE" ]]; then exit 1; fi
  if [[ -n "${ids}" ]]; then echo "${ids}"; exit 0; fi
fi
for s in /usr/bin/stat /bin/stat; do [[ -x "${s}" ]] && exec "${s}" "$@"; done
exit 1
EOF
# findmnt and df: a file-system type from FAKE_FS (path<TAB>type) for a folder listed there; UNREADABLE: neither answers.
# Otherwise the real tools (macOS has no findmnt: the installer then reads df and mount).
cat >"${STUB}/findmnt" <<'EOF'
#!/usr/bin/env bash
t="$(awk -F'\t' -v p="${*: -1}" '$1 == p { print $2; exit }' "${FAKE_FS}")"
if [[ "${t}" == UNREADABLE ]]; then exit 1; fi
if [[ -n "${t}" ]]; then echo "${t}"; exit 0; fi
for f in /usr/bin/findmnt /bin/findmnt; do [[ -x "${f}" ]] && exec "${f}" "$@"; done
exit 1
EOF
cat >"${STUB}/df" <<'EOF'
#!/usr/bin/env bash
t="$(awk -F'\t' -v p="${*: -1}" '$1 == p { print $2; exit }' "${FAKE_FS}")"
if [[ "${t}" == UNREADABLE ]]; then exit 1; fi
for f in /bin/df /usr/bin/df; do [[ -x "${f}" ]] && exec "${f}" "$@"; done
exit 1
EOF
# lsattr -d: the flags in FAKE_ATTRS (path<TAB>flags) for a folder listed there, UNREADABLE: it fails; none: no casefold.
# LSATTR_REAL=1 (a leg on a real ext4 folder): the real lsattr.
cat >"${STUB}/lsattr" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${LSATTR_REAL:-}" ]]; then for f in /usr/bin/lsattr /bin/lsattr /sbin/lsattr; do [[ -x "${f}" ]] && exec "${f}" "$@"; done; exit 1; fi
p="${*: -1}"
f="$(awk -F'\t' -v p="${p}" '$1 == p { print $2; exit }' "${FAKE_ATTRS}")"
if [[ "${f}" == UNREADABLE ]]; then exit 1; fi
printf '%s %s\n' "${f:---------------e-------}" "${p}"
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
printf '%s\t%s\n' "${ME}" "${REALHOME}" 1500 /home/projtest 999 /var/lib/svc 1000 /home/first 65534 /nonexistent >"${ACCOUNTS}"
unset XDG_CONFIG_HOME CONSOLE_PORT MINDSTONE_GATEWAY_PORT MINDSTONE_DIR MINDSTONE_REF CONSOLE_REF MINDSTONE_PROJECT DOCKER_HOST
unset MINDSTONE_PROJECT_DIR MINDSTONE_SANDBOX_UID MINDSTONE_SANDBOX_GID MINDSTONE_PROJECT_CASELESS MINDSTONE_SANDBOX_SCRATCH_SIZE
P="${PARENT}/projects"; mkdir -p "${P}"
mkrepo() { mkdir -p "$1"; "${REAL_GIT}" -C "$1" -c init.defaultBranch=main init -q; printf 'extends Node\n' >"$1/main.gd"; "${REAL_GIT}" -C "$1" add main.gd; "${REAL_GIT}" -C "$1" -c user.name=t -c user.email=t@example.com commit -qm init; }
GAME="${P}/game"; mkrepo "${GAME}"
# How this machine's file system treats the folder: the installer probes the same way.
CASELESS=""; [[ -e "${GAME}/.GIT" && "${GAME}/.GIT" -ef "${GAME}/.git" ]] && CASELESS=1
owner() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"${FAKE_OWNERS}"; }

SHA=1111111111111111111111111111111111111111
# run DIR [ARGS...]: the installer on DIR, stubs first on PATH; sets out and rc. --no-agent-sandboxes (#396, plan v2.2
# 2.24) on every run but an --uninstall (which takes no such flag): the shared sandbox's project folder is what this
# smoke checks.
run() {
  local dir="$1" agent_flag=(--no-agent-sandboxes) a; shift
  for a in "$@"; do [[ "${a}" != --uninstall ]] || agent_flag=(); done
  : >"${CALLS}"
  rc=0
  out="$(PATH="${STUB}:${ACCT}:${PATH}" bash "${INSTALLER}" --dir "${dir}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" ${agent_flag[@]+"${agent_flag[@]}"} "$@" </dev/null 2>&1)" || rc=$?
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
check "(P1) .env records what the folder was: the engine's class, the folder's device and inode" '[[ "$(value "${A}" MINDSTONE_PROJECT_ID)" == "vm:$(stat -c "%d:%i" "${GAME}" 2>/dev/null || stat -f "%d:%i" "${GAME}")" ]]'
check "(P1) compose.project.yml is this checkout's" 'cmp -s "${A}/compose.project.yml" "${ROOT}/deploy/docker/compose.project.yml"'
if [[ -n "${CASELESS}" ]]; then
  check "(P1) a case-insensitive folder: MINDSTONE_PROJECT_CASELESS=1 and compose.project-caseless.yml" '[[ "$(value "${A}" MINDSTONE_PROJECT_CASELESS)" == 1 ]] && cmp -s "${A}/compose.project-caseless.yml" "${ROOT}/deploy/docker/compose.project-caseless.yml"'
else
  check "(P1) a case-sensitive folder: no caseless key and no compose.project-caseless.yml" '[[ -z "$(value "${A}" MINDSTONE_PROJECT_CASELESS)" && ! -e "${A}/compose.project-caseless.yml" ]]'
fi
# git_reads_only: every git call naming the folder is sealed (sgit's settings first, fsmonitor and hooks off) and only
# reads: the index (ls-files --stage) or a configuration file as text (config --file).
SEAL_ARGS="git -c core.hooksPath=/dev/null -c core.fsmonitor=false -c credential.helper= -c core.sshCommand= -c protocol.ext.allow=never "
git_reads_only() {
  grep "^git " "${CALLS}" | grep -F "${GAME}" | awk -v seal="${SEAL_ARGS}" -v g="${GAME}" '
    $0 == seal "-C " g " -c safe.directory=" g " ls-files --stage" { next }
    index($0, seal "--git-dir=" g "/.git config --file ") == 1 { next }
    { bad = 1 } END { exit bad }'
}
check "(P2) nothing in the folder was created, changed or run (git, sealed, only reads its index and its configuration files, fsmonitor off)" '[[ "$(tree_hash "${GAME}")" == "${before_game}" ]] && grep -q "^git .*${GAME}" "${CALLS}" && git_reads_only'
check "(P4) the summary names the folder, the mount, .git read-only, the ids and the engine" '[[ "${out##*MindStone is running.}" == *"Project folder: ${GAME}, read-write at /workspace/project in the sandbox (.git read-only); the sandbox runs as ${ME}:${MYGID} (vm engine)"* ]]'

echo "== (P15) docker compose build runs no git (buildx's git info and labels off) =="
# The git calls between the stand-in docker's build start and end lines (the stand-in git records each one).
build_git_calls() { awk '/^build: BUILDX_/ { on = 1; next } /^build: end$/ { on = 0 } on && /^git / { n++ } END { print n + 0 }' "${CALLS}"; }
check "(P15) the build is run with BUILDX_GIT_INFO=0 and BUILDX_GIT_LABELS=0" 'grep -qxF "build: BUILDX_GIT_INFO=0 BUILDX_GIT_LABELS=0" "${CALLS}" && ! grep "^build: BUILDX_" "${CALLS}" | grep -qvxF "build: BUILDX_GIT_INFO=0 BUILDX_GIT_LABELS=0"'
check "(P15) and no git runs during the build" '[[ "$(grep -c "^build: end$" "${CALLS}")" -ge 1 && "$(build_git_calls)" == 0 ]]'

echo "== (P3) every compose call carries the file set, and no key from the shell =="
files_order() { grep "^docker compose --project-directory " "${CALLS}" | sed 's/ | shell:.*//' | while IFS= read -r line; do
  printf '%s\n' "$(grep -o -- "-f [^ ]*" <<<"${line}" | sed 's/^-f //' | xargs -n1 basename | tr '\n' ' ')"; done | sort -u; }
want_files="compose.yml compose.project.yml ${CASELESS:+compose.project-caseless.yml }"
check "(P3) every docker compose call has -f compose.yml then the project files (${want_files})" '[[ "$(files_order)" == "${want_files}" && "$(grep -c "^docker compose " "${CALLS}")" -ge 3 ]]'
# (Setup steps that need an earlier install to have worked don't stop the smoke when it didn't: its checks fail.)
printf 'services: {}\n' >"${A}/compose.override.yml" 2>/dev/null || true
MINDSTONE_PROJECT_DIR=/evil MINDSTONE_SANDBOX_UID=0 MINDSTONE_SANDBOX_GID=0 MINDSTONE_PROJECT_CASELESS=0 MINDSTONE_SANDBOX_SCRATCH_SIZE=64g run "${A}"
# The fresh-install state is read without compose.override.yml in every mode (#396, G9K rule 6: the mode isn't known
# yet, and nothing the override names runs before G11), so that one read is left out here.
files_order_but_state_read() { grep "^docker compose --project-directory " "${CALLS}" | grep -v " images -q gateway" | sed 's/ | shell:.*//' | while IFS= read -r line; do
  printf '%s\n' "$(grep -o -- "-f [^ ]*" <<<"${line}" | sed 's/^-f //' | xargs -n1 basename | tr '\n' ' ')"; done | sort -u; }
check "(P3) with compose.override.yml: compose.yml, the override, then the project files (but the fresh-install state's read, without the override)" '[[ "$(files_order_but_state_read)" == "compose.yml compose.override.yml compose.project.yml ${CASELESS:+compose.project-caseless.yml }" ]]'
check "(P3) the new keys exported in the shell never reach Compose (it reads them from .env)" '[[ "${rc}" == 0 ]] && grep -q "^docker compose --project-directory " "${CALLS}" && ! grep "^docker compose --project-directory " "${CALLS}" | grep -vq "shell: PD=- SU=- SG=- CL=- SS=-$"'
check "(P13) and the folder in the shell isn't taken for one: .env keeps the approved folder" '[[ "$(value "${A}" MINDSTONE_PROJECT_DIR)" == "${GAME}" && "$(value "${A}" MINDSTONE_SANDBOX_UID)" == "${ME}" ]]'
rm -f "${A}/compose.override.yml"

echo "== (P5) a bare re-run keeps everything =="
run "${A}"
kept="$(files_hash "${A}")"
cp "${A}/.env" "${TMP_DIR}/kept.env"; kept_project="$(project_files_hash "${A}")"
run "${A}"
check "(P5) a bare re-run keeps .env and the project files byte for byte" '[[ "${rc}" == 0 && "$(files_hash "${A}")" == "${kept}" ]]'
check "(P5) and says the folder again" '[[ "${out}" == *"Project folder: ${GAME}"* ]]'
# The host updater runs the installer with --dir, --ref and --console-ref only (deploy/updater/mindstone-updater.sh):
# the real installer, run that way, keeps the folder. Without --no-agent-sandboxes that run records the engine's verdict
# in .env (#396, plan v2.2 2.24 C5: every run but a --no-agent-sandboxes one), and nothing else changes: .env is the
# kept one plus exactly those eight keys (the time among them, so not compared byte for byte), and it sets up no
# per-agent sandboxes (an update never does).
: >"${CALLS}"; rc=0
out="$(PATH="${STUB}:${ACCT}:${PATH}" MINDSTONE_UPDATER_RUNNING=1 bash "${INSTALLER}" --dir "${A}" --ref "${SHA}" --console-ref main </dev/null 2>&1)" || rc=$?
VERDICT_KEYS='^MINDSTONE_ENGINE_(CLASS|VERDICT|VERSION|API|LIMITS|SECCOMP|LSM|RECORDED_AT)='
check "(P5b) run as the host updater runs it (--dir, --ref, --console-ref), the installer keeps the folder and its files" '[[ "${rc}" == 0 && "$(project_files_hash "${A}")" == "${kept_project}" ]] && grep -vE "${VERDICT_KEYS}" "${A}/.env" | cmp -s - "${TMP_DIR}/kept.env" && [[ "$(grep -cE "${VERDICT_KEYS}" "${A}/.env")" == 8 ]] && ! grep -qE "${VERDICT_KEYS}" "${TMP_DIR}/kept.env" && grep "^docker compose --project-directory " "${CALLS}" | grep -q "compose.project.yml"'

echo "== (P16) a stop after the fetch and before the build puts the project's .env keys and files back =="
# The run changes the project keys in .env (another folder, then none) and the project files, then stops at the image
# read, after the fetch: .env and the project files must be byte for byte as before the run.
GAME16="${P}/game16"; mkrepo "${GAME16}"
PB_LINE="Nothing was built, stopped or started: .env, compose.yml, librechat.yaml and console.env.example are as they were before this run."
# Before these runs: as P5b left them, the engine's verdict keys in .env included (#396).
kept="$(files_hash "${A}")"
for leg in "another folder:--project ${GAME16}" "no folder:--no-project"; do
  label="${leg%%:*}"; read -r -a leg_args <<<"${leg#*:}"
  STUB_IMAGE_INSPECT_FAILS=1 run "${A}" "${leg_args[@]}"
  check "(P16) ${label}: refused at the image read, after the fetch, and the files put back" '[[ "${rc}" != 0 && "${out}" == *"The stack'"'"'s images couldn'"'"'t be read"* && "${out}" == *"${PB_LINE}"* ]]'
  check "(P16) ${label}: .env (the project keys included) and the project files byte for byte as before" '[[ "$(files_hash "${A}")" == "${kept}" && "$(value "${A}" MINDSTONE_PROJECT_DIR)" == "${GAME}" && -f "${A}/compose.project.yml" ]]'
done

echo "== (P13) no shell variable sets the folder =="
B13="${S}/p13"
MINDSTONE_PROJECT_DIR="${GAME}" run "${B13}"
check "(P13) MINDSTONE_PROJECT_DIR in the shell sets no folder" '[[ "${rc}" == 0 && -z "$(value "${B13}" MINDSTONE_PROJECT_DIR)" && ! -e "${B13}/compose.project.yml" ]]'

echo "== (P6) refusals, on a fresh install folder and on a re-run =="
# refused_exact LABEL REASON ARGS...: as refused, and the reason is exactly REASON (": REASON. Nothing was changed.").
refused_exact() {
  local label="$1" reason="$2"; shift 2
  refused "${label}" "): ${reason}." "$@"
}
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
# A home that is a link: the folder it names is a home too, so a folder holding that folder is refused.
mkdir -p "${P}/holds-linked-home/fakehome"; ln -s "${P}/holds-linked-home/fakehome" "${PARENT}/homelink"
HOME="${PARENT}/homelink" refused_exact home-link "it is a home folder (${P}/holds-linked-home/fakehome), or contains one; use a folder of its own, such as ${P}/holds-linked-home/fakehome/projects/my-game" --project "${P}/holds-linked-home"
refused tilde-home "it is a home folder" --project "~"
refused ssh "it is inside a hidden folder of ${HOME}" --project "${HOME}/.ssh/keys"
refused config "it is inside a hidden folder of ${HOME}" --project "${HOME}/.config/game"
refused ssh-itself "it is inside a hidden folder of ${HOME}" --project "${HOME}/.ssh"
refused config-itself "it is inside a hidden folder of ${HOME}" --project "${HOME}/.config"
# A part of the path that starts or ends with a space: Compose drops a value's trailing spaces when it reads .env, so
# "<parent>/home " would be mounted as the home folder beside it.
mkrepo "${PARENT}/home "; mkrepo "${P}/ lead"; mkrepo "${P}/mid /game"
refused_exact trailing-space "a part of the path starts or ends with a space, which .env can't keep; rename that folder without the space" --project "${PARENT}/home "
refused leading-space "a part of the path starts or ends with a space" --project "${P}/ lead"
refused inner-trailing-space "a part of the path starts or ends with a space" --project "${P}/mid /game"
# Every system folder the installer names, through its own system_folder (a pure function of the path), and each one
# this machine has through a whole run.
eval "$(awk '/^inside_or_at\(\) \{/ { print } /^system_folder\(\) \{/, /^\}$/ { print }' "${INSTALLER}")"
for root in /etc /usr /var /opt /bin /sbin /lib /lib32 /lib64 /libx32 /boot /proc /sys /dev /run /System /Library /Applications /private/etc /private/var /private/tmp; do
  check "(P6s) ${root} and what is inside it are system folders" '[[ "$(system_folder "${root}" 2>/dev/null)" == "${root}" && "$(system_folder "${root}/a/b" 2>/dev/null)" == "${root}" ]]'
done
check "(P6s) without regard to case: /ETC, /library/Caches, /PRIVATE/VAR/x" '[[ "$(system_folder /ETC 2>/dev/null)" == /ETC && "$(system_folder /library/Caches 2>/dev/null)" == /library && "$(system_folder /PRIVATE/VAR/x 2>/dev/null)" == /private/var ]]'
for other in /usr2 /optx /home/dev /Users/dev /srv/game /private/x /libfoo /systems /library2 /devices /var2/x; do
  check "(P6s) ${other} is not a system folder" '[[ -z "$(system_folder "${other}" 2>/dev/null)" ]] && declare -F system_folder >/dev/null'
done
for root in /opt /bin /sbin /lib /lib64 /boot /proc /sys /dev /run /System /Library /Applications; do
  if [[ -d "${root}" ]]; then refused "sys-${root#/}" "it is a system folder (" --project "${root}"; fi
done
# On a case-insensitive disk (the macOS default) the same folders under another case are the same folders.
if [[ -n "${CASELESS}" ]]; then
  upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }
  refused case-home "it is a home folder (${HOME})" --project "$(upper "${HOME}")"
  refused case-ssh "it is inside a hidden folder of ${HOME}" --project "$(upper "${HOME}")/.ssh"
  refused case-library "it is a system folder (/Library), or inside one" --project /LIBRARY
  # A home folder, and an install folder, named in another case than the disk's are compared by their real names too.
  real_home="${HOME}"; real_ssh="${HOME}/.ssh"
  HOME="$(upper "${HOME}")" refused_exact case-home-env "it is inside a hidden folder of ${real_home} (one whose name starts with .); use a folder that isn't hidden, such as ${real_home}/projects/my-game" --project "${real_ssh}"
  HOME="$(upper "${HOME}")" refused_exact case-home-env-itself "it is a home folder (${real_home}), or contains one; use a folder of its own, such as ${real_home}/projects/my-game" --project "${real_home}"
  HOME="$(upper "${HOME}")" refused_exact case-library-env "it is ${real_home}/Library, or inside it; use a folder outside it, such as ${real_home}/projects/my-game" --project "${real_home}/Library/game"
  # A home named by another path to the same folder, which realpath keeps (macOS's /System/Volumes/Data): only identity
  # tells it is the same folder.
  DV=/System/Volumes/Data
  if [[ -d "${DV}${real_home}" && "${DV}${real_home}" -ef "${real_home}" ]]; then
    HOME="${DV}${real_home}" refused_exact home-other-path-itself "it is a home folder (${DV}${real_home}), or contains one; use a folder of its own, such as ${DV}${real_home}/projects/my-game" --project "${PARENT}"
    HOME="${DV}${real_home}" refused_exact home-other-path-hidden "it is inside a hidden folder of ${DV}${real_home} (one whose name starts with .); use a folder that isn't hidden, such as ${DV}${real_home}/projects/my-game" --project "${real_ssh}"
    HOME="${DV}${real_home}" refused_exact home-other-path-library "it is ${DV}${real_home}/Library, or inside it; use a folder outside it, such as ${DV}${real_home}/projects/my-game" --project "${real_home}/Library/game"
  fi
  run "$(upper "${S}/fresh-case-contains")" --project "${S}"
  check "(P6) case-install-contains: an install folder given in another case is still inside the folder" '[[ "${rc}" != 0 && "${out}" == *"): it is the install folder ($(upper "${S}/fresh-case-contains")), or contains it; use a folder outside the install folder. Nothing was changed."* ]]'
  # The boot disk under /Volumes (a link to /) is the same folder as the path from /.
  boot=""; for v in /Volumes/*; do if [[ -L "${v}" && "$(readlink "${v}")" == / ]]; then boot="${v}"; break; fi; done
  if [[ -n "${boot}" ]]; then
    refused_exact volumes-boot "it is inside a hidden folder of ${real_home} (one whose name starts with .); use a folder that isn't hidden, such as ${real_home}/projects/my-game" --project "${boot}${real_ssh}"
  fi
  mkdir -p "${A}/updater"
  run "$(upper "${A}")" --project "${A}/updater"
  check "(P6) case-install: an install folder given in another case still holds the folder" '[[ "${rc}" != 0 && "${out}" == *"it is inside the install folder ("* ]]'
fi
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
mkrepo "${P}/ownerless"; owner "${P}/ownerless" UNREADABLE UNREADABLE
refused owner-unreadable "its owner can't be read" --project "${P}/ownerless"
# realpath failing: the folder's real name can't be read, so nothing is compared.
RPF="${TMP_DIR}/realpath-fails"; mkdir -p "${RPF}"; printf '#!/bin/sh\nexit 1\n' >"${RPF}/realpath"; chmod +x "${RPF}/realpath"
PATH="${RPF}:${PATH}" refused realpath-fails "its real name can't be read (realpath failed)" --project "${GAME}"
# File systems: only those measured for other names that reach .git (APFS; ext4, xfs, btrfs) take a project folder.
USE_APFS="use a folder on an APFS volume"
fs_leg() { # fs_leg TYPE REASON: a repo on that file system (as findmnt and df report it) is refused with REASON
  mkrepo "${P}/fs-$1"; printf '%s\t%s\n' "${P}/fs-$1" "$1" >>"${FAKE_FS}"
  refused_exact "fs-$1" "$2" --project "${P}/fs-$1"
}
fs_leg hfs "this folder is on HFS+ (Mac OS Extended), where other names reach .git; ${USE_APFS}"
fs_leg exfat "this folder is on exFAT, where other names reach .git; ${USE_APFS}"
fs_leg msdos "this folder is on FAT, which a project folder hasn't been checked on; ${USE_APFS}"
fs_leg vfat "this folder is on FAT, which a project folder hasn't been checked on; ${USE_APFS}"
fs_leg ntfs "this folder is on NTFS, which a project folder hasn't been checked on; ${USE_APFS}"
fs_leg fuseblk "this folder is on NTFS, which a project folder hasn't been checked on; ${USE_APFS}"
fs_leg 9p "this folder is a Windows drive shared into Linux, which a project folder hasn't been checked on; ${USE_APFS}"
fs_leg drvfs "this folder is a Windows drive shared into Linux, which a project folder hasn't been checked on; ${USE_APFS}"
for net in nfs smbfs cifs afpfs; do fs_leg "${net}" "this folder is on a network file system (${net}), which a project folder doesn't support; ${USE_APFS} on this computer's own disk"; done
fs_leg zfs "this folder is on zfs, which a project folder hasn't been checked on; ${USE_APFS}"
fs_leg UNREADABLE "this folder's file system can't be read; ${USE_APFS}"
mkrepo "${P}/fs-linux-exfat"; printf '%s\t%s\n' "${P}/fs-linux-exfat" exfat >>"${FAKE_FS}"; owner "${P}/fs-linux-exfat" 1500 1500
STUB_ENGINE=native refused_exact fs-linux-exfat "this folder is on exFAT, where other names reach .git; use a folder on an ext4, xfs or btrfs file system" --project "${P}/fs-linux-exfat"
# SMOKE_REAL_HFS, SMOKE_REAL_EXFAT: git repos on real HFS+ and exFAT volumes (hdiutil images on a Mac), detected for
# real (no stand-in) and refused.
if [[ -n "${SMOKE_REAL_HFS:-}" ]]; then refused_exact real-hfs "this folder is on HFS+ (Mac OS Extended), where other names reach .git; ${USE_APFS}" --project "${SMOKE_REAL_HFS}"; fi
if [[ -n "${SMOKE_REAL_EXFAT:-}" ]]; then refused_exact real-exfat "this folder is on exFAT, where other names reach .git; ${USE_APFS}" --project "${SMOKE_REAL_EXFAT}"; fi
# ext4 with casefold (chattr +F, which lsattr shows as F) on the folder or a folder above it: names compared without case.
CASEFOLD="this folder is on ext4 with casefold (lsattr shows F) on it or a folder above it, so other names reach .git; use a folder without casefold"
mkrepo "${P}/fs-casefold"; printf '%s\t%s\n' "${P}/fs-casefold" ext4 >>"${FAKE_FS}"; printf '%s\t%s\n' "${P}/fs-casefold" "----------F---e-------" >>"${FAKE_ATTRS}"
refused_exact fs-casefold "${CASEFOLD}" --project "${P}/fs-casefold"
mkdir -p "${P}/casefolded"; mkrepo "${P}/casefolded/game"; printf '%s\t%s\n' "${P}/casefolded/game" ext4 >>"${FAKE_FS}"; printf '%s\t%s\n' "${P}/casefolded" "----------F---e-------" >>"${FAKE_ATTRS}"
refused_exact fs-casefold-parent "${CASEFOLD}" --project "${P}/casefolded/game"
mkrepo "${P}/fs-casefold-unknown"; printf '%s\t%s\n' "${P}/fs-casefold-unknown" ext4 >>"${FAKE_FS}"; printf '%s\t%s\n' "${P}/fs-casefold-unknown" UNREADABLE >>"${FAKE_ATTRS}"
refused_exact fs-casefold-unreadable "this folder is on ext4, and whether it has casefold can't be read (lsattr -d, from e2fsprogs, failed or is missing); install e2fsprogs, or use a folder on xfs or btrfs" --project "${P}/fs-casefold-unknown"
# SMOKE_REAL_CASEFOLD (native Linux only): a git repo in a folder with casefold on a real ext4, detected for real.
if [[ -n "${SMOKE_REAL_CASEFOLD:-}" ]]; then LSATTR_REAL=1 STUB_ENGINE=native refused_exact real-casefold "${CASEFOLD}" --project "${SMOKE_REAL_CASEFOLD}"; fi
# fs_type reads mount(8)'s table exactly (where there is no findmnt): only the line whose mount point is this one, and
# nothing when two lines claim it.
eval "$(awk '/^fs_type\(\) \{/, /^\}$/ { print }' "${INSTALLER}")"
fs_of() { # fs_of MOUNTPOINT LINE...: fs_type of a folder df places on MOUNTPOINT, mount(8) printing the LINEs
  (
    MP_FAKE="$1"; shift; TABLE=("$@")
    findmnt() { return 1; }
    df() { printf 'Filesystem 512-blocks Used Available Capacity Mounted on\n/dev/disk9s1 1 1 1 1%% %s\n' "${MP_FAKE}"; }
    mount() { printf '%s\n' "${TABLE[@]}"; }
    fs_type /anywhere
  )
}
check "(P6m) a mount whose path starts with this one's (\"V (apfs, local)\" beside V) doesn't stand in for it" '[[ "$(fs_of /x/V "/dev/disk5s1 on /x/V (hfs, local, nodev, nosuid, journaled, noowners, mounted by dev)" "/dev/disk6s1 on /x/V (apfs, local) (apfs, local, nodev, nosuid, journaled, noowners, mounted by dev)")" == hfs ]] && declare -F fs_type >/dev/null'
check "(P6m) two lines for the same mount point: no type (refused as unreadable)" '[[ -z "$(fs_of /x/V "map auto_v on /x/V (autofs, automounted, nobrowse)" "/dev/disk5s1 on /x/V (hfs, local, journaled)")" ]] && declare -F fs_type >/dev/null'
check "(P6m) a mount point with \" (\" in its name, macOS form" '[[ "$(fs_of "/x/My (old) Disk" "/dev/disk7s1 on /x/My (old) Disk (exfat, local, nodev, nosuid, noowners)")" == exfat ]]'
check "(P6m) the Linux form, a longer mount point beside it ignored" '[[ "$(fs_of /data "/dev/sda1 on /data type ext4 (rw,relatime)" "tmpfs on /data/x type tmpfs (rw)")" == ext4 ]]'
for ok_fs in apfs ext4 xfs btrfs; do
  mkrepo "${P}/fs-ok-${ok_fs}"; printf '%s\t%s\n' "${P}/fs-ok-${ok_fs}" "${ok_fs}" >>"${FAKE_FS}"
  run "${S}/fs-ok-${ok_fs}" --project "${P}/fs-ok-${ok_fs}"
  check "(P6f) a folder on ${ok_fs} is accepted" '[[ "${rc}" == 0 && "$(value "${S}/fs-ok-${ok_fs}" MINDSTONE_PROJECT_DIR)" == "${P}/fs-ok-${ok_fs}" ]]'
done
# Submodules: each mark of one refuses the folder (the agent could change what a submodule points to).
SUBMSG="this repository has submodules, which a project folder doesn't support yet (the agent could change what a submodule points to, and git commands you run in the folder would then run its code); use a clone without submodules"
mkrepo "${P}/sub-gitmodules"; printf '[submodule "lib"]\n\tpath = lib\n\turl = ../lib\n' >"${P}/sub-gitmodules/.gitmodules"
refused_exact sub-gitmodules "${SUBMSG}" --project "${P}/sub-gitmodules"
mkrepo "${P}/sub-config"; "${REAL_GIT}" -C "${P}/sub-config" config submodule.lib.url ../lib
refused_exact sub-config "${SUBMSG}" --project "${P}/sub-config"
mkrepo "${P}/sub-modules"; mkdir -p "${P}/sub-modules/.git/modules"
refused_exact sub-modules "${SUBMSG}" --project "${P}/sub-modules"
mkrepo "${P}/sub-gitlink"; "${REAL_GIT}" -C "${P}/sub-gitlink" update-index --add --cacheinfo "160000,$("${REAL_GIT}" -C "${P}/sub-gitlink" rev-parse HEAD),lib"
refused_exact sub-gitlink "${SUBMSG}" --project "${P}/sub-gitlink"
mkrepo "${P}/sub-lib"; mkrepo "${P}/sub-real"
"${REAL_GIT}" -C "${P}/sub-real" -c protocol.file.allow=always submodule add -q "${P}/sub-lib" lib >/dev/null 2>&1
"${REAL_GIT}" -C "${P}/sub-real" -c user.name=t -c user.email=t@example.com commit -qm sub
refused_exact sub-real "${SUBMSG}" --project "${P}/sub-real"
mkrepo "${P}/sub-badindex"; printf 'not an index' >"${P}/sub-badindex/.git/index"
refused_exact sub-index-unreadable "its git index can't be read to check for submodules (is git installed?); install git, or use a clone git can read" --project "${P}/sub-badindex"
# Another git repository inside the folder: a .git below its own, a folder, a file or a link, any case, any depth.
nested() { # nested LABEL REL: the repo P/LABEL holds REL and is refused, naming it
  refused_exact "$1" "it holds another git repository ($2), which a project folder doesn't support yet (git you run in the folder could then run code the agent put in it); remove that .git, or move that repository out of the folder" --project "${P}/$1"
}
mkrepo "${P}/nested-dir"; mkrepo "${P}/nested-dir/lib"; nested nested-dir lib/.git
mkrepo "${P}/nested-file"; mkdir -p "${P}/nested-file/vendor/x"; printf 'gitdir: ../../elsewhere\n' >"${P}/nested-file/vendor/x/.git"; nested nested-file vendor/x/.git
mkrepo "${P}/nested-link"; mkdir -p "${P}/nested-link/a"; ln -s /nonexistent "${P}/nested-link/a/.git"; nested nested-link a/.git
mkrepo "${P}/nested-upper"; mkdir -p "${P}/nested-upper/tools/.GIT"; nested nested-upper tools/.GIT
mkrepo "${P}/nested-deep"; mkdir -p "${P}/nested-deep/a/b/c/d/.Git"; nested nested-deep a/b/c/d/.Git
# A folder git would use as a repository without a .git: HEAD with refs, objects or commondir, the names looked up as
# git looks them up.
bare() { # bare LABEL REL: the repo P/LABEL holds the folder REL git would use as a repository, and is refused, naming it
  refused_exact "$1" "it holds another git repository ($2, a folder git would use as one: it holds HEAD with refs, objects or commondir), which a project folder doesn't support yet (git you run in that folder could then run code the agent put in it); remove that folder, or move it out of the project" --project "${P}/$1"
}
# bare_fs LABEL REL: names only a case-insensitive disk (APFS by default) folds onto HEAD and the rest (head, OBJECTS,
# objectſ with a long s, U+017F): refused there, as git uses the folder; accepted on a case-sensitive disk, where it
# doesn't.
bare_fs() {
  # The label in a variable of its own: check evaluates its expression in its own function, where $1 is the title.
  local bare_label="$1"
  if [[ -n "${CASELESS}" ]]; then bare "$1" "$2"; return 0; fi
  run "${S}/${bare_label}" --project "${P}/${bare_label}"
  check "(P6) ${bare_label}: on a case-sensitive disk git doesn't use that folder: accepted" '[[ "${rc}" == 0 && "$(value "${S}/${bare_label}" MINDSTONE_PROJECT_DIR)" == "${P}/${bare_label}" ]]'
}
mkrepo "${P}/nested-bare-refs"; mkdir -p "${P}/nested-bare-refs/engine/refs"; printf 'ref: refs/heads/main\n' >"${P}/nested-bare-refs/engine/HEAD"; bare nested-bare-refs engine
mkrepo "${P}/nested-bare-objects"; mkdir -p "${P}/nested-bare-objects/engine/objects"; printf 'ref: refs/heads/main\n' >"${P}/nested-bare-objects/engine/HEAD"; bare nested-bare-objects engine
mkrepo "${P}/nested-bare-mixed-case"; mkdir -p "${P}/nested-bare-mixed-case/a/b/OBJECTS"; printf 'ref: refs/heads/main\n' >"${P}/nested-bare-mixed-case/a/b/head"; printf '[core]\n' >"${P}/nested-bare-mixed-case/a/b/Config"; bare_fs nested-bare-mixed-case a/b
mkrepo "${P}/nested-bare-commondir"; mkdir -p "${P}/nested-bare-commondir/engine"; printf 'ref: refs/heads/main\n' >"${P}/nested-bare-commondir/engine/Head"; printf '../x\n' >"${P}/nested-bare-commondir/engine/commondir"; bare_fs nested-bare-commondir engine
mkrepo "${P}/nested-bare-long-s"; mkdir -p "${P}/nested-bare-long-s/engine/objectſ" "${P}/nested-bare-long-s/engine/refſ"; printf 'ref: refs/heads/main\n' >"${P}/nested-bare-long-s/engine/HEAD"; bare_fs nested-bare-long-s engine
mkrepo "${P}/nested-bare-long-s-mixed"; mkdir -p "${P}/nested-bare-long-s-mixed/a/OBJECTſ"; printf 'ref: refs/heads/main\n' >"${P}/nested-bare-long-s-mixed/a/head"; bare_fs nested-bare-long-s-mixed a
mkrepo "${P}/nested-bare-real"; "${REAL_GIT}" init -q --bare "${P}/nested-bare-real/store.git"; bare nested-bare-real store.git
# HEAD a link whose target isn't there (git reads a HEAD link as a symbolic ref): found as git finds it.
mkrepo "${P}/nested-bare-head-link"; mkdir -p "${P}/nested-bare-head-link/engine/objects" "${P}/nested-bare-head-link/engine/refs"; ln -s refs/heads/main "${P}/nested-bare-head-link/engine/HEAD"; bare nested-bare-head-link engine
# One that its own .gitignore hides from the top-level git status is found all the same.
mkrepo "${P}/nested-bare-hidden"; mkdir -p "${P}/nested-bare-hidden/tools/objects/x"; : >"${P}/nested-bare-hidden/tools/objects/x/y"
printf 'ref: refs/heads/main\n' >"${P}/nested-bare-hidden/tools/HEAD"; printf '/HEAD\n/objects/\n/.gitignore\n' >"${P}/nested-bare-hidden/tools/.gitignore"
check "(P6) nested-bare-hidden: setup: the top-level git status shows none of it" '[[ -z "$("${REAL_GIT}" -C "${P}/nested-bare-hidden" status --porcelain)" && -n "$("${REAL_GIT}" -C "${P}/nested-bare-hidden" status --porcelain --ignored)" ]]'
bare nested-bare-hidden tools
# Not one: HEAD alone, refs and objects without HEAD, or those names at the top of the folder (its own .git is there).
mkrepo "${P}/nested-bare-not"; mkdir -p "${P}/nested-bare-not/n1" "${P}/nested-bare-not/n2/refs" "${P}/nested-bare-not/n2/objects" "${P}/nested-bare-not/objects"
: >"${P}/nested-bare-not/n1/HEAD"; : >"${P}/nested-bare-not/HEAD"
run "${S}/nested-bare-not" --project "${P}/nested-bare-not"
check "(P6) nested-bare-not: HEAD alone, refs and objects alone, or at the top: accepted" '[[ "${rc}" == 0 && "$(value "${S}/nested-bare-not" MINDSTONE_PROJECT_DIR)" == "${P}/nested-bare-not" ]]'
if [[ "$(id -u)" != 0 ]]; then
  mkrepo "${P}/nested-locked"; mkdir -p "${P}/nested-locked/private"; chmod 000 "${P}/nested-locked/private"
  refused_exact nested-unreadable "a part of it can't be read to check for other git repositories inside it; make the whole folder readable by $(id -un), or use another folder" --project "${P}/nested-locked"
  chmod 755 "${P}/nested-locked/private"
fi
# A git setting (the repository's, yours or the system's, and what they include) that runs or reads something in the
# folder: hooks, includes, and commands that name a file there.
SETTING_WHY="which a project folder doesn't support yet (the agent could put code there that your git would run)"
SHELLCMD="git runs a command through the shell whose parts can't be checked"
# setting_fix WANT: the fix a refusal naming WANT ends with: the setting and the file, from WANT's "(key = value, ...,
# set in file)".
setting_fix() {
  local k="${1#*(}" f="${1##*, set in }"
  k="${k%% = *}"; f="${f%)}"
  case "$1" in
    "${SHELLCMD} ("*) printf 'write %s without that shell syntax, or remove it from %s' "${k}" "${f}" ;;
    "git runs an alias "*) printf 'move %s to your own configuration (git config --global), or remove it from %s' "${k}" "${f}" ;;
    *) printf 'point %s outside the folder, or remove it from %s' "${k}" "${f}" ;;
  esac
}
# setting_refused LABEL WANT: the repo P/LABEL is refused naming WANT (with the place in it) and its fix.
setting_refused() { refused_exact "$1" "$2, ${SETTING_WHY}; $(setting_fix "$2")" --project "${P}/$1"; }
setting() { # setting LABEL WANT KEY VALUE: the repo P/LABEL with KEY = VALUE in its .git/config is refused, naming WANT
  mkrepo "${P}/$1"; "${REAL_GIT}" -C "${P}/$1" config "$3" "$4"
  setting_refused "$1" "$2"
}
setting cfg-hookspath "git runs its hooks from the folder (core.hooksPath = .githooks, local configuration, set in .git/config)" core.hooksPath .githooks
setting cfg-husky "git runs its hooks from the folder (core.hooksPath = .husky/_, local configuration, set in .git/config)" core.hooksPath .husky/_
setting cfg-hookspath-abs "git runs its hooks from the folder (core.hooksPath = ${P}/cfg-hookspath-abs/tools/hooks, local configuration, set in .git/config)" core.hooksPath "${P}/cfg-hookspath-abs/tools/hooks"
ln -s "${P}/cfg-hookspath-link" "${PARENT}/plink"
setting cfg-hookspath-link "git runs its hooks from the folder (core.hooksPath = ${PARENT}/plink/hooks, local configuration, set in .git/config)" core.hooksPath "${PARENT}/plink/hooks"
setting cfg-include "git reads configuration from the folder (include.path = ../shared.gitconfig, local configuration, set in .git/config)" include.path ../shared.gitconfig
setting cfg-includeif "git reads configuration from the folder (includeif.gitdir:/elsewhere/.path = ${P}/cfg-includeif/team.gitconfig, local configuration, set in .git/config)" "includeIf.gitdir:/elsewhere/.path" "${P}/cfg-includeif/team.gitconfig"
setting cfg-fsmonitor "git runs a command from the folder (core.fsmonitor = ./tools/fsmon.sh, local configuration, set in .git/config)" core.fsmonitor ./tools/fsmon.sh
setting cfg-sshcommand "git runs a command from the folder (core.sshcommand = ssh -F tools/ssh_config, local configuration, set in .git/config)" core.sshCommand "ssh -F tools/ssh_config"
setting cfg-diff-external "git runs a command from the folder (diff.external = tools/diff.sh, local configuration, set in .git/config)" diff.external tools/diff.sh
setting cfg-filter "git runs a command from the folder (filter.x.smudge = node tools/smudge.js, local configuration, set in .git/config)" filter.x.smudge "node tools/smudge.js"
setting cfg-merge "git runs a command from the folder (merge.x.driver = tools/merge.sh %O %A %B, local configuration, set in .git/config)" merge.x.driver "tools/merge.sh %O %A %B"
# Hooks set in configuration (git 2.54), the SSH signing key command, the interactive diff filter and trailer commands.
setting cfg-hook-command "git runs a command from the folder (hook.lint.command = tools/lint.sh, local configuration, set in .git/config)" hook.lint.command tools/lint.sh
setting cfg-gpg-ssh-keycommand "git runs a command from the folder (gpg.ssh.defaultkeycommand = sh tools/key.sh, local configuration, set in .git/config)" gpg.ssh.defaultKeyCommand "sh tools/key.sh"
setting cfg-interactive-difffilter "git runs a command from the folder (interactive.difffilter = tools/filter.sh, local configuration, set in .git/config)" interactive.diffFilter tools/filter.sh
setting cfg-trailer-cmd "git runs a command from the folder (trailer.sign.cmd = tools/trailer.sh, local configuration, set in .git/config)" trailer.sign.cmd tools/trailer.sh
# An alias with "!" is a shell command git runs at the top of the folder: refused whatever it says.
setting cfg-alias-shell "git runs an alias through the shell at the top of the folder (alias.t = !cd tools && sh build.sh, local configuration, set in .git/config)" alias.t '!cd tools && sh build.sh'
setting cfg-alias-plain "git runs an alias through the shell at the top of the folder (alias.lg = !git log --oneline, local configuration, set in .git/config)" alias.lg '!git log --oneline'
# A command with shell syntax beyond one simple command with plain words: its words can't be checked.
setting cfg-shell-list "${SHELLCMD} (core.pager = cd tools && sh pager.sh, local configuration, set in .git/config)" core.pager 'cd tools && sh pager.sh'
setting cfg-shell-pipe "${SHELLCMD} (core.pager = cat | less -R, local configuration, set in .git/config)" core.pager 'cat | less -R'
setting cfg-shell-assign "${SHELLCMD} (core.editor = ENV=editor.rc vi, local configuration, set in .git/config)" core.editor 'ENV=editor.rc vi'
# setting_at LABEL WANT FILE KEY VALUE: as setting, with an empty FILE made at the repository's top first.
setting_at() { mkrepo "${P}/$1"; : >"${P}/$1/$3"; "${REAL_GIT}" -C "${P}/$1" config "$4" "$5"; setting_refused "$1" "$2"; }
# Words the shell would build by expansion (a word holding a $ that isn't one parameter), and $'...' quotes.
setting_at cfg-shell-ifs "${SHELLCMD} (core.pager = sh\${IFS}p.sh, local configuration, set in .git/config)" p.sh core.pager 'sh${IFS}p.sh'
setting_at cfg-shell-param-join "${SHELLCMD} (core.pager = sh \${X}p.sh, local configuration, set in .git/config)" p.sh core.pager 'sh ${X}p.sh'
setting_at cfg-shell-ansi-c "${SHELLCMD} (core.pager = sh \$'p.sh', local configuration, set in .git/config)" p.sh core.pager "sh \$'p.sh'"
setting_at cfg-shell-ansi-c-plain "${SHELLCMD} (core.pager = sh \$'p', local configuration, set in .git/config)" p core.pager "sh \$'p'"
# Each kind of shell syntax on its own (the parts earlier hand mutants took out), and single-quote joins.
setting_at cfg-shell-subshell "${SHELLCMD} (core.pager = (sh p.sh), local configuration, set in .git/config)" p.sh core.pager '(sh p.sh)'
setting_at cfg-shell-backquote "${SHELLCMD} (core.pager = less \`sh p.sh\`, local configuration, set in .git/config)" p.sh core.pager 'less `sh p.sh`'
setting_at cfg-shell-substitution "${SHELLCMD} (core.pager = less \$(sh p.sh), local configuration, set in .git/config)" p.sh core.pager 'less $(sh p.sh)'
setting_at cfg-shell-newline "${SHELLCMD} (core.pager = less"$'\n'"sh p.sh, local configuration, set in .git/config)" p.sh core.pager "less"$'\n'"sh p.sh"
setting_at cfg-shell-param-default "${SHELLCMD} (core.pager = sh \${X:-p.sh}, local configuration, set in .git/config)" p.sh core.pager 'sh ${X:-p.sh}'
setting_at cfg-quote-join-single "git runs a command from the folder (core.pager = sh 'p''.sh', local configuration, set in .git/config)" p.sh core.pager "sh 'p''.sh'"
# Quotes are taken out before the words are read, as the shell joins "build"".sh" into build.sh.
mkrepo "${P}/cfg-quote-join"; : >"${P}/cfg-quote-join/build.sh"; "${REAL_GIT}" -C "${P}/cfg-quote-join" config filter.x.clean 'sh "build"".sh"'
setting_refused cfg-quote-join "git runs a command from the folder (filter.x.clean = sh \"build\"\".sh\", local configuration, set in .git/config)"
# Your own configuration: a relative core.hooksPath is taken in each repository's folder; a configuration file in it.
printf '[core]\n\thooksPath = .githooks\n' >"${TMP_DIR}/relative-hooks.gitconfig"
mkrepo "${P}/cfg-global-hooks"
GIT_CONFIG_GLOBAL="${TMP_DIR}/relative-hooks.gitconfig" setting_refused cfg-global-hooks "git runs its hooks from the folder (core.hooksPath = .githooks, global configuration, set in ${TMP_DIR}/relative-hooks.gitconfig)"
mkrepo "${P}/cfg-global-file"; printf '[user]\n\tname = t\n' >"${P}/cfg-global-file/team.gitconfig"
GIT_CONFIG_GLOBAL="${P}/cfg-global-file/team.gitconfig" refused_exact cfg-global-file "git reads its global configuration from a file in the folder (${P}/cfg-global-file/team.gitconfig), ${SETTING_WHY}; move that file out of the folder" --project "${P}/cfg-global-file"
# The scope split: yours and the system's are read for what git runs on its own. An alias of yours runs only when you
# type it, so a "!" alias and a pager there are accepted; a setting git runs by itself that names a file in the folder
# (by a relative path, taken in the repository's folder, or an absolute one) is refused, naming its scope and file.
global_cfg() { # global_cfg NAME KEY VALUE [KEY VALUE...]: writes TMP_DIR/NAME.gitconfig with those settings
  local f="${TMP_DIR}/$1.gitconfig"; shift; : >"${f}"
  while [[ $# -gt 1 ]]; do "${REAL_GIT}" config -f "${f}" "$1" "$2"; shift 2; done
}
mkrepo "${P}/cfg-global-alias-ok"
global_cfg alias-ok alias.lg '!git log --oneline | head' core.pager 'less -FRX'
GIT_CONFIG_GLOBAL="${TMP_DIR}/alias-ok.gitconfig" run "${S}/cfg-global-alias-ok" --project "${P}/cfg-global-alias-ok"
check "(P6c) cfg-global-alias-ok: your own \"!\" alias and pager are accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-global-alias-ok" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-global-alias-ok" ]]'
global_setting() { # global_setting LABEL WANT KEY VALUE: the repo P/LABEL, with KEY = VALUE in your configuration, is refused
  mkrepo "${P}/$1"; global_cfg "$1" "$3" "$4"
  GIT_CONFIG_GLOBAL="${TMP_DIR}/$1.gitconfig" setting_refused "$1" "$2"
}
GLOBAL_AT() { printf 'global configuration, set in %s' "${TMP_DIR}/$1.gitconfig"; }
global_setting cfg-global-hookspath-abs "git runs its hooks from the folder (core.hooksPath = ${P}/cfg-global-hookspath-abs/.githooks, $(GLOBAL_AT cfg-global-hookspath-abs))" core.hooksPath "${P}/cfg-global-hookspath-abs/.githooks"
global_setting cfg-global-fsmonitor-rel "git runs a command from the folder (core.fsmonitor = tools/fsmon.sh, $(GLOBAL_AT cfg-global-fsmonitor-rel))" core.fsmonitor tools/fsmon.sh
global_setting cfg-global-fsmonitor-abs "git runs a command from the folder (core.fsmonitor = ${P}/cfg-global-fsmonitor-abs/tools/fsmon.sh, $(GLOBAL_AT cfg-global-fsmonitor-abs))" core.fsmonitor "${P}/cfg-global-fsmonitor-abs/tools/fsmon.sh"
# A hook set in your configuration runs on its own (git status, commit, checkout): refused when it names the folder.
mkrepo "${P}/cfg-global-hook-command"; global_cfg cfg-global-hook-command hook.lint.command ./tools/lint.sh hook.lint.event pre-commit
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-hook-command.gitconfig" setting_refused cfg-global-hook-command "git runs a command from the folder (hook.lint.command = ./tools/lint.sh, $(GLOBAL_AT cfg-global-hook-command))"
global_setting cfg-global-pager-unchecked "${SHELLCMD} (core.pager = less \$(cat tools/x), $(GLOBAL_AT cfg-global-pager-unchecked))" core.pager 'less $(cat tools/x)'
# A pipeline in yours (diff-so-fancy's documented pager) is read a part at a time: accepted when no part names the
# folder; refused when one does, or when a part is empty.
mkrepo "${P}/cfg-global-pager-pipe-ok"; global_cfg cfg-global-pager-pipe-ok core.pager 'diff-so-fancy | less --tabs=4 -RFX'
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-pager-pipe-ok.gitconfig" run "${S}/cfg-global-pager-pipe-ok" --project "${P}/cfg-global-pager-pipe-ok"
check "(P6c) cfg-global-pager-pipe-ok: your pager diff-so-fancy | less --tabs=4 -RFX is accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-global-pager-pipe-ok" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-global-pager-pipe-ok" ]]'
global_setting cfg-global-pager-pipe-in "git runs a command from the folder (core.pager = diff-so-fancy | tools/pager.sh, $(GLOBAL_AT cfg-global-pager-pipe-in))" core.pager 'diff-so-fancy | tools/pager.sh'
global_setting cfg-global-pager-pipe-empty "${SHELLCMD} (core.pager = less ||, $(GLOBAL_AT cfg-global-pager-pipe-empty))" core.pager 'less ||'
global_setting cfg-global-shell-ifs "${SHELLCMD} (core.pager = sh\${IFS}p.sh, $(GLOBAL_AT cfg-global-shell-ifs))" core.pager 'sh${IFS}p.sh'
# A configuration git can't read (here your own; the repository's own fails the index read before this).
printf '[core\n' >"${TMP_DIR}/broken.gitconfig"; mkrepo "${P}/cfg-unreadable"
GIT_CONFIG_GLOBAL="${TMP_DIR}/broken.gitconfig" refused_exact cfg-unreadable "its git configuration can't be read (git config --list failed); install git, or fix the configuration so git can read it" --project "${P}/cfg-unreadable"
# Your configuration at a path with an accented letter (git quotes such a path unless asked not to): not in the folder.
ACCENTED="${TMP_DIR}/caf$(printf '\303\251')"; mkdir -p "${ACCENTED}"; printf '[user]\n\tname = t\n' >"${ACCENTED}/g.gitconfig"; mkrepo "${P}/cfg-accented"
GIT_CONFIG_GLOBAL="${ACCENTED}/g.gitconfig" run "${S}/cfg-accented" --project "${P}/cfg-accented"
check "(P6c) your configuration at a path with an accented letter isn't taken for a file in the folder" '[[ "${rc}" == 0 && "$(value "${S}/cfg-accented" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-accented" ]]'
# Settings that point elsewhere, or name no file in the folder (as git-lfs and a merge tool set them): accepted.
mkrepo "${P}/cfg-outside"
for kv in "core.hooksPath=/usr/local/share/git-hooks" "core.fsmonitor=true" "core.sshCommand=ssh -i ~/.ssh/id_ed25519" "filter.lfs.clean=git-lfs clean -- %f" "filter.lfs.process=git-lfs filter-process" "include.path=~/.gitconfig-extra" "mergetool.x.cmd=/opt/tools/merge.sh \"\$LOCAL\" \"\$REMOTE\"" "mergetool.y.cmd=/opt/tools/merge.sh \"\${LOCAL}\" \"\${REMOTE}\"" "alias.st=status" "core.pager=less -R"; do
  "${REAL_GIT}" -C "${P}/cfg-outside" config "${kv%%=*}" "${kv#*=}"
done
run "${S}/cfg-outside" --project "${P}/cfg-outside"
check "(P6c) settings that point outside the folder, or name no file in it, are accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-outside" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-outside" ]]'
# One rule for every path git trusts: followed a part at a time, every link followed, the last part's included, a part
# not made yet kept as written; it is in the folder when any step of it is. These are its cases.
FILE_WHY="${SETTING_WHY}; move that file out of the folder"
# Your configuration file a link into the folder: GIT_CONFIG_GLOBAL, a stowed ~/.gitconfig, a linked XDG git/config,
# and a link whose target isn't made yet (the agent could make it).
mkrepo "${P}/cfg-global-file-link"; printf '[user]\n\tname = t\n' >"${P}/cfg-global-file-link/team.gitconfig"; ln -s "${P}/cfg-global-file-link/team.gitconfig" "${TMP_DIR}/stow.gitconfig"
GIT_CONFIG_GLOBAL="${TMP_DIR}/stow.gitconfig" refused_exact cfg-global-file-link "git reads its global configuration from a file in the folder (${TMP_DIR}/stow.gitconfig, which leads to team.gitconfig in the folder), ${FILE_WHY}" --project "${P}/cfg-global-file-link"
mkrepo "${P}/cfg-global-stow"; printf '[user]\n\tname = t\n' >"${P}/cfg-global-stow/team.gitconfig"; ln -s ../projects/cfg-global-stow/team.gitconfig "${HOME}/.gitconfig"
refused_exact cfg-global-stow "git reads its global configuration from a file in the folder (${HOME}/.gitconfig, which leads to team.gitconfig in the folder), ${FILE_WHY}" --project "${P}/cfg-global-stow"
rm -f "${HOME}/.gitconfig"
mkrepo "${P}/cfg-global-xdg-link"; mkdir -p "${HOME}/.config/git"; ln -s "${P}/cfg-global-xdg-link/git.config" "${HOME}/.config/git/config"; printf '[user]\n\tname = t\n' >"${P}/cfg-global-xdg-link/git.config"
refused_exact cfg-global-xdg-link "git reads its global configuration from a file in the folder (${HOME}/.config/git/config, which leads to git.config in the folder), ${FILE_WHY}" --project "${P}/cfg-global-xdg-link"
rm -rf "${HOME}/.config/git"
mkrepo "${P}/cfg-global-file-dangling"; ln -s "${P}/cfg-global-file-dangling/later.gitconfig" "${TMP_DIR}/dangling.gitconfig"
GIT_CONFIG_GLOBAL="${TMP_DIR}/dangling.gitconfig" refused_exact cfg-global-file-dangling "git reads its global configuration from a file in the folder (${TMP_DIR}/dangling.gitconfig, which leads to later.gitconfig in the folder), ${FILE_WHY}" --project "${P}/cfg-global-file-dangling"
# An include of yours, a link into the folder; a command of yours, ~/bin/fsmon, a link to a script in it.
mkdir -p "${P}/cfg-global-include-link"; printf '[user]\n\tname = t\n' >"${P}/cfg-global-include-link/x.gitconfig"; ln -s "${P}/cfg-global-include-link/x.gitconfig" "${TMP_DIR}/inc-link.gitconfig"
global_setting cfg-global-include-link "git reads configuration from the folder (include.path = ${TMP_DIR}/inc-link.gitconfig, $(GLOBAL_AT cfg-global-include-link))" include.path "${TMP_DIR}/inc-link.gitconfig"
mkrepo "${P}/cfg-global-fsmonitor-link"; mkdir -p "${P}/cfg-global-fsmonitor-link/tools" "${HOME}/bin"; : >"${P}/cfg-global-fsmonitor-link/tools/fsmon.sh"; ln -s "${P}/cfg-global-fsmonitor-link/tools/fsmon.sh" "${HOME}/bin/fsmon"
global_cfg cfg-global-fsmonitor-link core.fsmonitor '~/bin/fsmon'
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-fsmonitor-link.gitconfig" setting_refused cfg-global-fsmonitor-link "git runs a command from the folder (core.fsmonitor = ~/bin/fsmon, $(GLOBAL_AT cfg-global-fsmonitor-link))"
rm -f "${HOME}/bin/fsmon"
# A program git runs, found on PATH: refused when the shell would look in a folder of the project before it finds it
# (even before the agent puts it there); accepted when it is found first elsewhere.
mkrepo "${P}/cfg-global-path-program"; mkdir -p "${P}/cfg-global-path-program/bin"; global_cfg cfg-global-path-program core.pager 'mypager -R'
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-path-program.gitconfig" PATH="${P}/cfg-global-path-program/bin:${PATH}" refused_exact cfg-global-path-program "git runs a command the shell would look for in the folder (core.pager = mypager -R, $(GLOBAL_AT cfg-global-path-program); your PATH holds ${P}/cfg-global-path-program/bin, which leads to bin/mypager in the folder), ${SETTING_WHY}; take ${P}/cfg-global-path-program/bin off PATH, or give core.pager the program's full path" --project "${P}/cfg-global-path-program"
# A relative PATH entry is a folder in the project wherever git runs the program: refused.
mkrepo "${P}/cfg-global-path-relative"; global_cfg cfg-global-path-relative core.pager 'mypager -R'
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-path-relative.gitconfig" PATH="relbin:${PATH}" refused_exact cfg-global-path-relative "git runs a command the shell would look for in the folder (core.pager = mypager -R, $(GLOBAL_AT cfg-global-path-relative); your PATH holds relbin, which leads to relbin/mypager in the folder), ${SETTING_WHY}; take relbin off PATH, or give core.pager the program's full path" --project "${P}/cfg-global-path-relative"
# The program is this smoke's own stand-in, in a folder of its own ahead of the project's on PATH (no host program).
mkrepo "${P}/cfg-global-path-after"; mkdir -p "${P}/cfg-global-path-after/bin" "${TMP_DIR}/path-after"; global_cfg cfg-global-path-after core.pager 'sealpager -R'
printf '#!/bin/sh\ncat\n' >"${TMP_DIR}/path-after/sealpager"; chmod +x "${TMP_DIR}/path-after/sealpager"
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-path-after.gitconfig" PATH="${TMP_DIR}/path-after:${PATH}:${P}/cfg-global-path-after/bin" run "${S}/cfg-global-path-after" --project "${P}/cfg-global-path-after"
check "(P6c) cfg-global-path-after: a program found on PATH before a folder of the project is accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-global-path-after" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-global-path-after" ]]'
# The repository's own: an include of a link in .git to a file in the tree; a command that is a link in .git to a
# script in the tree; a hooks folder that is a link, outside, whose target in the folder isn't made yet.
mkrepo "${P}/cfg-include-git-link"; printf '[user]\n\tname = t\n' >"${P}/cfg-include-git-link/team.gitconfig"; ln -s ../team.gitconfig "${P}/cfg-include-git-link/.git/link.gitconfig"; "${REAL_GIT}" -C "${P}/cfg-include-git-link" config include.path link.gitconfig
setting_refused cfg-include-git-link "git reads configuration from the folder (include.path = link.gitconfig, local configuration, set in .git/config)"
mkrepo "${P}/cfg-fsmonitor-git-link"; mkdir -p "${P}/cfg-fsmonitor-git-link/tools"; : >"${P}/cfg-fsmonitor-git-link/tools/fsmon.sh"; ln -s ../tools/fsmon.sh "${P}/cfg-fsmonitor-git-link/.git/fsmon"; "${REAL_GIT}" -C "${P}/cfg-fsmonitor-git-link" config core.fsmonitor .git/fsmon
setting_refused cfg-fsmonitor-git-link "git runs a command from the folder (core.fsmonitor = .git/fsmon, local configuration, set in .git/config)"
ln -s "${P}/cfg-hookspath-dangling/later-hooks" "${PARENT}/hl-dangling"
setting cfg-hookspath-dangling "git runs its hooks from the folder (core.hooksPath = ${PARENT}/hl-dangling, local configuration, set in .git/config)" core.hooksPath "${PARENT}/hl-dangling"
# The repository's worktree file a link into the folder, its target not made yet (git doesn't list a file it can't read).
mkrepo "${P}/cfg-worktree-file-link"; ln -s ../wt.gitconfig "${P}/cfg-worktree-file-link/.git/config.worktree"
refused_exact cfg-worktree-file-link "git reads its worktree configuration from a file in the folder (${P}/cfg-worktree-file-link/.git/config.worktree, which leads to wt.gitconfig in the folder), ${FILE_WHY}" --project "${P}/cfg-worktree-file-link"
# A credential helper "store" is git's own git-credential-store, found in git's folder before PATH's: accepted with a
# folder of the project on PATH.
mkrepo "${P}/cfg-global-credential-helper"; mkdir -p "${P}/cfg-global-credential-helper/bin"; global_cfg cfg-global-credential-helper credential.helper store
GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-credential-helper.gitconfig" PATH="${P}/cfg-global-credential-helper/bin:${PATH}" run "${S}/cfg-global-credential-helper" --project "${P}/cfg-global-credential-helper"
check "(P6c) cfg-global-credential-helper: credential.helper = store, git's own, is accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-global-credential-helper" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-global-credential-helper" ]]'
# On a case-insensitive disk, the folder named in another case is the folder (identity, not text).
if [[ -n "${CASELESS}" ]]; then
  upper_p="$(printf '%s' "${P}/cfg-hookspath-case" | tr '[:lower:]' '[:upper:]')"
  setting cfg-hookspath-case "git runs its hooks from the folder (core.hooksPath = ${upper_p}/hooks, local configuration, set in .git/config)" core.hooksPath "${upper_p}/hooks"
fi
# A link outside the folder to a file outside it: accepted.
mkrepo "${P}/cfg-link-outside"; printf '[user]\n\tname = t\n' >"${TMP_DIR}/real-outside.gitconfig"; ln -s "${TMP_DIR}/real-outside.gitconfig" "${TMP_DIR}/link-outside.gitconfig"
GIT_CONFIG_GLOBAL="${TMP_DIR}/link-outside.gitconfig" run "${S}/cfg-link-outside" --project "${P}/cfg-link-outside"
check "(P6c) cfg-link-outside: your configuration a link to a file outside the folder is accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-link-outside" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-link-outside" ]]'
# $@ and the other special parameters are plain words (AWS CodeCommit's documented credential helper); a quoted path
# with a space is one word (Sublime Text's); an option's value is read on its own (ssh's ControlPath).
for cl in "credential-args|credential.helper|!aws codecommit credential-helper \$@" "editor-quoted|core.editor|'/Applications/Sublime Text.app/Contents/SharedSupport/bin/subl' -n -w" "ssh-controlpath|core.sshCommand|ssh -o ControlPath=~/.ssh/cm-%r@%h:%p"; do
  IFS='|' read -r cl_label cl_key cl_value <<<"${cl}"
  mkrepo "${P}/cfg-global-${cl_label}"; global_cfg "cfg-global-${cl_label}" "${cl_key}" "${cl_value}"
  GIT_CONFIG_GLOBAL="${TMP_DIR}/cfg-global-${cl_label}.gitconfig" run "${S}/cfg-global-${cl_label}" --project "${P}/cfg-global-${cl_label}"
  check "(P6c) cfg-global-${cl_label}: ${cl_key} = ${cl_value} is accepted" '[[ "${rc}" == 0 && "$(value "${S}/cfg-global-${cl_label}" MINDSTONE_PROJECT_DIR)" == "${P}/cfg-global-${cl_label}" ]]'
done
# Each part of a pipeline of yours is held to the shell-syntax rule (a substitution in the second part).
global_setting cfg-global-pager-pipe-unchecked "${SHELLCMD} (core.pager = diff-so-fancy | less \$(cat tools/x), $(GLOBAL_AT cfg-global-pager-pipe-unchecked))" core.pager 'diff-so-fancy | less $(cat tools/x)'
# An option's value naming a file in the folder is read as a path (NAME=value; #613).
global_setting cfg-global-ssh-option-value "git runs a command from the folder (core.sshcommand = ssh -o IdentityAgent=./tools/agent.sock, $(GLOBAL_AT cfg-global-ssh-option-value))" core.sshCommand 'ssh -o IdentityAgent=./tools/agent.sock'
# Your configuration file a link into a loop of links: 40 links count as in (fail closed; #613).
mkrepo "${P}/cfg-global-file-loop"; ln -s "${TMP_DIR}/loop-b.gitconfig" "${TMP_DIR}/loop-a.gitconfig"; ln -s "${TMP_DIR}/loop-a.gitconfig" "${TMP_DIR}/loop-b.gitconfig"
GIT_CONFIG_GLOBAL="${TMP_DIR}/loop-a.gitconfig" refused cfg-global-file-loop "): git reads its global configuration from a file in the folder (${TMP_DIR}/loop-a.gitconfig, which leads to ${TMP_DIR}/loop-" --project "${P}/cfg-global-file-loop"
rm -f "${TMP_DIR}/loop-a.gitconfig" "${TMP_DIR}/loop-b.gitconfig"
# The worktree's own configuration is the repository's: a "!" alias there is refused, naming that scope.
mkrepo "${P}/cfg-worktree-alias"; "${REAL_GIT}" -C "${P}/cfg-worktree-alias" config extensions.worktreeConfig true; "${REAL_GIT}" -C "${P}/cfg-worktree-alias" config --worktree alias.x '!sh p'
setting_refused cfg-worktree-alias "git runs an alias through the shell at the top of the folder (alias.x = !sh p, worktree configuration, set in .git/config.worktree)"
# A $"..." quote can't be checked.
setting_at cfg-shell-locale-quote "${SHELLCMD} (core.pager = sh \$\"p\", local configuration, set in .git/config)" p core.pager 'sh $"p"'
# git older than 2.26 can't say where each setting comes from: the refusal says so.
mkrepo "${P}/cfg-old-git"
STUB_GIT_VERSION=2.25.1 GIT_CONFIG_GLOBAL="${TMP_DIR}/broken.gitconfig" refused_exact cfg-old-git "its git configuration can't be checked: git 2.25 is older than 2.26, which can't say where each setting comes from (git config --show-scope); update git" --project "${P}/cfg-old-git"
# The folder's device and inode (what .env records for doctor) can't be read: refused, naming it, not stopped silently.
mkrepo "${P}/ino-unreadable"
STUB_STAT_INO_FAILS="${P}/ino-unreadable" refused_exact ino-unreadable "its device and inode can't be read" --project "${P}/ino-unreadable"
# A hook that is itself in the folder: a hook that is a link to a file there (made or not), or the hooks folder a link
# to a folder there. Refused, as core.hooksPath there is.
HOOK_LINK_FIX="replace the link with a copy of what it points to, or remove it"
mkrepo "${P}/hooks-link"; mkdir -p "${P}/hooks-link/scripts"; printf '#!/bin/sh\n' >"${P}/hooks-link/scripts/pre-commit"; ln -s ../../scripts/pre-commit "${P}/hooks-link/.git/hooks/pre-commit"
refused_exact hooks-link "git runs its hooks from the folder (.git/hooks/pre-commit leads to scripts/pre-commit in the folder), ${SETTING_WHY}; ${HOOK_LINK_FIX}" --project "${P}/hooks-link"
mkrepo "${P}/hooks-link-dangling"; ln -s ../../scripts/later "${P}/hooks-link-dangling/.git/hooks/pre-push"
refused_exact hooks-link-dangling "git runs its hooks from the folder (.git/hooks/pre-push leads to scripts/later in the folder), ${SETTING_WHY}; ${HOOK_LINK_FIX}" --project "${P}/hooks-link-dangling"
mkrepo "${P}/hooks-dir-link"; mkdir -p "${P}/hooks-dir-link/githooks"; rm -rf "${P}/hooks-dir-link/.git/hooks"; ln -s ../githooks "${P}/hooks-dir-link/.git/hooks"
refused_exact hooks-dir-link "git runs its hooks from the folder (.git/hooks leads to githooks in the folder), ${SETTING_WHY}; ${HOOK_LINK_FIX}" --project "${P}/hooks-dir-link"
# Hook managers in .git/hooks (pre-commit, lefthook, husky, lint-staged) run commands listed in files the agent can edit:
# not refused, each named at approval with the file it reads. A *.sample hook, or one git can't run, is not named.
# mkhooks KIND DIR: puts a hook manager's hooks in DIR/.git/hooks, as its installer writes them (the lines that name it),
# and the file it reads at DIR's top. Nothing here runs them.
mkhooks() {
  local h="$2/.git/hooks" k
  mkdir -p "${h}"
  case "$1" in
    pre-commit) printf '#!/usr/bin/env bash\n# File generated by pre-commit: https://pre-commit.com\n# start templated\nINSTALL_PYTHON=/usr/bin/python3\nARGS=(hook-impl --config=.pre-commit-config.yaml --hook-type=pre-commit)\n# end templated\n' >"${h}/pre-commit"; printf 'repos: []\n' >"$2/.pre-commit-config.yaml" ;;
    lefthook) for k in pre-commit pre-push; do printf '#!/bin/sh\ncall_lefthook()\n{\n  lefthook "$@"\n}\ncall_lefthook run "%s" "$@"\n' "${k}" >"${h}/${k}"; done; printf 'pre-commit:\n  commands: {}\n' >"$2/lefthook.yml" ;;
    husky4) printf '#!/bin/sh\n# husky\n# Hook created by Husky v4.3.8 (https://github.com/typicode/husky#readme)\n. "$(dirname "$0")/husky.sh"\n' >"${h}/pre-commit"; printf '{"name":"x","husky":{"hooks":{"pre-commit":"npm test"}}}\n' >"$2/package.json" ;;
    husky) printf '#!/usr/bin/env sh\n# husky\n. "$(dirname -- "$0")/../../.husky/commit-msg"\n' >"${h}/commit-msg"; mkdir -p "$2/.husky"; printf 'npx commitlint --edit "$1"\n' >"$2/.husky/commit-msg" ;;
    lint-staged) printf '#!/bin/sh\nnpx lint-staged\n' >"${h}/pre-commit"; printf '{"*.js":"eslint"}\n' >"$2/.lintstagedrc.json" ;;
    sample-only) printf '#!/bin/sh\n# https://pre-commit.com hook-impl\n' >"${h}/pre-commit.sample"; printf '#!/bin/sh\nlefthook run pre-push\n' >"${h}/pre-push" ;;
    pre-commit-config) printf '#!/usr/bin/env bash\n# File generated by pre-commit: https://pre-commit.com\nARGS=(hook-impl --config=tools/pc.yaml --hook-type=pre-commit)\n' >"${h}/pre-commit"; mkdir -p "$2/tools"; printf 'repos: []\n' >"$2/tools/pc.yaml" ;;
    exec-script) printf '#!/bin/sh\nexec ./scripts/pre-commit "$@"\n' >"${h}/pre-commit"; mkdir -p "$2/scripts"; printf '#!/bin/sh\n' >"$2/scripts/pre-commit" ;;
    source-script) printf '#!/bin/sh\n. "$(dirname "$0")/../../scripts/hooks.sh"\n' >"${h}/pre-commit"; mkdir -p "$2/scripts"; printf 'true\n' >"$2/scripts/hooks.sh" ;;
    npm-test) printf '#!/bin/sh\nnpm test --silent\n' >"${h}/pre-commit"; printf '{"scripts":{"test":"node t.js"}}\n' >"$2/package.json" ;;
    make-check) printf '#!/bin/sh\nmake -s check\n' >"${h}/pre-push"; printf 'check:\n\ttrue\n' >"$2/Makefile" ;;
    npm-pre-commit) printf '#!/usr/bin/env bash\nHAS_NODE=`which node 2> /dev/null`\n"$HAS_NODE" "$("$HAS_NODE" -e "console.log(require.resolve('"'"'pre-commit'"'"'))")"\n' >"${h}/pre-commit"; printf '{"pre-commit":["test"]}\n' >"$2/package.json" ;;
    yorkie) printf '#!/bin/sh\n#yorkie 2.0.0\nnode "./node_modules/yorkie/src/runner.js" pre-commit\n' >"${h}/pre-commit"; printf '{"gitHooks":{"pre-commit":"npm test"}}\n' >"$2/package.json" ;;
    captainhook) printf '#!/bin/sh\n# installed by CaptainHook\nvendor/bin/captainhook $INTERACTIVE --configuration=captainhook.json --bootstrap=vendor/autoload.php hook:pre-commit "$@" <&0\n' >"${h}/pre-commit"; printf '{}\n' >"$2/captainhook.json" ;;
    hk) printf '#!/bin/sh\ntest "${HK:-1}" = "0" || exec hk run pre-commit "$@"\n' >"${h}/pre-commit"; printf 'amends "x"\n' >"$2/hk.pkl" ;;
    plain) printf '#!/bin/sh\n/usr/local/bin/gitleaks protect --staged\n' >"${h}/pre-commit" ;;
    lfs-only) printf '#!/bin/sh\ncommand -v git-lfs >/dev/null 2>&1 || { printf >&2 "\\n%%s\\n\\n" "This repository is configured for Git LFS but git-lfs was not found on your path."; exit 2; }\ngit lfs pre-push "$@"\n' >"${h}/pre-push" ;;
  esac
  for k in "${h}"/*; do [[ "${k}" == */pre-push && "$1" == sample-only ]] && chmod a-x "${k}" || chmod a+x "${k}"; done
}
hooks_leg() { # hooks_leg LABEL KIND [WANT]: the repo P/LABEL with KIND's hooks is accepted, warning WANT (none without it)
  local hl_label="$1" hl_want="${3:-}"
  mkrepo "${P}/${hl_label}"; mkhooks "$2" "${P}/${hl_label}"
  run "${S}/${hl_label}" --project "${P}/${hl_label}"
  if [[ -n "${hl_want}" ]]; then
    check "(P6h) ${hl_label}: accepted, warning: ${hl_want}" '[[ "${rc}" == 0 && "$(value "${S}/${hl_label}" MINDSTONE_PROJECT_DIR)" == "${P}/${hl_label}" && "${out}" == *"Project folder ${P}/${hl_label}: ${hl_want}. Read the agent"* ]]'
  else
    check "(P6h) ${hl_label}: accepted, with no hook warning" '[[ "${rc}" == 0 && "$(value "${S}/${hl_label}" MINDSTONE_PROJECT_DIR)" == "${P}/${hl_label}" && "${out}" != *"the agent can edit"* && "${out}" != *"can'"'"'t be checked (.git/hooks"* ]]'
  fi
}
hooks_leg hooks-pre-commit pre-commit "git commit in this folder runs the commands listed in .pre-commit-config.yaml, which the agent can edit (pre-commit, from .git/hooks: pre-commit)"
hooks_leg hooks-lefthook lefthook "git commit and git push in this folder run the commands listed in lefthook.yml, which the agent can edit (lefthook, from .git/hooks: pre-commit, pre-push)"
hooks_leg hooks-husky4 husky4 "git commit in this folder runs the commands listed in package.json (its \"husky\" section), which the agent can edit (husky, from .git/hooks: pre-commit)"
hooks_leg hooks-husky husky "git commit in this folder runs the commands listed in .husky/commit-msg, which the agent can edit (husky, from .git/hooks: commit-msg)"
hooks_leg hooks-lint-staged lint-staged "git commit in this folder runs the commands listed in .lintstagedrc.json, which the agent can edit (lint-staged, from .git/hooks: pre-commit)"
hooks_leg hooks-sample-only sample-only
hooks_leg hooks-pre-commit-config pre-commit-config "git commit in this folder runs the commands listed in tools/pc.yaml, which the agent can edit (pre-commit, from .git/hooks: pre-commit)"
# Other hook managers, and hooks that run files in the folder themselves: named by what they run.
hooks_leg hooks-npm-pre-commit npm-pre-commit "git commit in this folder runs the commands listed in package.json (its \"pre-commit\" section), which the agent can edit (pre-commit (npm), from .git/hooks: pre-commit)"
hooks_leg hooks-yorkie yorkie "git commit in this folder runs the commands listed in package.json (its \"gitHooks\" section), which the agent can edit (yorkie, from .git/hooks: pre-commit)"
hooks_leg hooks-captainhook captainhook "git commit in this folder runs the commands listed in captainhook.json, which the agent can edit (CaptainHook, from .git/hooks: pre-commit)"
hooks_leg hooks-hk hk "git commit in this folder runs the commands listed in hk.pkl, which the agent can edit (hk, from .git/hooks: pre-commit)"
hooks_leg hooks-exec-script exec-script "git commit in this folder runs scripts/pre-commit, which the agent can edit (from .git/hooks: pre-commit)"
hooks_leg hooks-source-script source-script "git commit in this folder runs scripts/hooks.sh, which the agent can edit (from .git/hooks: pre-commit)"
hooks_leg hooks-npm-test npm-test "git commit in this folder runs the commands listed in package.json (its \"scripts\" section), which the agent can edit (npm, from .git/hooks: pre-commit)"
hooks_leg hooks-make-check make-check "git push in this folder runs the commands listed in Makefile, which the agent can edit (make, from .git/hooks: pre-push)"
hooks_leg hooks-plain plain "git commit in this folder runs .git/hooks/pre-commit, which can run files the agent can edit (from .git/hooks: pre-commit)"
hooks_leg hooks-lfs-only lfs-only
# The hooks folder git uses: your core.hooksPath (outside the folder) is read, not .git/hooks.
mkrepo "${P}/hooks-global-hookspath"; mkhooks lefthook "${TMP_DIR}/ghp"; rm -rf "${TMP_DIR}/ghp/.git/hooks/pre-push" "${TMP_DIR}/ghp/lefthook.yml"; printf 'pre-commit: {}\n' >"${P}/hooks-global-hookspath/lefthook.yml"
global_cfg hooks-global-hookspath core.hooksPath "${TMP_DIR}/ghp/.git/hooks"
GIT_CONFIG_GLOBAL="${TMP_DIR}/hooks-global-hookspath.gitconfig" run "${S}/hooks-global-hookspath" --project "${P}/hooks-global-hookspath"
check "(P6h) hooks-global-hookspath: your core.hooksPath's hooks are named, from that folder" '[[ "${rc}" == 0 && "${out}" == *"Project folder ${P}/hooks-global-hookspath: git commit in this folder runs the commands listed in lefthook.yml, which the agent can edit (lefthook, from ${TMP_DIR}/ghp/.git/hooks: pre-commit). Read the agent"* ]]'
mkrepo "${P}/hooks-unreadable"; mkhooks pre-commit "${P}/hooks-unreadable"; chmod 000 "${P}/hooks-unreadable/.git/hooks"
run "${S}/hooks-unreadable" --project "${P}/hooks-unreadable"
chmod 755 "${P}/hooks-unreadable/.git/hooks"
check "(P6h) hooks-unreadable: accepted, warning that the hooks can't be checked" '[[ "${rc}" == 0 && "${out}" == *"Project folder ${P}/hooks-unreadable: whether a git hook in .git/hooks runs commands from files the agent can edit can'"'"'t be checked"* ]]'
# Windows through WSL waits for the Windows test, as install-stack.ps1's -Project does.
WSL_DISTRO_NAME=Ubuntu run "${S}/fresh-wsl" --project "${GAME}"
check "(P6) wsl: refused with the Windows message, nothing made" '[[ "${rc}" != 0 && "${out}" == *"A project folder isn'"'"'t supported on Windows yet; it needs its Windows test first. This is Windows (WSL): run the installer without --project for now, or with --no-project to remove one. Nothing was changed."* && ! -e "${S}/fresh-wsl" ]]'
kept="$(files_hash "${A}")"
WSL_DISTRO_NAME=Ubuntu run "${A}"
check "(P6) wsl: a stored folder is refused the same way, nothing changed" '[[ "${rc}" != 0 && "${out}" == *"it needs its Windows test first. This is Windows (WSL)"* && "$(files_hash "${A}")" == "${kept}" ]]'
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
# The owner's own home, from the real account database (getent on Linux, dscl on macOS): no stand-in for the database.
# HOME is a stand-in, so that the refusal has to come from the database: a new folder under /var/tmp, outside the real
# home wherever TMPDIR is. A stand-in under TMPDIR is inside the real home when TMPDIR is (a TMPDIR in the home, as on
# a CI runner or a build box), and the installer then refuses the home for holding the stand-in, naming that instead.
REAL_HOME_P="$(cd -P "${REAL_HOME}" && pwd -P)"
standin_home() { cd -P "$(mktemp -d /var/tmp/mindstone-project-home.XXXXXX)" && pwd -P; }
# outside_real_home DIR: DIR is neither the real home nor inside it, and doesn't hold it.
outside_real_home() { [[ "$1/" != "${REAL_HOME_P}/"* && "${REAL_HOME_P}/" != "$1/"* ]]; }
own_home_leg() { # own_home_leg NAME [TMPDIR]: --project the real home, with a fresh stand-in HOME; sets standin, rc, out
  local name="$1" tmp="${2:-${TMPDIR:-/tmp}}"
  standin="$(TMPDIR="${tmp}" standin_home)"; STANDINS+=("${standin}")
  rc=0; out="$(TMPDIR="${tmp}" PATH="${STUB}:${PATH}" HOME="${standin}" bash "${INSTALLER}" --dir "${S}/${name}" --source "${ROOT}" --console-source "${CON}" --ref "${SHA}" --without-updater --admin-email owner@example.com --console-port "${CPORT}" --gateway-port "${GPORT}" --project "${REAL_HOME}" </dev/null 2>&1)" || rc=$?
}
own_home_leg realdb
check "(P6) your own home, read from this machine's account database, is refused" 'outside_real_home "${standin}" && [[ "${rc}" != 0 && "${out}" == *"it is a home folder (${REAL_HOME_P})"* && ! -e "${S}/realdb" ]]'
IN_HOME_TMP="$(cd -P "$(mktemp -d "${REAL_HOME}/mindstone-project-smoke-tmp.XXXXXX")" && pwd -P)"
own_home_leg realdb-tmp-in-home "${IN_HOME_TMP}"
check "(P6) your own home is refused by its own name with TMPDIR inside it" 'outside_real_home "${standin}" && [[ "${rc}" != 0 && "${out}" == *"it is a home folder (${REAL_HOME_P})"* && ! -e "${S}/realdb-tmp-in-home" ]]'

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
check "(P7) --no-project removes compose.project.yml, the caseless file and the five keys" '[[ ! -e "${M}/compose.project.yml" && ! -e "${M}/compose.project-caseless.yml" && -z "$(value "${M}" MINDSTONE_PROJECT_DIR)$(value "${M}" MINDSTONE_SANDBOX_UID)$(value "${M}" MINDSTONE_SANDBOX_GID)$(value "${M}" MINDSTONE_PROJECT_CASELESS)$(value "${M}" MINDSTONE_PROJECT_ID)" ]]'
check "(P7) and the compose calls no longer carry it" '! grep "^docker compose " "${CALLS}" | grep -q "compose.project"'
# --no-project on an install whose approved folder is there: the folder is left exactly as it was.
N7="${S}/p7-no-project"
run "${N7}" --project "${GAME16}"
n7_approve_rc="${rc}"; n7_approved="$(value "${N7}" MINDSTONE_PROJECT_DIR)"
before_game16="$(tree_hash "${GAME16}")"
run "${N7}" --no-project
check "(P7) --no-project never touches the folder" '[[ "${n7_approve_rc}" == 0 && "${n7_approved}" == "${GAME16}" && "${rc}" == 0 && ! -e "${N7}/compose.project.yml" && "$(tree_hash "${GAME16}")" == "${before_game16}" ]]'
before_game="$(tree_hash "${GAME}")"
run "${A}" --uninstall
check "(P7) --uninstall stops the stack with the project's files, so the sandbox is found" '[[ "${rc}" == 0 ]] && grep "^docker compose " "${CALLS}" | grep -q "compose.project.yml.* down"'
check "(P7) --uninstall removes compose.project.yml and the five keys, and says a reinstall needs --project" '[[ ! -e "${A}/compose.project.yml" && ! -e "${A}/compose.project-caseless.yml" && -z "$(value "${A}" MINDSTONE_PROJECT_DIR)$(value "${A}" MINDSTONE_SANDBOX_UID)$(value "${A}" MINDSTONE_SANDBOX_GID)$(value "${A}" MINDSTONE_PROJECT_CASELESS)$(value "${A}" MINDSTONE_PROJECT_ID)" && "${out}" == *"a reinstall"*"needs --project again"* ]]'
check "(P7) --uninstall never touches the folder" '[[ "$(tree_hash "${GAME}")" == "${before_game}" ]]'

echo "== (P10) the compose files, read as text =="
CY="${ROOT}/deploy/docker/compose.yml"; PY_="${ROOT}/deploy/docker/compose.project.yml"; CL="${ROOT}/deploy/docker/compose.project-caseless.yml"
sandbox_block="$(awk '/^  sandbox:$/{on=1; next} on && /^  [a-z]/{exit} on' "${CY}")"
gateway_block="$(awk '/^  gateway:$/{on=1; next} on && /^  [a-z]/{exit} on' "${CY}")"
check "(P10) the sandbox runs as MINDSTONE_SANDBOX_UID:GID, 1000 by default" 'grep -qxF "    user: \"\${MINDSTONE_SANDBOX_UID:-1000}:\${MINDSTONE_SANDBOX_GID:-1000}\"" <<<"${sandbox_block}"'
check "(P10) it joins the gateway's group 1000" 'grep -qxF "    group_add: [\"1000\"]" <<<"${sandbox_block}"'
check "(P10) its /workspace tmpfs belongs to the same ids" 'grep -qF "/workspace:size=\${MINDSTONE_SANDBOX_WORKSPACE_SIZE:-1g},uid=\${MINDSTONE_SANDBOX_UID:-1000},gid=\${MINDSTONE_SANDBOX_GID:-1000}," <<<"${sandbox_block}"'
check "(P10) its limits are unchanged: read-only root, no capabilities, no new privileges, the sandbox network only" 'grep -qxF "    read_only: true" <<<"${sandbox_block}" && grep -qxF "    cap_drop: [ALL]" <<<"${sandbox_block}" && grep -qxF "      - no-new-privileges:true" <<<"${sandbox_block}" && grep -qxF "    networks: [sandbox]" <<<"${sandbox_block}"'
check "(P10) the sandbox's build takes no build argument" '! grep -qE "^      args:" <<<"${sandbox_block}"'
check "(P10) the gateway is told the folder" 'grep -qxF "      MINDSTONE_PROJECT_DIR: \${MINDSTONE_PROJECT_DIR:-}" <<<"${gateway_block}"'
check "(P10) the overlay binds the folder in long syntax at /workspace/project, never creating it" '[[ "$(grep -cE "^ +- type: bind$" "${PY_}")" == 2 && "$(grep -cE "^ +create_host_path: false$" "${PY_}")" == 2 ]] && grep -qxF "        target: /workspace/project" "${PY_}" && grep -qF "source: \${MINDSTONE_PROJECT_DIR:?" "${PY_}"'
check "(P10) and its .git read-only over it" 'awk "/target: \\/workspace\\/project\\/.git\$/{t=1} t && /read_only: true/{print; exit}" "${PY_}" | grep -q read_only && grep -qF "source: \${MINDSTONE_PROJECT_DIR:?no project folder in .env}/.git" "${PY_}"'
check "(P10) the overlay adds /scratch and the exec server's three variables (the folder, scratch, the folder's host path), nothing else" '[[ "$(grep -cE "^      - /scratch:" "${PY_}")" == 1 && "$(grep -cE "^    [a-z_]+:" "${PY_}")" == 3 && "$(grep -cE "^      SANDBOX_[A-Z_]+:" "${PY_}")" == 3 ]] && grep -qxF "      SANDBOX_PROJECT_DIR: /workspace/project" "${PY_}" && grep -qxF "      SANDBOX_SCRATCH_DIR: /scratch" "${PY_}" && grep -qxF "      SANDBOX_PROJECT_HOST_DIR: \${MINDSTONE_PROJECT_DIR:?no project folder in .env}" "${PY_}" && ! grep -qE "^  [a-z]" <(sed -n "/^services:/,\$p" "${PY_}" | tail -n +2 | grep -v "^  sandbox:")'
check "(P10) the caseless file binds the seven other spellings of .git, each read-only, never creating them" '[[ "$(grep -cE "^ +read_only: true$" "${CL}")" == 7 && "$(grep -cE "^ +create_host_path: false$" "${CL}")" == 7 && "$(grep -oE "target: /workspace/project/\.[gG][iI][tT]$" "${CL}" | sort -u | wc -l | tr -d " ")" == 7 ]] && ! grep -q "target: /workspace/project/.git$" "${CL}"'
check "(P10) no compose file mounts the Docker socket" '! grep -q "docker.sock" "${CY}" "${PY_}" "${CL}"'
check "(P10) sandbox/Dockerfile trusts /workspace/project for git and has a /scratch mount point" 'grep -qxF "RUN git config --system --add safe.directory /workspace/project" "${ROOT}/sandbox/Dockerfile" && grep -qE "mkdir -p .* /scratch( |$)" "${ROOT}/sandbox/Dockerfile"'

echo "== (P14) a git that ignores GIT_NO_LAZY_FETCH: a warning when a checkout is described, never a refusal =="
# lazy_leg LABEL VERSION WARNS: an install with a stub git reporting VERSION goes ahead, with the warning (WARNS=1) or
# without it.
lazy_leg() {
  STUB_GIT_VERSION="$2" run "${S}/$1"
  if [[ "$3" == 1 ]]; then
    check "(P14) $1: git $2 ignores GIT_NO_LAZY_FETCH: the install goes ahead, warning why" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* && "${out}" == *"ignores GIT_NO_LAZY_FETCH (git 2.45.0 and later honor it"* ]]'
  else
    check "(P14) $1: git $2 honors GIT_NO_LAZY_FETCH: no such warning" '[[ "${rc}" == 0 && "${out}" == *"MindStone is running."* && "${out}" != *"GIT_NO_LAZY_FETCH"* ]]'
  fi
}
lazy_leg git-2.40.0 2.40.0 1
lazy_leg git-2.40.0-windows 2.40.0.windows.1 1
lazy_leg git-2.40.2 2.40.2 0
lazy_leg git-2.44.0 2.44.0 1
lazy_leg git-2.44.1 2.44.1 0
lazy_leg git-2.45.0 2.45.0 0

echo "== (P17) a git that can't say its version: the run goes on, and the refusal names the real reason =="
# A checkout is described (--source), so the GIT_NO_LAZY_FETCH check reads git's version: none, so no warning, and the
# install goes ahead past "Install dir:".
STUB_GIT_VERSION_FAILS=1 run "${S}/git-no-version"
check "(P17) git-no-version: the install goes ahead past \"Install dir:\", with no GIT_NO_LAZY_FETCH warning" '[[ "${rc}" == 0 && "${out}" == *"Install dir:"* && "${out}" == *"MindStone is running."* && "${out}" != *"GIT_NO_LAZY_FETCH"* ]]'
# A git configuration that can't be read, with a git that can't say its version: refused for the configuration, not
# for the version, and not stopped without a reason.
mkrepo "${P}/cfg-unreadable-no-version"
STUB_GIT_VERSION_FAILS=1 GIT_CONFIG_GLOBAL="${TMP_DIR}/broken.gitconfig" refused_exact cfg-unreadable-no-version "its git configuration can't be read (git config --list failed); install git, or fix the configuration so git can read it" --project "${P}/cfg-unreadable-no-version"

if [[ "${FAILED}" -gt 0 ]]; then echo "${FAILED} check(s) failed."; completed=1; exit 1; fi
echo "Project folder smoke passed."
completed=1
